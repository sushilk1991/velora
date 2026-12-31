"""Model registry + download management (huggingface_hub)."""

from __future__ import annotations

import functools
import threading
from contextlib import contextmanager
import hashlib
import logging
import json
import struct
import zipfile
import re
import shutil
import time
from dataclasses import asdict, dataclass
from pathlib import Path

log = logging.getLogger("velora.models")

TRANSCRIBE_CPP_Q8_MODEL = "handy-computer/whisper-large-v3-turbo-gguf"
TRANSCRIBE_CPP_Q8_REVISION = "d222c9f621c1128299248f2ded4d8a1820519780"
TRANSCRIBE_CPP_Q8_SHA256 = "d5e65f2b0828802ae2c231673d31982cebe3a778c95d9494a9f3efee6bd17448"
# Cohere Transcribe 2 Nano (Apache-2.0) as a transcribe.cpp GGUF. SHA-256 is
# the Hub LFS digest at the pinned revision, re-hashed locally (2026-12-08).
COHERE_NANO_MODEL = "handy-computer/cohere-transcribe-2.0-nano-gguf:Q4_K_M"
COHERE_NANO_REPO = "handy-computer/cohere-transcribe-2.0-nano-gguf"
COHERE_NANO_FILE = "cohere-transcribe-2.0-nano-Q4_K_M.gguf"
COHERE_NANO_REVISION = "e964315c3683c5c767418452ccce0819f455ac11"
COHERE_NANO_SHA256 = "96685bb54510d43e6cd7c729d02931a232466721cc4de3cec5d5d4f3438bcf81"
# Cohere's language hints; anything else decodes with automatic language ID.
COHERE_NANO_LANGUAGES = frozenset({
    "en", "es", "fr", "de", "it", "pt", "el", "nl", "pl", "zh", "ja", "ko", "vi", "ar",
})
# TinyASR (Apache-2.0): one pack of 1-4 languages decodes one language at a
# time and never detects it, so each catalog entry fixes both. SHA-256 is the
# Hub LFS digest at the pinned revision.
TINYASR_REPO = "TelegramMessenger/TinyASR"
TINYASR_REVISION = "0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239"


@dataclass(frozen=True)
class TinyASRPack:
    language: str
    file: str
    sha256: str


_TINYASR_FILES = {
    "hi-mr-ur": "e3e961db0dfb0fc7508b70015280a1e7aae97d5a458840ca08b7d475e59a94ed",
    "en-ru-uk": "5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53",
    "en-es-it-pt": "7f2dcfcf16abd076769291aff538afa48ae08697c1ec69b90c7b9896f28b2e20",
    "fr-de": "bad824503ae2250abab9004e36e863746e540209e01200a2294314e185a6b226",
}
TINYASR_PACKS = {
    f"{TINYASR_REPO}:{language}": TinyASRPack(
        language, f"models/{file}.tzf.gz", _TINYASR_FILES[file])
    for language, file in (
        ("hi", "hi-mr-ur"), ("ru", "en-ru-uk"), ("es", "en-es-it-pt"), ("de", "fr-de"),
    )
}
# Native LFM3 writing model: Velora's own Q4_K_M fine-tune served by the
# bundled velora-cleanup-native worker, not mlx-lm. One pinned GGUF downloads
# from a GitHub release; native_runtime owns its SHA, size and local paths.
NATIVE_LFM3_MODEL = "velora/lfm3-q4_k_m"
NATIVE_LFM3_URL = (
    "https://github.com/sushilk1991/velora/releases/download/"
    "models-lfm3-v4/velora-lfm3-q4_k_m.gguf"
)
# Registry sizes are decimal gigabytes of download (Hub byte counts).
_BYTES_PER_GB = 10**9
_SINGLE_FILE_MODELS = {
    TRANSCRIBE_CPP_Q8_MODEL: "whisper-large-v3-turbo-Q8_0.gguf",
    COHERE_NANO_MODEL: COHERE_NANO_FILE,
    **{model: pack.file for model, pack in TINYASR_PACKS.items()},
}
# Model ids that are not themselves Hub repo ids (a colon selects one file
# out of a many-model repository); ensure_downloaded downloads from here.
_SINGLE_FILE_REPOS = {
    COHERE_NANO_MODEL: COHERE_NANO_REPO,
    **dict.fromkeys(TINYASR_PACKS, TINYASR_REPO),
}
_SINGLE_FILE_REVISIONS = {
    TRANSCRIBE_CPP_Q8_MODEL: TRANSCRIBE_CPP_Q8_REVISION,
    COHERE_NANO_MODEL: COHERE_NANO_REVISION,
    **dict.fromkeys(TINYASR_PACKS, TINYASR_REVISION),
}
_SINGLE_FILE_SHA256 = {
    TRANSCRIBE_CPP_Q8_MODEL: TRANSCRIBE_CPP_Q8_SHA256,
    COHERE_NANO_MODEL: COHERE_NANO_SHA256,
    **{model: pack.sha256 for model, pack in TINYASR_PACKS.items()},
}

