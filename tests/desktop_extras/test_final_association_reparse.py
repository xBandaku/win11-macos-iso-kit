"""Strict checks for selective reparse-point rejection and ImageGlass registration."""

import json

import pytest

from ps_harness import extra, run_ps


@pytest.mark.parametrize("case,link_type,tag,reject", [
    ("symlink", "SymbolicLink", None, True),
    ("junction", "Junction", None, True),
    ("symlink-tag", "", 0xA000000C, True),
    ("junction-tag", "", 0xA0000003, True),
    ("onedrive", "", 0x9000001A, False),
    ("onedrive-other", "", 0x9000701A, False),
    ("unknown-tag", "", None, True),
    ("empty-tag", "", 0, True),
])
def test_reparse_check_rejects_only_links_and_fails_closed(tmp_path, case, link_type, tag, reject):
    body = r'''
$script:LinkType = __LINK__
$script:Tag = __TAG__
$script:TagReads = 0
$script:Logs = 0
function Get-Item {
 [CmdletBinding()]
 param([string]$LiteralPath,[switch]$Force)
 if ($script:LinkType) { return [PSCustomObject]@{LinkType=$script:LinkType} }
 return [PSCustomObject]@{Name='placeholder'}
}
function Get-WinMacOSReparseTag {
 [CmdletBinding()]
 param([string]$Path)
 $script:TagReads++
 return $script:Tag
}
function Write-WinMacOSLog { [CmdletBinding()]param($Message,$Level,$LogName) $script:Logs++ }
$errorText=''
try { Assert-WinMacOSNotLink -Path (Join-Path $env:QA_TMP 'candidate') -ErrorAction Stop }
catch { $errorText=[string]$_.Exception.Message }
if (__REJECT__) {
 Check ($errorText -like '*Rejected restore destination*') "Expected rejection for __CASE__, got: $errorText"
 Check ($script:Logs -eq 1) 'Rejected restore destination was not logged'
} else {
 Check ($errorText -eq '') "Cloud placeholder __CASE__ was rejected: $errorText"
 Check ($script:Logs -eq 0) 'Allowed cloud placeholder logged a rejection'
 Check ($script:TagReads -eq 1) 'Cloud placeholder reparse tag was not inspected'
}
'''
    ps_tag = "$null" if tag is None else f"[uint32]{tag}L"
    body = (body.replace("__LINK__", "'" + link_type + "'")
            .replace("__TAG__", ps_tag)
            .replace("__REJECT__", "$true" if reject else "$false")
            .replace("__CASE__", case))
    # Load two definitions: PowerShell JSON conversion unwraps a single nested entry.
    run_ps(tmp_path, [("lib/Common.psm1", "Assert-WinMacOSNotLink"),
                      ("lib/Common.psm1", "Get-WinMacOSReparseTag")], body)


def test_reparse_check_rejects_real_symlink_and_parent_symlink(tmp_path):
    target = tmp_path / "target"
    target.mkdir()
    (target / "file.txt").write_text("data")
    (tmp_path / "link").symlink_to(target, target_is_directory=True)
    body = r'''
function Write-WinMacOSLog { [CmdletBinding()]param($Message,$Level,$LogName) }
$normal = Join-Path $env:QA_TMP 'target/file.txt'
Assert-WinMacOSNoReparsePoint -Path $normal
foreach ($p in @((Join-Path $env:QA_TMP 'link'), (Join-Path $env:QA_TMP 'link/file.txt'))) {
 $errorText=''
 try { Assert-WinMacOSNoReparsePoint -Path $p -ErrorAction Stop } catch { $errorText=[string]$_.Exception.Message }
 Check ($errorText -like '*Rejected restore destination*') "Symbolic link path was not rejected: $p ($errorText)"
}
Check ([IO.File]::ReadAllText($normal) -eq 'data') 'Reparse check changed the target file'
'''
    run_ps(tmp_path, [("lib/Common.psm1", n) for n in (
        "Assert-WinMacOSNoReparsePoint", "Assert-WinMacOSNotLink", "Get-WinMacOSReparseTag"
    )], body)


