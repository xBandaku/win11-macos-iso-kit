"""Mocked NBD teardown, CI guard, diagnostics, and custom overlay release checks."""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_vm_harness_cleanup import ROOT, HARNESS, src, func, env_with, run

pytestmark = pytest.mark.skipif(os.name != "posix", reason="bash harness")

MOCK = r"""
import os, shutil, sys
from pathlib import Path
t = Path(os.environ["T"])
s = t / "sys"
dev = t / "dev" / "nbd4"
a = sys.argv[1:]
with (t / "calls").open("a") as f:
    f.write(" ".join(a) + "\n")
stuck = os.environ.get("STUCK", "")
if a[0] == "umount":
    target = Path(a[1]).name
    if target == "mnt" and stuck == "mount":
        print("target is busy", file=sys.stderr)
        sys.exit(32)
    if target == "dislocker":
        assert not (t / "state" / "mnt").exists(), "NTFS still mounted"
        assert not (s / "loop0" / "loop").exists(), "dislocker loop still attached"
    (t / "state" / target).unlink(missing_ok=True)
    lines = []
    mnt = t / "work dir" / "mnt"
    dl = t / "work dir" / "dislocker"
    if (t / "state" / "mnt").exists():
        lines.append("36 25 0:32 / " + str(mnt).replace(" ", "\\040") + " rw - fuse.ntfs root root\n")
    if (t / "state" / "dislocker").exists():
        lines.append("37 25 0:33 / " + str(dl).replace(" ", "\\040") + " rw - fuse.dislocker root root\n")
    (t / "mountinfo").write_text("".join(lines))
elif a[:2] == ["losetup", "-d"]:
    name = Path(a[2]).name
    if name == "loop0":
        assert not (t / "state" / "mnt").exists()
    if (s / name / "loop").exists():
        shutil.rmtree(s / name / "loop")
elif a[0] in ("nbd-client", "qemu-nbd") and ("-d" in a or "--disconnect" in a):
    if stuck != "nbd":
        (s / "nbd4" / "size").write_text("0\n")
        (s / "nbd4" / "pid").unlink(missing_ok=True)
        if (s / "nbd4" / "nbd4p1").exists() and stuck != "partition":
            (s / "nbd4" / "nbd4p1").rmdir()
        Path(str(dev) + "p1").unlink(missing_ok=True)
"""

NBD_FUNCS = ["nbd_environment_allowed", "require_nbd_environment", "nbd_attached_loops",
             "harness_is_mounted", "harness_unmount", "nbd_detach_loops", "umount_ntfs_ro", "nbd_check_clear",
             "disconnect_live_nbd", "connect_live_nbd"]


def nbd_setup(tmp_path: Path, stuck=""):
    sysfs = tmp_path / "sys"
    dev = tmp_path / "dev" / "nbd4"
    dev.parent.mkdir()
    dev.write_text("")
    (sysfs / "nbd4" / "nbd4p1").mkdir(parents=True)
    (sysfs / "nbd4" / "size").write_text("167327744\n")
    (sysfs / "nbd4" / "pid").write_text("123\n")
    Path(str(dev) + "p1").write_text("")
    work = tmp_path / "work dir"
    (work / "mnt").mkdir(parents=True)
    (work / "dislocker").mkdir()
    (tmp_path / "state").mkdir()
    (tmp_path / "state" / "mnt").touch()
    (tmp_path / "state" / "dislocker").touch()
    loops = {
        "loop0": str(work / "dislocker" / "dislocker-file"),
        "loop1": str(dev) + "p1",
        "loop2": str(tmp_path / "unrelated.img"),
        "loop3": str(dev) + "0p1",
    }
    for name, backing in loops.items():
        d = sysfs / name / "loop"
        d.mkdir(parents=True)
        (d / "backing_file").write_text(backing + "\n")
    (tmp_path / "mock.py").write_text(MOCK, encoding="utf-8")
    return "".join(func(n) for n in NBD_FUNCS) + f"export STUCK='{stuck}'\n" + r"""
NBD_SYSFS_ROOT="$T/sys"
MNT_DIR="$T/work dir/mnt"
DISLOCKER_DIR="$T/work dir/dislocker"
WORK="$T"
DEV="$T/dev/nbd4"
sleep() { :; }
refresh_mountinfo() {
  : > "$T/mountinfo"
  if [[ -e "$T/state/mnt" ]]; then printf '36 25 0:32 / %s rw - fuse.ntfs root root
' "${MNT_DIR// /\\040}" >> "$T/mountinfo"; fi
  if [[ -e "$T/state/dislocker" ]]; then printf '37 25 0:33 / %s rw - fuse.dislocker root root
' "${DISLOCKER_DIR// /\\040}" >> "$T/mountinfo"; fi
}
MOUNTINFO_FILE="$T/mountinfo"
refresh_mountinfo
sudo() { "$PYTHON" "$T/mock.py" "$@"; }
"""


