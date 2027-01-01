"""Temporary directory cleanup on normal exit, failure, and interruption."""

from __future__ import annotations

import os
import json
import re
import shutil
import signal
import subprocess
import tempfile
import time
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
SHELL_SCRIPTS = sorted(
    p.relative_to(ROOT).as_posix()
    for base in ("scripts", "tests")
    for p in (ROOT / base).rglob("*.sh")
    if "mktemp -d" in p.read_text(encoding="utf-8")
)
pytestmark = pytest.mark.skipif(os.name != "posix", reason="Bash signal tests require POSIX")


def script_harness(rel: str, ending: str) -> str:
    text = (ROOT / rel).read_text(encoding="utf-8")
    functions = re.findall(r"(?ms)^cleanup\(\) \{\n.*?^\}\n", text)
    assert len(functions) == 1, rel
    traps = re.findall(r"(?m)^trap .*$", text)
    assert "trap cleanup EXIT INT TERM" in traps, rel
    lines = text.splitlines()
    create = []
    for i, line in enumerate(lines):
        if re.match(r'\s*\w+="\$\(mktemp -d ', line):
            create.append(line.strip().rstrip("\\"))
            if line.rstrip().endswith("\\"):
                create[-1] += " " + lines[i + 1].strip()
                j = i + 2
            else:
                j = i + 1
            assert re.match(r'\s*OWNED_\w+=', lines[j]), (rel, lines[j])
            create.append(lines[j].strip())
    assert create, rel
    init = """set -euo pipefail
LABEL=kit
OUT_DIR=""
MNT_DIR=""
NBD_DEV=""
QEMU_PID=""
QMP_EVENT_PID=""
SWTPM_PID=""
die() { echo "$*" >&2; exit 1; }
"""
    return init + functions[0] + "\n".join(traps + create) + "\n" + ending + "\n"


def reset_signals():
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    signal.signal(signal.SIGTERM, signal.SIG_DFL)


def environment(tmp: Path, **extra):
    env = os.environ.copy()
    env["TMPDIR"] = str(tmp)
    env["RUNNER_TEMP"] = str(tmp)
    env.update(extra)
    return env


@pytest.fixture
def temp_base():
    with tempfile.TemporaryDirectory(prefix="win11-cleanup-test-", dir="/tmp") as d:
        yield Path(d)

def _non_tmp_parent() -> Path:
    """Return a writable directory guaranteed to lie outside /tmp and outside ROOT."""
    repo_root = ROOT.resolve()
    candidates = [Path("/var/tmp"), Path.home()]
    for cand in candidates:
        try:
            resolved = cand.resolve()
        except OSError:
            continue
        if resolved == Path("/tmp") or str(resolved).startswith("/tmp/"):
            continue
        if resolved == repo_root or str(resolved).startswith(str(repo_root) + os.sep):
            continue
        if resolved.is_dir() and os.access(resolved, os.W_OK):
            return resolved
    art = (ROOT / "artifacts").resolve()
    if art.is_dir() and os.access(art, os.W_OK) and art != Path("/tmp") and not str(art).startswith("/tmp/"):
        return art
    pytest.skip("No writable directory outside /tmp available on this host")


def _new_entries(base: Path, before: set[Path]) -> list[Path]:
    """Return entries in base created after 'before', excluding the repo checkout root."""
    repo_root = ROOT.resolve()
    out = []
    for p in sorted(base.iterdir()):
        if p in before:
            continue
        try:
            rp = p.resolve()
        except OSError:
            rp = p
        if rp == repo_root or str(repo_root).startswith(str(rp) + os.sep):
            continue
        out.append(p)
    return out


def wait_ready(proc, ready: Path, timeout=15):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if ready.exists() and ready.stat().st_size:
            return
        if proc.poll() is not None:
            out, err = proc.communicate()
            pytest.fail(f"script exited before becoming ready: {proc.returncode}\n{out}\n{err}")
        time.sleep(0.05)
    os.killpg(proc.pid, signal.SIGKILL)
    proc.communicate()
    pytest.fail("script did not become ready")


