"""Runtime size limits and link refusal for the windowless agent log."""
from __future__ import annotations

import logging
import os
import sys
import threading
from logging.handlers import RotatingFileHandler
from pathlib import Path
from types import SimpleNamespace

import pytest

ROOT = Path(__file__).resolve().parents[2]
AGENT = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "agent-control"


@pytest.fixture
def agent(tmp_path, monkeypatch):
    monkeypatch.syspath_prepend(str(AGENT))
    monkeypatch.setenv("LOCALAPPDATA", str(tmp_path / "local"))
    import agent_control.__main__ as module
    monkeypatch.setattr(module, "_AGENT_LOG_MAX_BYTES", 1024)
    streams = []

    def open_log():
        stream = module._open_agent_log()
        streams.append(stream)
        return stream

    yield module, module._agent_log_path(), open_log
    for stream in streams:
        stream.close()


def files(path):
    return sorted(p for p in path.parent.iterdir())


def assert_bounded(module, path):
    found = files(path)
    allowed = {path.name, path.name + ".1", path.name + ".2"}
    assert {p.name for p in found} <= allowed
    for p in found:
        assert p.stat().st_size <= module._AGENT_LOG_MAX_BYTES


def test_runtime_rotation_keeps_recent_logs_and_bounds_all_files(agent):
    module, path, open_log = agent
    stream = open_log()
    assert isinstance(stream._handler, RotatingFileHandler)
    assert module._AGENT_LOG_BACKUPS == 2
    for i in range(100):
        text = f"{i:03d} " + "x" * 120 + "\n"
        assert stream.write(text) == len(text)
        assert_bounded(module, path)
    assert path.read_text().endswith("099 " + "x" * 120 + "\n")
    assert len(files(path)) == 3
    combined = "".join(p.read_text() for p in [
        Path(str(path) + ".2"), Path(str(path) + ".1"), path])
    assert "000 " not in combined
    assert "070 " in combined or "080 " in combined


def test_default_limit_is_one_megabyte():
    sys.path.insert(0, str(AGENT))
    try:
        import agent_control.__main__ as module
        assert module._AGENT_LOG_MAX_BYTES == 1024 * 1024
    finally:
        sys.path.remove(str(AGENT))


def test_utf8_and_oversized_writes_are_bounded(agent):
    module, path, open_log = agent
    stream = open_log()
    assert stream.write("é" * 500) == 500
    stream.write("é" * 20)
    assert Path(str(path) + ".1").read_text() == "é" * 500
    assert path.read_text() == "é" * 20
    stream.write("z" * 5000)
    assert_bounded(module, path)
    assert path.read_text() == "z" * (5000 % 1024)
    stream.write("\udcff")
    assert "\\udcff" in "".join(p.read_bytes().decode("utf-8", "replace") for p in files(path))
    assert_bounded(module, path)


def test_startup_rotates_entire_legacy_oversized_log(agent):
    module, path, open_log = agent
    path.parent.mkdir(parents=True)
    original = b"a" * 5000 + b"recent"
    previous = b"b" * 7000
    path.write_bytes(original)
    Path(str(path) + ".1").write_bytes(previous)
    Path(str(path) + ".2").write_bytes(b"oldest")
    stream = open_log()
    assert isinstance(stream, module._AgentLogStream)
    assert Path(str(path) + ".1").read_bytes() == original
    assert Path(str(path) + ".2").read_bytes() == previous
    assert path.read_bytes() == b""
    stream.write("new")
    assert path.read_text() == "new"
    # The preserved oversized backup ages out through normal rotations.
    stream.write("x" * 1024)
    assert Path(str(path) + ".2").read_bytes() == original
    stream.write("y" * 1024)
    assert_bounded(module, path)


def link_path(module, path, kind):
    return {
        "root": path.parent.parent,
        "audit": path.parent,
        "current": path,
        "backup1": Path(str(path) + ".1"),
        "backup2": Path(str(path) + ".2"),
    }[kind]


