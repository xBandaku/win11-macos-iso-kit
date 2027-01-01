<#
.SYNOPSIS
  Exercises Build-Win11MacOSIso.ps1 with oscdimg.exe on Windows, including -Edition,
  -TrimEditions (real Get-WindowsImage / Export-WindowsImage), and -DriversPath.
  Deletes all temporary ISO/WIM files in finally.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$RepoRoot,

    [string]$InputIso = '',

    [string]$Edition = '',

    [string]$DriversPath = '',

    [string]$JsonOut = '',

    [string]$CaseLabel = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$work = Join-Path ([IO.Path]::GetTempPath()) ("oscdimg-smoke-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))

$status = 'fail'
$cases = @()
$errText = ''
$lastHash = ''

try {
    [void][IO.Directory]::CreateDirectory($work)
    $oscdimg = Get-Command 'oscdimg.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $oscdimg) {
        foreach ($root in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
            if (-not $root) { continue }
            $cand = Join-Path $root 'Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\amd64\Oscdimg\oscdimg.exe'
            if (Test-Path -LiteralPath $cand) { $oscdimg = Get-Item -LiteralPath $cand; break }
        }
    }
    if (-not $oscdimg) { throw 'oscdimg.exe not found on runner' }

    $srcIso = $InputIso
    $isSynthetic = [string]::IsNullOrWhiteSpace($srcIso)
    if ([string]::IsNullOrWhiteSpace($CaseLabel)) {
        $CaseLabel = if ($isSynthetic) { 'synthetic' } else { 'real-eval-iso' }
    }
    if (-not $isSynthetic -and [string]::IsNullOrWhiteSpace($Edition)) {
        throw 'Real eval ISO build requires -Edition set to the image name read from Get-WindowsImage'
    }
    if ($isSynthetic -and [string]::IsNullOrWhiteSpace($Edition)) {
        $Edition = 'Windows 11 Pro'
    }
    if ($isSynthetic) {
        # Create a real 2-image WIM using DISM New-WindowsImage so Get-WindowsImage and Export-WindowsImage
        # are exercised for real on Windows PowerShell 5.1!
        $stage = Join-Path $work 'src-tree'
        [void][IO.Directory]::CreateDirectory((Join-Path $stage 'boot'))
        [void][IO.Directory]::CreateDirectory((Join-Path $stage 'efi\microsoft\boot'))
        [void][IO.Directory]::CreateDirectory((Join-Path $stage 'sources'))
        [IO.File]::WriteAllBytes((Join-Path $stage 'boot\etfsboot.com'), (New-Object byte[] 4096))
        [IO.File]::WriteAllBytes((Join-Path $stage 'efi\microsoft\boot\efisys.bin'), (New-Object byte[] 32768))
        [IO.File]::WriteAllBytes((Join-Path $stage 'efi\microsoft\boot\efisys_noprompt.bin'), (New-Object byte[] 32768))
        [IO.File]::WriteAllText((Join-Path $stage 'bootmgr'), 'SYNTHETIC')
        [IO.File]::WriteAllText((Join-Path $stage 'bootmgr.efi'), 'SYNTHETIC')
        [IO.File]::WriteAllText((Join-Path $stage 'setup.exe'), 'SYNTHETIC')
        [IO.File]::WriteAllBytes((Join-Path $stage 'sources\boot.wim'), (New-Object byte[] 65536))

        $capHome = Join-Path $work 'cap-home'
        $capPro = Join-Path $work 'cap-pro'
        [void][IO.Directory]::CreateDirectory($capHome)
        [void][IO.Directory]::CreateDirectory($capPro)
        [IO.File]::WriteAllText((Join-Path $capHome 'edition.txt'), 'Windows 11 Home')
        [IO.File]::WriteAllText((Join-Path $capPro 'edition.txt'), 'Windows 11 Pro')

        $wimPath = Join-Path $stage 'sources\install.wim'
        New-WindowsImage -ImagePath $wimPath -CapturePath $capHome -Name 'Windows 11 Home' -Description 'Windows 11 Home' -Compression Fast | Out-Null
        Add-WindowsImage -ImagePath $wimPath -CapturePath $capPro -Name 'Windows 11 Pro' -Description 'Windows 11 Pro' | Out-Null

        $srcIso = Join-Path $work 'synthetic-src.iso'
        $etfs = Join-Path $stage 'boot\etfsboot.com'
        $efis = Join-Path $stage 'efi\microsoft\boot\efisys.bin'
        $bootData = "-bootdata:2#p0,e,b`"$etfs`"#pEF,e,b`"$efis`""
        & $oscdimg.FullName -m -o -u2 -udfver102 -lCCCOMA_X64FRE_EN-US_DV9 $bootData $stage $srcIso
        if ($LASTEXITCODE -ne 0) { throw "oscdimg failed creating synthetic input ISO (exit=$LASTEXITCODE)" }
    }

    $builder = Join-Path $RepoRoot 'scripts\Build-Win11MacOSIso.ps1'
    if ([string]::IsNullOrWhiteSpace($DriversPath)) {
        $DriversPath = Join-Path $RepoRoot 'tests\fixtures\test-driver'
    }

    function Read-BuilderSha256([string]$IsoFile) {
        $sidecar = $IsoFile + '.sha256'
        if (-not (Test-Path -LiteralPath $sidecar)) { throw "Missing builder SHA-256 sidecar: $sidecar" }
        $line = (Get-Content -LiteralPath $sidecar -TotalCount 1).Trim()
        if ($line -notmatch '^([0-9a-fA-F]{64})\s+') { throw "Invalid SHA-256 sidecar format in $sidecar" }
        return $Matches[1].ToLowerInvariant()
    }

    # Case 1: Standard oscdimg build
    $outStd = Join-Path $work 'out-std.iso'
    & $builder -InputIso $srcIso -OutputIso $outStd -Engine oscdimg -Verify
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $outStd)) { throw 'Standard oscdimg build failed' }
    $lastHash = Read-BuilderSha256 $outStd
    $cases += @{ name = ($CaseLabel + '_oscdimg_standard'); label = $CaseLabel; status = 'pass'; sha256 = $lastHash }
    Remove-Item -LiteralPath $outStd -Force -ErrorAction SilentlyContinue

    # Case 2: -Edition + -DriversPath (no trim)
    $outEd = Join-Path $work 'out-edition-drivers.iso'
    & $builder -InputIso $srcIso -OutputIso $outEd -Engine oscdimg -Edition $Edition -DriversPath $DriversPath -Verify
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $outEd)) { throw 'Edition + DriversPath oscdimg build failed' }
    $edHash = Read-BuilderSha256 $outEd
    $cases += @{ name = ($CaseLabel + '_oscdimg_edition_and_drivers'); label = $CaseLabel; status = 'pass'; edition = $Edition; sha256 = $edHash }
    # Static check on autounattend.xml inside the built ISO via Python helper
    $chkPy = Join-Path $RepoRoot 'tests\ci\check-edition-autounattend.py'
    & python $chkPy --iso $outEd --edition $Edition
    if ($LASTEXITCODE -ne 0) { throw 'Edition autounattend static check failed' }
    Remove-Item -LiteralPath $outEd -Force -ErrorAction SilentlyContinue

    # Case 3: -Edition + -TrimEditions (exercises real Get-WindowsImage + Export-WindowsImage!)
    $outTrim = Join-Path $work 'out-trimmed.iso'
    & $builder -InputIso $srcIso -OutputIso $outTrim -Engine oscdimg -Edition $Edition -TrimEditions -Verify
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $outTrim)) { throw 'TrimEditions oscdimg build failed' }
    $trimHash = Read-BuilderSha256 $outTrim
    $cases += @{ name = ($CaseLabel + '_oscdimg_trim_editions'); label = $CaseLabel; status = 'pass'; edition = $Edition; sha256 = $trimHash }
    Remove-Item -LiteralPath $outTrim -Force -ErrorAction SilentlyContinue

    $status = 'pass'
    Write-Output "[oscdimg-smoke] PASS (3 cases: standard, edition+drivers, trim-editions)"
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
            suite = if ($CaseLabel -eq 'synthetic') { 'windows-oscdimg-synthetic' } else { 'windows-oscdimg-build' }
            label = $CaseLabel
            status = $status
            output_iso_sha256 = $lastHash
            cases = $cases
            error = $errText
        } | ConvertTo-Json -Depth 5)
        [System.IO.File]::WriteAllText($JsonOut, $jsonText, (New-Object System.Text.UTF8Encoding($false)))
    }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
