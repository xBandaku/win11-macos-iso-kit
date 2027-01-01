"""Windowless Agent Control startup (pythonw.exe has no standard streams)."""
from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
AGENT = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "agent-control"

RUNNER = r"""
import json, os, runpy, sys, types

sys.path.insert(0, os.environ["TEST_AGENT"])
mode = os.environ["TEST_MODE"]
result = os.environ["TEST_RESULT"]

def record(**data):
    with open(result, "w", encoding="utf-8") as f:
        json.dump(data, f)

import uvicorn

def run(self, sockets=None):
    import logging
    logging.getLogger("uvicorn.error").info("test server started")
    record(host=self.config.host, port=self.config.port)

uvicorn.Server.run = run

app = types.SimpleNamespace(
    state=types.SimpleNamespace(
        mcp=types.SimpleNamespace(run=lambda transport: record(
            stdio=transport,
            stdout_none=sys.stdout is None,
        ))
    )
)

def fake_app(config=None, shutdown_callback=None):
    if mode == "startup-error":
        raise RuntimeError("test startup failure")
    return app

import agent_control.app
agent_control.app.create_app = fake_app

if mode == "import-error":
    sys.modules["agent_control.app"] = None

if mode != "console":
    sys.stdout = None
    sys.stderr = None

sys.argv = ["agent_control"]
if mode == "stdio":
    sys.argv.append("--stdio")

if mode == "direct":
    import importlib
    module = importlib.import_module("agent_control.__main__")
    code = module.main([])
    restored = sys.stdout is None and sys.stderr is None
    with open(result + ".restored", "w") as f:
        f.write(str(restored))
    sys.exit(code)

runpy.run_module("agent_control", run_name="__main__")
"""


def launch(tmp_path, mode):
    local = tmp_path / "local"
    local.mkdir(exist_ok=True)
    config = tmp_path / "agent.json"
    config.write_text(json.dumps({"host": "127.0.0.1", "port": 8765}))
    env = {k: v for k, v in os.environ.items() if not k.startswith("AGENT_CONTROL_")}
    env.update(
        LOCALAPPDATA=str(local),
        TEST_AGENT=str(AGENT),
        TEST_MODE=mode,
        TEST_RESULT=str(tmp_path / "result.json"),
        AGENT_CONTROL_CONFIG=str(config),
        PYTHONDONTWRITEBYTECODE="1",
    )
    p = subprocess.run([sys.executable, "-B", "-c", RUNNER], env=env, cwd=tmp_path,
                       capture_output=True, text=True, timeout=60)
    log = local / "WinMacOS-Agent" / "audit" / "agent-server.log"
    return p, log


@pytest.mark.parametrize("mode", ["windowless", "direct"])
def test_windowless_server_configures_uvicorn_and_logs(tmp_path, mode):
    p, log = launch(tmp_path, mode)
    assert p.returncode == 0, (log.read_text() if log.exists() else p.stderr)
    assert json.loads((tmp_path / "result.json").read_text()) == {"host": "127.0.0.1", "port": 8765}
    assert "test server started" in log.read_text()
    if mode == "direct":
        assert (tmp_path / "result.json.restored").read_text() == "True"


@pytest.mark.parametrize("mode,expected", [
    ("startup-error", "RuntimeError: test startup failure"),
    ("import-error", "ModuleNotFoundError"),
])
def test_windowless_startup_failure_is_logged(tmp_path, mode, expected):
    p, log = launch(tmp_path, mode)
    assert p.returncode != 0
    assert expected in log.read_text()
    assert not (tmp_path / "result.json").exists()


def test_console_server_keeps_console_streams(tmp_path):
    p, log = launch(tmp_path, "console")
    assert p.returncode == 0, p.stderr
    assert "test server started" in p.stderr + p.stdout
    assert not log.exists()


def test_stdio_mode_does_not_redirect(tmp_path):
    p, log = launch(tmp_path, "stdio")
    assert p.returncode == 0, p.stderr
    data = json.loads((tmp_path / "result.json").read_text())
    assert data["stdio"] == "stdio" and data["stdout_none"] is True
    assert not log.exists()


@pytest.mark.skipif(os.name == "nt", reason="POSIX symlink test")
def test_windowless_log_does_not_follow_symlink(tmp_path):
    audit = tmp_path / "local" / "WinMacOS-Agent" / "audit"
    audit.mkdir(parents=True)
    target = tmp_path / "outside.txt"
    target.write_text("unchanged")
    (audit / "agent-server.log").symlink_to(target)
    p, _ = launch(tmp_path, "windowless")
    assert p.returncode == 0, p.stderr
    assert target.read_text() == "unchanged"


def test_large_windowless_log_restarts(tmp_path):
    audit = tmp_path / "local" / "WinMacOS-Agent" / "audit"
    audit.mkdir(parents=True)
    log = audit / "agent-server.log"
    log.write_text("old\n" * (1024 * 1024 // 4))
    p, log = launch(tmp_path, "windowless")
    assert p.returncode == 0, p.stderr
    assert "old\n" not in log.read_text()
    assert log.stat().st_size < 1024 * 1024


@pytest.mark.parametrize("linked", [False, True])
def test_vm_collects_agent_server_log(tmp_path, linked):
    script = (ROOT / "tests" / "ci" / "run-vm-install.sh").read_text()

    def function(name):
        start = script.index(name + "() {")
        end = script.index("\n}\n", start) + 3
        return script[start:end]

    mount = tmp_path / "mount"
    audit = mount / "Users" / "test user" / "AppData" / "Local" / "WinMacOS-Agent" / "audit"
    out = tmp_path / "out"
    (out / "logs").mkdir(parents=True)
    if linked:
        external = tmp_path / "external"
        external.mkdir()
        audit.parent.mkdir(parents=True)
        audit.symlink_to(external, target_is_directory=True)
    else:
        audit.mkdir(parents=True)
    (audit / "agent-server.log").write_text("Agent Control starting\n")
    start = script.index("      # The limited Agent Control server writes its startup log")
    end = script.index('copy_tree', start)
    end = script.rfind("\n", 0, end) + 1
    body = "set -eu\nsudo() { \"$@\"; }\n" + function("copy_guest_file") + function("copy_if") + script[start:end]
    env = dict(os.environ, MNT_DIR=str(mount), OUT_DIR=str(out))
    p = subprocess.run(["bash", "-c", body], env=env, capture_output=True, text=True, timeout=20)
    assert p.returncode == 0, p.stderr
    collected = out / "logs" / "agent-server-1.log"
    if linked:
        assert not collected.exists()
    else:
        assert collected.read_text() == "Agent Control starting\n"