@pytest.mark.skipif(os.name == "nt", reason="POSIX symlink test")
@pytest.mark.parametrize("when", ["startup", "runtime"])
@pytest.mark.parametrize("kind", ["root", "audit", "current", "backup1", "backup2"])
def test_agent_log_refuses_symlinks(agent, tmp_path, kind, when):
    module, path, open_log = agent
    stream = open_log() if when == "runtime" else None
    if stream:
        stream.write("before\n")
    target_dir = tmp_path / "outside"
    target_dir.mkdir()
    target = target_dir / "target.txt"
    target.write_text("unchanged")
    (target_dir / "audit").mkdir()
    (target_dir / "audit" / "agent-server.log").write_text("unchanged")

    linked = link_path(module, path, kind)
    linked.parent.mkdir(parents=True, exist_ok=True)
    if linked.exists():
        if linked.is_dir():
            linked.rename(tmp_path / "moved")
        else:
            linked.unlink()
    linked.symlink_to(target_dir if kind in ("root", "audit") else target)

    if stream is None:
        stream = open_log()
        assert stream.name == os.devnull
    stream.write("after" * 400)
    stream.flush()
    assert target.read_text() == "unchanged"
    assert (target_dir / "audit" / "agent-server.log").read_text() == "unchanged"
    assert sorted(p.name for p in target_dir.iterdir()) == ["audit", "target.txt"]


@pytest.mark.parametrize("when", ["startup", "runtime"])
@pytest.mark.parametrize("kind", ["root", "audit", "current", "backup1", "backup2"])
def test_agent_log_refuses_reparse_points(agent, monkeypatch, kind, when):
    module, path, open_log = agent
    path.parent.mkdir(parents=True)
    for p in (path, Path(str(path) + ".1"), Path(str(path) + ".2")):
        p.write_text("")
    stream = open_log() if when == "runtime" else None
    linked = link_path(module, path, kind)
    original = Path.lstat

    def fake_lstat(self, *args, **kwargs):
        result = original(self, *args, **kwargs)
        if self == linked:
            return SimpleNamespace(
                st_mode=result.st_mode,
                st_dev=result.st_dev,
                st_ino=result.st_ino,
                st_size=result.st_size,
                st_file_attributes=0x400,
            )
        return result

    monkeypatch.setattr(Path, "lstat", fake_lstat)
    if stream is None:
        stream = open_log()
        assert stream.name == os.devnull
    stream.write("blocked" * 300)
    for p in (path, Path(str(path) + ".1"), Path(str(path) + ".2")):
        assert "blocked" not in p.read_text()


def test_logging_reconfiguration_does_not_close_stream(agent):
    module, path, open_log = agent
    stream = open_log()
    stream._handler.close()
    stream.write("still open")
    logging.getLogger("round17-test")
    assert path.read_text() == "still open"
    handler = stream._handler
    stream.close()
    assert handler.stream is None
    with pytest.raises(ValueError):
        stream.write("closed")


def test_concurrent_writes_remain_bounded(agent):
    module, path, open_log = agent
    stream = open_log()

    def worker(n):
        for i in range(50):
            stream.write(f"{n}:{i} " + "x" * 40 + "\n")

    threads = [threading.Thread(target=worker, args=(n,)) for n in range(4)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert not stream._failed
    assert_bounded(module, path)


def test_runtime_rotation_preserves_log_grown_past_limit(agent):
    module, path, open_log = agent
    stream = open_log()
    stream.write("start")
    with path.open("ab") as other:
        other.write(b"z" * 2048)
    Path(str(path) + ".1").write_bytes(b"previous")
    stream.write("next")
    assert path.read_text() == "next"
    assert Path(str(path) + ".1").read_bytes() == b"start" + b"z" * 2048
    assert Path(str(path) + ".2").read_bytes() == b"previous"
