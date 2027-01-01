"""Regression checks for the desktop kit's security fixes."""

from __future__ import annotations

import re

import pytest

from ps_harness import (
    EXTRA_STATE, FILE_PATH_ADAPTER, KEYBOARD, KEYBOARD_MOCKS, STATE_MOCKS,
    extra, run_ps,
)
from test_desktop_extras import (
    EXTRAS, ROOT, SCRIPTS, code_of, fn, has, logical_lines, ordered, read,
    rel, shared_constant, split_comments,
)

COMMON = SCRIPTS / "lib" / "Common.psm1"
UNINSTALL = SCRIPTS / "Uninstall-MacOSTheme.ps1"
TARGETS = [".jpg", ".jpeg", ".png", ".gif", ".bmp", ".webp", ".tif", ".tiff", ".heic", ".avif"]
SCAN_EXT = {
    ".ps1", ".psm1", ".psd1", ".cmd", ".bat", ".sh", ".py", ".xml", ".json",
    ".yaml", ".yml", ".ini", ".reg", ".vbs", ".js", ".cs", ".txt", ".inf",
}


def scan_files():
    result = []
    for path in sorted(ROOT.rglob("*")):
        if not path.is_file():
            continue
        parts = path.relative_to(ROOT).parts
        if parts[0] in {"tests", "artifacts", ".git", ".pytest_cache"} or "__pycache__" in parts:
            continue
        if path.suffix.lower() in SCAN_EXT:
            result.append(path)
    assert result, "No kit files found"
    return result


def source_function(path, name: str) -> str:
    code = code_of(path)
    m = re.search(r"(?im)^function\s+" + re.escape(name) + r"\b[^\n]*\{", code)
    assert m, f"{rel(path)}: missing function {name}"
    end = re.search(r"(?m)^\}[ \t]*$", code[m.end():])
    assert end, f"{rel(path)}: cannot find end of {name}"
    return code[m.start():m.end() + end.end()]


REG_IMPORT = re.compile(
    r"""(?ix)
    \breg(?:\.exe)?\b
    (?:[\s,;+]|-ArgumentList\b|-Arguments\b|["'@()])*
    \b(?:import|restore)\b
    |
    \bregedit(?:32)?(?:\.exe)?\b
    """
)


def registry_import_violations(text: str, suffix: str, name: str):
    code, _ = split_comments(text, suffix)
    if suffix.lower() in {".cmd", ".bat"}:
        code = re.sub(r"\^\r?\n\s*", " ", code)
    return [
        f"{name}:{line}: registry import is forbidden: {command.strip()}"
        for line, command in logical_lines(code)
        if REG_IMPORT.search(command)
    ]


def test_no_registry_import_anywhere():
    errors = []
    for path in scan_files():
        errors.extend(registry_import_violations(read(path), path.suffix, rel(path)))
    assert not errors, "\n".join(errors)


@pytest.mark.parametrize("text,suffix", [
    (r"& reg.exe import C:\backup.reg", ".ps1"),
    (r"reg.exe restore HKCU\Software\Test C:\backup", ".psm1"),
    ("@REG IMPORT backup.reg", ".cmd"),
    ("Start-Process reg.exe -ArgumentList 'import','backup.reg'", ".ps1"),
    ("& reg " + chr(96) + "\n import backup.reg", ".ps1"),
    ("regedit.exe /s backup.reg", ".ps1"),
])
def test_registry_import_scanner_rejects_imports(text, suffix):
    assert registry_import_violations(text, suffix, "fixture")


def test_registry_import_scanner_allows_exports():
    assert not registry_import_violations("& reg.exe export $reg $export /y", ".ps1", "fixture")