def is_english_only_whisper_cpp(model_id: str) -> bool:
    """True for a local whisper.cpp `.en.bin` file, which decodes English only
    and must be told so: asking it for auto/hi/... warns per window and some
    builds mis-decode."""
    return Path(model_id).name.lower().endswith(".en.bin")


# Dictation language scopes pick the default STT model (see _STT_TIERS).
LANGUAGE_SCOPES = ("multilingual", "english")

PARAKEET_V3_MODEL = "mlx-community/parakeet-tdt-0.6b-v3"
PARAKEET_V3_INT8_MODEL = PARAKEET_V3_MODEL + ":int8"
QWEN_ASR_MODEL = "mlx-community/Qwen3-ASR-1.7B-4bit"
QWEN_ASR_FAST_MODEL = "mlx-community/Qwen3-ASR-0.6B-8bit"
QWEN_ASR_ACCURACY_MODEL = "mlx-community/Qwen3-ASR-1.7B-5bit"
# Speech catalog IDs a later build replaced. A saved choice loads its
# successor instead of falling through create_backend to Parakeet: 5-bit
# matched the 8-bit Max Accuracy build's measured WER at a 0.7 GB smaller
# download. AppConfig.swift's STTModel.superseded mirrors this map.
SUPERSEDED_STT_MODELS: dict[str, str] = {
    "mlx-community/Qwen3-ASR-1.7B-8bit": QWEN_ASR_ACCURACY_MODEL,
}
# Qwen3-ASR's explicit language hints (auto leaves decoding unconstrained).
QWEN_ASR_LANGUAGES = {
    "zh": "Chinese", "en": "English", "yue": "Cantonese", "ar": "Arabic",
    "de": "German", "fr": "French", "es": "Spanish", "pt": "Portuguese",
    "id": "Indonesian", "it": "Italian", "ko": "Korean", "ru": "Russian",
    "th": "Thai", "vi": "Vietnamese", "ja": "Japanese", "tr": "Turkish",
    "hi": "Hindi", "ms": "Malay", "nl": "Dutch", "sv": "Swedish",
    "da": "Danish", "fi": "Finnish", "pl": "Polish", "cs": "Czech",
    "fil": "Filipino", "fa": "Persian", "el": "Greek", "ro": "Romanian",
    "hu": "Hungarian", "mk": "Macedonian",
}
_PARAKEET_QUANT_PARENTS = {
    PARAKEET_V3_INT8_MODEL: (PARAKEET_V3_MODEL, 8),
}
# Speech models the catalog no longer offers. Config.reload moves a saved
# choice to the scope-and-RAM recommendation (`recommended_stt_model`).
REMOVED_STT_MODELS = frozenset({
    "ggerganov/whisper.cpp:ggml-tiny.en",
    "ggerganov/whisper.cpp:ggml-base.en",
    "ggerganov/whisper.cpp:ggml-base",
    "ggerganov/whisper.cpp:ggml-small.en",
    "ConwayResearch/Underdog-Bark-3.0",
    "ConwayResearch/Underdog-Bark-3.0-Clean",
    "ConwayResearch/Underdog-Bark-3.0:coreml-ane",
    "mlx-community/whisper-large-v3-mlx",
    "mlx-community/whisper-large-v3-turbo-q4",
    "knownsense/whisper-hindi-apex-mlx",
    "mlx-community/parakeet-tdt-0.6b-v2",
    "mlx-community/parakeet-tdt-0.6b-v2:int8",
})


@dataclass(frozen=True)
class ModelInfo:
    id: str
    name: str  # short title for the Models pane ("Whisper Turbo")
    kind: str  # "stt" | "cleanup"
    backend: str  # qwen3_asr | parakeet | whisper | transcribe-cpp | transcribe-cpp-cohere | tinyasr | mlx-lm
    size: str  # human-readable download size
    description: str