def test_nbd_disconnect_releases_mounts_and_loops_first(tmp_path):
    body = nbd_setup(tmp_path)
    p = run(tmp_path, body + '\ndisconnect_live_nbd "$DEV"\nnbd_check_clear "$DEV"\n')
    assert p.returncode == 0, p.stdout + p.stderr
    calls = (tmp_path / "calls").read_text().splitlines()
    mnt = next(i for i, c in enumerate(calls) if c.startswith("umount ") and c.endswith("/mnt"))
    loop = calls.index("losetup -d /dev/loop0")
    dl = next(i for i, c in enumerate(calls) if c.startswith("umount ") and c.endswith("/dislocker"))
    disconnect = calls.index(f"qemu-nbd --disconnect {tmp_path}/dev/nbd4")
    assert mnt < loop < dl < disconnect
    assert calls.index("losetup -d /dev/loop1") < disconnect
    assert (tmp_path / "sys" / "loop2" / "loop").exists()
    assert (tmp_path / "sys" / "loop3" / "loop").exists()


@pytest.mark.parametrize("stuck,expected", [
    ("nbd", "size=167327744"),
    ("partition", "kernel-partition=nbd4p1"),
    ("mount", "mount="),
])
def test_nbd_disconnect_reports_leftovers_and_refuses_reconnect(tmp_path, stuck, expected):
    body = nbd_setup(tmp_path, stuck) + "".join(func(n) for n in ("record_owned_nbd", "nbd_owned_by_run", "forget_owned_nbd", "disconnect_owned_nbd"))
    # The leftover attachment belongs to this run, so reconnect may disconnect it first.
    (tmp_path / "owned-nbds").write_text(str(tmp_path / "dev" / "nbd4") + "\n")
    p = run(tmp_path, body + r"""
if connect_live_nbd "$DEV"; then
  echo unexpected connection
  exit 9
fi
echo refused
""")
    assert p.returncode == 0, p.stdout + p.stderr
    assert "refused" in p.stdout
    assert expected in p.stderr
    calls = (tmp_path / "calls").read_text()
    assert "--connect=" not in calls
    assert "nbd-client -N" not in calls


def test_live_offset_devices_from_subshell_are_disconnected(tmp_path):
    names = ["nbd_environment_allowed", "require_nbd_environment", "live_nbd_offset_parts",
             "live_nbd_userspace_cleanup", "nbd_attached_loops", "harness_unmount",
             "nbd_detach_loops", "umount_ntfs_ro", "record_owned_nbd", "nbd_owned_by_run",
             "forget_owned_nbd", "disconnect_owned_nbd"]
    body = "".join(func(n) for n in names) + r"""
WORK="$T"
NBD_SYSFS_ROOT="$T/empty"
LIVE_NBD_PORT=1234
log_action() { :; }
sudo() { return 0; }
live_nbd_dev_readable() { return 1; }
live_nbd_gpt_offsets() { printf '1048576 4096\n2097152 4096\n'; }
disconnect_live_nbd() {
  echo "$1" >> "$WORK/trace"
  return 0
}
nbd_check_clear() { [[ "$1" != /dev/nbd2 ]]; }
mapfile -t parts < <(live_nbd_offset_parts /dev/nbd1)
printf 'parts:%s\n' ${parts[0]} ${parts[1]}
: > "$WORK/trace"
live_nbd_userspace_cleanup
cat "$WORK/trace"
"""
    p = run(tmp_path, body)
    assert p.returncode == 0, p.stdout + p.stderr
    assert p.stdout.splitlines() == ["parts:/dev/nbd3", "parts:/dev/nbd4", "/dev/nbd3", "/dev/nbd4"]


