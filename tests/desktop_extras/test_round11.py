"""Round 11: missing pins, Files staging criticality, BOM-safe agent config."""

from __future__ import annotations

import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
KIT = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS"
SCRIPTS = KIT / "scripts"
AGENT = KIT / "agent-control"


def test_missing_required_pins_throw_typed_policy():
    text = (SCRIPTS / "FirstLogon-Setup.ps1").read_text(encoding="utf-8")
    assert "Missing $requiredPin entry in download-pins.json" in text
    assert "New-WinMacOSVerificationException -Kind policy -Message $pinMessage" in text
    for pin in ("winget-app-installer", "winget-app-installer-deps", "files-community-fallback", "alt-app-switcher"):
        assert pin in text
    assert "throw 'Missing files-community-fallback entry in download-pins.json'" not in text
    assert "throw 'Missing alt-app-switcher entry in download-pins.json'" not in text
    assert "New-WinMacOSVerificationException -Kind policy -Message 'Missing alt-app-switcher entry in download-pins.json'" in text


def test_files_fallback_staging_failure_is_registered_critical():
    text = (SCRIPTS / "FirstLogon-Setup.ps1").read_text(encoding="utf-8")
    start = text.index("$filesPin = $downloadPins['files-community-fallback']")
    block = text[start:start + 2500]
    init = block.index("Initialize-WinMacOSStagingDirectory")
    inner = block.index("try {")
    assert inner < init
    outer = text.index('Desktop package $pkg failed with exception')
    assert "Register-WinMacOSDownloadFailure -Step 'Desktop package'" in text[outer:outer + 500]
    assert "Register-WinMacOSDownloadFailure -Step 'Files pinned fallback cleanup'" in text


def test_early_marker_uses_handle_relative_write():
    text = (SCRIPTS / "FirstLogon-Setup.ps1").read_text(encoding="utf-8")
    assert "Write-WinMacOSHandleRelativeText -Directory $kitRoot -CreateChildDirectory 'state'" in text
    common = (SCRIPTS / "lib" / "Common.psm1").read_text(encoding="utf-8")
    assert "NtCreateFile" in common
    assert "FILE_FLAG_OPEN_REPARSE_POINT" in common
    assert "RootDirectory = parent.DangerousGetHandle()" in common
    assert "Write-WinMacOSHandleRelativeText -Directory $script:KitRoot -CreateChildDirectory 'logs'" in common


def test_agent_config_writes_are_utf8_without_bom():
    for name in ("Install-AgentControl.ps1", "Toggle-AgentControl.ps1"):
        text = (SCRIPTS / name).read_text(encoding="utf-8")
        assert "Set-Content -LiteralPath $configFile" not in text
        assert "Write-WinMacOSAtomicText -Path $configFile" in text


def test_config_py_accepts_utf8_bom(tmp_path, monkeypatch):
    sys.path.insert(0, str(AGENT))
    from agent_control.config import load_config

    cfg = tmp_path / "config.json"
    payload = {"host": "127.0.0.1", "port": 8765, "lan_enabled": False}
    cfg.write_bytes(b"\xef\xbb\xbf" + json.dumps(payload).encode("utf-8"))
    loaded = load_config(cfg)
    assert loaded.host == "127.0.0.1"
    assert loaded.port == 8765

    bad = tmp_path / "bad.json"
    bad.write_bytes(b"\xef\xbb\xbf" + b"{not json")
    try:
        load_config(bad)
    except json.JSONDecodeError:
        pass
    else:
        raise AssertionError("invalid JSON with a BOM must still be rejected")


def test_atomic_text_writer_emits_no_bom(tmp_path):
    import os, shutil, subprocess
    pwsh = shutil.which("pwsh") or "/tmp/pwsh/pwsh"
    target = tmp_path / "config.json"
    script = tmp_path / "write.ps1"
    script.write_text(
        "Import-Module '" + str(SCRIPTS / "lib" / "Common.psm1").replace("'", "''") + "' -Force\n"
        "Write-WinMacOSAtomicText -Path '" + str(target) + "' -Content '{\"host\":\"127.0.0.1\"}'\n",
        encoding="utf-8",
    )
    # Module import touches C:\\ on Linux. Call the function body by loading the definition.
    script.write_text(
        "$tokens=$null; $errors=$null\n"
        "$ast=[System.Management.Automation.Language.Parser]::ParseFile('" + str(SCRIPTS / "lib" / "Common.psm1") + "',[ref]$tokens,[ref]$errors)\n"
        "$fn=@($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Write-WinMacOSAtomicText' }, $true))[0]\n"
        ". ([scriptblock]::Create($fn.Extent.Text))\n"
        "Write-WinMacOSAtomicText -Path '" + str(target) + "' -Content '{\"host\":\"127.0.0.1\"}'\n",
        encoding="utf-8",
    )
    p = subprocess.run([pwsh, "-NoLogo", "-NoProfile", "-File", str(script)], capture_output=True, text=True)
    assert p.returncode == 0, p.stdout + p.stderr
    data = target.read_bytes()
    assert not data.startswith(b"\xef\xbb\xbf"), data[:8]
    # Simulate a Windows PowerShell 5.1 Set-Content -Encoding UTF8 BOM and confirm the reader accepts it.
    bom = tmp_path / "bom.json"
    bom.write_bytes(b"\xef\xbb\xbf" + data)
    sys.path.insert(0, str(AGENT))
    from agent_control.config import load_config
    assert load_config(bom).host == "127.0.0.1"
