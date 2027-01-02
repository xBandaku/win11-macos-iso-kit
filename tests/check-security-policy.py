#!/usr/bin/env python3
"""Suite 4b: Security policy & integrity invariant scanner across all kit files."""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "scripts"

SCAN_EXTENSIONS = {".xml", ".ps1", ".psm1", ".cmd", ".sh", ".py"}

# Forbidden patterns (integrity invariant, activation bypasses, DLL patching)
FORBIDDEN_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("DisableDefender/AntiSpyware", re.compile(r"(?i)DisableAntiSpyware|DisableRealtimeMonitoring|DisableBehaviorMonitoring|DisableIOAVProtection")),
    ("Defender exclusion (Add-MpPreference)", re.compile(r"(?i)\bAdd-MpPreference\b|\bSet-MpPreference\b.*-Disable")),
    ("Disable Windows Update service/policy", re.compile(r"(?i)NoAutoUpdate|Stop-Service\s+['\x22]?wuauserv|Set-Service\s+['\x22]?wuauserv.*Disabled")),
    ("Disable SmartScreen", re.compile(r"(?i)EnableSmartScreen\s*=\s*0|ShellSmartScreenLevel\s*=\s*['\x22]?Off")),
    ("Disable Windows Firewall", re.compile(r"(?i)Set-NetFirewallProfile\b.*-Enabled\s+False|netsh\s+advfirewall\s+set\s+.*state\s+off")),
    ("Activation bypass (KMS/HWID/massgrave/SkipAutoActivation)", re.compile(r"(?i)\b(kms38|hwidgen|massgrave|SkipAutoActivation|slmgr\s+/skms|slmgr\.vbs\s+/skms)\b")),
    ("ProductKey in script/XML", re.compile(r"<ProductKey>|\bProductKey\b\s*=")),
    ("System DLL patching", re.compile(r"(?i)(patch|replace|modify).*(uxtheme\.dll|shell32\.dll|explorer\.exe)|UltraUXThemePatcher|SecureUxTheme")),
    ("Forbidden wrong AutoDarkMode winget ID", re.compile(r"Armin2208\.WindowsAutoDarkMode")),
    ("Paid/unofficial download host", re.compile(r"(?i)https?://(www\.)?(stardock\.com|mydockfinder|softpedia|filehippo|download\.cnet|majorgeeks|getinto|cracked)")),
]

REQUIRED_WINGET_IDS = [
    "Microsoft.WindowsTerminal",
    "Git.Git",
    "Python.Python.3.12",
    "OpenJS.NodeJS.LTS",
    "Seelen.SeelenUI",
    "Flow-Launcher.Flow-Launcher",
    "Microsoft.PowerToys",
    "ArminOsaj.AutoDarkMode",
    "Flameshot.Flameshot",
    "voidtools.Everything",
    "Klocman.BulkCrapUninstaller",
    "JanDeDobbeleer.OhMyPosh",
    "M2Team.NanaZip",
    "QL-Win.QuickLook",
    "ModernFlyouts.ModernFlyouts",
    "FilesCommunity.Files",
    "LocalSend.LocalSend",
    "Ditto.Ditto",
    "MicaForEveryone.MicaForEveryone",
    "DuongDieuPhap.ImageGlass",
]

REQUIRED_WINGET_FLAGS = [
    "--id",
    "--exact",
    "--accept-package-agreements",
    "--accept-source-agreements",
    "--silent",
]