def test_registered_applications_uses_hive_relative_values():
    assert shared_constant("XRegisteredApps") == r"Software\RegisteredApplications"
    capabilities = shared_constant("XImageCapabilities")
    assert capabilities == r"Software\ImageGlass\Capabilities"
    writes = []
    for path in scan_files():
        for line, command in logical_lines(code_of(path)):
            if not re.search(r"RegisteredApplications|\$script:XRegisteredApps", command, re.I):
                continue
            where = f"{rel(path)}:{line}: {command.strip()}"
            if re.search(r"\$script:XRegisteredApps\s*=", command):
                assert not re.search(r"(?i)HKCU|HKLM|HKEY_|Registry::", command), where
            if re.search(r"(?i)\b(?:Write-XValue|Set-XValue|Set-ItemProperty|New-ItemProperty)\b|\breg(?:\.exe)?\s+add\b", command):
                writes.append(where)
                data = re.search(r"(?i)(?:^|\s)(?:-Data|-Value|/d)\s+(\"[^\"]*\"|'[^']*'|\S+)", command)
                assert data, f"Cannot determine RegisteredApplications value: {where}"
                value = data.group(1).strip("'\"")
                if value == "$script:XImageCapabilities":
                    value = capabilities
                # Windows requires the value stored in RegisteredApplications to
                # omit the hive prefix; the registry location itself still has one.
                assert value.lower().startswith("software\\"), \
                    f"RegisteredApplications data must be hive-relative: {where}"
        if path.suffix.lower() == ".reg":
            section = ""
            for line in read(path).splitlines():
                stripped = line.strip()
                if stripped.startswith("["):
                    section = stripped
                elif re.search(r"(?i)\\RegisteredApplications\]$", section) and "=" in stripped:
                    value = stripped.split("=", 1)[1]
                    assert not re.search(r"(?i)HKCU|HKLM|HKEY_|Registry::", value), f"{rel(path)}: {line}"
    assert writes, "No RegisteredApplications registration found"


def test_backup_directory_removes_acl_inheritance():
    common = code_of(COMMON)
    has(common, r"\$script:KitRoot\s*=\s*'C:\\Win11MacOS'")
    has(common, r"\$script:BackupDir\s*=\s*Join-Path\s+\$script:KitRoot\s+'backup'")
    protect = source_function(COMMON, "Protect-WinMacOSBackupDirectory")
    has(protect, r"Set-WinMacOSDirectoryAcl\s+-Path\s+\$script:BackupDir\s+-Mode\s+AdminOnly")
    assert "Set-RestrictedAcl" not in protect
    has(protect, r"ReparsePoint[\s\S]*throw")
    acl = source_function(COMMON, "Set-RestrictedAcl")
    has(acl, r"&?\s*icacls\.exe\s+\$Path\s+/inheritance:r\b")
    has(acl, r"if\s*\(\$LASTEXITCODE\s+-ne\s+0\)\s*\{\s*throw")
    assert not re.search(r"/inheritance:[ed]", acl, re.I)

    ordered(source_function(COMMON, "Save-BackupState"), r"Protect-WinMacOSBackupDirectory",
            r"Write-WinMacOSAtomicText", "Backup state must be protected before writing")
    ordered(source_function(COMMON, "Export-RegistryKeyBackup"), r"Protect-WinMacOSBackupDirectory",
            r"reg\.exe\s+export", "Registry backup must be protected before export")
    for name, write in [
        ("Save-XFile", r"\[System\.IO\.File\]::Copy"),
        ("Save-XRegistryTree", r"reg\.exe\s+export"),
        ("Set-XDitto", r"reg\.exe\s+export"),
    ]:
        ordered(fn(name), r"Protect-WinMacOSBackupDirectory", write,
                f"{name} must protect the backup directory before writing")


