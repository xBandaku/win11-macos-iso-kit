"""Regression tests for harness word splitting, NBD teardown, diagnostics, and release overlays."""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
HARNESS = ROOT / "tests" / "ci" / "run-vm-install.sh"
pytestmark = pytest.mark.skipif(os.name != "posix", reason="bash harness")


def src() -> str:
    return HARNESS.read_text(encoding="utf-8")


def func(name: str) -> str:
    m = re.search(r"(?ms)^" + re.escape(name) + r"\(\) \{.*?\n^\}\n", src())
    assert m, name
    return m.group(0)


def env_with(extra=None):
    env = dict(os.environ)
    for key in ("CI", "GITHUB_ACTIONS", "WIN11_VM_ALLOW_LOCAL_NBD", "NBD_SYSFS_ROOT"):
        env.pop(key, None)
    if extra is None:
        extra = {"GITHUB_ACTIONS": "true"}
    env.update(extra)
    return env


def run(tmp_path: Path, body: str, env=None):
    script = tmp_path / "run.sh"
    global_ifs = next(line for line in src().splitlines() if line.startswith("IFS="))
    script.write_text("#!/usr/bin/env bash\nset -euo pipefail\n" + global_ifs
                      + '\nT="' + str(tmp_path) + '"\nexport T\n'
                      + "PYTHON='" + sys.executable + "'\n" + body, encoding="utf-8")
    return subprocess.run(["bash", str(script)], text=True, capture_output=True,
                          env=env_with(env), timeout=30)


CHECK_IFS = r"""[[ "$IFS" == $'\n\t' ]]
"""


def drive(tmp_path: Path, legacy=False):
    (tmp_path / "screen.png").write_bytes(b"png")
    (tmp_path / "detect-setup-screen.py").write_text(
        """print('{"disk_targets":{"disk":[8934,16558],"next":[23097,26029]}}')\n""",
        encoding="utf-8")
    f = func("drive_disk_page")
    if legacy:
        f = f.replace("IFS=' ' read -r disk_ax", "read -r disk_ax")
    body = f + r"""
SCRIPT_DIR="$T"
OUT_DIR="$T"
DISK_ATTEMPTS=0
DISK_MAX_ATTEMPTS=8
DISK_PAGE_SEEN=0
DISK_PAGE_ADVANCED=0
DISK_PAGE_STUCK=0
: > "$T/trace"
log_action() { :; }
sleep() { :; }
screen_of() { echo "disk-page 0"; }
snapshot() { :; }
qmp() { printf '[%s]' "$@" >> "$T/trace"; printf '\n' >> "$T/trace"; }
drive_disk_page "$T/screen.png"
""" + CHECK_IFS
    p = run(tmp_path, body)
    assert p.returncode == 0, p.stdout + p.stderr
    return (tmp_path / "trace").read_text().splitlines()


def test_disk_clicks_split_coordinates_and_preserve_global_ifs(tmp_path):
    assert drive(tmp_path, legacy=True) == [
        "[click][8934 16558 23097 26029][]", "[click][][]"]
    assert drive(tmp_path) == [
        "[click][8934][16558]", "[click][23097][26029]"]


def gpt(tmp_path: Path, start: str, size: str, legacy=False):
    s = src()
    a = s.index("  part_current=0\n", s.index("Offline image has no GPT partitions"))
    b = s.index('    log_action "Ignoring stale partition node', a)
    b = s.rfind("\n", 0, b - 1) + 1
    block = s[a:b]
    if legacy:
        block = block.replace("IFS=' ' read -r expected_start", "read -r expected_start")
    body = (f"part_start={start}\npart_size={size}\n"
            + r"""image_gpt=$'1048576 209715200\n210763776 16777216\n227540992 84734377984'
"""
            + block + '\nprintf "%s\\n" "$part_current"\n' + CHECK_IFS)
    p = run(tmp_path, body)
    assert p.returncode == 0, p.stdout + p.stderr
    return p.stdout.strip()


def test_offline_gpt_accepts_matching_partitions_and_rejects_stale_ones(tmp_path):
    assert gpt(tmp_path, "2048", "409600", legacy=True) == "0"
    assert gpt(tmp_path, "2048", "409600") == "1"
    assert gpt(tmp_path, "411648", "32768") == "1"
    assert gpt(tmp_path, "444416", "165496832") == "1"
    assert gpt(tmp_path, "2049", "409600") == "0"
    assert gpt(tmp_path, "2048", "409601") == "0"


def test_every_multi_value_read_sets_its_own_ifs():
    assert re.findall(r"(?m)^IFS=.*$", src()) == [r"IFS=$'\n\t'"]
    offenders = []
    for n, line in enumerate(src().splitlines(), 1):
        if line.lstrip().startswith("#"):
            continue
        m = re.search(r"(?:^|\s)read\s+-r\s+(.*)", line)
        if not m:
            continue
        args = re.split(r"[;<|]", m.group(1))[0].split()
        if "-d" in args:
            continue
        names = [a for a in args if not a.startswith("-")]
        if len(names) > 1 and "IFS=" not in line[:m.start() + 1]:
            offenders.append((n, line.strip()))
    assert offenders == []
