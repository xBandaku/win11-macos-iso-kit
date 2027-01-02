"""Run the VM harness startup and screen loop with stubbed virtualization commands."""
from __future__ import annotations

import json
import os
import shlex
import shutil
import subprocess
import sys
import time
import importlib.util
from pathlib import Path

import pytest

CI = Path(__file__).resolve().parent


def load(name):
    spec = importlib.util.spec_from_file_location("r18_" + name.replace("-", "_").replace(".py", ""), CI / name)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def executable(path, content):
    path.write_text(content)
    path.chmod(0o755)


VARIANTS = {
    "kit": ["--label", "kit", "--engine", "xorriso", "--ci-completion-shutdown"],
    "edition": ["--label", "edition-drivers", "--engine", "genisoimage",
                "--ci-completion-shutdown", "--expect-driver", "dummy.inf"],
    "trim": ["--label", "trim-editions", "--engine", "xorriso", "--ci-completion-shutdown"],
    "baseline": ["--label", "baseline", "--engine", "stock"],
    "kit-without-second-cd": ["--label", "kit", "--engine", "xorriso"],
}


def run_startup(tmp_path, variant="kit", failure=None):
    ci = tmp_path / "ci"
    ci.mkdir()
    bins = tmp_path / "bin"
    bins.mkdir()
    media = tmp_path / "media with spaces"
    media.mkdir()
    iso = media / "windows install.iso"
    iso.write_bytes(b"iso")
    answer = media / "answer file.iso"
    answer.write_bytes(b"answer")
    kvm = tmp_path / "kvm"
    kvm.write_text("")
    code = tmp_path / "code.fd"
    code.write_text("code")
    variables = tmp_path / "vars.fd"
    variables.write_text("vars")

    src = (CI / "run-vm-install.sh").read_text()
    end = src.index('QEMU_PID=$!') + len('QEMU_PID=$!')
    prefix = src[:end]
    prefix = prefix.replace("/dev/kvm", str(kvm))
    prefix = prefix.replace("/usr/share/OVMF/OVMF_CODE_4M.secboot.fd", str(code))
    prefix = prefix.replace("/usr/share/OVMF/OVMF_VARS_4M.ms.fd", str(variables))
    prefix += '\nwait "${QEMU_PID}"\n'
    (ci / "run-vm-install.sh").write_text(prefix)
    shutil.copyfile(CI / "boot-order.py", ci / "real-boot-order.py")
    (ci / "boot-order.py").write_text(r"""
import os, subprocess, sys
from pathlib import Path
mode = os.environ.get("TEST_FAILURE", "")
if mode == "empty":
    sys.exit(0)
p = subprocess.run([sys.executable, str(Path(__file__).with_name("real-boot-order.py"))] + sys.argv[1:],
                   capture_output=True)
if mode == "error":
    sys.stderr.write("simulated boot-order failure\n")
    sys.exit(7)
if mode == "error-with-output":
    sys.stdout.buffer.write(p.stdout)
    sys.exit(7)
if mode == "truncated":
    sys.stdout.buffer.write(p.stdout[:-1])
    sys.exit(0)
sys.stdout.buffer.write(p.stdout)
sys.stderr.buffer.write(p.stderr)
sys.exit(p.returncode)
""")
    (ci / "ci-completion.py").write_text(r"""
import json, os, sys
work = sys.argv[sys.argv.index("--work") + 1]
with open(os.environ["TEST_WORK"], "w") as f:
    json.dump({"work": work}, f)
open(os.path.join(work, "ci-install-overlay.qcow2"), "wb").close()
open(os.path.join(work, "ci-completion.iso"), "wb").close()
""")
    executable(bins / "qemu-img", f"""#!{sys.executable}
import json, os, sys
from pathlib import Path
disk = sys.argv[-2]
Path(disk).touch()
p = Path(os.environ["TEST_WORK"])
p.write_text(json.dumps({{"work": str(Path(disk).parent)}}))
""")
    executable(bins / "qemu-system-x86_64", f"""#!{sys.executable}
import json, os, sys
with open(os.environ["TEST_QEMU"], "w") as f:
    json.dump(sys.argv[1:], f)
""")
    executable(bins / "swtpm", "#!/bin/sh\nexit 0\n")
    executable(bins / "sleep", "#!/bin/sh\nexit 0\n")
    executable(bins / "python3", f"#!/bin/sh\nexec {shlex.quote(sys.executable)} \"$@\"\n".replace("$", "$"))

    out = tmp_path / "out"
    result = tmp_path / "result.json"
    args = ["bash", str(ci / "run-vm-install.sh"), "--iso", str(iso),
            "--out-dir", str(out), "--json-out", str(result)] + VARIANTS[variant]
    if variant == "baseline":
        args += ["--answer-iso", str(answer)]
    env = dict(os.environ, GITHUB_ACTIONS="true", PATH=str(bins) + os.pathsep + os.environ["PATH"],
               RUNNER_TEMP=str(tmp_path), TEST_WORK=str(tmp_path / "work.json"),
               TEST_QEMU=str(tmp_path / "qemu.json"), TEST_FAILURE=failure or "",
               PYTHONDONTWRITEBYTECODE="1")
    p = subprocess.run(args, env=env, text=True, capture_output=True, timeout=30)
    work_file = tmp_path / "work.json"
    work = Path(json.loads(work_file.read_text())["work"]) if work_file.exists() else None
    qemu_file = tmp_path / "qemu.json"
    qemu = json.loads(qemu_file.read_text()) if qemu_file.exists() else None
    return p, qemu, work, result, iso, answer