@pytest.mark.parametrize("case,packaged,alias,exe,registers", [
    ("desktop", False, "", r"C:\Apps\ImageGlass.exe", True),
    ("packaged-with-alias", True, r"C:\Apps\Alias\ImageGlass.exe", r"C:\Apps\ImageGlass.exe", True),
    ("packaged-no-alias", True, None, r"C:\Apps\ImageGlass.exe", False),
    ("packaged-blank-alias", True, " ", r"C:\Apps\ImageGlass.exe", False),
    ("desktop-no-executable", False, "", "", False),
])
def test_imageglass_registers_as_option_without_changing_defaults(tmp_path, case, packaged, alias, exe, registers):
    config = {"Packaged": packaged, "Alias": alias, "Exe": exe, "Registers": registers}
    body = "$cfg = '" + json.dumps(config).replace("'", "''") + "' | ConvertFrom-Json\n" + r'''
$script:Events=New-Object System.Collections.ArrayList
$script:Writes=New-Object System.Collections.ArrayList
function Add-EventValue($Kind,$Path,$Name,$Data) {
 [void]$script:Events.Add([PSCustomObject]@{Kind=$Kind;Path=[string]$Path;Name=[string]$Name})
}
function Get-XImageGlass { [PSCustomObject]@{Packaged=[bool]$cfg.Packaged;Exe=[string]$cfg.Exe} }
function Stop-XProcess { param($Names) }
function Copy-XImageGlassConfig { }
function Get-XImageGlassAlias { return $cfg.Alias }
function Save-XRegistryTree { [CmdletBinding()]param($Path,$Group) Add-EventValue 'save' $Path '' '' }
function Save-XValue { [CmdletBinding()]param($Path,$Name,$Group,[switch]$RemoveEmptyKey) Add-EventValue 'save' $Path $Name '' }
function Read-XValue { param($Path,$Name) [PSCustomObject]@{Exists=$true;Data='MSPaint'} }
function Write-XValue {
 [CmdletBinding()]param($Path,$Name,$Kind,$Data)
 Add-EventValue 'write' $Path $Name $Data
 [void]$script:Writes.Add([PSCustomObject]@{Path=[string]$Path;Name=[string]$Name;Data=[string]$Data})
}
function Get-XEffectiveProgId { param($Extension) 'MSPaint' }
function Get-XFlag { param($Name,$Default) $true }
function Set-XFlag { param($Name,$Value) Add-EventValue 'flag' '' $Name $Value }
function Write-XLog { [CmdletBinding()]param($Message,$Level) }
function Start-Process { Add-EventValue 'launch' '' '' '' }

Set-XImageGlass

if (-not $cfg.Registers) {
 Check ($script:Events.Count -eq 0) "Skipped ImageGlass still changed association state: $($script:Events.Count) events"
} else {
 Check ($script:Writes.Count -gt 0) 'ImageGlass was not registered as an available viewer'
 $firstWrite=-1
 for ($i=0;$i -lt $script:Events.Count;$i++) {
   if ($script:Events[$i].Kind -eq 'write') { $firstWrite=$i; break }
 }
 foreach ($ext in $script:XImageExtensions) {
   $prog='ImageGlass.AssocFile.'+$ext.TrimStart('.').ToUpperInvariant()
   foreach ($saved in @("HKCU\Software\Classes\$ext","HKCU\Software\Classes\$prog")) {
     $before=@($script:Events | Select-Object -First $firstWrite | Where-Object {$_.Kind -eq 'save' -and $_.Path -eq $saved})
     Check ($before.Count -eq 1) "Association was not saved before registration: $saved"
   }
   $open=@($script:Writes | Where-Object {$_.Path -eq "HKCU\Software\Classes\$ext\OpenWithProgids" -and $_.Name -eq $prog})
   Check ($open.Count -eq 1) "ImageGlass was not offered for $ext"
   $cap=@($script:Writes | Where-Object {$_.Path -eq "HKCU\$($script:XImageCapabilities)\FileAssociations" -and $_.Name -eq $ext -and $_.Data -eq $prog})
   Check ($cap.Count -eq 1) "ImageGlass capability missing for $ext"
   $cmd=@($script:Writes | Where-Object {$_.Path -eq "HKCU\Software\Classes\$prog\shell\open\command"})
   $expected=if ($cfg.Packaged) { [string]$cfg.Alias } else { [string]$cfg.Exe }
   Check ($cmd.Count -eq 1 -and $cmd[0].Data -ceq ('"'+$expected+'" "%1"')) "Incorrect open command for $ext"
 }
 foreach ($w in $script:Writes) {
   $p=$w.Path.TrimEnd('\')
   Check ($p -notmatch '(?i)^HKCU\\Software\\Classes\\\.[^\\]+$') "ImageGlass changed a classic extension default: $p"
   Check ($p -notmatch '(?i)UserChoice|FileExts') "ImageGlass changed a Windows user choice: $p"
 }
}
'''
    run_ps(tmp_path, extra("Set-XImageGlass", "Save-XImageExtension"), body)