@pytest.mark.parametrize("env,allowed", [
    ({}, False),
    ({"CI": "false", "GITHUB_ACTIONS": "false"}, False),
    ({"WIN11_VM_ALLOW_LOCAL_NBD": "yes"}, False),
    ({"GITHUB_ACTIONS": "true"}, True),
    ({"CI": "true"}, True),
    ({"WIN11_VM_ALLOW_LOCAL_NBD": "1"}, True),
])
def test_nbd_guard(tmp_path, env, allowed):
    body = nbd_setup(tmp_path)
    p = run(tmp_path, body + '\ndisconnect_live_nbd "$DEV"\n', env=env)
    if allowed:
        assert p.returncode == 0, p.stderr
        assert (tmp_path / "calls").exists()
    else:
        assert p.returncode != 0
        assert "refusing NBD operations outside GitHub Actions/CI" in p.stderr
        assert not (tmp_path / "calls").exists()


def test_harness_startup_guard_and_help(tmp_path):
    s = src()
    marker = next(l for l in s.splitlines() if l.startswith("mkdir -p -- ") and "/screenshots" in l)
    prefix = s[:s.index(marker)].replace("[[ -r /dev/kvm && -w /dev/kvm ]]", "[[ 1 -eq 1 ]]")
    iso = tmp_path / "test.iso"
    iso.write_bytes(b"x")
    script = tmp_path / "startup.sh"
    script.write_text(prefix + "\necho startup-allowed\n", encoding="utf-8")
    args = ["bash", str(script), "--iso", str(iso), "--out-dir", str(tmp_path / "out"),
            "--json-out", str(tmp_path / "result.json")]
    p = subprocess.run(args, env=env_with({}), text=True, capture_output=True, timeout=15)
    assert p.returncode != 0
    assert "refusing NBD operations outside GitHub Actions/CI" in p.stderr
    p = subprocess.run(args, env=env_with(), text=True, capture_output=True, timeout=15)
    assert p.returncode == 0, p.stderr
    assert "startup-allowed" in p.stdout
    h = subprocess.run(["bash", str(HARNESS), "--help"], env=env_with({}), text=True,
                       capture_output=True, timeout=15)
    assert h.returncode == 0
    assert "WIN11_VM_ALLOW_LOCAL_NBD=1" in h.stdout
    for name in ("mount_ntfs_ro", "connect_live_nbd", "disconnect_live_nbd",
                 "live_nbd_offset_parts", "live_nbd_userspace_cleanup", "evidence_on_disk"):
        assert "require_nbd_environment" in func(name)


def test_host_sample_io_field_names(tmp_path):
    lines = [l.strip() for l in func("sample_host_resources").splitlines() if "awk '" in l and "read_bytes" in l]
    assert len(lines) == 1
    (tmp_path / "io").write_text("rchar: 1\nread_bytes: 12\nwrite_bytes: 34\n")
    import re
    line = re.sub(r'"/proc/[^"]+/io"', '"$T/io"', lines[0])
    p = run(tmp_path, line + '\nprintf "%s\\n" "$io"\n')
    assert p.returncode == 0, p.stderr
    assert p.stdout.strip() == "read_bytes=12 write_bytes=34"


