"""TinyASR through its C library: one language pack, decoded on the CPU.

Built by native/tinyasr/build.sh. The app exports its Resources/native as
VELORA_NATIVE_BINARY_DIR; a source checkout builds into build/native.
"""

from __future__ import annotations

import ctypes as ct
import gzip
import json
import os
from pathlib import Path

import numpy as np

LIBRARY_NAME = "libtinyasr.dylib"
VAD_NAME = "tinyasr-vad.onnx.gz"
_API_VERSION = 10
_THREADS = 4  # about 2x one thread on Apple Silicon; more is no faster
_BEAM = 4
_GREEDY = 1
_ERROR_BYTES = 512
_PAD = np.zeros(8_000, dtype=np.float32)  # 0.5 s at 16 kHz


def _native_directory() -> Path:
    directories = [Path(__file__).resolve().parents[3] / "build" / "native"]
    if explicit := os.environ.get("VELORA_NATIVE_BINARY_DIR"):
        directories.insert(0, Path(explicit).expanduser())
    for directory in directories:
        if (directory / LIBRARY_NAME).is_file() and (directory / VAD_NAME).is_file():
            return directory
    raise FileNotFoundError("This build of Velora does not include TinyASR")


def _library(path: Path) -> ct.CDLL:
    lib = ct.CDLL(os.fspath(path))
    pointer, text, size, integer = ct.c_void_p, ct.c_char_p, ct.c_size_t, ct.c_uint32
    for name, result, *arguments in (
        ("tinyasr_version", integer),
        ("tinyasr_load", pointer, text, size, text, size, text, size),
        ("tinyasr_free", None, pointer),
        ("tinyasr_set_threads", None, pointer, integer),
        ("tinyasr_file_new", pointer, pointer, text, integer, text, size),
        ("tinyasr_file_push", None, pointer, pointer, size),
        ("tinyasr_file_finish", None, pointer),
        ("tinyasr_file_next", text, pointer),
        ("tinyasr_file_free", None, pointer),
    ):
        function = getattr(lib, name)
        function.restype, function.argtypes = result, arguments
    if lib.tinyasr_version() != _API_VERSION:
        raise RuntimeError("TinyASR library version mismatch")
    return lib


class TinyASR:
    """One loaded pack. Not thread-safe: call it on the STT thread."""

    def __init__(self, pack: str | os.PathLike[str], language: str) -> None:
        directory = _native_directory()
        self._lib = _library(directory / LIBRARY_NAME)
        self._language = language.encode()
        weights = gzip.decompress(Path(pack).read_bytes())
        vad = gzip.decompress((directory / VAD_NAME).read_bytes())
        error = ct.create_string_buffer(_ERROR_BYTES)
        self._models = self._lib.tinyasr_load(
            weights, len(weights), vad, len(vad), error, _ERROR_BYTES)
        if not self._models:
            raise RuntimeError(f"TinyASR did not load: {error.value.decode(errors='replace')}")
        self._lib.tinyasr_set_threads(self._models, _THREADS)

    def transcribe(self, audio: np.ndarray) -> str:
        """Beam search returns nothing for some clips that hold speech, mostly
        Hinglish; greedy search, then room around the clip, recovers most."""
        return (self._decode(audio, _BEAM) or self._decode(audio, _GREEDY)
                or self._decode(np.concatenate([_PAD, audio, _PAD]), _GREEDY))

    def _decode(self, audio: np.ndarray, beam: int) -> str:
        if not self._models:
            raise RuntimeError("TinyASR is not loaded")
        audio = np.ascontiguousarray(audio, dtype=np.float32)
        error = ct.create_string_buffer(_ERROR_BYTES)
        file = self._lib.tinyasr_file_new(
            self._models, self._language, beam, error, _ERROR_BYTES)
        if not file:
            raise RuntimeError(f"TinyASR refused the clip: {error.value.decode(errors='replace')}")
        try:
            self._lib.tinyasr_file_push(file, audio.ctypes.data, len(audio))
            self._lib.tinyasr_file_finish(file)
            text = ""
            while (piece := self._lib.tinyasr_file_next(file)) is not None:
                for word in json.loads(piece):
                    text += ("" if word.get("join") else " ") + word["text"]
            return text.strip()
        finally:
            self._lib.tinyasr_file_free(file)

    def close(self) -> None:
        models, self._models = self._models, None
        if models:
            self._lib.tinyasr_free(models)