def test_backup_acl_failure_blocks_state_write(tmp_path):
    run_ps(tmp_path, [
        ("lib/Common.psm1", "Protect-WinMacOSBackupDirectory"),
        ("lib/Common.psm1", "Save-BackupState"),
        ("lib/Common.psm1", "Write-WinMacOSAtomicText"),
    ], r"""
$script:BackupDir = Join-Path $env:QA_TMP 'backup'
$script:StateFile = Join-Path $script:BackupDir 'state.json'
[void][System.IO.Directory]::CreateDirectory($script:BackupDir)
$script:Calls = New-Object System.Collections.ArrayList
$script:Fail = $false
function Initialize-WinMacOSDirectories { }
function Test-WinMacOSIsWindows { return $true }
function Set-WinMacOSDirectoryAcl {
    param([string]$Path, [string]$Mode)
    [void]$script:Calls.Add(@($Path, $Mode))
    if ($script:Fail) { throw 'ACL failure' }
}
Save-BackupState -State ([PSCustomObject]@{value='original'})
Check ($script:Calls.Count -gt 0) 'Saving backup state did not apply ACLs'
Check ($script:Calls[0][0] -eq $script:BackupDir) 'ACL applied to the wrong directory'
Check ($script:Calls[0][1] -eq 'AdminOnly') 'Backup ACL was not administrator-only'

$before = [System.IO.File]::ReadAllText($script:StateFile)
$script:Fail = $true
$threw = $false
try { Save-BackupState -State ([PSCustomObject]@{value='changed'}) } catch { $threw=$true }
Check $threw 'ACL failure did not stop saving backup state'
Check ([System.IO.File]::ReadAllText($script:StateFile) -ceq $before) 'Backup state changed after ACL failure'
""")


def test_restore_operations_check_allowlist_first():
    for name, kind in [
        ("Restore-XValue", "values"),
        ("Restore-XRegistryTree", "registry"),
        ("Restore-XFile", "files"),
    ]:
        body = fn(name)
        gate = has(body, rf"Assert-XAllowedRestore\s+-Type\s+'{kind}'\s+-Entry\s+\$Entry")
        mutations = list(re.finditer(
            r"(?i)Get-XHive|Read-XTree|Read-XValue|\[System\.IO\.File\]::|Write-XValue|Restore-XDittoExclusions",
            body))
        assert mutations, f"{name}: no restore operations found"
        assert gate.start() < mutations[0].start(), f"{name} accesses a restore target before checking the allowlist"
    ordered(fn("Remove-XEmptyDirs"), r"Assert-XAllowedRestore\s+-Type\s+'dirs'",
            r"(?:\[System\.IO\.Directory\]::Delete|Remove-WinMacOSSafeItem\s+-Path)", "Directory cleanup must check the allowlist")
    gate = fn("Assert-XAllowedRestore")
    has(gate, r"if\s*\(-not\s*\(Test-XAllowedRestore\s+-Type\s+\$Type\s+-Entry\s+\$Entry\)\)")
    has(gate, r"\bthrow\b")
    ordered(fn("Restore-XFile"), r"Assert-XBackupFile", r"\[System\.IO\.File\]::Copy",
            "File restore must verify the backup source")


