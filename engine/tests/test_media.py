"""File-transcription media decoding + batch splitting (pure + afconvert)."""

import shutil
import struct
import sys
import time
import types
import wave
from pathlib import Path

import numpy as np
import pytest
import soundfile as sf

from velora_engine import media
from velora_engine.media import (
    MAX_DURATION_S,
    MeetingAudio,
    SAMPLE_RATE,
    load_media,
    load_meeting_media,
    split_for_batch,
)

needs_afconvert = pytest.mark.skipif(shutil.which("afconvert") is None,
                                     reason="afconvert missing")


def _tone(seconds: float, freq: float = 440.0, rate: int = SAMPLE_RATE) -> np.ndarray:
    t = np.arange(int(seconds * rate)) / rate
    return (0.3 * np.sin(2 * np.pi * freq * t)).astype(np.float32)


def _write_wav(path: Path, pcm: np.ndarray, rate: int, channels: int = 1) -> None:
    pcm16 = (pcm * 32767.0).astype("<i2")
    if channels == 2:
        pcm16 = np.column_stack([pcm16, pcm16]).ravel()
    with wave.open(str(path), "wb") as w:
        w.setnchannels(channels)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(pcm16.tobytes())


def _meeting_caf(tmp_path, pcm=None, *, name="them.caf", subtype="FLOAT", rate=48_000):
    """A CAF under a meeting root; by default one second of stereo Float32
    silence, whose metadata passes validation."""
    root = tmp_path / "meetings"
    root.mkdir()
    src = root / name
    if pcm is None:
        pcm = np.zeros((rate, 2), dtype=np.float32)
    sf.write(str(src), pcm, rate, format="CAF", subtype=subtype)
    return src, root


def _load(src, root):
    return load_meeting_media(str(src), meeting_root=root, cancel=lambda: False)


def _expected_track(tmp_path: Path) -> MeetingAudio:
    """Use the production converted-file owner in loader success tests."""
    path = tmp_path / "expected-converted.caf"
    sf.write(str(path), np.zeros(SAMPLE_RATE, dtype=np.float32), SAMPLE_RATE,
             format="CAF", subtype="PCM_16")
    return MeetingAudio(path)


def _raise(exc):
    raise exc


def _append_to(path):
    with path.open("ab") as output:
        output.write(b"still recording")


# ---- split_for_batch ----


def test_short_clip_is_one_chunk():
    pcm = _tone(30.0)
    chunks = split_for_batch(pcm)
    assert len(chunks) == 1
    assert chunks[0] is pcm


def test_long_clip_splits_at_silence_and_concatenates():
    # 3 minutes of tone with a clear 2s silence around 55s and 115s.
    pcm = _tone(180.0)
    for at in (55.0, 115.0):
        lo = int(at * SAMPLE_RATE)
        pcm[lo : lo + 2 * SAMPLE_RATE] = 0.0
    chunks = split_for_batch(pcm, target_s=60.0, search_s=15.0)
    assert len(chunks) >= 2
    # Lossless: chunks concatenate to the exact original.
    assert np.array_equal(np.concatenate(chunks), pcm)
    # The first cut lands inside the silent gap, not mid-tone.
    assert 55 * SAMPLE_RATE <= len(chunks[0]) <= 57.5 * SAMPLE_RATE
    # No chunk is degenerate.
    assert all(len(c) >= 20 * SAMPLE_RATE for c in chunks)

    # No silence anywhere: still splits, still lossless.
    steady = _tone(200.0)
    chunks = split_for_batch(steady)
    assert len(chunks) >= 2
    assert np.array_equal(np.concatenate(chunks), steady)


def test_hour_long_track_chunks_in_linear_time_without_copying(tmp_path):
    # Sparse, file-backed zero audio keeps the fixture cheap while exercising
    # every boundary of a real one-hour meeting track. Chunks must remain views
    # into the decoded buffer, not duplicate hundreds of megabytes.
    samples = 60 * 60 * SAMPLE_RATE
    backing = tmp_path / "hour.f32"
    with backing.open("wb") as output:
        output.truncate(samples * np.dtype(np.float32).itemsize)
    pcm = np.memmap(backing, dtype=np.float32, mode="r", shape=(samples,))
    started = time.perf_counter()
    chunks = split_for_batch(pcm)
    elapsed = time.perf_counter() - started
    assert sum(map(len, chunks)) == samples
    assert 40 <= len(chunks) <= 100
    assert all(np.shares_memory(pcm, chunk) for chunk in chunks)
    assert elapsed < 5, f"one-hour boundary scan took {elapsed:.2f}s"


# ---- load_meeting_media ----