def iter_kit_files() -> list[Path]:
    files: list[Path] = []
    for p in sorted(ROOT.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(ROOT)
        # Skip test files themselves (which contain test literals for forbidden patterns / SSRF)
        if rel.parts[0] == "tests" or "__pycache__" in rel.parts or rel.parts[0] == "artifacts":
            continue
        if p.suffix.lower() in SCAN_EXTENSIONS:
            files.append(p)
    return files


# Shared Agent Control checks; the pytest file imports these from this self-contained scanner.
_LOCK_KIT = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS"
_LOCK_AGENT = _LOCK_KIT / "agent-control"
_LOCK_INSTALLER = _LOCK_KIT / "scripts" / "Install-AgentControl.ps1"


def _lock_norm(name: str) -> str:
    return re.sub(r"[-_.]+", "-", name).lower()


def _lock_parse_lock(text: str) -> dict[str, dict]:
    entries: dict[str, dict] = {}
    current = None
    filename = None
    for number, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line:
            assert current is None, f"blank line inside lock entry at {number}"
            continue
        if current is None and line.startswith("#"):
            candidate = line[1:].strip()
            is_file = candidate.endswith((".whl", ".tar.gz")) and " " not in candidate
            filename = candidate if is_file else None
            continue
        if current is None:
            m = re.fullmatch(r"([A-Za-z0-9][A-Za-z0-9._-]*)==([A-Za-z0-9][A-Za-z0-9.!+_-]*)\s+\\", line)
            assert m, f"unpinned or invalid lock line {number}: {raw}"
            name = _lock_norm(m.group(1))
            assert name not in entries, f"duplicate package: {name}"
            current = {"version": m.group(2), "hashes": [], "filename": filename}
            entries[name] = current
            continue
        m = re.fullmatch(r"--hash=sha256:([0-9a-f]{64})(\s+\\)?", line)
        assert m, f"missing hash or invalid lock line {number}: {raw}"
        current["hashes"].append(m.group(1))
        if not m.group(2):
            current = None
            filename = None
    assert current is None, "lock ends inside an entry"
    assert entries, "empty lock"
    return entries


def _lock_load(name: str) -> dict[str, dict]:
    return _lock_parse_lock((_LOCK_AGENT / name).read_text(encoding="utf-8"))


def _lock_direct_requirements() -> dict[str, str]:
    out = {}
    for line in (_LOCK_AGENT / "requirements.txt").read_text(encoding="utf-8").splitlines():
        line = line.split("#", 1)[0].strip()
        if line:
            m = re.match(r"([A-Za-z0-9_.-]+)==([^;\s]+)", line)
            assert m, line
            out[_lock_norm(m.group(1))] = m.group(2)
    return out


def _lock_pip_calls() -> list[str]:
    text = _LOCK_INSTALLER.read_text(encoding="utf-8")
    calls = re.findall(r"-PipArguments\s+@\((.*?)\)", text, re.S)
    for line in text.splitlines():
        if line.lstrip().startswith("#"):
            continue
        if re.search(r"(?i)\bpip\b.*\binstall\b", line):
            raise AssertionError(f"unchecked pip installation: {line}")
    return [c for c in calls if "'install'" in c]


def lockcheck_lock_files_are_fully_pinned_and_targeted():
    locks = {n: _lock_load(n) for n in ("requirements.lock", "build-requirements.lock", "pip.lock")}
    for lock_name, entries in locks.items():
        for name, e in entries.items():
            fn = e["filename"]
            assert fn and len(e["hashes"]) == 1, f"{lock_name}: {name} needs one target artifact"
            if fn.endswith(".tar.gz"):
                assert lock_name == "requirements.lock", f"{lock_name}: source distribution {fn}"
            else:
                assert fn.endswith(("-none-any.whl", "-win_amd64.whl")), fn
    runtime = locks["requirements.lock"]
    for name, version in _lock_direct_requirements().items():
        assert runtime[name]["version"] == version, name
    assert set(locks["pip.lock"]) == {"pip"}
    assert {"setuptools", "wheel"} <= set(locks["build-requirements.lock"])


def lockcheck_lock_parser_rejects_unlocked_lines():
    for bad in (
        "six==1.17.0\n",
        "six>=1.17.0\n",
        "six==1.17.0 \\\n",
        "--extra-index-url https://example.com\n",
    ):
        try:
            _lock_parse_lock(bad)
        except AssertionError:
            continue
        raise AssertionError(f"unlocked requirement was accepted: {bad!r}")


def lockcheck_installer_uses_hashed_locks_and_fails_closed():
    text = _LOCK_INSTALLER.read_text(encoding="utf-8")
    mapping = {
        "$" + var: fn
        for var, fn in re.findall(r"\$(\w+)\s*=\s*Join-Path \$agentRoot '([^']+\.lock)'", text)
    }
    installs = _lock_pip_calls()
    assert len(installs) == 3
    used = []
    for call in installs:
        assert "'--require-hashes'" in call
        assert "'--only-binary=:all:'" in call
        m = re.search(r"'-r',\s*(\$\w+)", call)
        assert m and m.group(1) in mapping, call
        used.append(mapping[m.group(1)])
    assert used == ["pip.lock", "build-requirements.lock", "requirements.lock"]

    runtime_call = installs[-1]
    assert "'--no-build-isolation'" in runtime_call
    m = re.search(r"'--no-binary',\s*'([^']+)'", runtime_call)
    assert m
    exceptions = {_lock_norm(n) for n in m.group(1).split(",")}
    sources = {n for n, e in _lock_load("requirements.lock").items() if e["filename"].endswith(".tar.gz")}
    assert exceptions == sources
    assert all("'--no-binary'" not in c for c in installs[:-1])

    block = text[text.index("$reqFile = "):text.index("# 2. Generate 256-bit")]
    assert "$null = $proc.Handle" in block
    assert "$proc.ExitCode -ne 0" in block and "WaitForExit($pipStepTimeoutSec * 1000)" in block
    assert "Stop-WinMacOSPipProcessTree -Process $proc" in block
    _stop = _lock_ps_function(_LOCK_INSTALLER.read_text(encoding="utf-8"), "Stop-WinMacOSPipProcessTree")
    assert "$Process.Kill()" in _stop
    assert "Get-Process" not in _stop
    assert "Required hash lock file is missing" in block
    failure = block[block.rindex("catch {"):]
    assert "Write-WinMacOSLog" in failure and "-Level 'ERROR'" in failure
    assert "throw $packageFailure" in failure
    assert "requirements.txt" not in block


def lockcheck_pip_upgrade_is_pinned_or_absent():
    text = _LOCK_INSTALLER.read_text(encoding="utf-8")
    for line in text.splitlines():
        if not line.lstrip().startswith("#"):
            assert not re.search(r"(?i)--upgrade[ =,]+['\"]?pip\b", line), line
    upgrade = [c for c in _lock_pip_calls() if "'--upgrade'" in c]
    if upgrade:
        assert len(upgrade) == 1
        assert "$pipLockFile" in upgrade[0] and "'--require-hashes'" in upgrade[0]
        assert re.fullmatch(r"[0-9][A-Za-z0-9.]*", _lock_load("pip.lock")["pip"]["version"])


def _lock_same_name(label: str, name: str) -> bool:
    label = label.lower().replace(chr(96), "")
    first = re.split(r"[\s(]", label, maxsplit=1)[0]
    if _lock_norm(first) == name:
        return True
    # Display names such as "MCP Python SDK (mcp)".
    inner = re.search(r"\(([^)]+)\)", label)
    return bool(inner and _lock_norm(inner.group(1)) == name)


def lockcheck_every_locked_package_has_license_credit():
    direct = set(_lock_direct_requirements())
    runtime = _lock_load("requirements.lock")
    tools = {**_lock_load("pip.lock"), **_lock_load("build-requirements.lock")}
    md = (ROOT / "LICENSE-THIRD-PARTY.md").read_text(encoding="utf-8")
    notice = (ROOT / "NOTICE").read_text(encoding="utf-8")

    sections: dict[str, list[list[str]]] = {}
    section = ""
    for line in md.splitlines():
        if line.startswith("## "):
            section = line[3:]
        if line.startswith("|"):
            cells = [c.strip() for c in line.strip().strip("|").split("|")]
            if len(cells) >= 3:
                sections.setdefault(section, []).append(cells)

    notices = []
    for block in notice.split("\n\n"):
        if block.startswith("Name: "):
            notices.append(dict(re.findall(r"(?m)^(Name|Version|License|Copyright|URL): (.*)$", block)))

    for name, e in runtime.items():
        if name in direct:
            rows = [r for r in sections.get("AI Agent OS Control runtime", []) if _lock_same_name(r[0], name)]
        else:
            rows = [r for r in sections.get("Transitive runtime dependencies", [])
                    if _lock_norm(r[0]) == name and r[1] == e["version"]]
        assert rows, f"LICENSE-THIRD-PARTY.md lacks {name} {e['version']}"
        assert any(_lock_same_name(n["Name"], name) and n.get("Version") == e["version"] for n in notices), \
            f"NOTICE lacks {name} {e['version']}"

    transitive = sections.get("Transitive runtime dependencies", [])
    listed = {_lock_norm(r[0]) for r in transitive if r[0] != "Component" and not set(r[0]) <= set("-:")}
    assert listed == set(runtime) - direct

    for name, e in tools.items():
        assert any(_lock_norm(r[0]) == name and r[1] == e["version"]
                   for r in sections.get("Build-time only, not shipped", [])), name
        assert any(_lock_norm(n["Name"]) == name and n.get("Version") == e["version"] for n in notices), name
    assert "Build-time only, not shipped\n===" in notice

def lockcheck_installer_recreates_fresh_venv():
    text = _LOCK_INSTALLER.read_text(encoding="utf-8-sig")
    code = "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))

    def function(name):
        m = re.search(r"(?m)^function " + re.escape(name) + r"\s*\{", code)
        assert m, f"missing function {name}"
        end = code.find("\n}", m.end())
        assert end >= 0, f"unterminated function {name}"
        return code[m.start():end + 2]

    assert re.search(r"(?m)^\$agentRoot = Join-Path \$kitRoot 'agent-control'\s*$", code)
    assert re.search(r"(?m)^\$venvDir = Join-Path \$agentRoot 'venv'\s*$", code)
    reset = function("Reset-WinMacOSAgentVenv")
    deletion = "Remove-WinMacOSSafeItem -Path $venvDir -Root $agentRoot -LogName $logName -ErrorAction Stop"
    assert reset.count("Remove-WinMacOSSafeItem") == 1 and deletion in reset, \
        "Agent Control installer must remove the venv with Remove-WinMacOSSafeItem -Root $agentRoot"
    delete_at = reset.index(deletion)
    creations = [m.start() for m in re.finditer(r"-m\s+venv\b", reset)]
    assert len(creations) == len(re.findall(r"-m\s+venv\b", code)) == 1, "unexpected virtual environment creation"
    assert all(delete_at < p for p in creations), "venv must be removed before -m venv"
    for operation in ("Stop-ScheduledTask", "Stop-WinMacOSVenvProcesses"):
        assert 0 <= reset.find(operation) < delete_at, f"{operation} must precede venv deletion"

    entry = function("Get-WinMacOSVenvEntryState")
    guard = function("Assert-WinMacOSAgentVenvNotLinked")
    assert "[System.IO.FileAttributes]::ReparsePoint" in entry and "'Link'" in entry
    assert "@($agentRoot, $venvDir)" in guard
    assert re.search(r"'\s*Link'\s*\)\s*\{\s*throw", guard), "venv and root links must be refused"
    assert 0 <= reset.find("Assert-WinMacOSAgentVenvNotLinked") < delete_at
    assert reset.rfind("Assert-WinMacOSAgentVenvNotLinked", 0, delete_at) > reset.find("Stop-WinMacOSVenvProcesses")

    result = reset[delete_at:creations[0]]
    assert re.search(
        r"if\s*\(-not \$removed -or \(Get-WinMacOSVenvEntryState -Path \$venvDir\) -ne 'Missing'\)\s*\{\s*throw",
        result), "failed or incomplete venv deletion must stop installation"
    assert "$removed = " + deletion in reset

    outer_catch = reset.rfind("\n    catch {")
    assert outer_catch > creations[-1], "venv recreation must have a terminating failure handler"
    assert reset.index("    try {") < delete_at
    failure = reset[outer_catch:]
    assert "Write-WinMacOSLog" in failure and "-Level 'ERROR'" in failure
    assert re.search(r"(?m)^\s*throw \$message\s*$", failure)
    assert reset.count("catch {") == 1, "inner handlers must not swallow venv deletion failures"
    assert "finally {" not in reset

    call = "\n$restartHotCorners = Reset-WinMacOSAgentVenv\n"
    assert code.count(call) == 1, "every installation must unconditionally reset the venv"
    call_at = code.index(call)
    assert code.index(reset) < call_at
    assert not re.search(r"if\s*\([^\n]*Test-Path[^\n]*\$venvPython", code[code.index(reset) + len(reset):call_at])
    first_pip = code.index("Invoke-WinMacOSLockedPip -Step")
    assert call_at < first_pip
    for marker in ("Register-ScheduledTask", "Start-ScheduledTask"):
        positions = [m.start() for m in re.finditer(marker, code)]
        assert positions and all(call_at < p for p in positions), f"{marker} occurs before venv recreation"
    assert not re.search(r"(?im)^\s*(?:Remove-Item|ri|rm|del|rd|rmdir)\b", reset)
    assert not re.search(r"(?i)::Delete\s*\(|-Recurse\b", reset)


def _lock_installer_code():
    lines = _LOCK_INSTALLER.read_text(encoding="utf-8-sig").splitlines()
    markers = (('# Preserve a working environment', '# 2. Generate 256-bit', '# 3. Ensure config.json exists', '# 4. Register interactive-session', '# Clear the persistent marker'))
    return "\n".join(line for line in lines if not line.lstrip().startswith("#") or line.startswith(markers))


def _lock_ps_function(code, name):
    m = re.search(r"(?m)^function " + re.escape(name) + r"\s*\{", code)
    assert m, f"missing function {name}"
    end = code.find("\n}", m.end())
    assert end >= 0, f"unterminated function {name}"
    return code[m.start():end + 2]


def _lock_before(text, first, second, message):
    a, b = text.find(first), text.find(second)
    assert 0 <= a < b, message


def lockcheck_pip_installs_disable_cache():
    calls = _lock_pip_calls()
    assert len(calls) == 3
    for call in calls:
        assert "'--no-cache-dir'" in call, "every pip install must use --no-cache-dir"
        assert "--cache-dir" not in call.replace("--no-cache-dir", ""), "pip cache must not be enabled"


def lockcheck_pip_is_isolated():
    code = _lock_installer_code()
    pip = _lock_ps_function(code, "Invoke-WinMacOSLockedPip")
    invocations = re.findall(r"(?m)^\s*\$childArgs = .*pip.*$", code)
    assert [x.strip() for x in invocations] == ["$childArgs = @('-I', '-m', 'pip') + @($PipArguments)"], \
        "pip must run with isolated Python (-I -m pip)"
    _lock_before(pip, "$previousConfig = [System.Environment]::GetEnvironmentVariable('PIP_CONFIG_FILE', 'Process')",
                 "$env:PIP_CONFIG_FILE = 'NUL'", "save the previous PIP_CONFIG_FILE")
    _lock_before(pip, "$env:PIP_CONFIG_FILE = 'NUL'", "$childArgs = @(", "set PIP_CONFIG_FILE before pip")
    assert "finally {" in pip, "pip environment must be restored in finally"
    final = pip[pip.index("finally {"):]
    assert "if ($null -eq $previousConfig)" in final
    assert "Remove-Item -LiteralPath 'Env:PIP_CONFIG_FILE'" in final
    assert "[System.Environment]::SetEnvironmentVariable('PIP_CONFIG_FILE', $previousConfig, 'Process')" in final
    assert "$environmentName.StartsWith('PIP_'," in pip and "$environmentName.StartsWith('PYTHON'," in pip
    assert "[System.Environment]::SetEnvironmentVariable($environmentName, $null, 'Process')" in pip
    assert "[System.Environment]::SetEnvironmentVariable($environmentName, [string]$savedEnvironment[$environmentName], 'Process')" in final
    assert code.count("$env:PIP_CONFIG_FILE =") == 1
    for call in re.findall(r"-PipArguments\s+@\((.*?)\)", code, re.S):
        assert "'--isolated'" in call
        assert not re.search(r"--extra-index-url|--trusted-host|--find-links", call)
        if "'install'" in call:
            assert "'--index-url', 'https://pypi.org/simple'" in call, "pip installs must use the default HTTPS PyPI index"


def lockcheck_python_version_is_verified():
    code = _lock_installer_code()
    reset = _lock_ps_function(code, "Reset-WinMacOSAgentVenv")
    probe = _lock_ps_function(code, "Assert-WinMacOSPythonVersion")
    selector = _lock_ps_function(code, "Get-WinMacOSInstallPython")
    assert "& $Executable @LauncherArguments -I -c 'import sys;print(sys.version_info[:2])'" in probe
    assert re.search(r"if \(\$probeExit -ne 0\)\s*\{\s*throw", probe)
    expected = "-cne '(3, 12)') {"
    assert expected in probe and 'throw ' in probe.split(expected, 1)[1].split("\n    }")[0], "non-3.12 Python must be rejected"
    assert "Get-WinMacOSMachinePython" in selector
    assert "Get-Command py" not in selector and "Get-Command python" not in selector
    assert "Get-Command py -CommandType Application" not in code
    assert "Get-Command python -CommandType Application" not in code
    pre = code[code.index("# Preserve a working environment") : code.index("\n$restartHotCorners = Reset-WinMacOSAgentVenv\n")]
    assert "Assert-WinMacOSPythonVersion -Executable $selectedPython.Executable -LauncherArguments ([string[]]$selectedPython.Arguments)" in pre
    assert "-Level 'ERROR'" in pre and "throw $prerequisiteFailure" in pre
    check = "Assert-WinMacOSPythonVersion -Executable $basePython.Executable -LauncherArguments $launcherArguments -Description $basePython.Description"
    assert code.count(check) == 1
    deletion = reset.index("Remove-WinMacOSSafeItem")
    assert 0 <= reset.index(check) < deletion, "base Python version must be checked before deleting the venv"
    creations = list(re.finditer(r"(?m)^\s*&\s+(.+?)\s+-m\s+venv\s+\$venvDir.*$", reset))
    assert [m.group(1) for m in creations] == [
        "$basePython.Executable -I"
    ], "venv creation must use the verified HKLM interpreter"
    venv_check = "Assert-WinMacOSPythonVersion -Executable $venvPython -Description 'Created virtual environment'"
    assert venv_check in reset and reset.index(venv_check) > creations[-1].start()
    assert code.index("before package installation'") < code.index("Invoke-WinMacOSLockedPip -Step")


def lockcheck_tasks_disabled_until_success():
    code = _lock_installer_code()
    reset = _lock_ps_function(code, "Reset-WinMacOSAgentVenv")
    disable = _lock_ps_function(code, "Disable-WinMacOSInstallTask")
    tasks = _lock_ps_function(code, "Get-WinMacOSInstallTasks")
    cleanup = _lock_ps_function(code, "Get-WinMacOSAgentInstallStopFailures")
    assert "'Win11MacOS Agent HUD', 'Win11MacOS Agent Control'" in tasks
    assert "'Win11MacOS Hot Corners'" in tasks and "Test-WinMacOSExecutableInVenv" in tasks
    assert re.search(r"Disable-ScheduledTask\s+-TaskName \$Task\.TaskName.*-ErrorAction Stop", disable)
    assert "[string]$check.State -ne 'Disabled'" in disable and "throw" in disable
    _lock_before(reset, "Save-WinMacOSInstallHotCorners", "Disable-WinMacOSInstallTask -Task $task",
                 "save hot corners state before disabling tasks")
    _lock_before(reset, "Disable-WinMacOSInstallTask -Task $task", "Stop-ScheduledTask",
                 "disable tasks before stopping them")
    _lock_before(reset, "Disable-WinMacOSInstallTask -Task $task", "Remove-WinMacOSSafeItem",
                 "disable tasks before deleting the venv")
    assert "Disable-WinMacOSInstallTask -Task $task" in cleanup
    assert "Related scheduled tasks remain disabled:" in cleanup
    for start, end, failure in (
        ("# Preserve a working environment", "\n$restartHotCorners = Reset-WinMacOSAgentVenv\n", "$prerequisiteFailure"),
        ("function Reset-WinMacOSAgentVenv {",   "$script:pythonVersionWarnings = @{}", "$message"),
        ("$reqFile = ", "# 2. Generate 256-bit", "$packageFailure"),
        ("# 4. Register interactive-session", "# Clear the persistent marker", "$taskFailure"),
    ):
        block = code[code.index(start):code.index(end, code.index(start) + len(start))]
        handler = block[block.rindex("catch {"):]
        assert "$stopFailures = Get-WinMacOSAgentInstallStopFailures" in handler, f"{start}: failure must disable tasks"
        assert "Write-WinMacOSLog" in handler and "-Level 'ERROR'" in handler
        assert f"throw {failure}" in handler
        assert "Enable-ScheduledTask" not in handler

    enables = [m.start() for m in re.finditer(r"(?m)^\s*Enable-ScheduledTask\b", code)]
    assert len(enables) == 3, "expected enabling of Agent Control, HUD and previously enabled hot corners"
    registers = [m.start() for m in re.finditer(r"(?m)^\s*Register-ScheduledTask\b", code)]
    assert len(registers) == 2
    pip_check = code.index("Invoke-WinMacOSLockedPip -Step 'Installed dependency check'")
    token_end = code.index("# 3. Ensure config.json exists")
    assert all(pip_check < token_end < r < enables[0] for r in registers), \
        "tasks may be enabled only after pip check, token security and both registrations"
    settings = next((l for l in code.splitlines() if "$settings = New-ScheduledTaskSettingsSet" in l), "")
    assert settings.rstrip().endswith(" -Disable"), "new tasks must be registered disabled"
    hot_block = code[code.index('if ($script:restoreHotCornersAfterInstall) {'):]
    hot_block = hot_block[:hot_block.index("\n    }")]
    assert "Enable-ScheduledTask -TaskName 'Win11MacOS Hot Corners'" in hot_block
    save = _lock_ps_function(code, "Save-WinMacOSInstallHotCorners")
    assert "[string]$hot[0].State -eq 'Disabled'" in save
    assert "$script:restoreHotCornersAfterInstall = ($saved -ne 'disabled')" in save
    for start in re.finditer(r"(?m)^\s*Start-ScheduledTask\b", code):
        assert start.start() > enables[-1], "tasks must not start before successful installation enables them"


def lockcheck_processes_match_executable_paths():
    code = _lock_installer_code()
    match = _lock_ps_function(code, "Test-WinMacOSExecutableInVenv")
    processes = _lock_ps_function(code, "Get-WinMacOSVenvProcesses")
    stop = _lock_ps_function(code, "Stop-WinMacOSVenvProcesses")
    assert "[System.IO.Path]::GetFullPath($candidate)" in match
    assert "[System.IO.Path]::GetFullPath($venvDir)" in match
    assert "$full.StartsWith($rootFull + [string][System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)" in match
    assert "Test-WinMacOSExecutableInVenv -ExecutablePath ([string]$process.ExecutablePath)" in processes
    assert "Test-WinMacOSExecutableInVenv -ExecutablePath $liveRaw" in stop
    assert "Test-WinMacOSExecutableInVenv -ExecutablePath $runningPath" in stop
    assert "$runningPath = [string]$running.Path" in stop
    _lock_before(stop, "Test-WinMacOSExecutableInVenv -ExecutablePath $runningPath", "$running.Kill()",
                 "verify the live executable before stopping a process")
    assert "CreationDate" in stop
    assert not re.search(r"(?i)\.CommandLine\b|\.IndexOf\s*\(|\$agentModule\b", code), \
        "processes must not be selected by command-line matching"
    assert "$running.Kill()" in code
    assert not re.search(r"(?im)^\s*(?:Stop-Process\s+-Name|taskkill|tskill)\b", code)
    reset = _lock_ps_function(code, "Reset-WinMacOSAgentVenv")
    _lock_before(reset, "Stop-WinMacOSVenvProcesses", "Remove-WinMacOSSafeItem", "stop verified processes before deletion")


def _round4_clean(path):
    return "\n".join(line for line in path.read_text(encoding="utf-8-sig").splitlines()
                     if not line.lstrip().startswith("#"))


def lockcheck_winget_python_is_pinned():
    path = SCRIPTS_DIR / "lib" / "Common.psm1"
    code = _round4_clean(path)
    install = _lock_ps_function(code, "Install-PinnedWingetPackage")
    details = _lock_ps_function(code, "Get-WinMacOSInstalledPythonDetails")
    assert "if ($PackageId -eq 'Python.Python.3.12')" in install
    assert "& winget install --id $PackageId --exact --version 3.12.10 --scope machine --accept-package-agreements --accept-source-agreements --silent --disable-interactivity" in install, \
        "winget must install Python 3.12.10 machine-wide"
    assert "& winget install --id $PackageId --exact --accept-package-agreements --accept-source-agreements --silent --disable-interactivity" in install, \
        "other winget packages must retain their existing installation command"
    existing_start = install.index("if ($pythonDetails.Installed) {")
    existing_end = install.index('Write-WinMacOSLog -Message "Installing pinned winget package: $PackageId (version 3.12.10, scope machine)"')
    existing = install[existing_start:existing_end]
    assert "winget install" not in existing and "winget upgrade" not in existing and "winget uninstall" not in existing
    assert "PythonMismatch = $true" in existing and "-Level 'WARN'" in existing
    assert "expected version 3.12.10, scope machine" in existing
    assert "HKCU:" in details and "HKLM:" in details
    first = _round4_clean(SCRIPTS_DIR / "FirstLogon-Setup.ps1")
    assert "$res.PythonMismatch" in first and ".Result = 'WARN (' + [string]$res.PythonDetails + ')'" in first, \
        "Python version or scope mismatch must be recorded in the Trust Report"

    installer = _lock_installer_code()
    version = _lock_ps_function(installer, "Assert-WinMacOSPythonVersion")
    assert "-cne '(3, 12)'" in version
    assert "$patchVersion -ne '3.12.10'" in version and "-Level 'WARN'" in version
    trust = _lock_ps_function(installer, "Assert-WinMacOSPythonTrustedLocation")
    for required in ("$env:USERPROFILE", "$env:LOCALAPPDATA", "Get-Acl", "GetAccessRules", "throw"):
        assert required in trust, f"Python location check missing {required}"
    assert version.count("Assert-WinMacOSPythonTrustedLocation") >= 3


def lockcheck_failed_install_blocks_enabling():
    installer = _round4_clean(_LOCK_INSTALLER)
    assert "$marker = Join-Path $agentRoot 'install-failed'" in installer
    marker = _lock_ps_function(installer, "Set-WinMacOSAgentInstallMarker")
    for required in ("S-1-5-32-544", "$acl.SetOwner($admin)", "Set-Acl -LiteralPath $marker", "throw"):
        assert required in marker, f"installation marker protection missing {required}"

    create = installer.index("    Set-WinMacOSAgentInstallMarker\n")
    prep = installer.index("    foreach ($requiredLock in")
    remove = installer.index("Remove-WinMacOSSafeItem -Path $completedMarker -Root $agentRoot -FileOnly")
    assert create < prep < remove
    assert installer.count("Remove-WinMacOSSafeItem -Path $completedMarker") == 1
    assert remove > installer.rindex("Start-ScheduledTask"), "remove failure marker only after installation completes"

    common = _round4_clean(SCRIPTS_DIR / "lib" / "Common.psm1")
    guard = _lock_ps_function(common, "Get-WinMacOSAgentEnableBlockReason")
    for required in ("'install-failed'", "'Directory'", "'File'", "'install-succeeded'", "'pyvenv.cfg'", "^3\\.12\\.\\d+"):
        assert required in guard, f"enable guard missing {required}"
    assert "& $python" not in guard, "enable guard must not execute the virtual environment"
    assert "'Get-WinMacOSAgentEnableBlockReason'" in common

    first = _round4_clean(SCRIPTS_DIR / "FirstLogon-Setup.ps1")
    assert "$agentInstallFailed = $true" in first
    assert "if ($agentInstallFailed -or $agentMarkerExists)" in first
    assert "'install-failed'" in first and "Hot corners initialization skipped" in first
    _lock_before(first, "if ($agentInstallFailed -or $agentMarkerExists)", "& $hotToggle -Initialize",
                 "first logon must skip hot corners after a failed installation")

    extras = _round4_clean(SCRIPTS_DIR / "lib" / "Extras.psm1")
    hotcheck = _lock_ps_function(extras, "Write-XHotCornersEnableBlock")
    hot = _lock_ps_function(extras, "Enable-XHotCorners")
    assert "Get-WinMacOSAgentEnableBlockReason" in hotcheck and "Write-XLog" in hotcheck and "Write-Host" in hotcheck
    _lock_before(hot, "if (Write-XHotCornersEnableBlock -Pythonw ([string]$pythonw)) { return }",
                 "Set-XFlag 'HotCornersOwned' $true", "hot corners must check the venv before making changes")

    toggle_hot = _round4_clean(SCRIPTS_DIR / "Toggle-HotCorners.ps1")
    assert toggle_hot.count("if (Test-ToggleHotCornersBlocked) { return }") == 2
    check = _lock_ps_function(toggle_hot, "Test-ToggleHotCornersBlocked")
    assert "Get-WinMacOSAgentEnableBlockReason" in check

    agent = _round4_clean(SCRIPTS_DIR / "Toggle-AgentControl.ps1")
    enable = agent[agent.index("if ($Enable) {"):agent.index("if ($RotateToken) {")]
    _lock_before(enable, "$reason = Get-AgentToggleBlockReason", "Enable-ScheduledTask",
                 "Agent Control toggle must check the venv before enabling tasks")
    assert "return" in enable and "Write-AgentToggleBlock" in enable
    start = _lock_ps_function(agent, "Start-AgentTasks")
    _lock_before(start, "$reason = Get-AgentToggleBlockReason", "Start-ScheduledTask",
                 "Agent Control toggle must check the venv before starting tasks")



def lockcheck_kit_acl_hardening():
    common = _round4_clean(SCRIPTS_DIR / "lib" / "Common.psm1")
    protect = _lock_ps_function(common, "Protect-WinMacOSKitAcl")
    snapshot = _lock_ps_function(common, "Save-WinMacOSAclSnapshot")
    restore = _lock_ps_function(common, "Restore-WinMacOSAclSnapshot")
    check = _lock_ps_function(common, "Assert-WinMacOSKitAcl")
    aclset = _lock_ps_function(common, "Set-WinMacOSDirectoryAcl")
    for required in ("S-1-5-32-544", "S-1-5-18", "S-1-5-32-545", "SetAccessRuleProtection($true, $false)"):
        assert required in aclset, f"kit ACL hardening missing {required}"
    for required in ("UsersRead", "AdminOnly", "Save-WinMacOSAclSnapshot"):
        assert required in protect, f"kit ACL hardening missing {required}"
    assert "secrets" in _lock_ps_function(common, "Get-WinMacOSAclTargets")
    assert "FileMode]::CreateNew" in snapshot and "acl-snapshot.json" in common
    assert "if ([System.IO.File]::Exists($snapshotPath))" in snapshot
    assert "SetSecurityDescriptorSddlForm" in restore
    assert "AreAccessRulesProtected" in check and "S-1-5-32-544" in check

    installer = _round4_clean(_LOCK_INSTALLER)
    protect_at = installer.index("Protect-WinMacOSKitAcl -LogName $logName")
    marker_at = installer.index("Remove-WinMacOSAgentInstallSuccess -AgentRoot $agentRoot")
    assert protect_at < marker_at, "ACLs must be applied before the marker"
    reset = _lock_ps_function(installer, "Reset-WinMacOSAgentVenv")
    assert reset.index("-m venv $venvDir") < reset.index("Assert-WinMacOSKitAcl -LogName $logName"),         "ACLs must be rechecked after the venv build"
    assert "Set-WinMacOSAgentInstallSuccess -AgentRoot $agentRoot" in installer
    assert installer.index("Set-WinMacOSAgentInstallSuccess -AgentRoot $agentRoot") < installer.index("Remove-WinMacOSSafeItem -Path $completedMarker")

    for name in ("Uninstall-AgentControl.ps1", "Uninstall-MacOSTheme.ps1"):
        text = _round4_clean(SCRIPTS_DIR / name)
        assert "Restore-WinMacOSAclSnapshot" in text, f"{name} must restore the ACL snapshot"

    agent = (ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "agent-control")
    config_py = (agent / "agent_control" / "config.py").read_text(encoding="utf-8")
    default_json = (agent / "config.default.json").read_text(encoding="utf-8")
    assert "WinMacOS-Agent" in config_py and "audit" in config_py
    assert "%LOCALAPPDATA%\\\\WinMacOS-Agent\\\\audit\\\\agent-audit.jsonl" in default_json
    assert "C:\\\\Win11MacOS\\\\logs\\\\agent-audit.jsonl" not in default_json

    hot = (ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "hotcorners" / "hotcorners.py").read_text(encoding="utf-8")
    assert "WinMacOS-Agent" in hot and "hotcorners.log" in hot and "migrate_hotcorners_config" in hot
    assert 'HERE.parent / "logs"' not in hot
    extras = _round4_clean(SCRIPTS_DIR / "lib" / "Extras.psm1")
    assert "function Sync-XHotUserConfig" in extras
    setter = _lock_ps_function(extras, "Set-XHotConfig")
    assert "Sync-XHotUserConfig" in setter
    assert "hotcorners\\config.json" not in setter

    uninstall = _round4_clean(SCRIPTS_DIR / "Uninstall-AgentControl.ps1")
    assert "WinMacOS-Agent" in uninstall and "$agentUserParent" in uninstall
    assert "browser-profile" in uninstall


def lockcheck_hklm_python_and_authenticode():
    common = _round4_clean(SCRIPTS_DIR / "lib" / "Common.psm1")
    selector = _lock_ps_function(common, "Get-WinMacOSMachinePython") + _lock_ps_function(common, "Get-WinMacOSPythonInstallRegistration")
    chain = _lock_ps_function(common, "Assert-WinMacOSTrustedPathChain")
    for required in (
        "RegistryView]::Registry64",
        "SOFTWARE\\Python\\PythonCore\\3.12\\InstallPath",
        "WOW6432Node",
        "ExecutablePath",
        "Test-WinMacOSAuthenticodeSignature",
        "$script:WinMacOSPsfSubject",
    ):
        assert required in selector, f"HKLM Python selection missing {required}"
    assert "HKCU" not in selector
    assert "Get-Command py" not in selector and "Get-Command python" not in selector
    for required in ("ReparsePoint", "WinMacOSTrustedOwnerSids", "WRITE_OWNER", "GetDirectoryName"):
        if required == "TrustedInstaller":
            assert "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464" in common
        elif required == "WRITE_OWNER":
            assert "0x80000" in chain
        else:
            assert required in chain, f"path chain check missing {required}"
    assert "CN=Python Software Foundation, O=Python Software Foundation, L=Beaverton, S=Oregon, C=US" in common

    installer = _round4_clean(_LOCK_INSTALLER)
    assert "Get-Command py" not in installer and "Get-Command python" not in installer
    assert "py -3.12" not in installer
    pre = installer.rindex("Get-WinMacOSMachinePython -LogName $logName")
    marker = installer.index("Remove-WinMacOSAgentInstallSuccess -AgentRoot $agentRoot")
    assert pre < marker, "HKLM Python must be validated before the install-failed marker"
    assert "before the install-failed marker" in installer
    assert "-B -m agent_control" in installer and "-B -m hud.hud_app" in installer
    assert "RandomNumberGenerator" in installer
    toggle = _round4_clean(SCRIPTS_DIR / "Toggle-AgentControl.ps1")
    assert "RandomNumberGenerator" in toggle
    assert "& $venvPython" not in toggle



def lockcheck_round6_backup_restore_and_user_data():
    common = _round4_clean(SCRIPTS_DIR / 'lib' / 'Common.psm1')
    backup = _lock_ps_function(common, 'Protect-WinMacOSBackupDirectory')
    assert 'AdminOnly' in backup, 'backup directory must be Administrators/SYSTEM only'
    assert 'Set-RestrictedAcl' not in backup, 'backup protection must not grant the current user'
    protect = _lock_ps_function(common, 'Protect-WinMacOSKitAcl')
    assert protect.index('Protect-WinMacOSBackupDirectory') < protect.index('Save-WinMacOSAclSnapshot'), 'backup must be protected before the ACL snapshot is written'
    targets = _lock_ps_function(common, 'Get-WinMacOSAclTargets')
    assert 'Test-WinMacOSSecretsPath' in targets
    assert '$pending.Enqueue($kit)' in targets, 'ACL reset must walk the whole kit tree'
    restore = _lock_ps_function(common, 'Restore-WinMacOSAclSnapshot')
    for required in ('version', 'Assert-WinMacOSAdminOnlyAcl', 'Assert-WinMacOSRestoreParentChain', 'Resolve-WinMacOSRestorePath', 'AgentControl', '-Descending'):
        assert required in restore, f'ACL restore missing {required}'
    resolve = _lock_ps_function(common, 'Resolve-WinMacOSRestorePath')
    assert '..' in resolve and 'outside' in resolve
    integrity = _lock_ps_function(common, 'Assert-WinMacOSAgentSourceIntegrity')
    assert 'agent-integrity.sha256' in integrity and 'checksums.sha256' not in integrity and 'Get-FileHash' in integrity
    installer = _round4_clean(_LOCK_INSTALLER)
    assert 'Assert-WinMacOSAgentSourceIntegrity' in installer
    assert installer.index('Assert-WinMacOSKitAcl -LogName $logName') < installer.index("Assert-WinMacOSPythonVersion -Executable $venvPython -Description 'Created virtual environment'"), 'ACL recheck must precede the first venv Python execution'
    agent_uninstall = _round4_clean(SCRIPTS_DIR / 'Uninstall-AgentControl.ps1')
    assert '-Scope AgentControl' in agent_uninstall
    assert 'Test-AgentUninstallElevated' in agent_uninstall and 'left in place because uninstall is elevated' in agent_uninstall
    theme = _round4_clean(SCRIPTS_DIR / 'Uninstall-MacOSTheme.ps1')
    assert 'Restore-WinMacOSAclSnapshot -LogName $logName' in theme
    assert "childName in @('audit', 'hotcorners')" in theme
    extras = _round4_clean(SCRIPTS_DIR / 'lib' / 'Extras.psm1')
    sync = _lock_ps_function(extras, 'Sync-XHotUserConfig')
    assert 'elevated' in sync and 'Test-XHotUserPathChain' in sync
    hot = (ROOT / 'iso-overlay' / 'sources' / '$OEM$' / '$1' / 'Win11MacOS' / 'hotcorners' / 'hotcorners.py').read_text(encoding='utf-8')
    assert 'current.parent == current' in hot

def lockcheck_round7_agent_integrity_bytecode_and_denial():
    common = _round4_clean(SCRIPTS_DIR / 'lib' / 'Common.psm1')
    integrity = _lock_ps_function(common, 'Assert-WinMacOSAgentSourceIntegrity')
    assert 'agent-integrity.sha256' in integrity and 'checksums.sha256' not in integrity
    for required in ('backslash', "'..'", 'duplicate', 'outside the allowed set', 'not listed'):
        assert required in integrity, f'integrity check missing {required}'
    clean = _lock_ps_function(common, 'Remove-WinMacOSAgentBytecodeCache')
    assert 'Remove-WinMacOSSafeItem' in clean and '__pycache__' in clean and 'reparse point' in clean
    installer = _round4_clean(_LOCK_INSTALLER)
    assert installer.index('Protect-WinMacOSKitAcl -LogName $logName') < installer.index('Remove-WinMacOSAgentBytecodeCache -LogName $logName') < installer.index('Assert-WinMacOSAgentSourceIntegrity -LogName $logName')
    assert '-B -m agent_control' in installer and '-B -m hud.hud_app' in installer
    assert "PYTHONDONTWRITEBYTECODE = '1'" in installer
    extras = _round4_clean(SCRIPTS_DIR / 'lib' / 'Extras.psm1')
    assert '-B "' in extras
    toggle = (SCRIPTS_DIR / 'Toggle-HotCorners.ps1').read_text(encoding='utf-8')
    assert 'needs administrator rights' in toggle
    assert 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\\Win11MacOS\\scripts\\Toggle-HotCorners.ps1"' in toggle


def check_agent_control_locks(errors):
    lock_names = ("requirements.lock", "build-requirements.lock", "pip.lock")
    present = [name for name in lock_names if (_LOCK_AGENT / name).exists() or (_LOCK_AGENT / name).is_symlink()]
    missing = [name for name in lock_names if name not in present]
    installer_present = _LOCK_INSTALLER.exists() or _LOCK_INSTALLER.is_symlink()

    def skipped(check, reason):
        print(f"[check-security-policy] skipped: {check}: {reason}")

    def run(check):
        label = check.__name__.removeprefix("lockcheck_")
        try:
            check()
        except (AssertionError, OSError, KeyError, ValueError) as exc:
            errors.append(f"Agent Control dependency lock ({label}): {exc}")

    if installer_present:
        run(lockcheck_installer_recreates_fresh_venv)
        run(lockcheck_pip_installs_disable_cache)
        run(lockcheck_pip_is_isolated)
        run(lockcheck_python_version_is_verified)
        run(lockcheck_tasks_disabled_until_success)
        run(lockcheck_processes_match_executable_paths)
        run(lockcheck_winget_python_is_pinned)
        run(lockcheck_failed_install_blocks_enabling)
        run(lockcheck_kit_acl_hardening)
        run(lockcheck_hklm_python_and_authenticode)
        run(lockcheck_round6_backup_restore_and_user_data)
        run(lockcheck_round7_agent_integrity_bytecode_and_denial)
    else:
        skipped("fresh virtual environment", "scripts/Install-AgentControl.ps1 is absent from the scanned tree")

    if not present:
        skipped("dependency locks", "agent-control lock files are absent from the scanned tree")
        return
    if missing:
        errors.append("Agent Control dependency lock: incomplete lock set; missing " + ", ".join(missing))
        return

    run(lockcheck_lock_files_are_fully_pinned_and_targeted)
    if installer_present:
        run(lockcheck_installer_uses_hashed_locks_and_fails_closed)
        run(lockcheck_pip_upgrade_is_pinned_or_absent)
    else:
        skipped("installer dependency locks", "scripts/Install-AgentControl.ps1 is absent from the scanned tree")

    licenses = [name for name in ("LICENSE-THIRD-PARTY.md", "NOTICE") if not (ROOT / name).exists()]
    if len(licenses) == 2:
        skipped("dependency license credits", "LICENSE-THIRD-PARTY.md and NOTICE are absent from the scanned tree")
    elif licenses:
        errors.append("Agent Control dependency lock: missing license file " + ", ".join(licenses))
    else:
        run(lockcheck_every_locked_package_has_license_credit)


def main() -> int:
    errors: list[str] = []
    scanned = iter_kit_files()

    # 1. Scan every XML, PS1, PSM1, CMD, SH, PY file for forbidden patterns & winget invocations
    winget_install_lines: list[tuple[Path, int, str]] = []
    for f in scanned:
        text = f.read_text(encoding="utf-8", errors="replace")
        rel = f.relative_to(ROOT)
        for label, pat in FORBIDDEN_PATTERNS:
            for m in pat.finditer(text):
                line_no = text.count("\n", 0, m.start()) + 1
                errors.append(f"{rel}:{line_no}: forbidden pattern [{label}]: {m.group(0)!r}")

        for lineno, line in enumerate(text.splitlines(), 1):
            stripped = line.strip()
            if stripped.startswith("#"):
                continue
            if re.search(r"(?i)^(?:&\s+)?winget(?:\.exe)?\s+install\b", stripped):
                winget_install_lines.append((f, lineno, stripped))
                for flag in REQUIRED_WINGET_FLAGS:
                    if flag not in stripped:
                        errors.append(f"{rel}:{lineno}: winget install missing required flag '{flag}': {stripped}")

    if not winget_install_lines:
        errors.append("No 'winget install' invocation found in kit scripts")

    # 2. Verify all 20 required pinned winget IDs are present in FirstLogon-Setup.ps1
    first_logon = SCRIPTS_DIR / "FirstLogon-Setup.ps1"
    if not first_logon.is_file():
        errors.append("Missing FirstLogon-Setup.ps1")
    else:
        fl_text = first_logon.read_text(encoding="utf-8")
        package_text = fl_text
        source_name = "FirstLogon-Setup.ps1"
        if re.search(r"\bGet-WinMacOSPinnedPackages\s+-Group\s+Runtime\b", fl_text) and \
                re.search(r"\bGet-WinMacOSPinnedPackages\s+-Group\s+Desktop\b", fl_text):
            common_path = SCRIPTS_DIR / "lib" / "Common.psm1"
            common_text = common_path.read_text(encoding="utf-8-sig") if common_path.is_file() else ""
            shared = re.search(
                r"\$script:PinnedWingetPackages\s*=\s*\[PSCustomObject\]@\{\s*"
                r"Runtime\s*=\s*@\((.*?)\)\s*Desktop\s*=\s*@\((.*?)\)\s*\}",
                common_text, re.S,
            )
            package_text = ""
            if shared:
                # Only quoted package entries count, not comments.
                for group in shared.groups():
                    for line in group.splitlines():
                        m = re.fullmatch(r"\s*'([^']+)'\s*,?\s*(?:#.*)?", line)
                        if m:
                            package_text += m.group(1) + "\n"
            source_name = "FirstLogon-Setup.ps1 / Common.psm1 shared package list"
        available = set(re.findall(r"[A-Za-z0-9_.-]+", package_text))
        for pkg_id in REQUIRED_WINGET_IDS:
            if pkg_id not in available:
                errors.append(f"{source_name} missing required pinned winget ID: {pkg_id}")

    # 3. Isolated Browser Profile check
    start_browser = SCRIPTS_DIR / "Start-BrowserDebug.ps1"
    reset_browser = SCRIPTS_DIR / "Reset-AgentBrowserProfile.ps1"
    if not start_browser.is_file():
        errors.append("Missing Start-BrowserDebug.ps1")
    else:
        sb_text = start_browser.read_text(encoding="utf-8")
        if "--remote-debugging-address=127.0.0.1" not in sb_text:
            errors.append("Start-BrowserDebug.ps1 must bind strictly to --remote-debugging-address=127.0.0.1")
        if "0.0.0.0" in sb_text:
            errors.append("Start-BrowserDebug.ps1 must NEVER reference 0.0.0.0")
        if "WinMacOS-Agent" not in sb_text or "browser-profile" not in sb_text:
            errors.append("Start-BrowserDebug.ps1 must use isolated %LOCALAPPDATA%\\WinMacOS-Agent\\browser-profile")
        if re.search(r"(?i)Google\\Chrome\\User Data|Microsoft\\Edge\\User Data", sb_text):
            errors.append("Start-BrowserDebug.ps1 must NEVER target default Chrome/Edge User Data profile")
    if not reset_browser.is_file():
        errors.append("Missing Reset-AgentBrowserProfile.ps1")

    # 4. Backup / restore coverage check in Apply-MacOSTheme.ps1 and Uninstall-MacOSTheme.ps1
    apply_ps = SCRIPTS_DIR / "Apply-MacOSTheme.ps1"
    uninstall_ps = SCRIPTS_DIR / "Uninstall-MacOSTheme.ps1"
    if not apply_ps.is_file() or not uninstall_ps.is_file():
        errors.append("Missing Apply-MacOSTheme.ps1 or Uninstall-MacOSTheme.ps1")
    else:
        apply_text = apply_ps.read_text(encoding="utf-8")
        uninst_text = uninstall_ps.read_text(encoding="utf-8")
        coverage_items = [
            ("PrintScreenKeyForSnippingEnabled", r"PrintScreenKeyForSnippingEnabled"),
            (r"AppEvents\Schemes", r"AppEvents\\Schemes"),
            ("Cursors", r"Control Panel\\Cursors"),
            ("Sound scheme", r"sound-schemes\.reg|AppEvents\\Schemes"),
            ("FancyZones", r"(?i)FancyZones"),
            ("Lock Screen", r"LockScreenImage"),
            ("Desktop Icons", r"HideDesktopIcons\\NewStartPanel"),
        ]
        for name, pat in coverage_items:
            if not re.search(pat, apply_text):
                errors.append(f"Apply-MacOSTheme.ps1 missing snapshot/backup coverage for: {name}")
            if not re.search(pat, uninst_text):
                errors.append(f"Uninstall-MacOSTheme.ps1 missing restore coverage for: {name}")


    # 5. H1 Agent Control privilege-boundary & token ACL checks
    install_ac = SCRIPTS_DIR / "Install-AgentControl.ps1"
    if not install_ac.is_file():
        errors.append("Missing Install-AgentControl.ps1")
    else:
        inst_text = install_ac.read_text(encoding="utf-8")
        if re.search(r"(?i)-RunLevel\s+Highest", inst_text):
            errors.append("Install-AgentControl.ps1 must NEVER register scheduled tasks with -RunLevel Highest")
        if not re.search(r"(?i)-RunLevel\s+Limited", inst_text):
            errors.append("Install-AgentControl.ps1 must register scheduled tasks with -RunLevel Limited")
        if "Set-RestrictedAcl" not in inst_text or "-IncludeAdministrators" not in inst_text:
            errors.append("Install-AgentControl.ps1 must lock token/secrets ACL with Set-RestrictedAcl -IncludeAdministrators")
        if "/setintegritylevel High" not in inst_text:
            errors.append("Install-AgentControl.ps1 must set High mandatory integrity level on the token file")

    ac_default_cfg = SCRIPTS_DIR.parent / "agent-control" / "config.default.json"
    if not ac_default_cfg.is_file():
        errors.append("Missing agent-control/config.default.json")
    else:
        import json as _json
        cfg_data = _json.loads(ac_default_cfg.read_text(encoding="utf-8"))
        if cfg_data.get("shell_exec_enabled") is not False:
            errors.append("agent-control/config.default.json must default shell_exec_enabled to false")
        if cfg_data.get("service_control_enabled") is not False:
            errors.append("agent-control/config.default.json must default service_control_enabled to false")

    # 6. H2 Pinned downloads, Authenticode verification, and Trust Report checks
    for p in scanned:
        if p.name == "Common.psm1":
            # Common.psm1 contains the regex guard that rejects /releases/latest
            continue
        text = p.read_text(encoding="utf-8", errors="ignore")
        if re.search(r'''(?i)https?://[^\s"']*?/releases/latest\b''', text):
            errors.append(f"Unpinned releases/latest URL found in {p.relative_to(ROOT)}")

    pins_file = SCRIPTS_DIR / "download-pins.json"
    if not pins_file.is_file():
        errors.append("Missing scripts/download-pins.json")
    else:
        import json as _json
        pins_data = _json.loads(pins_file.read_text(encoding="utf-8"))
        downloads = pins_data.get("downloads", [])
        if not isinstance(downloads, list) or len(downloads) < 4:
            errors.append("scripts/download-pins.json must define pinned downloads (AltAppSwitcher, Files fallback, cursors)")
        seen_ids = set()
        for entry in downloads:
            eid = entry.get("id", "<missing>")
            seen_ids.add(eid)
            url = str(entry.get("url", ""))
            sha = str(entry.get("sha256", ""))
            pol = entry.get("signaturePolicy")
            if not url.startswith("https://") or re.search(r"(?i)/releases/latest\b", url):
                errors.append(f"download-pins.json entry '{eid}' has invalid or unpinned URL: {url}")
            if not re.fullmatch(r"[0-9a-f]{64}", sha):
                errors.append(f"download-pins.json entry '{eid}' missing valid 64-hex sha256")
            if pol not in ("require-valid", "hash-only"):
                errors.append(f"download-pins.json entry '{eid}' has invalid signaturePolicy: {pol!r}")
            if pol == "require-valid" and not entry.get("expectedSigner"):
                errors.append(f"download-pins.json entry '{eid}' requires expectedSigner when signaturePolicy is require-valid")
        for req_id in ("alt-app-switcher", "files-community-fallback", "apple-cursor-dark", "apple-cursor-light"):
            if req_id not in seen_ids:
                errors.append(f"scripts/download-pins.json missing required entry '{req_id}'")

    common_text = (SCRIPTS_DIR / "lib" / "Common.psm1").read_text(encoding="utf-8")
    if "Get-AuthenticodeSignature" not in common_text:
        errors.append("Common.psm1 must implement Get-AuthenticodeSignature verification")
    if "Write-WinMacOSTrustReport" not in common_text:
        errors.append("Common.psm1 must implement Write-WinMacOSTrustReport")

    first_logon_text = (SCRIPTS_DIR / "FirstLogon-Setup.ps1").read_text(encoding="utf-8")
    for req_call in ("Get-WinMacOSDownloadPins", "Test-WinMacOSAuthenticodeSignature", "Protect-WinMacOSToolsDirectory", "Write-WinMacOSTrustReport"):
        if req_call not in first_logon_text:
            errors.append(f"FirstLogon-Setup.ps1 missing required H2 call: {req_call}")

    if uninstall_ps.is_file():
        if "Win11MacOS Trust Report.txt" not in uninstall_ps.read_text(encoding="utf-8"):
            errors.append("Uninstall-MacOSTheme.ps1 must remove Desktop 'Win11MacOS Trust Report.txt'")


    # 7. H2 Locked-down staging directory (%ProgramData%\Win11MacOS\staging) checks
    if "Win11MacOS\\staging" not in common_text or "$env:ProgramData" not in common_text:
        errors.append("Common.psm1 must stage third-party downloads in %ProgramData%\\Win11MacOS\\staging")
    if "Initialize-WinMacOSStagingDirectory" not in common_text or "Clear-WinMacOSStagingDirectory" not in common_text:
        errors.append("Common.psm1 must implement Initialize-WinMacOSStagingDirectory and Clear-WinMacOSStagingDirectory")
    if "SetAccessRuleProtection($true, $false)" not in common_text:
        errors.append("Initialize-WinMacOSStagingDirectory must disable inheritance on parent and staging directories")
    staging_security = re.search(r"(?ms)^function New-WinMacOSStagingSecurity \{.*?^\}", common_text)
    staging_text = staging_security.group(0) if staging_security else ""
    for required in (
        "$security.SetOwner($admins)",
        "[System.Security.AccessControl.FileSystemRights]::FullControl",
        "$users, [System.Security.AccessControl.FileSystemRights]::ReadAndExecute",
        "'S-1-5-32-544'", "'S-1-5-18'", "'S-1-5-32-545'",
    ):
        if required not in staging_text:
            errors.append(f"Staging security descriptor missing required setting: {required}")
    if re.search(r"\$users,\s*\[System.Security.AccessControl.FileSystemRights\]::(?!ReadAndExecute\b)\w+", staging_text):
        errors.append("Staging directories must grant Users read and execute only")
    if re.search(r"\*S-1-5-32-545:[^'\"]*\([FMWD]", common_text):
        errors.append("Staging directory must NEVER grant write/modify/full/delete permissions to Users")
    if not re.search(r"Staging\s+:", common_text) or not re.search(r"Hash Check\s+:", common_text):
        errors.append("Write-WinMacOSTrustReport must record Staging path and Hash Check result")

    for req_stage_call in ("Initialize-WinMacOSStagingDirectory", "Clear-WinMacOSStagingDirectory"):
        if req_stage_call not in first_logon_text:
            errors.append(f"FirstLogon-Setup.ps1 missing required staging call: {req_stage_call}")
    if not re.search(r"(?is)finally\s*\{[^}]*Clear-WinMacOSStagingDirectory", first_logon_text):
        errors.append("FirstLogon-Setup.ps1 must wipe staging directory inside a finally block")

    # Ensure no script downloads to or executes downloads from $env:TEMP, $env:TMP, $env:LOCALAPPDATA, or Downloads
    for ps_file in sorted(SCRIPTS_DIR.rglob("*.ps1")):
        ps_txt = ps_file.read_text(encoding="utf-8", errors="ignore")
        if re.search(r"(?i)(Invoke-SafeHttpsDownload|Invoke-WebRequest|Invoke-RestMethod)[^\n]*(\$env:TEMP|\$env:TMP|\$env:LOCALAPPDATA|Downloads)", ps_txt):
            errors.append(f"{ps_file.relative_to(ROOT)} downloads into a user-writable folder")
        if ps_file.name == "FirstLogon-Setup.ps1" and re.search(r"(?i)\$env:TEMP|\$env:TMP", ps_txt):
            errors.append("FirstLogon-Setup.ps1 must not reference $env:TEMP/$env:TMP for downloads or installs")

    if uninstall_ps.is_file():
        uninst_all = uninstall_ps.read_text(encoding="utf-8")
        if "Clear-WinMacOSStagingDirectory -RemoveDirectory" not in uninst_all:
            errors.append("Uninstall-MacOSTheme.ps1 must remove %ProgramData%\\Win11MacOS\\staging via Clear-WinMacOSStagingDirectory -RemoveDirectory")

    # 8. Agent uninstall and browser reset: rooted, non-following deletes
    agent_delete_rules = {
        "Uninstall-AgentControl.ps1": [
            ("$secretsDir", "$agentRoot"),
            ("$venvDir", "$agentRoot"),
            ("$profileDir", "$profileRoot"),
            ("$shortcutPath", "$shortcutDeleteRoot"),
            ("$openSshMarker", "$kitRoot"),
            ("$child", "$agentUserParent"),
            ("$agentUserRoot", "$agentUserParent"),
        ],
        "Reset-AgentBrowserProfile.ps1": [
            ("$profileDir", "$profileRoot"),
        ],
    }
    for agent_name, expected_calls in agent_delete_rules.items():
        agent_file = SCRIPTS_DIR / agent_name
        if not agent_file.is_file():
            errors.append(f"Missing {agent_name}")
            continue
        agent_code = "\n".join(
            line for line in agent_file.read_text(encoding="utf-8").splitlines()
            if not line.lstrip().startswith("#")
        )
        agent_code = agent_code.replace(chr(96) + "\n", " ")
        if re.search(r"(?i)-Recurse\b|::Delete\s*\(|\b(?:rm|rmdir|rd|del|erase|ri)\s+-", agent_code):
            errors.append(f"{agent_name} contains a raw recursive or equivalent delete")
        actual_calls = re.findall(r"Remove-WinMacOSSafeItem\s+-Path\s+(\$\w+)\s+-Root\s+(\$\w+)", agent_code)
        if actual_calls != expected_calls or len(re.findall(r"Remove-WinMacOSSafeItem\b", agent_code)) != len(expected_calls):
            errors.append(f"{agent_name} must delete through Remove-WinMacOSSafeItem with expected roots {expected_calls}")
        required_roots = [
            "$profileRoot = Join-Path $env:LOCALAPPDATA 'WinMacOS-Agent'",
            "$profileDir = Join-Path $profileRoot 'browser-profile'",
        ]
        if agent_name == "Uninstall-AgentControl.ps1":
            required_roots += [
                "$agentRoot = Join-Path $kitRoot 'agent-control'",
                "$secretsDir = Join-Path $agentRoot 'secrets'",
                "$venvDir = Join-Path $agentRoot 'venv'",
                "$programsPath = [Environment]::GetFolderPath('Programs')",
                "[PSCustomObject]@{ Directory = $desktopPath; Root = $desktopPath }",
                "[PSCustomObject]@{ Directory = $startDir; Root = $programsPath }",
                "$shortcutDeleteRoot = [string]$shortcutTarget.Root",
            ]
            shortcut_code = agent_code[agent_code.find("\n$desktopPath = "):agent_code.find("\nif ($DisableOpenSSH) {")]
            shortcut_branch = shortcut_code.find("if (Test-AgentUninstallElevated) {")
            shortcut_else = shortcut_code.find("} else {", shortcut_branch)
            if (shortcut_branch < 0 or shortcut_else < 0 or
                    "Remove-" in shortcut_code[shortcut_branch:shortcut_else] or
                    "Remove the following files yourself" not in shortcut_code[shortcut_branch:shortcut_else] or
                    "Remove-WinMacOSSafeItem -Path $shortcutPath -Root $shortcutDeleteRoot -FileOnly" not in shortcut_code[shortcut_else:]):
                errors.append("Uninstall-AgentControl.ps1 must leave shortcuts for the user when elevated and use safe deletion otherwise")
            if re.search(r"\bRemove-Item\b", shortcut_code):
                errors.append("Uninstall-AgentControl.ps1 shortcut cleanup must not use plain Remove-Item")

        for required_root in required_roots:
            if required_root not in agent_code:
                errors.append(f"{agent_name} missing expected delete path definition: {required_root}")

    # 9. Common.psm1 integrity: unique functions, exported helpers, intact hash checks
    from collections import Counter
    common_functions = re.findall(r"(?im)^\s*(?:function|filter)\s+([\w:-]+)", common_text)
    for func_name, count in Counter(f.lower() for f in common_functions).items():
        if count > 1:
            errors.append(f"Common.psm1 defines {func_name} {count} times")
    export_match = re.search(r"Export-ModuleMember\s+-Function\s+@\((.*?)\)", common_text, re.S)
    exported = re.findall(r"'([^']+)'", export_match.group(1)) if export_match else []
    required_exports = (
        "Initialize-WinMacOSDirectories", "Write-WinMacOSLog", "Get-KitConfig", "Update-SessionPath",
        "Set-RestrictedAcl", "Protect-WinMacOSBackupDirectory", "Write-WinMacOSAtomicText",
        "Test-FileSha256", "Invoke-SafeHttpsDownload", "Test-WingetPackageInstalled",
        "Get-WinMacOSPinnedPackages", "Assert-WinMacOSNoReparsePoint", "Remove-WinMacOSSafeItem",
        "Assert-WinMacOSSafeDeletePath", "Protect-WinMacOSScriptsDirectory", "Install-PinnedWingetPackage",
        "Get-WinMacOSStagingDirectory", "Initialize-WinMacOSStagingDirectory", "Clear-WinMacOSStagingDirectory",
        "Get-WinMacOSDownloadPins", "Test-WinMacOSAuthenticodeSignature", "Protect-WinMacOSToolsDirectory",
        "Get-WingetPackageTrustInfo", "Write-WinMacOSTrustReport",
    )
    for exported_name in required_exports:
        if exported.count(exported_name) != 1:
            errors.append(f"Common.psm1 must export {exported_name} exactly once")
    hash_lines = [line for line in common_text.splitlines() if "[0-9a-f]" in line]
    if len(hash_lines) < 2 or any("'[0-9a-f" in line or "'^[0-9a-f]{64}$'" not in line for line in hash_lines):
        errors.append("Common.psm1 SHA-256 format checks are missing or malformed")

    # 10. Re-review conditions for staging, publisher matching, and Trust Report
    def common_function(name):
        match = re.search(r"(?ms)^function " + re.escape(name) + r" \{.*?^\}", common_text)
        if not match:
            errors.append(f"Common.psm1 missing function {name}")
            return ""
        return match.group(0)

    init_staging = common_function("Initialize-WinMacOSStagingDirectory")
    trust_staging = common_function("Assert-WinMacOSTrustedStagingDirectory")
    if "Assert-WinMacOSTrustedStagingDirectory -Path $d" not in init_staging or "/grant" in init_staging:
        errors.append("Initialize-WinMacOSStagingDirectory must verify existing folders and refuse untrusted ones")
    for required in ("$owner -ne 'S-1-5-32-544'", "AreAccessRulesProtected", "Get-WinMacOSStagingEntryState"):
        if required not in trust_staging:
            errors.append(f"Staging trust check missing: {required}")

    signature_fn = common_function("Test-WinMacOSAuthenticodeSignature")
    if "-notlike" in signature_fn or "-like" in signature_fn:
        errors.append("Authenticode publisher check must not use wildcard or substring matching")
    if "[string]::Equals($signer, $ExpectedSigner, [StringComparison]::Ordinal)" not in signature_fn:
        errors.append("Authenticode publisher check must compare the full subject exactly")
    if "expectedThumbprint" not in signature_fn or "expectedThumbprint" not in common_function("Get-WinMacOSDownloadPins"):
        errors.append("Download pins and Authenticode checks must support optional expectedThumbprint")

    report_fn = common_function("Write-WinMacOSTrustReport")
    winget_fn = common_function("Get-WingetPackageTrustInfo")
    if "not performed (winget-managed)" not in report_fn or "not performed (winget-managed)" not in winget_fn:
        errors.append("Trust Report must state that winget hash checks were not performed by the kit")
    if "Verified by winget manifest SHA-256" in common_text or "else { 'Verified' }" in report_fn:
        errors.append("Trust Report must not claim hash verification that did not happen")
    if "Write-WinMacOSCheckedTrustFile -Path $logReport" not in report_fn or "return $logReport" not in report_fn:
        errors.append("Trust Report must use the kit logs folder as its primary copy")
    if report_fn.count("Assert-WinMacOSTrustReportPath") < 1 or "Write-WinMacOSCheckedTrustFile -Path $desktopReport" not in report_fn:
        errors.append("Desktop Trust Report copy must refuse reparse points")

    # 11. Phase 2 caller checks
    import json

    def phase2_text(name):
        return (SCRIPTS_DIR / name).read_text(encoding="utf-8")

    def phase2_require(condition, message):
        if not condition:
            errors.append(message)

    for token_script in ("Install-AgentControl.ps1", "Toggle-AgentControl.ps1"):
        token_text = phase2_text(token_script)
        marker = "& icacls.exe $tokenFile /setintegritylevel High"
        phase2_require(marker in token_text, f"{token_script} must set High integrity on the token")
        after = token_text.split(marker, 1)[-1]
        following = after.lstrip().splitlines()
        phase2_require(
            len(following) > 2 and "if ($LASTEXITCODE -ne 0)" in following[1] and "throw " in following[2],
            f"{token_script} must fail if setting the token integrity label fails",
        )
        for required in (
            "$tokenLabelSddl = Get-WinMacOSTokenLabelSddl -Path $tokenFile",
            "if (-not (Test-WinMacOSHighIntegritySddl -Sddl $tokenLabelSddl)) {",
            "Remove-WinMacOSSafeItem -Path $tokenFile -Root $agentRoot -FileOnly",
            "Disable-ScheduledTask",
        ):
            phase2_require(required in after, f"{token_script} token verification missing: {required}")
        phase2_require(
            not re.search(r"try\s*\{\s*&\s*icacls\.exe\s+\$tokenFile\s+/setintegritylevel\s+High.*?catch\s*\{\s*\}", token_text),
            f"{token_script} must not ignore token integrity failures",
        )

        phase2_require(
            "Mandatory Label" not in token_text and not re.search(r"&\s*icacls\.exe\s+\$tokenFile\s+2>&1", token_text),
            f"{token_script} must verify token integrity from SDDL, not localized icacls text",
        )
        expected_reads = 2 if token_script == "Toggle-AgentControl.ps1" else 1
        phase2_require(
            token_text.count("Get-WinMacOSTokenLabelSddl -Path $tokenFile") == expected_reads
            and all(x in token_text for x in (
                "function Get-WinMacOSTokenLabelSddl {",
                "function Test-WinMacOSHighIntegritySddl {",
                'DllImport("advapi32.dll"',
                "GetNamedSecurityInfoW",
                "ConvertSecurityDescriptorToStringSecurityDescriptorW",
                "labelSecurityInformation = 0x10",
                "'S-1-16-12288'",
                "'NW' { $mask = $mask -bor 1 }",
                "if (($mask -band 1) -eq 0) { return $false }",
            )),
            f"{token_script} must read every token integrity label through the Win32 label API",
        )
        phase2_require(
            not re.search(r"GetSecurityDescriptorSddlForm\s*\(\s*['\"]Label['\"]", token_text, re.IGNORECASE),
            f"{token_script} must not use GetSecurityDescriptorSddlForm('Label')",
        )

    phase2_pins = {p["id"]: p for p in json.loads(phase2_text("download-pins.json"))["downloads"]}
    files_pin = phase2_pins.get("files-community-fallback", {})
    phase2_require(
        files_pin.get("expectedSigner") == "CN=Yair Aichenbaum, O=Yair Aichenbaum, L=Baltimore, S=Maryland, C=US"
        and files_pin.get("signaturePolicy") == "require-valid",
        "Files must require the exact publisher subject",
    )
    phase2_require(
        files_pin.get("expectedThumbprint") == "8CE51C0995500AE31A86F9D62454D6F8129A57D6",
        "Files must pin its signing certificate thumbprint",
    )
    first_logon = phase2_text("FirstLogon-Setup.ps1")
    phase2_require(
        any("Test-WinMacOSAuthenticodeSignature -Path $dlPath" in line and "-Pin $filesPin" in line
            for line in first_logon.splitlines()),
        "FirstLogon-Setup.ps1 must pass the Files pin to signature verification",
    )

    cursor_start = first_logon.find("foreach ($cid in @('apple-cursor-dark', 'apple-cursor-light'))")
    cursor_end = first_logon.find("$reportPath = Write-WinMacOSTrustReport", cursor_start)
    cursor_block = first_logon[cursor_start:cursor_end] if cursor_start >= 0 and cursor_end > cursor_start else ""
    phase2_require(bool(cursor_block), "FirstLogon-Setup.ps1 missing cursor Trust Report entries")
    phase2_require("PASS (SHA-256 pinned)" not in cursor_block, "Cursor Trust Report entries must not hardcode a passing hash check")
    for required in ("$recordedCursor.HashCheck", "$recordedCursor.Result", "Test-FileSha256", "FilePath"):
        phase2_require(required in cursor_block, f"Cursor Trust Report entries missing: {required}")
    apply_text = phase2_text("Apply-MacOSTheme.ps1")
    phase2_require(
        "Set-WinMacOSCursorVerification -Url" in apply_text
        and "-HashCheck $cursorHashCheck" in apply_text
        and "Get-WinMacOSCursorVerification" in first_logon
        and "cursor-verification.json" not in apply_text
        and "cursor-verification.json" not in first_logon,
        "Cursor Trust Report entries must use in-memory verification results, not a logs file",
    )
    for cursor_function in ("Set-WinMacOSCursorVerification", "Get-WinMacOSCursorVerification"):
        phase2_require(
            f"'{cursor_function}'" in common_text and bool(common_function(cursor_function)),
            f"Common.psm1 must define and export {cursor_function}",
        )

    for required in (
        r"$expectedReportPath = Join-Path $kitRoot 'logs\trust-report.txt'",
        "[string]::Equals([string]$reportPath, $expectedReportPath",
    ):
        phase2_require(required in first_logon, f"FirstLogon-Setup.ps1 must verify the logs-path Trust Report: {required}")
    theme_uninstall = phase2_text("Uninstall-MacOSTheme.ps1")
    phase2_require(
        "'trust-report.txt'" in theme_uninstall and "'cursor-verification.json'" in theme_uninstall
        and "'Win11MacOS Trust Report.txt'" in theme_uninstall,
        "Uninstall-MacOSTheme.ps1 must remove the primary Trust Report and its Desktop copy",
    )
    readme_text = (ROOT / "README.md").read_text(encoding="utf-8")
    phase2_require(
        r"C:\Win11MacOS\logs\trust-report.txt" in readme_text
        and "to your Desktop\nrecording each app" not in readme_text,
        "README.md must describe the logs-path Trust Report",
    )

    agent_uninstall = phase2_text("Uninstall-AgentControl.ps1")
    purge_start = agent_uninstall.find("\nif ($PurgeBrowserProfile) {")
    purge_end = agent_uninstall.find("\n$desktopPath = ", purge_start)
    purge = agent_uninstall[purge_start:purge_end] if purge_start >= 0 and purge_end > purge_start else ""
    elevated_start = purge.find("if ($purgeElevated) {")
    standard_start = purge.find("} else {", elevated_start)
    elevated_branch = purge[elevated_start:standard_start] if elevated_start >= 0 and standard_start > elevated_start else ""
    standard_branch = purge[standard_start:] if standard_start >= 0 else ""
    phase2_require(bool(elevated_branch), "-PurgeBrowserProfile must have an elevated branch")
    phase2_require(
        all(x not in elevated_branch for x in ("Remove-WinMacOSSafeItem", "Remove-Item", "Delete(")),
        "-PurgeBrowserProfile must not delete the browser profile while elevated",
    )
    phase2_require(
        "left in place" in elevated_branch and "Reset-AgentBrowserProfile.ps1" in elevated_branch
        and "Write-WinMacOSLog" in elevated_branch and "Write-Host" in elevated_branch,
        "Elevated -PurgeBrowserProfile must log and print the non-elevated cleanup command",
    )
    phase2_require(
        "Remove-WinMacOSSafeItem -Path $profileDir -Root $profileRoot" in standard_branch,
        "Non-elevated -PurgeBrowserProfile must use the rooted safe delete",
    )
    detector = agent_uninstall.split("function Test-AgentUninstallElevated {", 1)
    detector_text = detector[1].split("\n}", 1)[0] if len(detector) == 2 else ""
    phase2_require(
        "WindowsBuiltInRole]::Administrator" in detector_text and "'S-1-5-18'" in detector_text
        and detector_text.count("$purgeElevated = $true") == 2
        and "$purgeElevated = Test-AgentUninstallElevated" in purge,
        "-PurgeBrowserProfile must detect elevation and fail closed when it is unknown",
    )

    reset_text = phase2_text("Reset-AgentBrowserProfile.ps1")
    reset_guard_start = reset_text.find("function Test-AgentBrowserResetElevated {")
    reset_branch = reset_text.find("if (Test-AgentBrowserResetElevated) {")
    reset_import = reset_text.find("Import-Module")
    reset_detector = reset_text[reset_guard_start:reset_branch] if 0 <= reset_guard_start < reset_branch else ""
    reset_refusal = reset_text[reset_branch:reset_import] if 0 <= reset_branch < reset_import else ""
    phase2_require(
        all(x in reset_detector for x in (
            "[System.Security.Principal.WindowsIdentity]::GetCurrent()",
            "WindowsBuiltInRole]::Administrator", "'S-1-5-18'", "catch {",
        )) and reset_detector.count("$resetElevated = $true") == 2,
        "Reset-AgentBrowserProfile.ps1 must use the same fail-closed elevation detection as -PurgeBrowserProfile",
    )
    phase2_require(
        "Write-Host" in reset_refusal and "normal (non-admin) PowerShell window" in reset_refusal
        and "exit 1" in reset_refusal
        and all(reset_branch < reset_text.find(x) for x in (
            "Import-Module", "Write-WinMacOSLog", "Stop-WinMacOSVerifiedProcess",
            "Remove-WinMacOSSafeItem", "New-Item",
        )),
        "Reset-AgentBrowserProfile.ps1 must refuse elevated execution before making any change",
    )

    # Agent Control hash-locked Python dependencies
    check_agent_control_locks(errors)

    if errors:
        for e in errors:
            print(f"FAIL: {e}", file=sys.stderr)
        return 1

    print(
        f"[check-security-policy] PASS: scanned {len(scanned)} files; "
        f"verified integrity invariant, {len(REQUIRED_WINGET_IDS)} pinned winget IDs, "
        f"isolated browser profile, and full backup/restore coverage"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