READY = """printf '%s' ready > "$READY_FILE"
sleep 30
echo 'unexpected continuation'
"""


@pytest.mark.parametrize("rel", SHELL_SCRIPTS)
@pytest.mark.parametrize("mode", ["failure", "SIGINT", "SIGTERM"])
def test_temp_dirs_removed_on_failure_or_interrupt(tmp_path, temp_base, rel, mode):
    unrelated = temp_base / "user-output"
    unrelated.mkdir()
    (unrelated / "keep.txt").write_text("keep")
    before = set(temp_base.iterdir())
    ready = tmp_path / "ready"
    ending = "false\n" if mode == "false" else ("(exit 7)\n" if mode == "failure" else READY)
    harness = tmp_path / "harness.sh"
    harness.write_text(script_harness(rel, ending))
    # An inherited ownership variable must never authorize deleting another directory.
    env = environment(temp_base, READY_FILE=str(ready))
    proc = subprocess.Popen(
        ["bash", str(harness)], env=env, text=True,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        start_new_session=True, preexec_fn=reset_signals,
    )
    try:
        if mode != "failure":
            wait_ready(proc, ready)
            assert len(_new_entries(temp_base, before)) >= 1
            os.killpg(proc.pid, getattr(signal, mode))
        out, err = proc.communicate(timeout=15)
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.communicate()
    expected = {"failure": 7, "SIGINT": 130, "SIGTERM": 143}[mode]
    assert proc.returncode == expected, (rel, out, err)
    assert _new_entries(temp_base, before) == [], (rel, out, err)
    assert unrelated.is_dir()
    assert (unrelated / "keep.txt").read_text() == "keep"


@pytest.mark.parametrize("rel", SHELL_SCRIPTS)
def test_temp_dirs_removed_on_normal_exit(tmp_path, temp_base, rel):
    before = set(temp_base.iterdir())
    output = tmp_path / "user-output.iso"
    output.write_text("keep")
    harness = tmp_path / "harness.sh"
    harness.write_text(script_harness(rel, "exit 0"))
    res = subprocess.run(["bash", str(harness)], env=environment(temp_base),
                         capture_output=True, text=True, timeout=15)
    assert res.returncode == 0, res.stderr
    assert _new_entries(temp_base, before) == []
    assert output.read_text() == "keep"


def test_cleanup_refuses_paths_outside_temp_and_preserves_exit_code(tmp_path):
    with tempfile.TemporaryDirectory(prefix="win11-outside-", dir=str(_non_tmp_parent())) as outside:
        # Use an owned-looking path outside /tmp with no custom TMPDIR to verify the guard.
        harness = tmp_path / "harness.sh"
        text = (ROOT / "scripts/create-test-iso.sh").read_text()
        fn = re.search(r"(?ms)^cleanup\(\) \{\n.*?^\}\n", text).group(0)
        harness.write_text(
            'set -eu\n' + fn + '\nOWNED_WORK="$OUTSIDE"\n'
            'trap cleanup EXIT INT TERM\nexit 9\n'
        )
        env = os.environ.copy()
        env.pop("TMPDIR", None)
        env["OUTSIDE"] = outside
        res = subprocess.run(["bash", str(harness)], env=env, capture_output=True, text=True, timeout=15)
        assert res.returncode == 9, res.stderr
        assert Path(outside).is_dir()