def test_restore_allowlist_accepts_managed_targets_and_rejects_others(tmp_path):
    run_ps(tmp_path, EXTRA_STATE + extra("ConvertTo-XComparable", "Restore-XValue",
                                         "Restore-XRegistryTree"),
           STATE_MOCKS + r'''
$script:Touched = 0
function Get-XHive { param($Path) $script:Touched++; throw 'unexpected hive access' }
function Read-XTree { param($Path) $script:Touched++; throw 'unexpected tree access' }
function Read-XValue { param($Path,$Name) $script:Touched++; throw 'unexpected value access' }

foreach ($ext in $script:XImageExtensions) {
 $prog='ImageGlass.AssocFile.'+$ext.TrimStart('.').ToUpperInvariant()
 foreach ($target in @("HKCU\Software\Classes\$ext", "HKCU\Software\Classes\$prog", "HKLM\SOFTWARE\Classes\$prog")) {
   Assert-XAllowedRestore -Type registry -Entry ([PSCustomObject]@{Target=$target;Group='imageglass'})
 }
 foreach ($suffix in @('UserChoice','UserChoiceLatest')) {
   $target = "HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\$ext\$suffix"
   Check (-not (Test-XAllowedRestore -Type registry -Entry ([PSCustomObject]@{Target=$target;Group='imageglass'}))) "UserChoice restore target is allowed: $target"
 }
}
foreach ($name in $script:XDittoValues) {
 $entry=[PSCustomObject]@{Target="$($script:XDittoKey)|$name";Path=$script:XDittoKey;Name=$name;Group='ditto'}
 Assert-XAllowedRestore -Type values -Entry $entry
}

$rejected = 0
function Expect-Rejected([scriptblock]$Action) {
 $message = ''
 try { & $Action | Out-Null } catch { $message = [string]$_ }
 Check ($message -like '*Restore target is not allowed*') "Restore was not rejected by the allowlist: $message"
}

foreach ($target in @(
 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
 "HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\.exe\UserChoice",
 'HKCU\Software\ImageGlass\..\Microsoft'
)) {
 $e=[PSCustomObject]@{Target=$target;Group='imageglass';Existed=$false;Nodes=@()}
 Expect-Rejected { Restore-XRegistryTree -Entry $e -ForUninstall }
}
$e=[PSCustomObject]@{Target="HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\.jpg\UserChoice";Group='ditto'}
Expect-Rejected { Restore-XRegistryTree -Entry $e -ForUninstall }

foreach ($pair in @(
 @($script:XDittoKey,'UnmanagedValue'),
 @($script:XRunKey,'OtherStartup'),
 @('HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run','Ditto')
)) {
 $e=[PSCustomObject]@{Target="$($pair[0])|$($pair[1])";Path=$pair[0];Name=$pair[1];Group='ditto';Exists=$false}
 Expect-Rejected { Restore-XValue -Entry $e }
}

# Use Windows-style environment paths for the unmodified file allowlist.
$env:LOCALAPPDATA='C:\Users\QA\AppData\Local'
$allowed=[PSCustomObject]@{Target='C:\Users\QA\AppData\Local\ImageGlass\igconfig.json';Group='imageglass';Existed=$false;Backup=$null}
Check (Test-XAllowedRestore -Type files -Entry $allowed) 'Managed ImageGlass file was rejected'
foreach ($target in @(
 'C:\Windows\System32\drivers\etc\hosts',
 'C:\Users\QA\AppData\Local\ImageGlass\..\..\secret.txt'
)) {
 $e=[PSCustomObject]@{Target=$target;Group='imageglass';Existed=$false;Backup=$null}
 Expect-Rejected { Restore-XFile -Entry $e }
}
Check ($script:Touched -eq 0) 'Restore accessed an unmanaged registry target'

$inside=Join-Path $script:Bak 'allowed.bak'
Assert-XBackupFile -Path $inside
Must-Throw { Assert-XBackupFile -Path (Join-Path $env:QA_TMP 'outside.bak') } 'Accepted backup outside backup directory'
''')


DITTO_FUNCTIONS = EXTRA_STATE + extra(
    "Split-XDittoList", "Get-XDittoSeparator", "Merge-XDittoExclusions",
    "Restore-XDittoExclusions", "Restore-XValue", "Set-XDitto",
)