REGISTRY: list[ModelInfo] = [
    ModelInfo(
        id=QWEN_ASR_MODEL, name="Qwen3-ASR", kind="stt", backend="qwen3_asr",
        size="1.6 GB",
        description="Accurate local dictation for Macs with 16 GB or more. 30 languages, including English, Spanish, Hindi, French, German, Chinese, Japanese and Arabic. Supports bilingual code-switching.",
    ),
    ModelInfo(
        id=QWEN_ASR_FAST_MODEL, name="Qwen3-ASR Fast", kind="stt", backend="qwen3_asr",
        size="1.0 GB",
        description="Fast dictation for English and Macs with 8 GB of memory. Also supports 30 languages and bilingual code-switching.",
    ),
    ModelInfo(
        id=QWEN_ASR_ACCURACY_MODEL, name="Qwen3-ASR Max Accuracy", kind="stt", backend="qwen3_asr",
        size="1.8 GB",
        description="Highest Qwen3-ASR accuracy, with a larger download and memory footprint. 30 languages and bilingual code-switching.",
    ),
    ModelInfo(
        id=COHERE_NANO_MODEL, name="Cohere Transcribe 2 Nano", kind="stt",
        backend="transcribe-cpp-cohere", size="0.34 GB",
        description="Fastest and most accurate for English and 13 European/Asian languages (~35 ms, 340 MB). For Hindi/Hinglish or custom dictionary hotwords, use Qwen3-ASR.",
    ),
    ModelInfo(
        id="mlx-community/whisper-large-v3-turbo",
        name="Whisper Turbo",
        kind="stt",
        backend="whisper",
        size="1.6 GB",
        description=(
            "Fast, and understands 99 languages, including Hindi, Indian "
            "English, Mandarin, Arabic, Spanish and French."
        ),
    ),
    ModelInfo(
        id=TRANSCRIBE_CPP_Q8_MODEL,
        name="Whisper Turbo Q8 (Experimental)",
        kind="stt",
        backend="transcribe-cpp",
        size="0.9 GB",
        description=(
            "Faster and smaller than Whisper Turbo, with the same languages. "
            "Still in testing."
        ),
    ),
    ModelInfo(
        id=PARAKEET_V3_INT8_MODEL,
        name="Parakeet v3 Fast (8-bit)",
        kind="stt",
        backend="parakeet",
        size="0.7 GB",
        description=(
            "Ultra-fast 8-bit quantized Parakeet v3 (~730 MB runtime footprint). "
            "English and 24 European languages with minimal latency."
        ),
    ),
    ModelInfo(
        id=PARAKEET_V3_MODEL,
        name="Parakeet v3",
        kind="stt",
        backend="parakeet",
        size="2.5 GB",
        description=(
            "Fastest. English and 24 European languages. No Hindi, Mandarin "
            "or Arabic."
        ),
    ),
    ModelInfo(
        id=f"{TINYASR_REPO}:hi", name="TinyASR Hindi", kind="stt",
        backend="tinyasr", size="0.03 GB",
        description=(
            "Hindi and Hinglish only. More accurate and faster than "
            "Qwen3-ASR in our tests, and keeps English words in English "
            "letters. Drops speech that is mostly English."
        ),
    ),
    ModelInfo(
        id=f"{TINYASR_REPO}:ru", name="TinyASR Russian", kind="stt",
        backend="tinyasr", size="0.03 GB",
        description=(
            "Russian only. More accurate and faster than Qwen3-ASR in our "
            "tests. Uses about 0.3 GB of memory."
        ),
    ),
    ModelInfo(
        id=f"{TINYASR_REPO}:es", name="TinyASR Spanish", kind="stt",
        backend="tinyasr", size="0.03 GB",
        description=(
            "Spanish only. The smallest download, and uses about 0.4 GB of "
            "memory. Cohere Transcribe 2 Nano makes fewer mistakes."
        ),
    ),
    ModelInfo(
        id=f"{TINYASR_REPO}:de", name="TinyASR German", kind="stt",
        backend="tinyasr", size="0.03 GB",
        description=(
            "German only. The smallest download, and uses about 0.3 GB of "
            "memory. Cohere Transcribe 2 Nano makes fewer mistakes."
        ),
    ),
    # --- cleanup / formatting LLMs: the native default, then MLX by size ---
    ModelInfo(
        id=NATIVE_LFM3_MODEL,
        name="LFM3 Fast",
        kind="cleanup",
        backend="native_lfm3",
        size="1.1 GB",
        description=(
            "Recommended default. Covers 90% of dictation, live cleanup, and "
            "Action Mode at 4-6x speed and ~2 GB RAM."
        ),
    ),
    ModelInfo(
        id="mlx-community/Qwen3.5-2B-MLX-4bit",
        name="Compact",
        kind="cleanup",
        backend="mlx-lm",
        size="1.7 GB",
        description=(
            "For Macs with 8 GB of memory. Uses the least memory and disk."
        ),
    ),
    ModelInfo(
        id="mlx-community/Qwen3.5-4B-MLX-4bit",
        name="Balanced",
        kind="cleanup",
        backend="mlx-lm",
        size="3.1 GB",
        description=(
            "Max Accuracy option for Macs with 16 GB of memory. The Quality "
            "model in about half the memory; about 3x slower than LFM3 Fast."
        ),
    ),
    ModelInfo(
        id="mlx-community/Qwen3.5-4B-MLX-8bit",
        name="Quality",
        kind="cleanup",
        backend="mlx-lm",
        size="5.2 GB",
        description=(
            "Max Accuracy for Macs with 24 GB of memory or more. The cleanest "
            "writing; about 3x slower than LFM3 Fast."
        ),
    ),
]