@pytest.mark.parametrize("variant", list(VARIANTS))
def test_harness_passes_disk_and_cds_to_qemu(tmp_path, variant):
    p, qemu, work, _, iso, answer = run_startup(tmp_path, variant)
    assert p.returncode == 0, p.stdout + p.stderr
    assert qemu is not None, p.stdout + p.stderr
    assert f"file={work / 'win11.qcow2'},format=qcow2,if=none,id=disk0,file.locking=off" in qemu
    assert "ide-hd,drive=disk0,bus=ide.0,bootindex=0" in qemu
    if variant == "baseline":
        install = f"file={iso},format=raw,if=none,id=installcd,readonly=on"
        second = answer
    elif variant == "kit-without-second-cd":
        install = f"file={iso},format=raw,if=none,id=installcd,readonly=on"
        second = None
    else:
        install = f"file={work / 'ci-install-overlay.qcow2'},format=qcow2,if=none,id=installcd,readonly=on"
        second = work / "ci-completion.iso"
    assert install in qemu
    assert "ide-cd,drive=installcd,bus=ide.2,bootindex=1" in qemu
    if second is not None:
        assert f"file={second},format=raw,if=none,id=answercd,readonly=on" in qemu
        assert "ide-cd,drive=answercd,bus=ide.3,bootindex=2" in qemu
    else:
        assert not any("answercd" in arg for arg in qemu)


@pytest.mark.parametrize("variant", ["kit", "edition", "trim", "baseline"])
@pytest.mark.parametrize("failure,reason", [
    ("error", "boot-order.py failed with exit status 7"),
    ("error-with-output", "boot-order.py failed with exit status 7"),
    ("empty", "boot-order.py returned no storage arguments"),
    ("truncated", "incomplete or malformed storage arguments"),
])
def test_harness_aborts_before_qemu_when_storage_arguments_fail(tmp_path, variant, failure, reason):
    p, qemu, work, result, _, _ = run_startup(tmp_path, variant, failure)
    assert p.returncode != 0, p.stdout + p.stderr
    assert qemu is None
    assert reason in p.stderr
    data = json.loads(result.read_text())
    assert data["status"] == "fail"
    assert data["boot_ok"] is False
    assert reason in data["reasons"][0]
    assert not work.exists()


def section(src, start, end):
    a = src.index(start)
    return src[a:src.index(end, a)]


