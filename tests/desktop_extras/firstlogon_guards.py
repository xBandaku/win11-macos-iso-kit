"""Load the real FirstLogon/uninstall guards into isolated PowerShell test sections."""

from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[2] / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "scripts"


def guard_loader() -> str:
    common = str(SCRIPTS / "lib" / "Common.psm1").replace("'", "''")
    first = str(SCRIPTS / "FirstLogon-Setup.ps1").replace("'", "''")
    return r"""
$guardCommon = '__COMMON__'
$guardFirst = '__FIRST__'
foreach ($guardSource in @($guardCommon, $guardFirst)) {
    $guardTokens = $null; $guardErrors = $null
    $guardAst = [System.Management.Automation.Language.Parser]::ParseFile($guardSource, [ref]$guardTokens, [ref]$guardErrors)
    if ($guardErrors.Count) { throw "Parse error in $guardSource" }
    foreach ($guardFn in $guardAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
        if ($guardFn.Name -in @('New-WinMacOSSecureMutex','Get-WinMacOSFirstLogonMutexState','Enter-WinMacOSFirstLogonMutex','Exit-WinMacOSFirstLogonMutex',
            'Write-WinMacOSUninstalledNotice','Test-WinMacOSFirstLogonContinue','Test-WinMacOSFirstLogonUninstalled',
            'Assert-WinMacOSFirstLogonCanContinue')) {
            $guardText = $guardFn.Extent.Text
            if ($guardFn.Name -eq 'Assert-WinMacOSFirstLogonCanContinue') {
                $guardText = $guardText.Replace('$canContinue = [bool]', ('if ($null -eq (Microsoft.PowerShell.Utility\Get-Variable -Name kitRoot -ErrorAction SilentlyContinue)) { $kitRoot = [IO.Path]::Combine([IO.Path]::GetTempPath(), (''win11macos-isolated-'' + [guid]::NewGuid().ToString(''N''))) }'+ [char]10 + '    $canContinue = [bool]'))
            }
            . ([scriptblock]::Create($guardText))
        }
    }
}
""".replace("__COMMON__", common).replace("__FIRST__", first)