_BY_ID = {m.id: m for m in REGISTRY}

# Cleanup-model tiers by physical RAM (GB), largest that fits first. LFM3
# Fast needs ~2 GB, so it is the default on every Mac; the Qwen MLX models
# remain selectable as Max Accuracy options.
_CLEANUP_TIERS: list[tuple[int, str]] = [
    (0, NATIVE_LFM3_MODEL),
]

# Writing models a previous build shipped as a RAM-tier default, each mapped to
# its replacement in the SAME size class — a user who took a small model for
# speed and disk keeps a small model. `Config` rewrites a matching
# `cleanup_model` once (guarded by a config marker), the server's normal
# startup path downloads the replacement with the usual progress UI, and the
# old weights are pruned only after the replacement has actually loaded.
SUPERSEDED_CLEANUP_MODELS: dict[str, str] = {
    "mlx-community/Qwen3-1.7B-8bit": "mlx-community/Qwen3.5-2B-MLX-4bit",
    "mlx-community/Qwen3-4B-Instruct-2507-4bit": "mlx-community/Qwen3.5-4B-MLX-4bit",
}


@functools.lru_cache(maxsize=1)
def physical_ram_gb() -> float:
    """Total physical RAM in GB (macOS `hw.memsize`); 16.0 if it can't be read.

    Cached: RAM doesn't change at runtime and this shells out to `sysctl`, which
    shouldn't run on the event loop for every `status` request."""
    import subprocess

    try:
        out = subprocess.check_output(["/usr/sbin/sysctl", "-n", "hw.memsize"], timeout=2)
        return int(out.strip()) / (1024**3)
    except Exception:  # noqa: BLE001 — detection is best-effort
        return 16.0


def recommended_cleanup_model(ram_gb: float | None = None) -> str:
    """Pick the best cleanup model that comfortably fits this Mac's RAM."""
    ram = ram_gb if ram_gb is not None else physical_ram_gb()
    for min_gb, model_id in _CLEANUP_TIERS:
        if ram >= min_gb:
            return model_id
    return _CLEANUP_TIERS[-1][1]


# STT defaults by language scope, tiered by RAM (GB), best-that-fits first.
# English: Cohere Nano on every Mac (owner bench, 47 English clips: 2.6% WER
# at ~36 ms p50 vs Qwen3-ASR 1.7B-4bit's 4.1% at ~151 ms). Multilingual keeps
# Qwen3-ASR: Cohere has no Hindi/Hinglish and no hotwords.
_STT_TIERS: dict[str, list[tuple[int, str]]] = {
    "english": [(0, COHERE_NANO_MODEL)],
    "multilingual": [
        (16, QWEN_ASR_MODEL),
        (0, QWEN_ASR_FAST_MODEL),
    ],
}