@pytest.mark.parametrize("mode", ["normal", "failure", "SIGINT"])
def test_actual_baseline_script_cleans_temp_and_keeps_output(tmp_path, temp_base, mode):
    bindir = tmp_path / "bin"
    bindir.mkdir()
    fake = bindir / "xorriso"
    fake.write_text(
        "#!/usr/bin/env bash\n"
        'out=""\n'
        'while [[ $# -gt 0 ]]; do\n'
        '  if [[ "$1" == -o ]]; then out="$2"; shift 2; else shift; fi\n'
        "done\n"
        'printf iso > "$out"\n'
        'if [[ "$TEST_MODE" == failure ]]; then exit 6; fi\n'
        'if [[ "$TEST_MODE" == SIGINT ]]; then\n'
        '  printf ready > "$READY_FILE"\n'
        "  sleep 30\n"
        "fi\n"
    )
    fake.chmod(0o755)
    before = set(temp_base.iterdir())
    output = tmp_path / "output" / "answer.iso"
    ready = tmp_path / "ready"
    env = environment(temp_base, TEST_MODE=mode, READY_FILE=str(ready))
    env["PATH"] = str(bindir) + os.pathsep + env["PATH"]
    proc = subprocess.Popen(
        ["bash", str(ROOT / "tests/ci/make-baseline-answer-iso.sh"), "--out", str(output)],
        env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        start_new_session=True, preexec_fn=reset_signals,
    )
    try:
        if mode == "SIGINT":
            wait_ready(proc, ready)
            assert _new_entries(temp_base, before)
            os.killpg(proc.pid, signal.SIGINT)
        out, err = proc.communicate(timeout=15)
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.communicate()
    assert proc.returncode == {"normal": 0, "failure": 6, "SIGINT": 130}[mode], (out, err)
    assert _new_entries(temp_base, before) == []
    assert output.read_text() == "iso"


def test_powershell_temp_paths_are_cleaned_in_finally(tmp_path):
    pwsh = shutil.which("pwsh") or ("/tmp/pwsh/pwsh" if os.access("/tmp/pwsh/pwsh", os.X_OK) else None)
    assert pwsh
    script = tmp_path / "check.ps1"
    script.write_text(r"""
$ErrorActionPreference = 'Stop'
$root = $env:CLEANUP_ROOT
$problems = @()
$count = 0
foreach ($dir in @('scripts','iso-overlay','tests')) {
  $files = Get-ChildItem -LiteralPath (Join-Path $root $dir) -Recurse -File |
    Where-Object { $_.Extension -in @('.ps1','.psm1') }
  foreach ($f in $files) {
    $tokens = $null; $errs = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errs)
    if ($errs.Count) { $problems += "Parse error: $($f.FullName)" }
    $uses = @($ast.FindAll({
      param($n)
      $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
        $n.Member.Extent.Text -in @('GetTempPath','GetTempFileName')
    }, $true))
    foreach ($u in $uses) {
      $count++
      $parent = $u.Parent
      while ($parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst] -and
             $parent -isnot [System.Management.Automation.Language.ScriptBlockAst]) {
        $parent = $parent.Parent
      }
      $tries = @()
      if ($parent) {
        $tries = @($parent.FindAll({
          param($n)
          $n -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $n.Finally
        }, $true))
      }
      if ($tries.Count -eq 0) {
        # The image-version test creates its own directory just before the top-level try.
        $whole = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errs)
        $tries = @($whole.FindAll({
          param($n)
          $n -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $n.Finally
        }, $true))
      }
      if ($tries.Count -eq 0) {
        $problems += "$($f.FullName):$($u.Extent.StartLineNumber): temporary path without try/finally"
      }
    }
  }
}
$problems | ForEach-Object { Write-Output $_ }
Write-Output "Checked $count PowerShell temporary paths"
if ($problems.Count -gt 0) { exit 1 }
""")
    res = subprocess.run([pwsh, "-NoProfile", "-NonInteractive", "-File", str(script)],
                         env=dict(os.environ, CLEANUP_ROOT=str(ROOT)),
                         capture_output=True, text=True, timeout=60)
    assert res.returncode == 0, res.stdout + res.stderr



def _isolated_env(base: Path) -> dict:
    env = os.environ.copy()
    env.update(TMPDIR=str(base), TEMP=str(base), TMP=str(base))
    return env


def _pwsh() -> str:
    pwsh = shutil.which("pwsh") or ("/tmp/pwsh/pwsh" if os.access("/tmp/pwsh/pwsh", os.X_OK) else None)
    assert pwsh
    return pwsh