def test_setup_error_count_uses_all_collected_logs_without_duplicates(tmp_path):
    logs = tmp_path / "logs"
    logs.mkdir()

    def count(files):
        for p in logs.iterdir():
            p.unlink()
        for name, data in files.items():
            (logs / name).write_bytes(data)
        p = run(tmp_path, func("count_setup_errors") + 'count_setup_errors "$T/logs"\n')
        assert p.returncode == 0, p.stderr
        return int(p.stdout.strip())

    entries = b"".join(
        f"2027-01-02 09:43:{i:02d}, Error                 TEST failed\r\n".encode()
        + (b"\r\n" if i < 8 else b"")
        for i in range(28))
    data = b"\xef\xbb\xbf" + entries
    assert count({}) == 0
    assert count({"windows-panther-setuperr.log": data}) == 28
    assert count({"setuperr.log": data, "windows-panther-setuperr.log": data}) == 28
    assert count({"setuperr.log": data}) == 28
    assert count({
        "windows-panther-setuperr.log": data,
        "winpe-setuperr.log": "one\r\ntwo".encode("utf-16"),
        "newos-panther-setuperr.log": b"three\n",
        "bt-panther-setuperr.log": b"",
    }) == 31
    s = src()
    assert s.index('SETUPERR_LINES="$(count_setup_errors') > s.index("trying read-only qemu-nbd offset mappings")


def test_custom_overlay_is_scanned_by_python_guard(tmp_path):
    kit = tmp_path / "kit"
    (kit / "iso-overlay").mkdir(parents=True)
    custom = tmp_path / "custom overlay"
    custom.mkdir()
    (custom / "autounattend.xml").write_text("<unattend/>")
    cmd = [sys.executable, str(ROOT / "scripts" / "check-baseline-release.py"),
           "--root", str(kit), "--overlay", str(custom)]

    def check(args=cmd):
        return subprocess.run(args, text=True, capture_output=True)

    assert check().returncode == 0
    (custom / "tests" / "ci").mkdir(parents=True)
    bad = custom / "tests" / "ci" / "leak.txt"
    bad.write_text("qa-test-only-" + "baseline")
    p = check()
    assert p.returncode == 1 and "overlay/tests/ci/leak.txt" in p.stderr
    bad.unlink()

    (custom / "artifacts").mkdir()
    (custom / "artifacts" / "x.cmd").write_text("shutdown.exe /s /t 0")
    p = check()
    assert p.returncode == 1 and "shutdown command" in p.stderr
    shutil.rmtree(custom / "artifacts")

    name = "baseline-" + "autounattend.xml"
    (custom / name).write_text("x")
    assert check().returncode == 1
    (custom / name).unlink()

    (custom / "link").symlink_to(custom / "autounattend.xml")
    p = check()
    assert p.returncode == 1 and "symlink or reparse point" in p.stderr
    (custom / "link").unlink()
    linked = tmp_path / "linked"
    linked.symlink_to(custom, target_is_directory=True)
    p = check(cmd[:-1] + [str(linked)])
    assert p.returncode == 1
    linux = (ROOT / "scripts" / "build-iso.sh").read_text(encoding="utf-8")
    assert '--overlay "$OVERLAY_DIR"' in linux or '--overlay "${OVERLAY_DIR}"' in linux


def test_custom_overlay_is_scanned_by_powershell_builder(tmp_path):
    pwsh = shutil.which("pwsh") or ("/tmp/pwsh/pwsh" if Path("/tmp/pwsh/pwsh").exists() else None)
    if not pwsh:
        pytest.fail("PowerShell is required to test the Windows builder")
    kit = tmp_path / "kit"
    (kit / "scripts").mkdir(parents=True)
    (kit / "iso-overlay").mkdir()
    builder = kit / "scripts" / "Build-Win11MacOSIso.ps1"
    shutil.copyfile(ROOT / "scripts" / "Build-Win11MacOSIso.ps1", builder)
    custom = tmp_path / "custom overlay"
    custom.mkdir()
    (custom / "autounattend.xml").write_text("<unattend/>")

    def q(v):
        return "'" + str(v).replace("'", "''") + "'"

    template = r"""
$ErrorActionPreference = 'Stop'
$t = $null; $e = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(@BUILDER@, [ref]$t, [ref]$e)
if ($e.Count) { throw ($e | Out-String) }
$fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Merge-Overlay' }, $true)
$text = $fn.Extent.Text.Replace('$PSScriptRoot', @SCRIPTS@)
Invoke-Expression $text
try {
  Merge-Overlay -Work @WORK@ -Overlay @CUSTOM@ | Out-Null
  Write-Output 'unexpected-success'
} catch {
  Write-Output $_.Exception.Message
}
"""
    script = tmp_path / "check.ps1"
    script.write_text(template.replace("@BUILDER@", q(builder))
                      .replace("@SCRIPTS@", q(q(kit / "scripts")))
                      .replace("@WORK@", q(tmp_path))
                      .replace("@CUSTOM@", q(custom)), encoding="utf-8")

    def check():
        p = subprocess.run([pwsh, "-NoProfile", "-NonInteractive", "-File", str(script)],
                           text=True, capture_output=True, timeout=60)
        assert p.returncode == 0, p.stdout + p.stderr
        return p.stdout

    # No sources directory: reaching that error means the release guard passed.
    assert "Overlay is missing sources" in check()
    (custom / "leak.txt").write_text("qa-test-only-" + "baseline", encoding="utf-16")
    out = check()
    assert "guard failed" in out and "overlay/leak.txt" in out, out
    (custom / "leak.txt").write_text("shutdown /s", encoding="utf-8")
    out = check()
    assert "guard failed" in out and "shutdown command" in out, out

