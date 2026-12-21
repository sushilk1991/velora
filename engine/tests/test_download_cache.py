"""Owned download manifests, integrity and restart containment."""
import hashlib
import json

import pytest

from velora_engine.download_cache import _Cache, _File, _Manifest, _ManifestError


def manifest(payload=b"weights", revision="a" * 40):
    return _Manifest("example/model", revision, (
        _File("weights.bin", len(payload), hashlib.sha256(payload).hexdigest(), "sha256"),
    ))


def saved(root):
    cache, spec = _Cache(root, "example/model"), manifest()
    cache._save_manifest(spec)
    return cache, spec


def write(path, payload):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(payload)
    return path


def test_offline_cache_integrity(tmp_path):
    cache, spec = saved(tmp_path)
    path = write(cache._complete(spec, spec.files[0]), b"weights")
    assert cache._cached() == (str(path.parent), spec)
    path.write_bytes(b"corrupt")
    assert cache._cached() is None
    path.unlink()
    assert cache._cached() is None


def test_missing_shard(tmp_path):
    cache = _Cache(tmp_path, "example/model")
    shard = _File("second.bin", 1, hashlib.sha256(b"x").hexdigest(), "sha256")
    spec = _Manifest("example/model", "a" * 40, (*manifest().files, shard))
    cache._save_manifest(spec)
    write(cache._complete(spec, spec.files[0]), b"weights")
    assert cache._cached() is None


def test_restart_owned_only(tmp_path):
    # Restart drops this model's known partials only: not another model's, not
    # an unknown file beside them, not a completed file.
    cache, spec = saved(tmp_path)
    file = spec.files[0]
    part = write(cache._partial(spec, file), b"wei")
    theirs = write(_Cache(tmp_path, "other/model")._partial(spec, file), b"wei")
    unknown = write(part.parent / "someone-elses.part", b"not owned")
    complete = write(cache._complete(spec, file), b"weights")
    cache._restart()
    assert not part.exists()
    assert theirs.exists()
    assert unknown.read_bytes() == b"not owned"
    assert complete.read_bytes() == b"weights"


def test_restart_symlink_escape(tmp_path):
    cache = _Cache(tmp_path / "cache", "example/model")
    victim = write(tmp_path / "outside" / "keep.part", b"keep")
    cache._base.mkdir(parents=True)
    (cache._base / "partials").symlink_to(victim.parent, target_is_directory=True)
    with pytest.raises(ValueError, match="symlink"):
        cache._restart()
    assert victim.read_bytes() == b"keep"


def test_manifest_paths_identity(tmp_path):
    cache, spec = saved(tmp_path)
    path = cache._base / "manifests" / (spec.revision + ".json")
    original = path.read_text()
    # The stored document is identity only: no URL or token.
    assert set(json.loads(original)) == {"model", "revision", "files"}
    assert "http" not in original
    # A saved revision is immutable; the refusal neither rewrites nor quarantines it.
    with pytest.raises(ValueError, match="immutable"):
        cache._save_manifest(manifest(b"changed"))
    assert path.read_text() == original
    assert not (cache._base / "quarantine").exists()
    with pytest.raises(ValueError):
        cache._save_manifest(_Manifest("example/model", "../escape", manifest().files))
    with pytest.raises(ValueError):
        cache._save_manifest(_Manifest("example/model", "b" * 40, (
            _File("../escape", 1, "0" * 64, "sha256"),)))


def test_lock_excludes_owner(tmp_path):
    first = _Cache(tmp_path, "example/model")
    second = _Cache(tmp_path, "example/model")
    with first._lock():
        with pytest.raises(BlockingIOError):
            with second._lock():
                pass
    with second._lock():
        pass


def test_manifest_absent_invalid(tmp_path):
    cache = _Cache(tmp_path, "example/model")
    assert cache._manifest() is None
    write(cache._base / "current.json", b"broken json")
    with pytest.raises(ValueError, match="manifest"):
        cache._manifest()


def test_corruption_vs_incomplete(tmp_path):
    cache, spec = saved(tmp_path)
    assert not cache._has_corruption(spec)
    part = write(cache._partial(spec, spec.files[0]), b"wei")
    assert not cache._has_corruption(spec)
    part.write_bytes(b"invalid")
    assert cache._has_corruption(spec)
    part.unlink()
    write(cache._complete(spec, spec.files[0]), b"invalid")
    assert cache._has_corruption(spec)


def test_quarantine_rejects_links(tmp_path):
    cache = _Cache(tmp_path / "cache", "example/model")
    outside = tmp_path / "outside.json"
    outside.write_text("untouched")
    with cache._lock():
        current = cache._base / "current.json"
        current.symlink_to(outside)
        with pytest.raises(ValueError, match="symlink"):
            cache._quarantine(_ManifestError((current,)))
    assert outside.read_text() == "untouched"
    assert current.is_symlink()


def test_quarantine_scope(tmp_path):
    cache = _Cache(tmp_path, "example/model")
    with cache._lock():
        foreign = cache._base / "foreign.json"
        foreign.write_text("untouched")
        with pytest.raises(ValueError, match="unowned"):
            cache._quarantine(_ManifestError((foreign,)))
    assert foreign.read_text() == "untouched"