def test_export_trim_test_leaves_no_mount_directories(temp_base):
    before = set(temp_base.iterdir())
    res = subprocess.run(
        [_pwsh(), "-NoProfile", "-NonInteractive", "-File", str(ROOT / "tests/ps/test-export-trimmed-image.ps1")],
        env=_isolated_env(temp_base), capture_output=True, text=True, timeout=120,
    )
    assert res.returncode == 0, res.stdout + res.stderr
    assert not list(temp_base.glob("win11macos-mnt-*")), res.stdout
    assert _new_entries(temp_base, before) == [], res.stdout


@pytest.mark.parametrize("mode", ["clean", "dismount-fails", "still-mounted", "query-fails", "root-link"])
def test_builder_mount_cleanup_respects_mount_and_link_safety(tmp_path, temp_base, mode):
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "keep.txt").write_text("keep")
    script = tmp_path / "mount.ps1"
    script.write_text(r"""
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($env:MOUNT_BUILDER, [ref]$tokens, [ref]$errs)
if ($errs.Count) { throw ($errs | Out-String) }
foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    . ([scriptblock]::Create($fn.Extent.Text))
}
$script:mode = $env:MOUNT_MODE
$script:dir = ''
$script:mounted = $false
function Get-Sha256 { param($Path) return 'hash' }
function Mount-WindowsImage {
 param([string]$ImagePath,[int]$Index,[string]$Path,[switch]$ReadOnly)
 $script:dir = $Path
 $script:mounted = $true
 if ($script:mode -eq 'root-link') {
   [IO.Directory]::Delete($Path)
   & ln -s $env:MOUNT_OUTSIDE $Path
   return
 }
 New-Item -ItemType Directory -Path (Join-Path $Path 'nested') | Out-Null
 $f = Join-Path $Path 'nested/content.txt'
 [IO.File]::WriteAllText($f,'same content')
 [IO.File]::SetAttributes($f,[IO.FileAttributes]::ReadOnly)
 & ln -s $env:MOUNT_OUTSIDE (Join-Path $Path 'directory-link')
 & ln -s (Join-Path $env:MOUNT_OUTSIDE 'keep.txt') (Join-Path $Path 'file-link')
}
function Dismount-WindowsImage {
 param([string]$Path,[switch]$Discard)
 if ($script:mode -eq 'dismount-fails') { throw 'simulated dismount failure' }
 if ($script:mode -ne 'still-mounted') { $script:mounted = $false }
}
function Get-WindowsImage {
 [CmdletBinding()] param([switch]$Mounted)
 if ($script:mode -eq 'query-fails' -and -not $script:mounted) { throw 'simulated mount query failure' }
 if ($script:mounted) { [PSCustomObject]@{Path=$script:dir} }
}
function Clear-WindowsCorruptMountPoint { }
$failed = $false
try { $null = Get-MountedImageEntries -Path 'fake.wim' -Index 1 } catch { $failed = $true }
[PSCustomObject]@{
 failed=$failed
 remains=@(Get-ChildItem -LiteralPath $env:TMPDIR -Force -Filter 'win11macos-mnt-*').Count
 dir=$script:dir
} | ConvertTo-Json -Compress
""")
    env = _isolated_env(temp_base)
    env.update(MOUNT_BUILDER=str(ROOT / "scripts/Build-Win11MacOSIso.ps1"),
               MOUNT_MODE=mode, MOUNT_OUTSIDE=str(outside))
    res = subprocess.run([_pwsh(), "-NoProfile", "-NonInteractive", "-File", str(script)],
                         env=env, capture_output=True, text=True, timeout=60)
    assert res.returncode == 0, res.stdout + res.stderr
    data = json.loads(res.stdout.strip().splitlines()[-1])
    assert (outside / "keep.txt").read_text() == "keep"
    leftovers = list(temp_base.glob("win11macos-mnt-*"))
    try:
        if mode == "clean":
            assert data["failed"] is False, data
            assert leftovers == [], data
        else:
            assert len(leftovers) == 1, data
    finally:
        for p in leftovers:
            if p.is_symlink():
                p.unlink()
            else:
                shutil.rmtree(p)