DITTO_MOCKS = r'''
$script:Registry = @{}
$script:Logs = New-Object System.Collections.ArrayList
function Write-XLog { param($Message,$Level) [void]$script:Logs.Add("$Level $Message") }
function Get-XDittoExe { return (Join-Path $env:QA_TMP 'Ditto.exe') }
function Get-XSource { param($Relative) return (Join-Path $env:QA_ROOT 'assets/configs/ditto/ditto-settings.json') }
function Get-Process { param($Name,$ErrorAction) return @() }
function Stop-XProcess { param($Names) }
function Read-XValue {
 param([string]$Path,[AllowEmptyString()][string]$Name)
 $exists=$script:Registry.ContainsKey($Name)
 return [PSCustomObject]@{KeyExisted=$true;Exists=$exists;Kind=$(if($exists){$script:Registry[$Name].Kind}else{$null});Data=$(if($exists){$script:Registry[$Name].Data}else{$null})}
}
function Store-QAValue($Path,$Name,$Value) {
 $key=$Path.Replace(':','')
 Check ($key -eq $script:XDittoKey) "Ditto wrote to unexpected registry path $Path"
 $snap=Find-XEntry -State (Get-XBackup) -List 'values' -Target "$key|$Name"
 Check ($null -ne $snap) "Ditto wrote $Name before saving a snapshot"
 $kind=if($Value -is [int]){'DWord'}elseif($Value -is [long]){'QWord'}else{'String'}
 $script:Registry[$Name]=[PSCustomObject]@{Kind=$kind;Data=$Value}
}
function Set-ItemProperty { param($LiteralPath,$Name,$Value,[switch]$Force,$ErrorAction) Store-QAValue $LiteralPath $Name $Value }
function New-ItemProperty { param($LiteralPath,$Name,$Value,$PropertyType,[switch]$Force,$ErrorAction) Store-QAValue $LiteralPath $Name $Value }
function Test-Path {
 param($LiteralPath,$Path,$PathType)
 if ($LiteralPath -eq 'HKCU:\Software\Ditto') { return $true }
 if ($PSBoundParameters.ContainsKey('LiteralPath')) {
   return Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath
 }
 return Microsoft.PowerShell.Management\Test-Path -Path $Path
}
function Set-XFlag {
 param([string]$Name,$Value)
 $s=Get-XBackup -Create
 Set-XP -Object $s.extras.flags -Name $Name -Value $Value
 Save-BackupState -State $s
}
function Set-XAutostart { param($Name,$Command,$Group) }
function Test-XAdmin { return $false }
function Start-Process { }
function Start-XUserApp { param($Target,$Arguments) }
Set-XFlag 'DittoExportRecorded' $true
Set-XFlag 'DittoKeyExisted' $true
$kit = @((Read-XJson (Get-XSource 'unused')).values | Where-Object {$_.name -eq 'CopyAppExclude'})[0].data -split ';'
'''


@pytest.mark.parametrize("separator", [None, "|", ","])
def test_ditto_merges_exclusions_using_configured_separator(tmp_path, separator):
    setup = "\n$initialSeparator = $null\n" if separator is None else \
        "\n$initialSeparator = " + "'" + separator + "'\n"
    run_ps(tmp_path, DITTO_FUNCTIONS, STATE_MOCKS + DITTO_MOCKS + setup + r'''
$sep = if ($null -eq $initialSeparator) { ';' } else { $initialSeparator }
if ($null -ne $initialSeparator) {
 $script:Registry['CopyAppSeparator']=[PSCustomObject]@{Kind='String';Data=$initialSeparator}
}
$original = @('MyPrivateApp.exe','keepass.exe','Another App.exe') -join $sep
$script:Registry['CopyAppExclude']=[PSCustomObject]@{Kind='String';Data=$original}
Set-XDitto
$errors=@($script:Logs | Where-Object {$_ -like 'ERROR*'})
Check ($errors.Count -eq 0) ($errors -join [Environment]::NewLine)
$actual=@([string]$script:Registry['CopyAppExclude'].Data -split [regex]::Escape($sep))
$expected=@('MyPrivateApp.exe','keepass.exe','Another App.exe') + @($kit | Where-Object {$_ -ine 'KeePass.exe'})
Check (($actual -join '|') -ceq ($expected -join '|')) ("Ditto exclusions were overwritten or merged incorrectly: " + [string]$script:Registry['CopyAppExclude'].Data)
if ($null -ne $initialSeparator) {
 Check ($script:Registry['CopyAppSeparator'].Data -ceq $initialSeparator) 'User separator was changed'
}
$first=[string]$script:Registry['CopyAppExclude'].Data
Set-XDitto
Check ([string]$script:Registry['CopyAppExclude'].Data -ceq $first) 'Repeated Ditto setup changed the exclusions'

# Restore preserves exclusions the user added after setup.
$script:Registry['CopyAppExclude'].Data = $first + $sep + 'LaterApp.exe'
function Write-XValue {
 param($Path,$Name,$Kind,$Data)
 $script:Registry[$Name]=[PSCustomObject]@{Kind=$Kind;Data=$Data}
}
$entry=Find-XEntry -State (Get-XBackup) -List 'values' -Target "$($script:XDittoKey)|CopyAppExclude"
Restore-XValue -Entry $entry
$restored=[string]$script:Registry['CopyAppExclude'].Data
Check ($restored -ceq ($original + $sep + 'LaterApp.exe')) "Ditto restore lost user exclusions: $restored"
''')


