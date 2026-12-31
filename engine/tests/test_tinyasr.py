"""TinyASR: catalog, language and retry contract. The C library is faked."""
import numpy as np
import pytest

from velora_engine import models, stt, tinyasr

HINDI = f"{models.TINYASR_REPO}:hi"


def speech(seconds):
    return np.full(int(seconds * stt.SAMPLE_RATE), 0.1, dtype=np.float32)


class FakePack:
    def __init__(self, path, language):
        self.path, self.language, self.clips, self.closed = path, language, [], False

    def transcribe(self, audio):
        self.clips.append(audio)
        return "नमस्ते"

    def close(self):
        self.closed = True


@pytest.fixture
def backend(monkeypatch):
    monkeypatch.delenv("VELORA_FAKE_STT", raising=False)
    monkeypatch.setattr(models, "ensure_downloaded", lambda _model_id: "/cache/hi.tzf.gz")
    monkeypatch.setattr(tinyasr, "TinyASR", FakePack)
    backend = stt.create_backend(HINDI, "en")
    backend.model_id = "/cache/hi.tzf.gz"  # as the server does around load()
    backend.load()
    return backend


def test_catalog_entries_match_the_packs():
    entries = [info.id for info in models.REGISTRY if info.backend == "tinyasr"]
    assert entries == list(models.TINYASR_PACKS)
    for model in entries:
        assert models.hub_repo(model) == models.TINYASR_REPO
        # A colon ID that downloads tens of megabytes, not a default anywhere.
        assert 25_000_000 < models.expected_bytes(model) < 45_000_000
        assert all(model != choice for tiers in models._STT_TIERS.values() for _, choice in tiers)


def test_catalog_entry_fixes_the_language(backend):
    assert type(backend) is stt.TinyASRBackend
    # The app's language setting says English; the Hindi pack stays Hindi.
    assert backend._native.language == "hi"
    assert not hasattr(backend, "set_vocabulary")
    assert stt.transcribe_clip(backend, speech(1)) == "नमस्ते"
    assert len(backend._native.clips[-1]) == stt.SAMPLE_RATE


def test_silence_never_reaches_the_decoder(backend):
    assert stt.transcribe_clip(backend, np.zeros(stt.SAMPLE_RATE, dtype=np.float32)) == ""
    assert backend._native.clips == []


def test_close_releases_the_pack(backend):
    pack = backend._native
    backend.close()
    assert pack.closed and not backend._loaded


@pytest.mark.parametrize("answers,passes", [
    (["one"], [(4, 0)]),
    (["", "two"], [(4, 0), (1, 0)]),
    (["", "", "three"], [(4, 0), (1, 0), (1, 16_000)]),
    (["", "", ""], [(4, 0), (1, 0), (1, 16_000)]),
])
def test_blank_beam_result_retries_greedy_then_padded(answers, passes):
    pack, calls, left = object.__new__(tinyasr.TinyASR), [], list(answers)

    def decode(audio, beam):
        calls.append((beam, len(audio) - stt.SAMPLE_RATE))
        return left.pop(0)

    pack._decode = decode
    assert pack.transcribe(speech(1)) == answers[-1]
    assert calls == passes


def test_missing_library_is_a_clear_error(monkeypatch, tmp_path):
    monkeypatch.setenv("VELORA_NATIVE_BINARY_DIR", str(tmp_path))
    monkeypatch.setattr(tinyasr, "LIBRARY_NAME", "absent.dylib")
    with pytest.raises(FileNotFoundError, match="does not include TinyASR"):
        tinyasr._native_directory()
