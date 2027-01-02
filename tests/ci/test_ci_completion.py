"""CI-only guest completion signal and release isolation."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import shutil
import subprocess
import sys
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path

import pytest

CI = Path(__file__).resolve().parent
ROOT = CI.parents[1]


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, CI / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


injector = load("ci_completion", "ci-completion.py")
TOKENS = (b"WINMACOS_CI_ONLY_COMPLETION_HOOK_V1", b"WinMacOS-CI-Completion", b"WinMacOS CI Completion Shutdown")


def run(args):
    return subprocess.run([str(a) for a in args], check=True, capture_output=True)


@pytest.mark.parametrize("engine", ["genisoimage", "xorriso"])
def test_ci_media_is_temporary_and_original_iso_is_unchanged(tmp_path, engine):
    if not all(shutil.which(x) for x in (engine, "xorriso", "qemu-img", "qemu-io")):
        pytest.skip("ISO or QEMU tools unavailable")
    src = tmp_path / "src"
    src.mkdir()
    shutil.copyfile(ROOT / "iso-overlay" / "autounattend.xml", src / "autounattend.xml")
    (src / "other.txt").write_text("unchanged")
    iso = tmp_path / "original.iso"
    build = ["genisoimage", "-udf"] if engine == "genisoimage" else ["xorriso", "-as", "mkisofs"]
    run(build + ["-quiet", "-J", "-r", "-o", iso, src])
    before = hashlib.sha256(iso.read_bytes()).hexdigest()
    work = tmp_path / "work"
    work.mkdir()

    overlay, second = injector.prepare(iso, work)
    assert hashlib.sha256(iso.read_bytes()).hexdigest() == before
    assert overlay.parent == work and second.parent == work
    raw = tmp_path / "ci.iso"
    run(["qemu-img", "convert", "-O", "raw", overlay, raw])
    answer = tmp_path / "answer.xml"
    run(["xorriso", "-osirrox", "on", "-indev", raw, "-extract", "/autounattend.xml", answer])
    ns = {"u": injector.NS}
    commands = ET.parse(answer).getroot().findall(".//u:FirstLogonCommands/u:SynchronousCommand", ns)
    assert len(commands) == 2
    by_order = {int(c.find("u:Order", ns).text): c.find("u:CommandLine", ns).text for c in commands}
    assert injector.HOOK_NAME in by_order[1] and "-Install" in by_order[1]
    assert "FirstLogon-Setup.ps1" in by_order[2]
    hook = tmp_path / "hook.ps1"
    run(["xorriso", "-osirrox", "on", "-indev", second, "-extract", "/" + injector.HOOK_NAME, hook])
    text = hook.read_text()
    assert "WINMACOS_CI_ONLY_COMPLETION_HOOK_V1" in text
    assert "-UserId 'SYSTEM'" in text
    assert "first-logon.done" in text and "first-logon.failed" in text
    assert "shutdown.exe" in text
    assert "BitLocker" not in text


@pytest.mark.parametrize(
    "done,failed,timeout,expected",
    [
        (1, 0, 0, "pass"),
        (0, 1, 0, "fail"),
        (1, 1, 0, "fail"),
        (0, 0, 0, "fail"),
        (1, 0, 1, "fail"),
    ],
)
def test_ci_verdict_requires_offline_completion_markers(tmp_path, done, failed, timeout, expected):
    out = tmp_path / "verdict.json"
    p = subprocess.run([
        sys.executable, str(CI / "vm-verdict.py"),
        "--first-logon", "1", "--setupcomplete", "1",
        "--timed-out", str(timeout),
        "--require-completion-markers",
        "--completion-done", str(done), "--completion-failed", str(failed),
        "--json-out", str(out),
    ], capture_output=True, text=True)
    assert json.loads(out.read_text())["status"] == expected
    assert p.returncode == (0 if expected == "pass" else 1)


def test_ci_hook_is_absent_from_release_payload_builders_and_archive(tmp_path):
    for folder in ("iso-overlay", "assets", "driver-app", "scripts"):
        for path in (ROOT / folder).rglob("*"):
            if path.is_file() and not path.is_symlink():
                data = path.read_bytes()
                if path == ROOT / "scripts" / "package-kit.sh":
                    assert b"Waiting for first-logon completion." not in data
                    continue
                assert not any(token in data for token in TOKENS), str(path)
                if folder == "scripts":
                    assert b"ci-completion.py" not in data or path.name == "package-kit.sh", str(path)

    archive = ROOT / "artifacts" / "win11-macos-iso-kit.zip"
    if archive.exists():
        with zipfile.ZipFile(archive) as z:
            for name in z.namelist():
                if name.split("/", 1)[0] in ("iso-overlay", "assets", "driver-app", "scripts"):
                    data = z.read(name)
                    if name == "scripts/package-kit.sh":
                        assert b"Waiting for first-logon completion." not in data
                        continue
                    assert not any(token in data for token in TOKENS), name
                assert not name.endswith((".iso", ".qcow2")), name

    # The packaging guard must reject an accidentally copied hook.
    script = (ROOT / "scripts" / "package-kit.sh").read_text()
    start = script.index("assert_no_ci_completion_hook() {")
    end = script.index("\nbuild_zip() {", start)
    guard = script[start:end]
    payload = tmp_path / "iso-overlay"
    payload.mkdir()
    target = payload / "file.ps1"
    target.write_text("normal")
    body = (
        "set -eu\nKIT_ROOT=\"$1\"\nSCRIPT_DIR=" + repr(str(ROOT / "scripts")) + "\n"
        "die() { echo \"$*\" >&2; exit 1; }\n"
        "list_kit_files() { echo iso-overlay/file.ps1; }\n"
        + guard + "\nassert_no_ci_completion_hook\n"
    )
    ok = subprocess.run(["bash", "-c", body, "test", str(tmp_path)], capture_output=True)
    assert ok.returncode == 0, ok.stderr
    # The detector itself must not be treated as a leaked hook.
    (tmp_path / "scripts").mkdir()
    (tmp_path / "scripts" / "package-kit.sh").write_text(script)
    self_body = body.replace("list_kit_files() { echo iso-overlay/file.ps1; }",
                             "list_kit_files() { echo scripts/package-kit.sh; }")
    self_check = subprocess.run(["bash", "-c", self_body, "test", str(tmp_path)], capture_output=True)
    assert self_check.returncode == 0, self_check.stderr
    shutil.copyfile(CI / injector.HOOK_NAME, target)
    bad = subprocess.run(["bash", "-c", body, "test", str(tmp_path)], capture_output=True)
    assert bad.returncode != 0


def test_ci_completion_is_opt_in_and_not_used_for_baseline():
    harness = (CI / "run-vm-install.sh").read_text()
    assert "\nCI_COMPLETION=0\n" in harness
    assert 'if [[ "${CI_COMPLETION}" -eq 1 ]]; then' in harness
    workflow = (ROOT / ".github" / "workflows" / "vm-install-ci.yml").read_text()
    calls = workflow.split("bash tests/ci/run-vm-install.sh")[1:]
    assert len(calls) == 4
    for call in calls:
        invocation = call.split("\n          rm ", 1)[0]
        lines = []
        for line in call.splitlines()[1:]:
            lines.append(line)
            if not line.rstrip().endswith("\\"):
                break
        invocation = "\n".join(lines)
        if "--label baseline" in invocation:
            assert "--ci-completion-shutdown" not in invocation
        else:
            assert "--ci-completion-shutdown" in invocation