def recommended_stt_model(
    language_scope: str = "multilingual", ram_gb: float | None = None
) -> str:
    """Default STT model for a dictation language scope on this Mac.

    The onboarding flow asks whether the user dictates English or other
    languages too; the answer picks the scope. An unrecognized scope falls
    back to the historical multilingual default rather than refusing to
    start.
    """
    scope = language_scope if language_scope in LANGUAGE_SCOPES else "multilingual"
    ram = ram_gb if ram_gb is not None else physical_ram_gb()
    for min_gb, model_id in _STT_TIERS[scope]:
        if ram >= min_gb:
            return model_id
    return _STT_TIERS[scope][-1][1]


def parakeet_quant_bits(ram_gb: float | None = None) -> int | None:
    """Affine-quantization tier for parakeet models; None = full precision.

    One fp16 download serves every Mac: the engine derives an int8 (or int4)
    cache locally instead of asking the user to download a separate variant.
    With retained floating parameters converted to FP16 first, the derived
    int8 Parakeet v2 artifact measured 734 MB versus the 2.47 GB Hub source.
    This is a disk-size comparison, not an RSS claim: from_pretrained also
    casts the original source at load time. Speed depends on the backend
    and hardware. Full precision stays on Macs with RAM to spare; int4 is
    the floor for 8 GB machines.
    """
    ram = ram_gb if ram_gb is not None else physical_ram_gb()
    if ram >= 24:
        return None
    if ram >= 12:
        return 8
    return 4


def parakeet_requested_bits(
    model_id: str, ram_gb: float | None = None
) -> int | None:
    """Explicit quantization override for `:int8` fast Parakeet aliases, falling
    back to the RAM-tier policy for standard Parakeet IDs."""
    explicit = _PARAKEET_QUANT_PARENTS.get(model_id)
    if explicit is not None:
        tier = parakeet_quant_bits(ram_gb)
        # On 8 GB Macs keep int4 floor; on 12+ GB Macs honor explicit 8-bit.
        return min(explicit[1], tier) if tier is not None else explicit[1]
    return parakeet_quant_bits(ram_gb)


def registry_payload() -> list[dict[str, str]]:
    return [asdict(m) for m in REGISTRY]


def lookup(model_id: str) -> ModelInfo | None:
    return _BY_ID.get(model_id)


def hub_repo(model_id: str) -> str:
    """Resolve a catalog file selector to its real Hub repository.

    Only registered aliases are mapped; arbitrary colon IDs still fail Hub
    validation. Owned cache identity remains the catalog ID, not this repo.
    """
    if model_id in _PARAKEET_QUANT_PARENTS:
        return _PARAKEET_QUANT_PARENTS[model_id][0]
    return _SINGLE_FILE_REPOS.get(model_id, model_id)


@functools.lru_cache(maxsize=8)
def _verified_sha256(path: str, size: int, mtime_ns: int, expected: str) -> bool:
    """Hash an immutable Hub artifact once per process/stat identity."""
    del size, mtime_ns  # cache-key inputs; the path is streamed below
    digest = hashlib.sha256()
    with Path(path).open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest() == expected


def native_model_path() -> str | None:
    """SHA-verified local LFM3 weights, without any network request.

    Prefers the downloaded copy, then a legacy trial kit's identical weights.
    Hashes once per file identity per process; call off the event loop.
    """
    import os
    import stat as stat_module
    from .native_runtime import MODEL_BYTES, MODEL_SHA256, native_model_candidates

    for path in native_model_candidates():
        try:
            info = path.lstat()
        except OSError:
            continue
        if not stat_module.S_ISREG(info.st_mode) or info.st_size != MODEL_BYTES:
            continue
        try:
            if _verified_sha256(os.fspath(path), info.st_size, info.st_mtime_ns, MODEL_SHA256):
                return str(path)
        except OSError:
            continue
    return None


def _single_file_is_valid(model_id: str, path: str) -> bool:
    expected = _SINGLE_FILE_SHA256.get(model_id)
    if expected is None:
        return True
    try:
        stat = Path(path).stat()
        return _verified_sha256(
            str(Path(path).resolve()), stat.st_size, stat.st_mtime_ns,
            expected,
        )
    except OSError:
        return False