def test_meeting_path_accepts_a_recording_past_the_file_caps(tmp_path, monkeypatch):
    """A sparse five-hour CAF is over load_media's 2 GB cap, but an app-owned
    duration is never a permanent unsupported-audio reason."""
    duration_s, rate = 5 * 3600, 96_000
    assert duration_s > MAX_DURATION_S
    # A real CAF header and sparse PCM exercise the physical frame count.
    src, root = _meeting_caf(tmp_path, np.zeros((1, 2), dtype=np.float32), rate=rate)
    raw = bytearray(src.read_bytes())
    data = raw.index(b"data")
    raw[data + 4:data + 12] = (-1).to_bytes(8, "big", signed=True)
    src.write_bytes(raw)
    with src.open("r+b") as output:
        output.truncate(data + 16 + duration_s * rate * 2 * 4)
    expected = _expected_track(tmp_path)
    durations = []
    monkeypatch.setattr(media, "_convert_meeting",
                        lambda _src, seconds, **_kw: durations.append(seconds) or expected)

    with pytest.raises(ValueError, match=r"file too large \(over 2 GB\)"):
        load_media(str(src))
    assert _load(src, root) is expected
    assert durations == [duration_s]
    expected.close()


def test_load_meeting_media_accepts_legacy_m4a_inside_storage(tmp_path, monkeypatch):
    meeting_root = tmp_path / "meetings"
    meeting_root.mkdir()
    src = meeting_root / "them.m4a"
    src.write_bytes(b"legacy compressed meeting")
    alias = meeting_root / "legacy-link.m4a"
    alias.symlink_to(src)
    expected = _expected_track(tmp_path)
    decoded = []
    monkeypatch.setattr(media, "_convert_meeting", lambda path, duration, **_kwargs: (
        decoded.append((Path(path), duration)) or expected))
    monkeypatch.setattr(media, "_m4a_duration_s", lambda _src, **_kwargs: 60)

    assert _load(alias, meeting_root) is expected
    assert decoded == [(src.resolve(), 60)]
    expected.close()


def test_load_meeting_media_rejects_source_outside_app_storage(tmp_path):
    meeting_root = tmp_path / "meetings"
    meeting_root.mkdir()
    outside = tmp_path / "outside.caf"
    outside.write_bytes(b"placeholder")

    with pytest.raises(ValueError, match="outside Velora storage"):
        _load(outside, meeting_root)


@needs_afconvert
@pytest.mark.parametrize("subtype", ["PCM_16", "PCM_24", "PCM_32", "DOUBLE"])
def test_load_meeting_media_decodes_device_native_pcm_caf(tmp_path, subtype):
    """Mic capture writes the input device's native PCM. A USB mic delivers
    Int16, so the 2026-09-14 meeting failed on "unsupported meeting audio
    format" although afconvert decodes every one of these subtypes."""
    src, root = _meeting_caf(tmp_path, _tone(0.5, rate=48_000), subtype=subtype)
    pcm = _load(src, root)
    try:
        assert len(pcm) == SAMPLE_RATE // 2
        assert pcm.peak(cancel=lambda: False) > 0.25
    finally:
        pcm.close()


@needs_afconvert
def test_caf_metadata_parsed_once(tmp_path, monkeypatch):
    """The one CAF parse uses the already-open recording handle."""
    src, root = _meeting_caf(tmp_path, _tone(0.5, rate=48_000))
    original = media._recover_caf_info
    sources = []
    monkeypatch.setattr(media, "_recover_caf_info",
                        lambda source, size: sources.append(source) or original(source, size))
    track = _load(src, root)
    try:
        assert len(sources) == 1 and sources[0].closed
        assert len(track) == SAMPLE_RATE // 2
        assert track.peak(cancel=lambda: False) > 0.25
    finally:
        track.close()


def test_caf_rate_guard(tmp_path, monkeypatch):
    """An implausible CAF rate is rejected before conversion."""
    src, root = _meeting_caf(tmp_path, np.zeros(1, dtype=np.float32))
    raw = bytearray(src.read_bytes())
    raw[20:28] = struct.pack(">d", 768_000.0)
    src.write_bytes(raw)
    monkeypatch.setattr(media, "_convert_meeting",
                        lambda *_a, **_kw: pytest.fail("converter ran"))

    with pytest.raises(ValueError, match="unsupported meeting audio format"):
        _load(src, root)


def test_load_meeting_media_keeps_a_stable_unparseable_file_permanent(tmp_path):
    """Only a file that stays put and that libsndfile cannot parse is
    unsupported."""
    src, root = _meeting_caf(tmp_path)
    src.write_bytes(b"not a caf file" * 64)

    with pytest.raises(ValueError, match="unreadable meeting audio") as rejected:
        _load(src, root)
    assert not isinstance(rejected.value, media.TransientMediaError)