def section(text: str, start: str, end: str) -> str:
    a = text.find(start)
    assert a >= 0, f"Missing uninstall section: {start}"
    b = text.find(end, a + len(start))
    assert b >= 0, f"Missing uninstall section end: {end}"
    return text[a:b]


@pytest.mark.parametrize("failure", ["throws", "still-enabled", "restore-throws", "none"])
def test_uninstall_counts_failed_shortcut_disable_and_retains_snapshot(tmp_path, failure):
    text = read(UNINSTALL)
    first = section(text, "# Remove additional desktop features before", "# 1. Remove Agent Control")
    second = section(text, "$state = Read-BackupState\n$extrasRestoreFailures", "# 3. Remove kit-created")
    configs = section(text, "    if ($state.configs) {", "# Remove extracted cursor files")
    # The preceding wrapper is removed; drop its closing brace.
    configs = configs.rstrip()
    assert configs.endswith("}")
    configs = configs[:configs.rfind("}")].rstrip()
    final = text[text.index("if ($Purge -and $extrasRestoreFailures -gt 0)"):]
    assert re.search(r"if\s*\(\$extrasRestoreFailures\s+-gt\s+0\)\s*\{[^{}]*\bexit\s+1\s*\}", final)
    final = re.sub(r"\bexit\s+1\b", "$script:ExitCode = 1", final)

    script = STATE_MOCKS + FILE_PATH_ADAPTER + KEYBOARD_MOCKS + r'''
Enable-XCmdShortcuts
$c=Read-XJson $kb
$c | Add-Member -NotePropertyName userEdit -NotePropertyValue 'keep'
Put $c
$activeText=Text $kb
$initialSnapshots=@((Get-XBackup).extras.files | Where-Object {$_.Group -in @('keyboard','keyboard-powertoys')})
Check ($initialSnapshots.Count -eq 2) 'Expected keyboard and PowerToys snapshots'
$backupCopies=@($initialSnapshots | ForEach-Object {[string]$_.Backup})

$scriptsDir=$env:QA_SCRIPTS
$backupDir=$script:BackupDir
$kitRoot=$script:Root
$logName='uninstall.log'
$Purge=$true
$script:ExitCode=0
function Import-Module { }
function Write-WinMacOSLog { }
''' + "\n$scenario = '" + failure + "'\n" + r'''
if ($scenario -eq 'throws' -or $scenario -eq 'restore-throws') {
 function Disable-XCmdShortcuts { [CmdletBinding()]param() throw 'Simulated shortcut disable failure' }
} elseif ($scenario -eq 'still-enabled') {
 function Disable-XCmdShortcuts { [CmdletBinding()]param() }
}
''' + first + "\n"
    if failure == "restore-throws":
        script += r'''
function Restore-XDesktopExtras { [CmdletBinding()]param([switch]$SkipCmdRetry) throw 'Simulated restore failure' }
'''
    script += "function Write-WinMacOSUninstalledMarker { [CmdletBinding()] param([string]$KitRoot) $script:UninstalledMarkerWritten = $true }\n"
    script += second + r'''
$restoreCount=$extrasRestoreFailures
$state=Read-BackupState
$baseline=Join-Path $script:BackupDir 'baseline-powertoys.bak'
[System.IO.File]::WriteAllText($baseline,'old baseline')
if (-not $state.PSObject.Properties['configs']) {
 $state | Add-Member -NotePropertyName configs -NotePropertyValue ([PSCustomObject]@{})
}
$state.configs | Add-Member -NotePropertyName powerToys -NotePropertyValue ([PSCustomObject]@{
 Existed=$true; Target=$ptFile; Backup=$baseline
}) -Force
$powerToysBefore=Text $ptFile
''' + configs + "\n" + r'''
if ($scenario -ne 'none') {
 Check ($restoreCount -gt 0) 'Uninstall did not count the failed Cmd-shortcuts disable'
 Check ([bool](Get-XFlag 'CmdEnabled' $false)) 'Failed disable changed the enabled flag'
 Check ((Text $kb) -ceq $activeText) 'Failed uninstall overwrote Keyboard Manager'
 Check ((Text $ptFile) -ceq $powerToysBefore) 'Failed uninstall overwrote PowerToys settings'
 $retained=@((Get-XBackup).extras.files | Where-Object {$_.Group -in @('keyboard','keyboard-powertoys')})
 Check ($retained.Count -eq 2) 'Failed uninstall discarded keyboard snapshot records'
 foreach ($b in $backupCopies) { Check ([System.IO.File]::Exists($b)) "Failed uninstall deleted snapshot $b" }
} else {
 Check ($restoreCount -eq 0) "Successful uninstall reported $restoreCount failures"
 Check (-not [bool](Get-XFlag 'CmdEnabled' $false)) 'Successful uninstall left shortcuts enabled'
}
''' + final + r'''
if ($scenario -ne 'none') {
 Check ($script:ExitCode -eq 1) 'Failed uninstall did not exit with an error'
 Check ([System.IO.Directory]::Exists($backupDir)) 'Purge deleted retained backups'
 $retained=@((Get-XBackup).extras.files | Where-Object {$_.Group -in @('keyboard','keyboard-powertoys')})
 Check ($retained.Count -eq 2) 'Purge discarded retained keyboard snapshots'
} else {
 Check ($script:ExitCode -eq 0) 'Successful uninstall reported an error'
 Check ([bool](Get-Variable -Name UninstalledMarkerWritten -Scope Script -ValueOnly -ErrorAction SilentlyContinue)) 'Purge did not restore the uninstall marker'
}
'''
    run_ps(tmp_path, KEYBOARD + [
        ("Uninstall-MacOSTheme.ps1", "Invoke-ThemeRestore"),
        ("Uninstall-MacOSTheme.ps1", "Remove-ThemeObject"),
        ("lib/Common.psm1", "Get-WinMacOSThemeConfigPattern"),
        ("lib/Common.psm1", "Get-WinMacOSThemeConfigTargets"),
        ("lib/Common.psm1", "ConvertTo-WinMacOSSafePath"),
        ("lib/Common.psm1", "Resolve-WinMacOSThemeConfigRestore"),
    ], script)