# Bound legacy tensor-header JSON parsing before reading data.
_MAX_SAFE_HEADER = 100_000_000
_SAFE_LENGTH_BYTES = 8
_WHISPER_DIMENSIONS = (
    "n_mels", "n_audio_ctx", "n_audio_state", "n_audio_head", "n_audio_layer",
    "n_vocab", "n_text_ctx", "n_text_state", "n_text_head", "n_text_layer",
)


def _blob_valid(path: Path) -> bool:
    """Verify Hub symlink identities when available; plain legacy files lack digests."""
    from .download_cache import _File, _file_valid

    if not path.is_file() or path.stat().st_size == 0:
        return False
    if not path.is_symlink():
        return True
    digest = path.resolve().name
    if re.fullmatch(r"[0-9a-f]{64}", digest):
        return _file_valid(path, _File(path.name, path.stat().st_size, digest, "sha256"))
    if re.fullmatch(r"[0-9a-f]{40}", digest):
        return _file_valid(path, _File(path.name, path.stat().st_size, digest, "git-sha1"))
    return False


def _weights_valid(path: Path) -> bool:
    # Legacy cache checks format/extent plus available blob digests, not model
    # tensor semantics. The live backend load remains the adoption gate.
    if not _blob_valid(path):
        return False
    if path.suffix == ".npz":
        with zipfile.ZipFile(path) as archive:
            return bool(archive.namelist()) and archive.testzip() is None
    with path.open("rb") as handle:
        length_bytes = handle.read(_SAFE_LENGTH_BYTES)
        if len(length_bytes) != _SAFE_LENGTH_BYTES:
            return False
        length = struct.unpack("<Q", length_bytes)[0]
        if not 0 < length <= min(_MAX_SAFE_HEADER, path.stat().st_size - _SAFE_LENGTH_BYTES):
            return False
        header = json.loads(handle.read(length))
    data_size = path.stat().st_size - length - _SAFE_LENGTH_BYTES
    end = 0
    tensors = []
    for name, tensor in header.items():
        if name == "__metadata__":
            continue
        start, stop = tensor["data_offsets"]
        if not isinstance(tensor["shape"], list) or not tensor["dtype"]:
            return False
        if not isinstance(start, int) or not isinstance(stop, int) or start < 0 or stop < start:
            return False
        tensors.append((start, stop))
    for start, stop in sorted(tensors):
        if start != end:
            return False
        end = stop
    return bool(tensors) and end == data_size


def _json_valid(path: Path) -> bool:
    return _blob_valid(path) and isinstance(json.loads(path.read_text()), dict)


def _infer_backend(config: dict) -> str:
    if config.get("model_type") == "qwen3_asr":
        return "qwen3_asr"
    if all(key in config for key in _WHISPER_DIMENSIONS):
        return "whisper"
    target = config.get("target", "")
    if isinstance(target, str) and target.startswith("nemo.collections.asr.models."):
        return "parakeet"
    return "mlx-lm"


def _legacy_valid(model_id: str, path: str) -> bool:
    """Backend-required artifact check for pre-manifest installed snapshots."""
    root = Path(path)
    info = lookup(model_id)
    backend = info.backend if info else None
    try:
        if not _json_valid(root / "config.json"):
            return False
        config = json.loads((root / "config.json").read_text())
        # Registry selection remains authoritative. Custom snapshots identify
        # their required speech format through config, not cleanup-model defaults.
        if backend is None:
            backend = _infer_backend(config)
        if backend == "whisper":
            if any(not isinstance(config.get(key), int) or config[key] <= 0 for key in _WHISPER_DIMENSIONS):
                return False
            weights = root / "weights.safetensors"
            if not weights.exists():
                weights = root / "weights.npz"
            return _weights_valid(weights)
        if backend == "parakeet":
            if not config.get("target") or not config.get("encoder") or not config.get("preprocessor"):
                return False
            return _weights_valid(root / "model.safetensors")
        if not config.get("model_type"):
            return False
        if not _json_valid(root / "tokenizer_config.json"):
            return False
        if backend == "qwen3_asr" and not _json_valid(root / "preprocessor_config.json"):
            return False
        tokenizer = root / "tokenizer.json"
        if tokenizer.exists():
            if not _json_valid(tokenizer):
                return False
        elif backend == "qwen3_asr":
            if not (_json_valid(root / "vocab.json") and _blob_valid(root / "merges.txt")):
                return False
        elif not _blob_valid(root / "tokenizer.model"):
            return False
        index = root / "model.safetensors.index.json"
        if index.exists():
            if not _json_valid(index):
                return False
            mapping = json.loads(index.read_text())["weight_map"]
            names = set(mapping.values())
            if not names:
                return False
            weights = []
            for name in names:
                candidate = Path(name)
                if candidate.is_absolute() or ".." in candidate.parts:
                    return False
                weights.append(root / candidate)
        else:
            weights = list(root.glob("model*.safetensors"))
            # Shard numbering provides a completeness check even without an index.
            for weight in weights:
                match = re.fullmatch(r"model-(\d+)-of-(\d+)\.safetensors", weight.name)
                if match and len(weights) != int(match.group(2)):
                    return False
        return bool(weights) and all(_weights_valid(weight) for weight in weights)
    except (OSError, ValueError, TypeError, KeyError, AttributeError, zipfile.BadZipFile):
        return False