@pytest.mark.parametrize("mutate,parsed,match", [
    pytest.param(_append_to, "valid", "changed during validation", id="grew-after-parse"),
    # Changed bytes take precedence over an invalid parsed header.
    pytest.param(_append_to, "zero-rate", None, id="grew-and-header-invalid"),
    # A malformed header caught mid-write is a transient read.
    pytest.param(_append_to, ValueError("incomplete CAF header"), None, id="grew-mid-parse"),
    pytest.param(Path.unlink, ValueError("incomplete CAF header"), None, id="deleted-mid-parse"),
    pytest.param(None, OSError(24, "Too many open files"), None, id="emfile-on-open-handle"),
])
def test_caf_that_changes_or_cannot_be_read_during_validation_retries(
    tmp_path, monkeypatch, mutate, parsed, match
):
    """A recording still being written must never be judged by its header."""
    src, root = _meeting_caf(tmp_path)
    original = media._recover_caf_info

    def parse(source, size):
        info = None if isinstance(parsed, Exception) else original(source, size)
        if mutate:
            mutate(src)
        if info is None:
            raise parsed
        if parsed == "zero-rate":
            info.samplerate = 0
        return info

    monkeypatch.setattr(media, "_recover_caf_info", parse)
    with pytest.raises(media.TransientMediaError, match=match):
        _load(src, root)


def test_no_full_native_read(tmp_path, monkeypatch):
    """A converter failure never materializes the entire source."""
    src, root = _meeting_caf(tmp_path, np.zeros(48_000, dtype=np.float32))
    monkeypatch.setattr(sf, "read", lambda *_a, **_kw: pytest.fail("native read"))
    monkeypatch.setattr(media, "_convert_meeting",
                        lambda *_a, **_kw: _raise(ValueError("decode failed")))

    with pytest.raises(media.TransientMediaError, match="could not be converted"):
        _load(src, root)


@pytest.mark.parametrize("mutate", [_append_to, Path.unlink], ids=["grew", "deleted"])
def test_load_meeting_media_reports_a_conversion_failure_on_a_changing_file_as_transient(
    tmp_path, monkeypatch, mutate
):
    src, root = _meeting_caf(tmp_path)

    def failing_convert(path, _duration, **_kwargs):
        mutate(path)
        raise ValueError("afconvert failed: 'typ?'")

    monkeypatch.setattr(media, "_convert_meeting", failing_convert)
    with pytest.raises(media.TransientMediaError):
        _load(src, root)


def test_load_meeting_media_reports_a_file_changed_during_conversion_as_transient(
    tmp_path, monkeypatch
):
    expected = _expected_track(tmp_path)
    src, root = _meeting_caf(tmp_path)
    monkeypatch.setattr(media, "_convert_meeting",
                        lambda path, _duration, **_kwargs: _append_to(path) or expected)

    with pytest.raises(media.TransientMediaError, match="changed during conversion"):
        _load(src, root)
    assert expected._source.closed


def test_load_meeting_media_checks_free_disk_before_converting(tmp_path, monkeypatch):
    """afconvert on a full disk exits non-zero exactly like a decode
    rejection, so the room for its WAV is checked first."""
    src, root = _meeting_caf(tmp_path)
    monkeypatch.setattr(media.shutil, "disk_usage",
                        lambda _path: types.SimpleNamespace(total=1, used=1, free=0))
    monkeypatch.setattr(media, "_convert_meeting",
                        lambda _src, _duration, **_kwargs: pytest.fail("decoder must not run"))

    with pytest.raises(media.TransientMediaError, match="disk space"):
        _load(src, root)


# ---- load_media ----


def test_load_media_missing_file():
    with pytest.raises(ValueError, match="not found"):
        load_media("/nonexistent/velora-test.m4a")


def test_load_media_rejects_garbage(tmp_path):
    src = tmp_path / "notaudio.m4a"
    src.write_bytes(b"this is not audio at all" * 100)
    with pytest.raises(ValueError):
        load_media(str(src))


def test_load_media_wav_resamples_to_16k_mono(tmp_path):
    # 44.1kHz stereo in → 16kHz mono float32 out (via afconvert on macOS,
    # soundfile fallback elsewhere).
    src = tmp_path / "clip.wav"
    _write_wav(src, _tone(2.0, rate=44100), rate=44100, channels=2)
    pcm = load_media(str(src))
    assert pcm.dtype == np.float32
    assert pcm.ndim == 1
    assert abs(len(pcm) - 2 * SAMPLE_RATE) < SAMPLE_RATE // 10
    assert float(np.max(np.abs(pcm))) > 0.1