def run_screens(tmp_path, texts):
    ci = tmp_path / "ci"
    ci.mkdir()
    for name in ("boot-order.py", "detect-setup-screen.py"):
        shutil.copyfile(CI / name, ci / name)
    (ci / "detect-setup-screen.py").write_text(f"""
import sys
from importlib.machinery import SourceFileLoader
from pathlib import Path
d = SourceFileLoader("detector", {str(CI / "detect-setup-screen.py")!r}).load_module()
windows_stage_detected = d.windows_stage_detected
if __name__ == "__main__":
    import json
    text = Path(sys.argv[1]).read_text()
    out = d.classify(text)
    out["ocr"] = text
    print(json.dumps(out))
""")
    out = tmp_path / "out"
    (out / "screenshots").mkdir(parents=True)
    work = tmp_path / "work"
    work.mkdir()
    (tmp_path / "texts.json").write_text(json.dumps(texts))

    src = (CI / "run-vm-install.sh").read_text()
    funcs = section(src, "check_reboot_into_media() {", "\nBOOT_OK=0")
    loop = section(src, "\nBOOT_OK=0", "\n# Final screendump before stopping")
    script = tmp_path / "screens.sh"
    script.write_text(r"""#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
SCRIPT_DIR=$1
WORK=$2/work
OUT_DIR=$2/out
TEST_ROOT=$2
CI_COMPLETION=1
LABEL=kit
ENGINE=xorriso
TIMEOUT_SEC=3600
T0=100
FAKE_NOW=100
SHOTS=0
sleep() { :; }
echo 100 > "$TEST_ROOT/clock"
date() {
 if [[ "${1:-}" == "+%s" ]]; then
   local clock
   clock=$(cat "$TEST_ROOT/clock")
   clock=$((clock + 20))
   echo "$clock" > "$TEST_ROOT/clock"
   echo "$clock"
 else
   command date "$@"
 fi
}
df() { echo 'header'; echo '/dev/test 1 1 99999999 1 /'; }
log_action() { printf '%s\n' "$*" >> "$TEST_ROOT/actions"; }
reset_count() { echo 0; }
to_png() { cp -- "$1" "$2"; }
screen_of() {
 python3 "$SCRIPT_DIR/detect-setup-screen.py" "$1" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("screen","other"),0)'
}
qmp() {
 [[ "$1" == screendump ]] || return 0
 SHOTS=$((SHOTS+1))
 python3 - "$TEST_ROOT/texts.json" "$SHOTS" "$2" <<'PY'
import json, sys
from pathlib import Path
texts = json.loads(Path(sys.argv[1]).read_text())
i = int(sys.argv[2]) - 1
Path(sys.argv[3]).write_text(texts[i])
PY
 printf '%s %s\n' "$SHOTS" before >> "$TEST_ROOT/trace"
}
drive_disk_page() { printf 'boot=%s\n' "$BOOT_OK" >> "$TEST_ROOT/trace"; }
drive_oobe_page() {
 if [[ "$SHOTS" -ge $(( $(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$TEST_ROOT/texts.json") )) ]]; then
   kill -TERM "$QEMU_PID"
   wait "$QEMU_PID" 2>/dev/null || true
 fi
}
maybe_eject_install_cd() { :; }
wake_display() { :; }
/bin/sleep 60 >/dev/null 2>&1 &
QEMU_PID=$!
trap 'kill "$QEMU_PID" 2>/dev/null || true' EXIT
""".replace("1%%", "1%") + funcs + "\n" + loop + r"""
printf '%s %s %s\n' "$BOOT_OK" "$NO_BOOTABLE_DEVICE" "$TIMED_OUT" > "$TEST_ROOT/result"
""")
    p = subprocess.run(["bash", str(script), str(ci), str(tmp_path)],
                       text=True, capture_output=True, timeout=30,
                       env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1"))
    trace = (tmp_path / "trace").read_text() if (tmp_path / "trace").exists() else ""
    assert p.returncode == 0, p.stdout + p.stderr + trace
    return tuple(map(int, (tmp_path / "result").read_text().split())), trace, out


def test_boot_ok_waits_for_windows_setup(tmp_path):
    result, trace, _ = run_screens(tmp_path, [
        "TianoCore UEFI firmware",
        "Press any key to boot from CD or DVD",
        "Windows Setup\nSelect language to install",
    ])
    assert trace.splitlines() == ["1 before", "boot=0", "2 before", "boot=0", "3 before", "boot=1"]
    assert result == (1, 0, 0)


def test_later_desktop_stage_sets_boot_ok(tmp_path):
    result, _, _ = run_screens(tmp_path, ["Recycle Bin"])
    assert result == (1, 0, 0)


def test_no_bootable_device_stops_loop_immediately(tmp_path):
    result, trace, out = run_screens(tmp_path, [
        "BdsDxe: No bootable option or device was found.\nBdsDxe: Press any key to enter the Boot Manager Menu.",
        "Windows Setup",
    ])
    assert result == (0, 1, 0)
    assert trace.splitlines() == ["1 before"]
    assert (out / "screenshots" / "no-bootable-device.png").exists()
    assert "FAIL: no-bootable-device" in (tmp_path / "actions").read_text()


@pytest.mark.parametrize("text,screen,booted", [
    ("BdsDxe: No bootable option or device was found.", "no-bootable-device", False),
    ("NO BOOTABLE OPTION OR\nDEVICE WAS FOUND.", "no-bootable-device", False),
    ("Press any key to boot from CD or DVD", "boot-prompt", False),
    ("BdsDxe: loading Boot0001 DVD-ROM", "other", False),
    ("Windows Setup", "other", True),
    ("Installing Windows 50%", "other", True),
    ("Choose privacy settings for your device", "oobe-privacy", True),
])
def test_screen_detection(text, screen, booted):
    det = load("detect-setup-screen.py")
    result = det.classify(text)
    assert result["screen"] == screen
    assert det.windows_stage_detected(result["screen"], text) is booted


@pytest.mark.parametrize("args,expected", [
    (["--boot-ok", "1"], "fail"),
    (["--boot-ok", "1", "--first-logon", "1"], "pass"),
    (["--boot-ok", "0", "--first-logon", "1"], "fail"),
    (["--boot-ok", "0", "--no-bootable-device", "1"], "fail"),
    (["--boot-ok", "1", "--no-bootable-device", "1", "--first-logon", "1"], "fail"),
])
def test_verdict_requires_installation_evidence(args, expected):
    p = subprocess.run([sys.executable, str(CI / "vm-verdict.py")] + args,
                       text=True, capture_output=True, timeout=20)
    data = json.loads(p.stdout)
    assert data["status"] == expected
    assert (p.returncode == 0) == (expected == "pass")
    if "--no-bootable-device" in args:
        assert any(r.startswith("no-bootable-device:") for r in data["reasons"])
    elif "--boot-ok" in args and args[1] == "0":
        assert any(r.startswith("boot not detected:") for r in data["reasons"])


def test_result_check_does_not_accept_boot_alone():
    verdict = load("vm-verdict.py")
    assert verdict.evidence_ok({"status": "pass", "boot_ok": True})[0] is False
    ok, problems = verdict.evidence_ok({
        "status": "pass", "boot_ok": False, "first_logon_marker_present": True,
    })
    assert not ok and "boot_ok=false" in problems
    assert verdict.evidence_ok({
        "status": "pass", "boot_ok": True, "first_logon_marker_present": True,
    }) == (True, [])


@pytest.mark.parametrize("completion", [0, 1])
@pytest.mark.parametrize("boot,no_boot,first,expected", [
    (1, 0, 1, "pass"),
    (0, 0, 1, "fail"),
    (1, 0, 0, "fail"),
    (0, 1, 0, "fail"),
    (1, 1, 1, "fail"),
])
def test_harness_forwards_boot_state_to_verdict(tmp_path, completion, boot, no_boot, first, expected):
    src = (CI / "run-vm-install.sh").read_text()
    body = section(src, 'VERDICT_JSON=', '\nmkdir -p -- "$(dirname -- ')
    (tmp_path / "logs").mkdir()
    if first:
        (tmp_path / "logs" / "first-logon.done").touch()
    script = tmp_path / "verdict.sh"
    script.write_text(
        "#!/usr/bin/env bash\nset -euo pipefail\nIFS=$'\\n\\t'\n"
        'SCRIPT_DIR=$1\nWORK=$2\nOUT_DIR=$2\nCI_COMPLETION=$3\nBOOT_OK=$4\nNO_BOOTABLE_DEVICE=$5\nFIRSTLOGON_OK=$6\n'
        "TIMED_OUT=0\nQEMU_EXIT=0\nSETUPCOMPLETE_OK=0\nEXPECT_DRIVER=\nDRIVER_EVIDENCE=0\n"
        "REBOOT_INTO_MEDIA=0\nOOBE_STUCK_PAGE=\nGUEST_CRASH=\n" + body + '\nexit "$VERDICT_RC"\n'
    )
    p = subprocess.run(
        ["bash", str(script), str(CI), str(tmp_path), str(completion), str(boot), str(no_boot), str(first)],
        text=True, capture_output=True, timeout=20,
        env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1"),
    )
    assert (tmp_path / "verdict.json").exists(), p.stdout + p.stderr
    data = json.loads((tmp_path / "verdict.json").read_text())
    assert data["status"] == expected, data
    assert (p.returncode == 0) == (expected == "pass"), p.stdout + p.stderr
    if no_boot:
        assert any(r.startswith("no-bootable-device:") for r in data["reasons"]), data
    elif not boot:
        assert any(r.startswith("boot not detected:") for r in data["reasons"]), data