def _owned_cached(model_id: str) -> str | None:
    from .download_cache import _Cache, _cache_root

    try:
        cached = _Cache(_cache_root(), model_id)._cached()
        return cached[0] if cached else None
    except (OSError, ValueError):
        return None


def _legacy_cached(model_id: str) -> str | None:
    from huggingface_hub import hf_hub_download, snapshot_download
    from huggingface_hub.errors import LocalEntryNotFoundError

    try:
        filename = _SINGLE_FILE_MODELS.get(model_id)
        if filename:
            path = hf_hub_download(repo_id=hub_repo(model_id), filename=filename,
                                   revision=_SINGLE_FILE_REVISIONS[model_id], local_files_only=True)
            if not _single_file_is_valid(model_id, path):
                raise ValueError("legacy pinned artifact integrity failed")
            return path
        path = snapshot_download(repo_id=model_id, local_files_only=True)
        if not _legacy_valid(model_id, path):
            raise ValueError("legacy required artifact integrity failed")
        return path
    except LocalEntryNotFoundError:
        return None


_resolution_policy = threading.local()


@contextmanager
def installed_only():
    """Constrain one loader thread to installed files, even if a cache disappears."""
    previous = getattr(_resolution_policy, "installed_only", False)
    _resolution_policy.installed_only = True
    try:
        yield
    finally:
        _resolution_policy.installed_only = previous


def ensure_downloaded(model_id: str) -> str:
    """Return the local snapshot path, downloading only when not cached.

    Local-first: a complete cached snapshot is used without any network
    request — the Hub is only contacted when files are actually missing.
    """
    if model_id == NATIVE_LFM3_MODEL:
        path = native_model_path()
        if path is not None:
            return path
        if getattr(_resolution_policy, "installed_only", False):
            raise FileNotFoundError("The selected writing model is not installed")
        from .download_worker import _run
        return _run(model_id, Path(), False, lambda _: None)[0]

    local_path = Path(model_id).expanduser()
    if local_path.exists():
        resolved = str(local_path.resolve())
        log.info("model loaded from pinned local path %s", resolved)
        return resolved

    # Recovery downloads remain usable through existing synchronous model APIs.
    owned = _owned_cached(model_id)
    if owned is not None:
        return owned

    if getattr(_resolution_policy, "installed_only", False):
        cached = _legacy_cached(model_id)
        if cached is None:
            raise FileNotFoundError("The selected speech model is not installed")
        return cached

    info = lookup(model_id)
    if info is not None and info.backend == "qwen3_asr":
        # Reuse the pinned, bounded worker pipeline instead of fetching the
        # repository through a loader. Qwen's BPE/audio artifacts and weights
        # must share the same verified immutable snapshot.
        from .download_worker import _run
        from .download_cache import _cache_root
        return _run(model_id, _cache_root(), False, lambda _: None)[0]

    from huggingface_hub import hf_hub_download, snapshot_download
    from huggingface_hub.errors import LocalEntryNotFoundError

    filename = _SINGLE_FILE_MODELS.get(model_id)
    if filename is not None:
        revision = _SINGLE_FILE_REVISIONS[model_id]
        repo = hub_repo(model_id)
        try:
            path = hf_hub_download(
                repo_id=repo,
                filename=filename,
                revision=revision,
                local_files_only=True,
            )
            if _single_file_is_valid(model_id, path):
                log.info("model %s found in verified local cache at %s", model_id, path)
                return path
            log.warning("cached model %s failed SHA-256 verification; replacing it", model_id)
        except LocalEntryNotFoundError:
            pass
        log.info("downloading model %s artifact %s ...", model_id, filename)
        t0 = time.perf_counter()
        path = hf_hub_download(
            repo_id=repo, filename=filename, revision=revision,
            force_download=True,
        )
        if not _single_file_is_valid(model_id, path):
            raise OSError(f"downloaded model {model_id} failed SHA-256 verification")
        log.info("model %s ready at %s (%.1fs)", model_id, path, time.perf_counter() - t0)
        return path

    try:
        path = snapshot_download(repo_id=model_id, local_files_only=True)
        if _legacy_valid(model_id, path):
            log.info("model %s found in local cache at %s", model_id, path)
            return path
        log.warning("model %s has an incomplete or corrupt legacy cache", model_id)
    except LocalEntryNotFoundError:
        pass

    log.info("downloading model %s ...", model_id)
    t0 = time.perf_counter()
    path = snapshot_download(repo_id=model_id)
    if not _legacy_valid(model_id, path):
        raise OSError("Model cache integrity failed. Required model files are missing or corrupt.")
    log.info("model %s ready at %s (%.1fs)", model_id, path, time.perf_counter() - t0)
    return path


