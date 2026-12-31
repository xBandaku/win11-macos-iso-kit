<#
.SYNOPSIS
  Real Agent Control install + verify + uninstall round-trip on Windows PowerShell 5.1.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$RepoRoot,

    [string]$JsonOut = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$kitSrc = Join-Path $RepoRoot 'iso-overlay\sources\$OEM$\$1\Win11MacOS'
$installRoot = 'C:\Win11MacOS'
$status = 'fail'
$errText = ''
$details = @{}

try {
    if (-not (Test-Path -LiteralPath $installRoot)) {
        Copy-Item -LiteralPath $kitSrc -Destination $installRoot -Recurse -Force
    }
    $installScript = Join-Path $installRoot 'scripts\Install-AgentControl.ps1'
    $uninstallScript = Join-Path $installRoot 'scripts\Uninstall-AgentControl.ps1'

    Write-Output '[roundtrip] Running Install-AgentControl.ps1...'
    & $installScript
    $details.install_exit = $LASTEXITCODE

    $tokenFile = Join-Path $env:ProgramData 'Win11MacOS\agent-control\api.token'
    $details.token_exists_after_install = (Test-Path -LiteralPath $tokenFile)
    if ($details.token_exists_after_install) {
        $ic = (& icacls.exe $tokenFile 2>&1) -join [Environment]::NewLine
        $details.token_high_label = ($ic -match 'High Mandatory Level|S-1-16-12288')
    }

    Write-Output '[roundtrip] Running Uninstall-AgentControl.ps1...'
    & $uninstallScript
    $details.uninstall_exit = $LASTEXITCODE
    $details.token_removed_after_uninstall = (-not (Test-Path -LiteralPath $tokenFile))

    if (-not $details.token_removed_after_uninstall) {
        throw "Token file still exists after Uninstall-AgentControl.ps1: $tokenFile"
    }
    $status = 'pass'
    Write-Output '[roundtrip] PASS'
}
catch {
    $errText = $_.Exception.Message
    throw
}
finally {
    if (-not [string]::IsNullOrWhiteSpace($JsonOut)) {
        $dir = Split-Path -Parent $JsonOut
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { [void][IO.Directory]::CreateDirectory($dir) }
        $jsonText = (@{
            suite = 'windows-install-uninstall-roundtrip'
            status = $status
            details = $details
            error = $errText
        } | ConvertTo-Json -Depth 4)
        [System.IO.File]::WriteAllText($JsonOut, $jsonText, (New-Object System.Text.UTF8Encoding($false)))
    }
}