ATOMIC_WRITERS = [
    ("lib/Common.psm1", "Write-WinMacOSAtomicText"),
    ("lib/Extras.psm1", "Copy-XFile"),
    ("Apply-MacOSTheme.ps1", "Copy-StagedConfig"),
]


@pytest.mark.parametrize("file,name", ATOMIC_WRITERS, ids=[n for _, n in ATOMIC_WRITERS])
def test_atomic_writer_moves_temporary_file_into_place(file, name):
    body = source_function(SCRIPTS / file, name)
    temp = has(body, r"\$tmp\s*=\s*Join-Path\s+[^\n]+\[guid\]::NewGuid\(\)[^\n]*\.tmp")
    write = re.search(r"(?i)(?:WriteAllText|WriteAllBytes|File\]::Copy|\bCopy-Item|\bSet-Content)\b[^\n]*\$tmp\b", body)
    move = has(body, r"Move-Item\s+-LiteralPath\s+\$tmp\s+-Destination\s+\$(?:Path|Destination)\s+-Force\b")
    assert write, f"{name} does not write to its temporary file"
    assert temp.start() < write.start() < move.start(), f"{name}: writes are not ordered temp creation, temp write, move"
    assert re.search(r"(?i)\bfinally\s*\{", body), f"{name} does not clean up temporary files"