def cached_model_path(model_id: str) -> str | None:
    """Resolve an already installed, verified registered model without downloading."""
    info = lookup(model_id)
    if info is None or info.kind != "stt":
        return None
    try:
        return _owned_cached(model_id) or _legacy_cached(model_id)
    except Exception:
        return None


def is_cached(model_id: str) -> bool:
    """Probe owned manifests or backend-required legacy files without network."""
    if model_id == NATIVE_LFM3_MODEL:
        try:
            return native_model_path() is not None
        except Exception:  # noqa: BLE001 — probe must never raise
            return False
    try:
        return _owned_cached(model_id) is not None or _legacy_cached(model_id) is not None
    except Exception:  # noqa: BLE001 — probe must never raise
        return False


def expected_bytes(model_id: str) -> int | None:
    """Approximate download size from the registry ("1.6 GB" → bytes).

    GB is decimal, like the Hub's byte counts and the on-disk cache that
    download progress divides by this.
    """
    info = lookup(model_id)
    if info is None:
        return None
    m = re.match(r"([\d.]+)\s*GB", info.size or "")
    return int(float(m.group(1)) * _BYTES_PER_GB) if m else None


def _repo_cache_dir(model_id: str) -> Path | None:
    """Hub cache directory for a repo id, or None if the constant moved."""
    try:
        from huggingface_hub.constants import HF_HUB_CACHE
    except ImportError:  # pragma: no cover — constant moved
        return None
    return Path(HF_HUB_CACHE) / f"models--{model_id.replace('/', '--')}"


def remove_from_cache(model_id: str) -> int:
    """Delete a superseded model's Hub cache dir; returns bytes reclaimed.

    Hard-gated to `SUPERSEDED_CLEANUP_MODELS`: this deletes multi-GB weights,
    so it must be impossible to point at an arbitrary repo — including the
    model the user is currently running. Callers must additionally wait until
    the replacement has loaded (see `_prune_superseded_models`), so a failed
    upgrade never leaves a user with no writing model at all.
    """
    if model_id not in SUPERSEDED_CLEANUP_MODELS:
        raise ValueError(f"not a superseded model, refusing to delete: {model_id}")
    repo_dir = _repo_cache_dir(model_id)
    if repo_dir is None or not repo_dir.is_dir():
        return 0
    freed = cached_bytes(model_id)
    shutil.rmtree(repo_dir, ignore_errors=True)
    return 0 if repo_dir.is_dir() else freed


def cached_bytes(model_id: str) -> int:
    """Bytes currently on disk in the hub cache for this repo — includes
    in-flight `.incomplete` blobs, so it grows during a download and drives
    the first-run progress UI."""
    repo_dir = _repo_cache_dir(model_id)
    if repo_dir is None:
        return 0
    total = 0
    seen = set()
    if repo_dir.is_dir():
        for p in repo_dir.rglob("*"):
            try:
                if p.is_file():
                    stat = p.stat()
                    identity = (stat.st_dev, stat.st_ino)
                    if identity in seen:
                        continue
                    seen.add(identity)
                    total += stat.st_size
            except OSError:  # pragma: no cover — racing the downloader
                pass
    return total