OWN = ["record_owned_nbd", "nbd_owned_by_run", "forget_owned_nbd", "disconnect_owned_nbd"]


def test_connect_does_not_disconnect_device_attached_by_another_job(tmp_path):
    body = nbd_setup(tmp_path) + "".join(func(n) for n in OWN)
    p = run(tmp_path, body + r"""
if connect_live_nbd "$DEV"; then
  echo unexpected connection
  exit 9
fi
echo refused
""")
    assert p.returncode == 0, p.stdout + p.stderr
    assert "refused" in p.stdout
    assert "not attached by this run" in p.stderr
    calls = (tmp_path / "calls").read_text() if (tmp_path / "calls").exists() else ""
    assert "--disconnect" not in calls
    assert "nbd-client -d" not in calls
    assert "losetup -d" not in calls
    assert (tmp_path / "sys" / "nbd4" / "pid").exists()


def test_owned_disconnect_only_touches_recorded_devices(tmp_path):
    body = "".join(func(n) for n in OWN) + r"""
WORK="$T"
trace="$T/trace"
disconnect_live_nbd() { echo "$1" >> "$trace"; }
disconnect_owned_nbd /dev/nbd5
printf '/dev/nbd6\n' >> "$WORK/owned-nbds"
disconnect_owned_nbd /dev/nbd6
disconnect_owned_nbd /dev/nbd6
cat "$trace"
"""
    p = run(tmp_path, body)
    assert p.returncode == 0, p.stdout + p.stderr
    assert p.stdout.splitlines() == ["/dev/nbd6"]


def test_offline_path_never_globs_all_nbd_devices():
    s = src()
    assert "/dev/nbd[0-9]*" not in s
    assert 'disconnect_live_nbd "${stale_nbd}"' not in s
    assert s.count('if nbd_check_clear "${part_nbd}" >/dev/null; then') == 2
    assert 'if disconnect_live_nbd "${part_nbd}"; then' not in s


def test_exit_cleanup_skips_removal_while_mounted():
    s = src()
    start = s.index("for cleanup_dir in")
    block = s[start:s.index('exit "$rc"', start)]
    assert 'harness_is_mounted "${MNT_DIR}"' in block
    assert 'harness_is_mounted "${DISLOCKER_DIR}"' in block
    assert block.index("harness_is_mounted") < block.index("rm -rf")


def test_setup_error_count_does_not_follow_symlinks(tmp_path):
    logs = tmp_path / "logs"
    logs.mkdir()
    outside = tmp_path / "outside.log"
    outside.write_bytes(b"one\ntwo\nthree\n")
    (logs / "windows-panther-setuperr.log").symlink_to(outside)
    (logs / "setuperr.log").write_bytes(b"real\n")
    (logs / "winpe-setuperr.log").symlink_to(outside)
    p = run(tmp_path, func("count_setup_errors") + 'count_setup_errors "$T/logs"\n')
    assert p.returncode == 0, p.stderr
    assert p.stdout.strip() == "1"