def test_state_and_configuration_writers_use_atomic_helpers():
    state = source_function(COMMON, "Save-BackupState")
    has(state, r"Write-WinMacOSAtomicText\s+-Path\s+\$script:StateFile\b")
    data = fn("Write-XJson")
    has(data, r"Write-WinMacOSAtomicText\s+-Path\s+\$Path\b")
    for name in ("Enable-XCmdShortcuts", "Disable-XCmdShortcuts"):
        has(fn(name), r"Write-XJson\s+-Path\s+\$path\b")
    has(fn("Set-XMica"), r"\bCopy-XFile\b")
    has(fn("Copy-XImageGlassConfig"), r"\bCopy-XFile\b")

    direct = re.compile(
        r"(?i)\b(?:Set-Content|Add-Content|Out-File)\b|"
        r"\[(?:System\.)?IO\.File\]::(?:WriteAll\w*|Copy|Create|AppendAll\w*)\s*\("
    )
    for name, body in [("Save-BackupState", state), ("Write-XJson", data)]:
        assert not direct.search(body), f"{name} bypasses atomic writing"


@pytest.mark.parametrize("file,name", ATOMIC_WRITERS, ids=[n for _, n in ATOMIC_WRITERS])
@pytest.mark.parametrize("fail_move", [False, True], ids=["success", "move-fails"])
def test_atomic_writer_behavior(tmp_path, file, name, fail_move):
    functions = list(EXTRA_STATE)
    if (file, name) not in functions:
        functions.append((file, name))
    calls = {
        "Write-WinMacOSAtomicText": "Write-WinMacOSAtomicText -Path $destination -Content 'new content'",
        "Copy-XFile": "Copy-XFile -Source $source -Destination $destination -Group 'imageglass'",
        "Copy-StagedConfig": "Copy-StagedConfig -Source $source -Destination $destination",
    }
    body = STATE_MOCKS + FILE_PATH_ADAPTER + r'''
$destination=Join-Path $env:QA_TMP 'destination.json'
$source=Join-Path $env:QA_TMP 'source.json'
[System.IO.File]::WriteAllText($destination,'old content')
[System.IO.File]::WriteAllText($source,'new content')
$script:Moves=0
$script:FailMove=__FAIL__
function Save-XFile { param($Path,$Group) }
function Write-WinMacOSLog { }
function Move-Item {
 [CmdletBinding()]
 param([string]$LiteralPath,[string]$Destination,[switch]$Force)
 $script:Moves++
 Check ($LiteralPath -ne $Destination) 'Atomic writer moved the destination onto itself'
 Check ([System.IO.Path]::GetDirectoryName($LiteralPath) -eq [System.IO.Path]::GetDirectoryName($Destination)) 'Temporary file is not beside destination'
 Check ([System.IO.File]::ReadAllText($LiteralPath) -match '^new content') 'Temporary file does not contain new content'
 Check ([System.IO.File]::ReadAllText($Destination) -eq 'old content') 'Destination changed before the move'
 Check ([bool]$Force) 'Move-Item did not use -Force'
 if ($script:FailMove) { throw 'Simulated move failure' }
 Microsoft.PowerShell.Management\Move-Item -LiteralPath $LiteralPath -Destination $Destination -Force:$Force -ErrorAction Stop
}
$failed=$false
try {
 __CALL__
} catch { $failed=$true }
Check ($script:Moves -eq 1) "Expected one move, got $($script:Moves)"
if ($script:FailMove) {
 Check $failed 'Failed move was not reported'
 Check ([System.IO.File]::ReadAllText($destination) -eq 'old content') 'Failed move damaged the original file'
} else {
 Check (-not $failed) 'Atomic write failed'
 Check ([System.IO.File]::ReadAllText($destination) -match '^new content') 'Atomic write did not replace destination'
}
$leftovers=@(Get-ChildItem -LiteralPath $env:QA_TMP -Force -Filter '*.tmp')
Check ($leftovers.Count -eq 0) 'Temporary file was left behind'
'''
    body = body.replace("__FAIL__", "$true" if fail_move else "$false").replace("__CALL__", calls[name])
    run_ps(tmp_path, functions, body)