def test_soundfile_fallback_streams_resampling_without_full_file_read(
    tmp_path, monkeypatch
):
    src = tmp_path / "clip.flac"
    mono = _tone(3.0, rate=48_000)
    sf.write(str(src), np.column_stack([mono, mono * 0.5]), 48_000)
    decoded_reference, reference_rate = sf.read(
        str(src), dtype="float32", always_2d=True
    )
    real_sound_file = sf.SoundFile
    read_sizes = []

    class TrackedSoundFile:
        def __init__(self, *args, **kwargs):
            self.source = real_sound_file(*args, **kwargs)

        def __enter__(self):
            self.source.__enter__()
            return self

        def __exit__(self, *args):
            return self.source.__exit__(*args)

        def __getattr__(self, name):
            return getattr(self.source, name)

        def __len__(self):
            return len(self.source)

        def read(self, frames, *args, **kwargs):
            read_sizes.append(frames)
            return self.source.read(frames, *args, **kwargs)

    monkeypatch.setattr(
        media, "_load_via_afconvert", lambda _src: _raise(ValueError("force fallback")))
    monkeypatch.setattr(media, "_SOUNDFILE_SOURCE_BLOCK_BYTES", 64 * 1024)
    monkeypatch.setattr(sf, "SoundFile", TrackedSoundFile)
    monkeypatch.setattr(
        sf, "read",
        lambda *_args, **_kwargs: pytest.fail("module-level full read must not run"),
    )

    pcm = load_media(str(src))

    assert pcm.dtype == np.float32
    assert pcm.ndim == 1
    assert abs(len(pcm) - 3 * SAMPLE_RATE) < SAMPLE_RATE // 10
    assert float(np.max(np.abs(pcm))) > 0.1
    assert len(read_sizes) > 1
    assert max(read_sizes) * 2 * np.dtype(np.float32).itemsize <= 64 * 1024
    reference_mono = decoded_reference.mean(axis=1)
    reference_positions = (
        np.arange(len(pcm), dtype=np.float64) * reference_rate / SAMPLE_RATE
    )
    expected = np.interp(
        reference_positions,
        np.arange(len(reference_mono), dtype=np.float64),
        reference_mono,
    ).astype(np.float32)
    np.testing.assert_allclose(pcm, expected, atol=1e-6)


@pytest.mark.parametrize("frames,channels,match", [
    ((MAX_DURATION_S + 1) * 48_000, 2, "longer than 4 hours"),
    (48_000, 9, "unsupported audio channel count"),
])
def test_soundfile_rejects_from_the_header_before_decoding(
    tmp_path, monkeypatch, frames, channels, match
):
    src = tmp_path / "header-only.flac"
    src.write_bytes(b"placeholder")
    fake = types.SimpleNamespace(
        info=lambda _path: types.SimpleNamespace(
            frames=frames, samplerate=48_000, channels=channels),
        read=lambda *_args, **_kwargs: pytest.fail("payload must not be read"),
        SoundFile=lambda *_args, **_kwargs: pytest.fail("decoder must not open"),
    )
    monkeypatch.setitem(sys.modules, "soundfile", fake)

    with pytest.raises(ValueError, match=match):
        media._load_via_soundfile(src)


def test_read_wav_16k_keeps_decoded_samples_from_truncated_container(tmp_path):
    # A crash mid-write can cut the payload mid-sample. The reader must keep
    # every fully decoded sample instead of raising on the odd trailing byte.
    src = tmp_path / "whole.wav"
    _write_wav(src, _tone(1.0), rate=SAMPLE_RATE)
    data = src.read_bytes()
    truncated = tmp_path / "truncated.wav"
    truncated.write_bytes(data[: len(data) - 3])  # odd byte count in payload

    pcm = media._read_wav_16k(truncated)
    assert pcm.dtype == np.float32
    assert pcm.base is None
    # All but the last (half-cut) sample survive.
    assert len(pcm) >= SAMPLE_RATE - 2
    assert float(np.max(np.abs(pcm))) > 0.1


def test_read_wav_16k_rejects_absurd_declared_length_before_allocating(tmp_path):
    src = tmp_path / "huge.wav"
    _write_wav(src, _tone(0.1), rate=SAMPLE_RATE)
    data = bytearray(src.read_bytes())
    # Patch the data-chunk size to declare ~5 hours of frames.
    absurd = 5 * 3600 * SAMPLE_RATE * 2
    data[4:8] = (absurd + 36).to_bytes(4, "little")
    data[40:44] = absurd.to_bytes(4, "little")
    src.write_bytes(bytes(data))
    with pytest.raises(ValueError):
        media._read_wav_16k(src)
