"""Guard kit PowerShell against Windows PowerShell 5.1-incompatible syntax."""

from __future__ import annotations

import os
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
PWSH = shutil.which("pwsh") or ("/tmp/pwsh/pwsh" if os.access("/tmp/pwsh/pwsh", os.X_OK) else None)

SCAN = r"""
$ErrorActionPreference = 'Stop'
$root = $env:QA_ROOT
$files = @(Get-ChildItem -Path (Join-Path $root 'iso-overlay'), (Join-Path $root 'scripts') -Include *.ps1,*.psm1 -Recurse -File)
$bad = @('if','foreach','switch','while','for','do','try','trap','function','filter','workflow','param','begin','process','end','clean','dynamicparam','else','elseif','catch','finally','until')
$hits = New-Object System.Collections.Generic.List[string]
foreach ($f in $files) {
  $tokens = $null; $errs = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errs)
  if ($errs.Count -gt 0) { $hits.Add("parse $($f.FullName): $($errs -join '; ')") }
  $cmds = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
  foreach ($c in $cmds) {
    $name = $c.GetCommandName()
    if ($name -and $bad -contains $name.ToLowerInvariant()) {
      $hits.Add("statement-as-command $($f.FullName.Substring($root.Length+1)):$($c.Extent.StartLineNumber): $name")
    }
  }
  foreach ($t in $tokens) {
    if ($t.Kind -in @('QuestionMark','QuestionQuestion','QuestionDot','AndAnd','OrOr')) {
      $hits.Add("ps7-token $($f.FullName.Substring($root.Length+1)):$($t.Extent.StartLineNumber): $($t.Kind)")
    }
    if ($t.Text -eq '-Parallel') {
      $hits.Add("parallel $($f.FullName.Substring($root.Length+1)):$($t.Extent.StartLineNumber)")
    }
  }
}
$settings = @{
  IncludeRules = @('PSUseCompatibleSyntax')
  Rules = @{ PSUseCompatibleSyntax = @{ Enable = $true; TargetVersions = @('5.1') } }
}
foreach ($f in $files) {
  foreach ($x in @(Invoke-ScriptAnalyzer -Path $f.FullName -Settings $settings)) {
    $hits.Add("PSUseCompatibleSyntax $($f.FullName.Substring($root.Length+1)):$($x.Line): $($x.Message)")
  }
}
$profDir = Join-Path (Split-Path (Get-Module PSScriptAnalyzer).Path) 'compatibility_profiles'
$prof = Get-ChildItem -Path $profDir -Filter '*5.1*framework.json' -File | Select-Object -First 1
if ($prof) {
  $cmdSettings = @{
    IncludeRules = @('PSUseCompatibleCommands','PSUseCompatibleTypes')
    Rules = @{
      PSUseCompatibleCommands = @{ Enable = $true; TargetProfiles = @($prof.FullName) }
      PSUseCompatibleTypes = @{ Enable = $true; TargetProfiles = @($prof.FullName) }
    }
  }
  $cmdHits = 0
  foreach ($f in $files) {
    $cmdHits += @(Invoke-ScriptAnalyzer -Path $f.FullName -Settings $cmdSettings).Count
  }
  Write-Output "compat-commands-profile=$($prof.Name) findings=$cmdHits"
}
Write-Output "files=$($files.Count)"
if ($hits.Count -gt 0) {
  $hits | ForEach-Object { Write-Output $_ }
  exit 1
}
Write-Output 'ps51-compat=PASS'
"""


@pytest.mark.skipif(PWSH is None, reason="pwsh is required")
def test_kit_scripts_are_windows_powershell_51_compatible(tmp_path):
    script = tmp_path / "scan.ps1"
    script.write_text(SCAN, encoding="utf-8")
    env = dict(os.environ, QA_ROOT=str(ROOT))
    p = subprocess.run([PWSH, "-NoLogo", "-NoProfile", "-NonInteractive", "-File", str(script)],
                       capture_output=True, text=True, env=env, timeout=180)
    assert p.returncode == 0, p.stdout + "\n" + p.stderr
    assert "ps51-compat=PASS" in p.stdout
