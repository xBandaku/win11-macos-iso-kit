<#
.SYNOPSIS
  Builds a UEFI + BIOS bootable Win11-macOS-Edition ISO from an official Windows 11 x64 ISO.

.DESCRIPTION
  Injects iso-overlay\autounattend.xml and iso-overlay\sources\$OEM$\ into the source ISO.
  Primary engine: oscdimg.exe from the Windows ADK (-u2 -udfver102, UDF 1.02 bridge).
  Fallback engines: xorriso or genisoimage (for example from MSYS2 or Cygwin).
  Works on Windows PowerShell 5.1 and PowerShell 7+.

.EXAMPLE
  .\Build-Win11MacOSIso.ps1 -InputIso C:\ISO\Win11_x64.iso

.EXAMPLE
  .\Build-Win11MacOSIso.ps1 -InputIso C:\ISO\Win11_x64.iso -OutputIso C:\ISO\Win11-macOS-Edition.iso -NoPrompt -Verify
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateNotNullOrEmpty()]
    [string]$InputIso,

    [Parameter(Position = 1)]
    [string]$OutputIso,

    [string]$OverlayDir,

    [ValidateSet('auto', 'oscdimg', 'xorriso', 'genisoimage')]
    [string]$Engine = 'auto',

    [switch]$NoPrompt,

    [switch]$Verify,

    [ValidatePattern('^[A-Fa-f0-9]{64}$')]
    [string]$Sha256,

    [ValidatePattern('^[A-Za-z0-9._-]{1,20}$')]
    [string]$Username,

    [ValidatePattern('^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$')]
    [string]$Locale,

    [ValidateSet('dark', 'light')]
    [string]$Theme,

    [switch]$AgentControl,

    [switch]$NoAgentControl,

    [string]$DriversPath,

    [string]$Edition,

    [switch]$TrimEditions
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:KitRoot = Split-Path -Parent $PSScriptRoot
$script:Work = $null
$script:MountedImages = New-Object System.Collections.ArrayList
$script:EfiImageRel = 'efi\microsoft\boot\efisys.bin'
$script:VolumeLabel = 'WIN11_MACOS'

function Write-Log {
    param([string]$Message)
    Write-Host "[Build-Win11MacOSIso] $Message"
}

function Write-Warn2 {
    param([string]$Message)
    Write-Warning "[Build-Win11MacOSIso] $Message"
}

function Resolve-FullPath {
    param([string]$Path)
    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }
    return [System.IO.Path]::GetFullPath((Join-Path (Get-Location).ProviderPath $Path))
}

function Get-Sha256 {
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    try {
        $buf = New-Object byte[] (4 * 1024 * 1024)
        while (($read = $stream.Read($buf, 0, $buf.Length)) -gt 0) {
            [void]$sha.TransformBlock($buf, 0, $read, $null, 0)
        }
        [void]$sha.TransformFinalBlock($buf, 0, 0)
        return ([System.BitConverter]::ToString($sha.Hash).Replace('-', '').ToLowerInvariant())
    }
    finally {
        $stream.Dispose()
        $sha.Dispose()
    }
}

function Clear-ReadOnlyRecursive {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    Get-ChildItem -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.Attributes -band [System.IO.FileAttributes]::ReadOnly) {
            $_.Attributes = $_.Attributes -band (-bnot [System.IO.FileAttributes]::ReadOnly)
        }
    }
}

function Find-ChildCaseInsensitive {
    param([string]$Parent, [string]$Name)
    if (-not (Test-Path -LiteralPath $Parent -PathType Container)) { return $null }
    $hit = Get-ChildItem -LiteralPath $Parent -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ieq $Name } | Select-Object -First 1
    if ($hit) { return $hit.FullName }
    return $null
}

function Find-RelativeCaseInsensitive {
    param([string]$Root, [string]$RelativePath)
    $current = $Root
    foreach ($part in ($RelativePath -split '[\\/]')) {
        if ([string]::IsNullOrEmpty($part)) { continue }
        $current = Find-ChildCaseInsensitive -Parent $current -Name $part
        if (-not $current) { return $null }
    }
    return $current
}

function Find-Oscdimg {
    $cmd = Get-Command 'oscdimg.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    $roots = @()
    foreach ($pf in @(${env:ProgramFiles(x86)}, $env:ProgramFiles)) {
        if ($pf) { $roots += (Join-Path $pf 'Windows Kits') }
    }
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($kit in @('10', '11', '8.1')) {
            foreach ($arch in @('amd64', 'x86', 'arm64')) {
                $candidate = Join-Path $root (Join-Path $kit (Join-Path 'Assessment and Deployment Kit' (Join-Path 'Deployment Tools' (Join-Path $arch 'Oscdimg\oscdimg.exe'))))
                if (Test-Path -LiteralPath $candidate) { return $candidate }
            }
        }
    }
    return $null
}

function Find-SevenZip {
    foreach ($n in @('7z.exe', '7z')) {
        $cmd = Get-Command $n -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { return $cmd.Source }
    }
    foreach ($pf in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if (-not $pf) { continue }
        $candidate = Join-Path $pf '7-Zip\7z.exe'
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    return $null
}

function Find-OnPath {
    param([string]$Name)
    $c = Get-Command $Name -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $c) { $c = Get-Command ($Name + '.exe') -ErrorAction SilentlyContinue | Select-Object -First 1 }
    if ($c) { return $c.Source }
    return $null
}

function Select-Engine {
    param([string]$Requested)
    $oscdimg = Find-Oscdimg
    switch ($Requested) {
        'oscdimg' {
            if (-not $oscdimg) { throw 'oscdimg.exe requested but not found. Install the Windows ADK Deployment Tools, or use -Engine xorriso / genisoimage.' }
            return @{ Name = 'oscdimg'; Path = $oscdimg }
        }
        'xorriso' {
            $c = Find-OnPath 'xorriso'
            if (-not $c) { throw 'xorriso requested but not found on PATH.' }
            return @{ Name = 'xorriso'; Path = $c }
        }
        'genisoimage' {
            $c = Find-OnPath 'genisoimage'
            if (-not $c) { throw 'genisoimage requested but not found on PATH.' }
            return @{ Name = 'genisoimage'; Path = $c }
        }
        default {
            if ($oscdimg) { return @{ Name = 'oscdimg'; Path = $oscdimg } }
            foreach ($name in @('xorriso', 'genisoimage')) {
                $c = Find-OnPath $name
                if ($c) {
                    Write-Warn2 "oscdimg.exe not found; falling back to $name."
                    return @{ Name = $name; Path = $c }
                }
            }
            throw 'No ISO engine found. Install the Windows ADK Deployment Tools (oscdimg.exe), or put xorriso/genisoimage on PATH.'
        }
    }
}

function Expand-SourceIso {
    param([string]$Iso, [string]$Destination)
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    $extracted = $false
    try {
        Write-Log 'Mounting ISO with Mount-DiskImage'
        $image = Mount-DiskImage -ImagePath $Iso -PassThru -ErrorAction Stop
        [void]$script:MountedImages.Add($Iso)
        $volume = $null
        for ($i = 0; $i -lt 20 -and -not $volume; $i++) {
            $volume = $image | Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter } | Select-Object -First 1
            if (-not $volume) { Start-Sleep -Milliseconds 500 }
        }
        if (-not $volume) { throw 'Mounted ISO has no drive letter.' }
        $source = ('{0}:\' -f $volume.DriveLetter)
        Get-ChildItem -LiteralPath $source -Force | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination $Destination -Recurse -Force
        }
        $extracted = $true
    }
    catch {
        Write-Warn2 ("Mount-DiskImage extraction failed: {0}" -f $_.Exception.Message)
    }
    finally {
        if ($script:MountedImages -contains $Iso) {
            Dismount-DiskImage -ImagePath $Iso -ErrorAction SilentlyContinue | Out-Null
            [void]$script:MountedImages.Remove($Iso)
        }
    }

    if (-not $extracted) {
        $sevenZip = Find-SevenZip
        if (-not $sevenZip) { throw 'Could not extract the ISO. Mount-DiskImage failed and 7-Zip was not found.' }
        Write-Log 'Extracting ISO with 7-Zip'
        & $sevenZip 'x' '-y' '-bso0' '-bsp0' ('-o' + $Destination) $Iso | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "7-Zip failed to extract $Iso (exit $LASTEXITCODE)." }
    }
    Clear-ReadOnlyRecursive -Path $Destination
}

function Set-BuildParameters {
    param([string]$UnattendPath, [string]$KitJsonPath)
    $agent = ''
    if ($AgentControl) { $agent = 'true' }
    if ($NoAgentControl) { $agent = 'false' }
    if (-not ($Username -or $Locale -or $Theme -or $agent)) { return }

    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $xml = [System.IO.File]::ReadAllText($UnattendPath)

    if ($Username) {
        if ($xml.Contains('{{KIT_USERNAME}}')) {
            $xml = $xml.Replace('{{KIT_USERNAME}}', $Username)
        }
        else {
            $pattern = '(<LocalAccount\b[^>]*>.*?<Name>)[^<]*(</Name>)'
            $regex = New-Object System.Text.RegularExpressions.Regex($pattern, [System.Text.RegularExpressions.RegexOptions]::Singleline)
            if (-not $regex.IsMatch($xml)) { throw 'autounattend.xml has no <LocalAccount><Name> to set -Username.' }
            $xml = $regex.Replace($xml, ('${1}' + $Username + '${2}'), 1)
        }
    }

    if ($Locale) {
        if ($xml.Contains('{{KIT_LOCALE}}')) {
            $xml = $xml.Replace('{{KIT_LOCALE}}', $Locale)
        }
        else {
            $tags = 'SetupUILanguage|InputLocale|SystemLocale|UILanguage|UserLocale'
            $pattern = '(<(' + $tags + ')>)[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*(</\2>)'
            $regex = New-Object System.Text.RegularExpressions.Regex($pattern)
            if (-not $regex.IsMatch($xml)) { throw 'autounattend.xml has no locale elements to set -Locale.' }
            $xml = $regex.Replace($xml, ('${1}' + $Locale + '${4}'))
        }
    }
    [System.IO.File]::WriteAllText($UnattendPath, $xml, $utf8)

    if ($Theme -or $agent) {
        if (Test-Path -LiteralPath $KitJsonPath -PathType Leaf) {
            $raw = [System.IO.File]::ReadAllText($KitJsonPath)
            if ($Theme) { $raw = $raw.Replace('{{KIT_THEME}}', $Theme) }
            if ($agent) { $raw = $raw.Replace('{{KIT_AGENT_CONTROL}}', $agent) }
            $kit = $raw | ConvertFrom-Json
            if ($Theme) {
                if ($kit.PSObject.Properties['theme']) { $kit.theme = $Theme }
                else { $kit | Add-Member -NotePropertyName 'theme' -NotePropertyValue $Theme }
            }
            if ($agent) {
                $enabled = ($agent -eq 'true')
                if (-not $kit.PSObject.Properties['agentControl'] -or -not $kit.agentControl) {
                    $kit | Add-Member -NotePropertyName 'agentControl' -NotePropertyValue ([pscustomobject]@{ enabled = $enabled }) -Force
                }
                elseif ($kit.agentControl.PSObject.Properties['enabled']) { $kit.agentControl.enabled = $enabled }
                else { $kit.agentControl | Add-Member -NotePropertyName 'enabled' -NotePropertyValue $enabled }
            }
            [System.IO.File]::WriteAllText($KitJsonPath, ($kit | ConvertTo-Json -Depth 20), $utf8)
        }
        else {
            Write-Warn2 'kit.json not found in overlay; -Theme / -AgentControl / -NoAgentControl not applied.'
        }
    }
    Write-Log 'Build parameters applied to the temporary copy only.'
}

function Merge-Overlay {
    param([string]$Work, [string]$Overlay)
    $unattend = Join-Path $Overlay 'autounattend.xml'
    if (-not (Test-Path -LiteralPath $unattend -PathType Leaf)) { throw "Overlay is missing autounattend.xml: $unattend" }
    $unattendItem = Get-Item -LiteralPath $unattend -Force
    if ($unattendItem.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Overlay autounattend.xml is a reparse point; refusing to copy it.' }
    $kitRootForGuard = Split-Path -Parent $PSScriptRoot
    $baselineName = 'baseline-' + 'autounattend.xml'
    $signature = ('qa-test-only-' + 'baseline').ToLowerInvariant()
    $marker = ('baseline-first-' + 'logon.marker').ToLowerInvariant()
    $shutdownNote = ('first logon reached;' + ' shutting down').ToLowerInvariant()
    $shutdownCmd = [regex]::new('shutdown(?:[.]exe)?["'']?\s+["'']?/s\b', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $answerNames = @('autounattend.xml', 'unattend.xml', $baselineName)
    $findings = New-Object System.Collections.Generic.List[string]
    foreach ($item in @(Get-ChildItem -LiteralPath $kitRootForGuard -Recurse -Force -ErrorAction SilentlyContinue)) {
        $rel = $item.FullName.Substring($kitRootForGuard.Length).TrimStart('\', '/').Replace('\', '/')
        if ($rel -match '(^|/)(\.git|__pycache__|\.pytest_cache|artifacts|iso-cache|node_modules|\.venv)(/|$)') { continue }
        if ($rel -eq 'tests/fixtures/real-boot' -or $rel.StartsWith('tests/fixtures/real-boot/')) { continue }
        $base = $item.Name.ToLowerInvariant()
        $isLink = [bool]($item.Attributes -band [IO.FileAttributes]::ReparsePoint)
        if ($isLink) {
            if ($answerNames -contains $base) { $findings.Add("${rel}: symlinked answer file") }
            else { $findings.Add("${rel}: symlink or reparse point") }
            continue
        }
        if ($item.PSIsContainer) { continue }
        if ($base -eq $baselineName -and $rel -ne ('tests/ci/fixtures/' + $baselineName)) {
            $findings.Add("${rel}: test-only baseline answer file outside tests/ci/fixtures")
        }
        if ($rel.StartsWith('tests/ci/') -or $rel -eq 'checksums.sha256') { continue }
        $bytes = [IO.File]::ReadAllBytes($item.FullName)
        if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) { $text = [Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2) }
        elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) { $text = [Text.Encoding]::BigEndianUnicode.GetString($bytes, 2, $bytes.Length - 2) }
        elseif ($bytes.Length -ge 2 -and ($bytes[1] -eq 0 -or $bytes[0] -eq 0)) { $text = [Text.Encoding]::Unicode.GetString($bytes) }
        else { $text = [Text.Encoding]::UTF8.GetString($bytes) }
        $low = $text.ToLowerInvariant()
        if ($low.Contains($baselineName) -or $low.Contains($signature) -or $low.Contains($marker) -or $low.Contains($shutdownNote)) {
            $findings.Add("${rel}: test-only baseline content outside tests/ci")
        }
        if ($rel.StartsWith('iso-overlay/') -and $shutdownCmd.IsMatch($low)) {
            $findings.Add("${rel}: test-only baseline shutdown command in release answer file")
        }
    }
    $defaultOverlayPath = [IO.Path]::GetFullPath((Join-Path $kitRootForGuard 'iso-overlay')).TrimEnd('\', '/')
    $overlayRootItem = Get-Item -LiteralPath $Overlay -Force -ErrorAction Stop
    $overlayPath = [IO.Path]::GetFullPath($overlayRootItem.FullName).TrimEnd('\', '/')
    $pathComparison = [StringComparison]::Ordinal
    if ([IO.Path]::DirectorySeparatorChar -eq '\') { $pathComparison = [StringComparison]::OrdinalIgnoreCase }
    if (-not [string]::Equals($overlayPath, $defaultOverlayPath, $pathComparison)) {
        if ($overlayRootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            $findings.Add("overlay/.: symlink or reparse point")
        } else {
            $overlayItems = @(Get-ChildItem -LiteralPath $overlayRootItem.FullName -Recurse -Force -ErrorAction Stop)
            foreach ($overlayItem in $overlayItems) {
                $overlayRel = $overlayItem.FullName.Substring($overlayRootItem.FullName.Length).TrimStart('\', '/').Replace('\', '/')
                $label = 'overlay/' + $overlayRel
                $overlayBase = $overlayItem.Name.ToLowerInvariant()
                if ($overlayItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                    if ($answerNames -contains $overlayBase) { $findings.Add("${label}: symlinked answer file") }
                    else { $findings.Add("${label}: symlink or reparse point") }
                    continue
                }
                if ($overlayItem.PSIsContainer) { continue }
                if ($overlayBase -eq $baselineName) {
                    $findings.Add("${label}: test-only baseline answer file outside tests/ci/fixtures")
                }
                $overlayBytes = [IO.File]::ReadAllBytes($overlayItem.FullName)
                if ($overlayBytes.Length -ge 2 -and $overlayBytes[0] -eq 0xFF -and $overlayBytes[1] -eq 0xFE) { $overlayText = [Text.Encoding]::Unicode.GetString($overlayBytes, 2, $overlayBytes.Length - 2) }
                elseif ($overlayBytes.Length -ge 2 -and $overlayBytes[0] -eq 0xFE -and $overlayBytes[1] -eq 0xFF) { $overlayText = [Text.Encoding]::BigEndianUnicode.GetString($overlayBytes, 2, $overlayBytes.Length - 2) }
                elseif ($overlayBytes.Length -ge 2 -and ($overlayBytes[1] -eq 0 -or $overlayBytes[0] -eq 0)) { $overlayText = [Text.Encoding]::Unicode.GetString($overlayBytes) }
                else { $overlayText = [Text.Encoding]::UTF8.GetString($overlayBytes) }
                $overlayLow = $overlayText.ToLowerInvariant()
                if ($overlayLow.Contains($baselineName) -or $overlayLow.Contains($signature) -or $overlayLow.Contains($marker) -or $overlayLow.Contains($shutdownNote)) {
                    $findings.Add("${label}: test-only baseline content outside tests/ci")
                }
                if ($shutdownCmd.IsMatch($overlayLow)) {
                    $findings.Add("${label}: test-only baseline shutdown command in release answer file")
                }
            }
        }
    }
    if ($findings.Count -gt 0) {
        throw ('Test-only baseline answer file guard failed: ' + ($findings -join '; '))
    }
    $overlayOem = Join-Path $Overlay 'sources\$OEM$'
    if (-not (Test-Path -LiteralPath $overlayOem -PathType Container)) { throw "Overlay is missing sources\`$OEM`$: $overlayOem" }

    Copy-Item -LiteralPath $unattend -Destination (Join-Path $Work 'autounattend.xml') -Force

    $sources = Find-RelativeCaseInsensitive -Root $Work -RelativePath 'sources'
    if (-not $sources) {
        $sources = Join-Path $Work 'sources'
        New-Item -ItemType Directory -Path $sources -Force | Out-Null
    }
    $destOem = Find-ChildCaseInsensitive -Parent $sources -Name '$OEM$'
    if ($destOem) {
        Write-Log 'Source ISO already has sources\$OEM$; merging without deleting existing content.'
    }
    else {
        $destOem = Join-Path $sources '$OEM$'
        New-Item -ItemType Directory -Path $destOem -Force | Out-Null
    }
    Get-ChildItem -LiteralPath $overlayOem -Force | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination $destOem -Recurse -Force
    }
    Clear-ReadOnlyRecursive -Path $destOem

    $kitJson = Find-RelativeCaseInsensitive -Root $destOem -RelativePath '$1\Win11MacOS\kit.json'
    if (-not $kitJson) { $kitJson = Join-Path $destOem '$1\Win11MacOS\kit.json' }
    Set-BuildParameters -UnattendPath (Join-Path $Work 'autounattend.xml') -KitJsonPath $kitJson
}

function Test-LargeFile {
    param([string]$Path)
    $big = Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Length -gt 4294967295 } | Select-Object -First 1
    return [bool]$big
}

function Invoke-Repack {
    param([hashtable]$SelectedEngine, [string]$Work, [string]$Out)
    if (Test-Path -LiteralPath $Out) { Remove-Item -LiteralPath $Out -Force }
    $efi = Join-Path $Work $script:EfiImageRel
    $bios = Join-Path $Work 'boot\etfsboot.com'
    $efiRel = $script:EfiImageRel -replace '\\', '/'

    switch ($SelectedEngine.Name) {
        'oscdimg' {
            # DESIGN.md 4.3. Boot image paths are quoted so directories with spaces work.
            $bootData = '-bootdata:2#p0,e,b"{0}"#pEF,e,b"{1}"' -f $bios, $efi
            $oscdimgArgs = @('-m', '-o', '-u2', '-udfver102', ('-l' + $script:VolumeLabel), $bootData, $Work, $Out)
            Write-Log ("oscdimg.exe " + ($oscdimgArgs -join ' '))
            & $SelectedEngine.Path @oscdimgArgs
            if ($LASTEXITCODE -ne 0) { throw "oscdimg.exe failed (exit $LASTEXITCODE)." }
        }
        'genisoimage' {
            $genArgs = @('-o', $Out, '-iso-level', '3', '-udf')
            if (Test-LargeFile -Path $Work) {
                $genArgs += '-allow-limited-size'
                Write-Log 'File larger than 4 GB detected; adding -allow-limited-size.'
            }
            # Never pass -eltorito-platform efi to genisoimage (DESIGN.md 1.4).
            $genArgs += @('-J', '-joliet-long', '-r', '-V', $script:VolumeLabel,
                '-b', 'boot/etfsboot.com', '-no-emul-boot', '-boot-load-size', '8',
                '-eltorito-alt-boot', '-e', $efiRel, '-no-emul-boot',
                $Work)
            & $SelectedEngine.Path @genArgs
            if ($LASTEXITCODE -ne 0) { throw "genisoimage failed (exit $LASTEXITCODE)." }
        }
        'xorriso' {
            Write-Warn2 'xorriso fallback: output is ISO9660 level 3 without a UDF bridge.'
            $xorArgs = @('-as', 'mkisofs', '-o', $Out, '-iso-level', '3', '-J', '-joliet-long', '-r',
                '-V', $script:VolumeLabel,
                '-b', 'boot/etfsboot.com', '-no-emul-boot', '-boot-load-size', '8',
                '-eltorito-alt-boot', '-e', $efiRel, '-no-emul-boot',
                $Work)
            & $SelectedEngine.Path @xorArgs
            if ($LASTEXITCODE -ne 0) { throw "xorriso failed (exit $LASTEXITCODE)." }
        }
    }
    if (-not (Test-Path -LiteralPath $Out -PathType Leaf)) { throw 'The repacker produced no output.' }
}

function Test-OutputIso {
    param([string]$Out, [string]$ReferenceWork, [string]$Overlay, [string]$EngineName)
    $problems = 0
    $verifyDir = Join-Path ([System.IO.Path]::GetTempPath()) ('win11macos-verify-' + [guid]::NewGuid().ToString('N'))
    try {
        Expand-SourceIso -Iso $Out -Destination $verifyDir

        $unattend = Find-RelativeCaseInsensitive -Root $verifyDir -RelativePath 'autounattend.xml'
        if ($unattend) {
            Write-Log 'autounattend.xml present in ISO.'
            if ($ReferenceWork) {
                if ((Get-Sha256 $unattend) -eq (Get-Sha256 (Join-Path $ReferenceWork 'autounattend.xml'))) {
                    Write-Log 'autounattend.xml checksum matches the injected copy.'
                }
                else { Write-Warn2 'autounattend.xml checksum differs from the injected copy.'; $problems++ }
            }
            try { $parsed = [xml](Get-Content -LiteralPath $unattend -Raw); Write-Log 'autounattend.xml is well-formed XML.' }
            catch { Write-Warn2 'autounattend.xml is not well-formed XML.'; $problems++ }
        }
        else { Write-Warn2 'autounattend.xml missing from ISO.'; $problems++ }

        $oem = Find-RelativeCaseInsensitive -Root $verifyDir -RelativePath 'sources\$OEM$'
        if ($oem) {
            Write-Log 'sources\$OEM$ present in ISO.'
            if (-not (Find-RelativeCaseInsensitive -Root $oem -RelativePath '$$\Setup\Scripts\SetupComplete.cmd')) {
                Write-Warn2 'SetupComplete.cmd missing under sources\$OEM$\$$\Setup\Scripts.'; $problems++
            }
            if (-not (Find-RelativeCaseInsensitive -Root $oem -RelativePath '$1\Win11MacOS')) {
                Write-Warn2 'sources\$OEM$\$1\Win11MacOS missing.'; $problems++
            }
            $overlayOem = Join-Path $Overlay 'sources\$OEM$'
            if (Test-Path -LiteralPath $overlayOem -PathType Container) {
                $mismatch = 0
                $files = @(Get-ChildItem -LiteralPath $overlayOem -Recurse -File -Force)
                foreach ($f in $files) {
                    $rel = $f.FullName.Substring($overlayOem.Length).TrimStart('\')
                    $target = Join-Path $oem $rel
                    if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
                        Write-Warn2 "Missing in ISO: sources\`$OEM`$\$rel"; $mismatch++
                    }
                    elseif ((Get-Sha256 $f.FullName) -ne (Get-Sha256 $target)) {
                        Write-Warn2 "Checksum differs in ISO: sources\`$OEM`$\$rel"; $mismatch++
                    }
                }
                if ($mismatch -eq 0) { Write-Log ("All {0} overlay `$OEM`$ files present with matching checksums." -f $files.Count) }
                elseif ($Theme -or $AgentControl -or $NoAgentControl) {
                    Write-Warn2 "$mismatch overlay `$OEM`$ file(s) differ (expected for kit.json when -Theme / -AgentControl / -NoAgentControl is used)."
                }
                else { $problems += $mismatch }
            }
        }
        else { Write-Warn2 'sources\$OEM$ missing from ISO.'; $problems++ }

        if ($ReferenceWork) {
            foreach ($img in @('install.wim', 'install.esd')) {
                $a = Find-RelativeCaseInsensitive -Root $ReferenceWork -RelativePath "sources\$img"
                if (-not $a) { continue }
                $b = Find-RelativeCaseInsensitive -Root $verifyDir -RelativePath "sources\$img"
                if (-not $b) { Write-Warn2 "sources\$img missing from output ISO."; $problems++ }
                elseif ((Get-Item -LiteralPath $a).Length -eq (Get-Item -LiteralPath $b).Length) {
                    Write-Log ("sources\$img size preserved ({0} bytes)." -f (Get-Item -LiteralPath $b).Length)
                }
                else { Write-Warn2 "sources\$img size changed."; $problems++ }
            }
        }

        foreach ($boot in @('boot\etfsboot.com', $script:EfiImageRel)) {
            if (-not (Find-RelativeCaseInsensitive -Root $verifyDir -RelativePath $boot)) {
                Write-Warn2 "Boot image missing from output ISO: $boot"; $problems++
            }
        }
    }
    finally {
        if (Test-Path -LiteralPath $verifyDir) {
            Clear-ReadOnlyRecursive -Path $verifyDir
            Remove-Item -LiteralPath $verifyDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    $xorriso = Find-OnPath 'xorriso'
    if ($xorriso) {
        $report = (& $xorriso '-indev' $Out '-report_el_torito' 'plain' 2>&1 | Out-String)
        if ($report -match 'El Torito boot img :\s+1\s+BIOS') { Write-Log 'El Torito image 1: BIOS OK.' }
        else { Write-Warn2 'El Torito BIOS boot entry missing.'; $problems++ }
        if ($report -match 'El Torito boot img :\s+2\s+UEFI') { Write-Log 'El Torito image 2: UEFI OK.' }
        else { Write-Warn2 'El Torito UEFI boot entry missing.'; $problems++ }
    }
    else {
        Write-Log 'xorriso not available; El Torito catalog not inspected. Boot images were checked for presence. Test booting in a VM (BIOS and UEFI).'
    }

    $stream = [System.IO.File]::OpenRead($Out)
    try {
        $length = [int][Math]::Min($stream.Length, 1048576)
        $buffer = New-Object byte[] $length
        [void]$stream.Read($buffer, 0, $length)
    }
    finally { $stream.Dispose() }
    $ascii = [System.Text.Encoding]::ASCII.GetString($buffer)
    if ($ascii.Contains('NSR02')) { Write-Log 'UDF bridge present (NSR02 descriptor).' }
    elseif ($EngineName -eq 'xorriso') { Write-Warn2 'No UDF bridge (expected for the xorriso fallback).' }
    else { Write-Warn2 'No UDF bridge detected.'; $problems++ }

    return $problems
}


# ---------------------------------------------------------------------------
# v1.2 feature 13: driver drop-in folder -> $WinPEDriver$ at the ISO root.
# Drivers are only copied there. install.wim and boot.wim are never modified.
# ---------------------------------------------------------------------------

$script:DriverPayloadExtensions = @(
    '.inf', '.sys', '.cat', '.dll', '.bin', '.ini', '.dat', '.exe', '.txt',
    '.xml', '.json', '.cab', '.mof', '.pnf', '.din', '.vp', '.vxd', '.drv',
    '.ocx', '.cpl', '.mui', '.nls', '.efi', '.rom', '.hex', '.fw', '.sig',
    '.cer', '.man', '.mum'
)

function Test-PathInside {
    param([string]$Root, [string]$Path)
    $cmp = [System.StringComparison]::OrdinalIgnoreCase
    if ($PSVersionTable.PSVersion.Major -ge 6 -and -not $IsWindows) { $cmp = [System.StringComparison]::Ordinal }
    $rootFull = [System.IO.Path]::GetFullPath($Root).TrimEnd([char[]]@('/', '\'))
    $pathFull = [System.IO.Path]::GetFullPath($Path).TrimEnd([char[]]@('/', '\'))
    if ([string]::Equals($rootFull, $pathFull, $cmp)) { return $true }
    return $pathFull.StartsWith($rootFull + [System.IO.Path]::DirectorySeparatorChar, $cmp)
}

function Resolve-LinkTargetPath {
    param([System.IO.FileSystemInfo]$Item)
    $target = $null
    try { $target = $Item.ResolveLinkTarget($true) } catch { $target = $null }
    if ($target) { return $target.FullName }
    $t = @($Item.Target) | Select-Object -First 1
    if (-not $t) { return $null }
    if (-not [System.IO.Path]::IsPathRooted($t)) { $t = Join-Path $Item.Parent.FullName $t }
    try { return (Resolve-Path -LiteralPath $t -ErrorAction Stop).ProviderPath } catch { return $null }
}

function Get-DriverFolderScan {
    param([string]$Root)
    $rootItem = Get-Item -LiteralPath $Root -Force
    $rootFull = $rootItem.FullName
    if ($rootItem.LinkType) {
        $resolved = Resolve-LinkTargetPath -Item $rootItem
        if ($resolved) { $rootFull = $resolved }
    }
    $scan = [pscustomobject]@{
        Files = New-Object System.Collections.ArrayList
        Dirs = New-Object System.Collections.ArrayList
        InfCount = 0
        TotalBytes = [long]0
        Odd = New-Object System.Collections.ArrayList
    }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    $stack = New-Object System.Collections.Stack
    $stack.Push(@{ Rel = ''; Path = $rootFull })
    while ($stack.Count -gt 0) {
        $cur = $stack.Pop()
        if (-not $seen.Add([string]$cur.Path)) { throw "-DriversPath contains a symlink loop at: $(if ($cur.Rel) { $cur.Rel } else { '.' })" }
        $entries = @(Get-ChildItem -LiteralPath $cur.Path -Force -ErrorAction Stop | Sort-Object Name)
        foreach ($e in $entries) {
            $rel = if ($cur.Rel) { $cur.Rel + '/' + $e.Name } else { $e.Name }
            if (($rel -split '/') -contains '..') { throw "-DriversPath contains a path traversal component: $rel" }
            $isLink = [bool]$e.LinkType
            $realPath = $e.FullName
            $isDir = $e.PSIsContainer
            if ($isLink) {
                $realPath = Resolve-LinkTargetPath -Item $e
                if (-not $realPath -or -not (Test-Path -LiteralPath $realPath)) { throw "-DriversPath contains a broken symlink: $rel" }
                if (-not (Test-PathInside -Root $rootFull -Path $realPath)) { throw "-DriversPath contains a symlink that escapes the folder: $rel -> $(@($e.Target) -join ',')" }
                $isDir = (Get-Item -LiteralPath $realPath -Force).PSIsContainer
            }
            elseif (($e.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -and ($PSVersionTable.PSVersion.Major -lt 6 -or $IsWindows)) {
                throw "-DriversPath contains an unsupported reparse point: $rel"
            }
            if ($isDir) {
                [void]$scan.Dirs.Add($rel)
                $stack.Push(@{ Rel = $rel; Path = $realPath })
            }
            else {
                $len = (Get-Item -LiteralPath $realPath -Force).Length
                [void]$scan.Files.Add([pscustomobject]@{ Rel = $rel; Source = $realPath })
                $scan.TotalBytes += $len
                $ext = [System.IO.Path]::GetExtension($e.Name).ToLowerInvariant()
                if ($ext -eq '.inf') { $scan.InfCount++ }
                elseif ($script:DriverPayloadExtensions -notcontains $ext) { [void]$scan.Odd.Add($rel) }
            }
        }
    }
    return $scan
}

function Test-DriversPath {
    if (-not $DriversPath) { return $null }
    if (-not (Test-Path -LiteralPath $DriversPath)) { throw "-DriversPath folder not found: $DriversPath" }
    if (-not (Test-Path -LiteralPath $DriversPath -PathType Container)) { throw "-DriversPath is not a folder: $DriversPath" }
    $full = (Resolve-Path -LiteralPath $DriversPath).ProviderPath
    $scan = Get-DriverFolderScan -Root $full
    if ($scan.InfCount -eq 0) { throw "-DriversPath folder contains no .inf file: $full" }
    if ($scan.Odd.Count -gt 0) {
        $shown = (@($scan.Odd) | Select-Object -First 10) -join ', '
        if ($scan.Odd.Count -gt 10) { $shown += ' ...' }
        Write-Warn2 ("-DriversPath contains {0} file(s) that are not typical driver payloads: {1}" -f $scan.Odd.Count, $shown)
    }
    Write-Log ("Drivers folder OK: {0} .inf file(s), {1} file(s), {2} bytes in {3}" -f $scan.InfCount, $scan.Files.Count, $scan.TotalBytes, $full)
    return $scan
}

function Copy-DriversToWinPEDriver {
    param([string]$Work, $Scan)
    if (-not $Scan) { return }
    $dest = Join-Path $Work '$WinPEDriver$'
    $existing = Find-ChildCaseInsensitive -Parent $Work -Name '$WinPEDriver$'
    if ($existing) {
        if (-not (Test-Path -LiteralPath $existing -PathType Container)) { throw '$WinPEDriver$ exists in the source ISO but is not a folder.' }
        $dest = $existing
        Write-Log 'Source ISO already has $WinPEDriver$; merging without deleting existing content.'
    }
    else {
        New-Item -ItemType Directory -Path $dest -Force | Out-Null
    }
    foreach ($d in $Scan.Dirs) {
        $p = Join-Path $dest ($d -replace '/', [string][System.IO.Path]::DirectorySeparatorChar)
        if (-not (Test-Path -LiteralPath $p -PathType Container)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
    }
    foreach ($f in $Scan.Files) {
        $p = Join-Path $dest ($f.Rel -replace '/', [string][System.IO.Path]::DirectorySeparatorChar)
        if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force }
        Copy-Item -LiteralPath $f.Source -Destination $p -Force
    }
    Write-Log ("Copied drivers to `$WinPEDriver`$: {0} .inf file(s), {1} file(s), {2} bytes" -f $Scan.InfCount, $Scan.Files.Count, $Scan.TotalBytes)
}

# ---------------------------------------------------------------------------
# v1.2 feature 14: edition selection and optional single-edition trim.
# ---------------------------------------------------------------------------

function Find-Wimlib {
    return (Find-OnPath 'wimlib-imagex')
}

function Invoke-Native {
    param([string]$Exe, [string[]]$Arguments)
    $out = & $Exe @Arguments 2>&1
    return @{ Code = $LASTEXITCODE; Text = (($out | ForEach-Object { "$_" }) -join "`n") }
}

function ConvertFrom-WimXmlText {
    param([string]$Text)
    $i = $Text.IndexOf('<WIM')
    if ($i -lt 0) { throw 'Could not read the WIM XML metadata.' }
    $doc = New-Object System.Xml.XmlDocument
    $doc.XmlResolver = $null
    $doc.LoadXml($Text.Substring($i).Trim([char]0, [char]0xFEFF, [char]13, [char]10, [char]32))
    return $doc
}

function ConvertTo-ImageVersion {
    # Get-WindowsImage on Windows returns Version as a string; other providers may
    # return [version]. Always return a normalized four-part [version].
    # An omitted Build or Revision (-1 in System.Version) is treated as 0, so
    # "10.0.26100" and "10.0.26100.0" are equal.
    param(
        [AllowNull()][object]$Value,
        [object]$Index = '?',
        [AllowEmptyString()][string]$Name = ''
    )
    $parsed = $null
    $raw = '<null>'
    $success = $false
    if ($Value -is [System.Management.Automation.PSObject] -and $null -ne $Value) {
        $Value = $Value.PSObject.BaseObject
    }
    if ($null -ne $Value) {
        if ($Value -is [version]) {
            $parsed = $Value
            $success = $true
        }
        else {
            try {
                if ($Value -is [string]) { $raw = $Value }
                else { $raw = [string]$Value }
                $candidate = $null
                $success = [version]::TryParse($raw.Trim(), [ref]$candidate)
                if ($success) { $parsed = $candidate }
            }
            catch { $success = $false }
        }
    }
    if (-not $success -or $null -eq $parsed) {
        throw "Install image index $Index ('$Name') reported an unparseable Version '$raw'."
    }
    if ($parsed.Build -lt 0 -or $parsed.Revision -lt 0) {
        $buildPart = [int]$parsed.Build
        $revisionPart = [int]$parsed.Revision
        if ($buildPart -lt 0) { $buildPart = 0 }
        if ($revisionPart -lt 0) { $revisionPart = 0 }
        $parsed = New-Object System.Version($parsed.Major, $parsed.Minor, $buildPart, $revisionPart)
    }
    return $parsed
}

function Add-NormalizedWimVersion {
    # Collapse structured wimlib XML and dotted version metadata into one normalized
    # string field. Images that contain no version metadata remain without that field.
    param([hashtable]$Fields, [System.Xml.XmlElement]$Image)
    $rootKey = 'WINDOWS/VERSION'
    $parts = @('MAJOR', 'MINOR', 'BUILD', 'SPBUILD')
    $present = $Fields.ContainsKey($rootKey)
    foreach ($part in $parts) {
        if ($Fields.ContainsKey("$rootKey/$part")) { $present = $true }
    }
    if (-not $present) { return }

    $index = $Image.GetAttribute('INDEX')
    $name = ''
    $nameNode = $Image.SelectSingleNode('NAME')
    if ($nameNode) { $name = $nameNode.InnerText }

    $raw = $null
    if ($Fields.ContainsKey($rootKey)) {
        $raw = [string]$Fields[$rootKey]
        $Fields.Remove($rootKey)
    }
    else {
        $values = New-Object System.Collections.ArrayList
        $gap = $false
        $bad = $false
        foreach ($part in $parts) {
            $key = "$rootKey/$part"
            if ($Fields.ContainsKey($key)) {
                $text = [string]$Fields[$key]
                $Fields.Remove($key)
                if ($gap -or $text -notmatch '^[0-9]+$') { $bad = $true }
                [void]$values.Add($text)
            }
            else { $gap = $true }
        }
        $raw = $values -join '.'
        if ($bad) {
            $node = $Image.SelectSingleNode('WINDOWS/VERSION')
            $shown = $raw
            if ($node) { $shown = $node.OuterXml }
            throw "Install image index $index ('$name') reported an unparseable Version '$shown'."
        }
    }
    $Fields[$rootKey] = (ConvertTo-ImageVersion -Value $raw -Index $index -Name $name).ToString()
}

function Get-ImageProp {
    # Safe access to DISM image objects under StrictMode.
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory = $true)][string]$Name,
        [switch]$Required,
        [string]$Context = ''
    )
    $prop = $null
    if ($null -ne $InputObject) { $prop = $InputObject.PSObject.Properties[$Name] }
    if ($null -eq $prop) {
        if ($Required) { throw "Missing required image property '$Name'$Context." }
        return $null
    }
    if ($prop.Value -is [System.Array]) { return ,$prop.Value }
    return $prop.Value
}

function Format-ImageRawValue {
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return '<null>' }
    if ($Value -is [System.Array]) {
        $items = @(foreach ($item in $Value) {
            if ($null -eq $item) { '<null>' } else { [string]$item }
        })
        return '[' + ($items -join ', ') + ']'
    }
    return [string]$Value
}

function ConvertTo-ImageUInt64 {
    param([AllowNull()][object]$Value, [string]$Field, [string]$Context = '')
    if ($null -eq $Value -or [string]$Value -eq '') { return $null }
    $text = ''
    if ($Value -is [System.Enum]) {
        $text = [System.Convert]::ToString($Value, [System.Globalization.CultureInfo]::InvariantCulture)
        try { $text = [System.Convert]::ToUInt64($Value).ToString([System.Globalization.CultureInfo]::InvariantCulture) }
        catch { throw "Invalid $Field value '$(Format-ImageRawValue $Value)'$Context." }
    }
    elseif ($Value -is [string]) { $text = $Value.Trim() }
    elseif ($Value -is [byte] -or $Value -is [uint16] -or $Value -is [uint32] -or $Value -is [uint64] -or
            $Value -is [sbyte] -or $Value -is [int16] -or $Value -is [int32] -or $Value -is [int64]) {
        $text = [System.Convert]::ToString($Value, [System.Globalization.CultureInfo]::InvariantCulture)
    }
    $number = [uint64]0
    if ($text -notmatch '^[0-9]+$' -or -not [uint64]::TryParse($text, [System.Globalization.NumberStyles]::None, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$number)) {
        throw "Invalid $Field value '$(Format-ImageRawValue $Value)'$Context; expected a non-negative integer."
    }
    return $number.ToString([System.Globalization.CultureInfo]::InvariantCulture)
}

function ConvertTo-ImageArchitecture {
    # WIM WINDOWS/ARCH and DISM Architecture use the same numeric codes.
    param([AllowNull()][object]$Value, [string]$Context = '')
    if ($null -eq $Value -or [string]$Value -eq '') { return $null }
    if ($Value -is [string]) {
        switch ($Value.Trim().ToLowerInvariant()) {
            'x86' { return '0' }
            'arm' { return '5' }
            'ia64' { return '6' }
            { $_ -in @('amd64', 'x64', 'x86_64') } { return '9' }
            'arm64' { return '12' }
        }
    }
    return (ConvertTo-ImageUInt64 -Value $Value -Field 'Architecture' -Context $Context)
}

function Get-ImageDefaultLanguage {
    # Null or empty Languages means no language metadata; the caller omits LANGUAGES.
    # If exactly one language exists and the default index is missing or null, index 0
    # is the only possible choice. Use it (the caller issues a warning), because real
    # DISM data can be sparse. All other missing or invalid indexes fail.
    param([AllowNull()][object]$InputObject, [string]$Context = '')
    $languages = Get-ImageProp $InputObject 'Languages'
    $index = Get-ImageProp $InputObject 'DefaultLanguageIndex'
    $indexText = Format-ImageRawValue $index
    if ($null -ne $InputObject -and $null -eq $InputObject.PSObject.Properties['DefaultLanguageIndex']) {
        $indexText = '<missing>'
    }
    $errorText = "Install image$Context reported invalid language metadata: Languages=$(Format-ImageRawValue $languages), DefaultLanguageIndex=$indexText."
    if ($null -eq $languages) { return $null }
    if ($languages -is [string]) {
        if ([string]::IsNullOrWhiteSpace($languages)) { throw $errorText }
        $list = @($languages)
    }
    elseif ($languages -is [System.Collections.IEnumerable]) {
        $list = @($languages)
    }
    else {
        throw $errorText
    }
    if ($list.Count -eq 0) { return $null }
    foreach ($language in $list) {
        if ($language -isnot [string] -or [string]::IsNullOrWhiteSpace($language)) { throw $errorText }
    }
    if ($null -eq $index -and $list.Count -eq 1) { return [string]$list[0] }
    $integral = $index -is [byte] -or $index -is [sbyte] -or $index -is [int16] -or $index -is [uint16] -or
                $index -is [int32] -or $index -is [uint32] -or $index -is [int64] -or $index -is [uint64]
    if (-not $integral) { throw $errorText }
    if ($index -lt 0 -or [decimal]$index -ge $list.Count) { throw $errorText }
    return [string]$list[[int]$index]
}

function Add-NormalizedWimNumbers {
    # Normalize architecture and byte/file counts for both DISM-derived and wimlib XML.
    param([hashtable]$Fields, [System.Xml.XmlElement]$Image)
    $context = " for image index $($Image.GetAttribute('INDEX'))"
    foreach ($key in @('DIRCOUNT', 'FILECOUNT', 'TOTALBYTES', 'HARDLINKBYTES', 'WINDOWS/VERSION/SPLEVEL')) {
        if ($Fields.ContainsKey($key) -and $Fields[$key] -ne '') {
            $Fields[$key] = ConvertTo-ImageUInt64 -Value $Fields[$key] -Field $key -Context $context
        }
    }
    if ($Fields.ContainsKey('WINDOWS/ARCH') -and $Fields['WINDOWS/ARCH'] -ne '') {
        $Fields['WINDOWS/ARCH'] = ConvertTo-ImageArchitecture -Value $Fields['WINDOWS/ARCH'] -Context $context
    }
}

function Write-ImageMetadataWarning {
    param(
        [string]$ImagePath,
        [object]$ImageIndex,
        [AllowEmptyString()][string]$ImageName,
        [string]$Field,
        [string]$Message
    )
    # A trimmed export lives beside the source as .trim-<file> and becomes index 1.
    # Key by the normalized file, image name and field so repeated reads warn only once.
    $full = [System.IO.Path]::GetFullPath($ImagePath)
    $dir = [System.IO.Path]::GetDirectoryName($full)
    $leaf = [System.IO.Path]::GetFileName($full)
    if ($leaf.StartsWith('.trim-')) { $leaf = $leaf.Substring(6) }
    $key = (Join-Path $dir $leaf) + '|' + $ImageName + '|' + $Field
    if ($null -eq (Get-Variable -Name ImageMetadataWarnings -Scope Script -ValueOnly -ErrorAction SilentlyContinue)) {
        $script:ImageMetadataWarnings = @{}
    }
    if ($script:ImageMetadataWarnings.ContainsKey($key)) { return }
    $script:ImageMetadataWarnings[$key] = $true
    $text = "Install image index $ImageIndex ('$ImageName'): $Message"
    Write-Warning "[Build-Win11MacOSIso] $text"
    Write-Log "WARNING: $text"
}

function Get-RequiredImageIdentity {
    param(
        [AllowNull()][object]$InputObject,
        [string]$Name,
        [string]$Context = ''
    )
    $value = Get-ImageProp $InputObject $Name -Required -Context $Context
    if ($null -eq $value -or ([string]$value).Trim() -eq '') {
        throw "Missing required image property '$Name'$Context; value is '$(Format-ImageRawValue $value)'."
    }
    return $value
}

function Get-OptionalImageProp {
    # Optional metadata that is absent, null or empty is omitted after one warning.
    # Numeric zero remains a valid value. Invalid non-empty values are rejected by the converters.
    param(
        [AllowNull()][object]$InputObject,
        [string]$Name,
        [string]$ImagePath,
        [object]$ImageIndex,
        [AllowEmptyString()][string]$ImageName
    )
    $value = Get-ImageProp $InputObject $Name
    if ($null -eq $value -or ($value -is [string] -and $value.Trim() -eq '')) {
        Write-ImageMetadataWarning -ImagePath $ImagePath -ImageIndex $ImageIndex -ImageName $ImageName -Field $Name -Message "optional metadata '$Name' is missing; omitting it."
        return $null
    }
    return $value
}

function Remove-EmptyOptionalWimFields {
    # Apply identical normalization to both sides of trim verification.
    # If an optional field is present on only one side, it remains a mismatch.
    param([hashtable]$Fields)
    foreach ($key in @('DESCRIPTION', 'DIRCOUNT', 'FILECOUNT', 'TOTALBYTES', 'WINDOWS/EDITIONID', 'WINDOWS/ARCH', 'WINDOWS/INSTALLATIONTYPE', 'WINDOWS/PRODUCTTYPE', 'WINDOWS/VERSION', 'WINDOWS/VERSION/MAJOR', 'WINDOWS/VERSION/MINOR', 'WINDOWS/VERSION/BUILD', 'WINDOWS/VERSION/SPBUILD', 'WINDOWS/VERSION/SPLEVEL')) {
        if ($Fields.ContainsKey($key) -and [string]$Fields[$key] -eq '') { $Fields.Remove($key) }
    }
    $languageKeys = @($Fields.Keys | Where-Object { $_ -eq 'WINDOWS/LANGUAGES' -or $_.StartsWith('WINDOWS/LANGUAGES/') })
    $hasLanguage = $false
    foreach ($key in $languageKeys) {
        if ([string]$Fields[$key] -ne '') { $hasLanguage = $true }
    }
    if (-not $hasLanguage) {
        foreach ($key in $languageKeys) { $Fields.Remove($key) }
    }
}

function Test-WimDumpEnabled {
    # Diagnostics run in CI ($env:CI) or when the builder is started with -Verbose.
    if ($env:CI) { return $true }
    if ($VerbosePreference -ne 'SilentlyContinue') { return $true }
    return $false
}

function ConvertTo-WimDumpValue {
    # Metadata only. Byte arrays are recorded by length, never by content.
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) { return $Value.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture) }
    if ($Value -is [byte[]]) { return ('<bytes:{0}>' -f $Value.Length) }
    if ($Value -is [System.Array]) {
        $items = New-Object System.Collections.ArrayList
        foreach ($item in $Value) { [void]$items.Add((ConvertTo-WimDumpValue $item)) }
        return ,$items.ToArray()
    }
    if ($Value -is [enum]) { return [string]$Value }
    if ($Value -is [string] -or $Value -is [bool] -or $Value -is [char]) { return $Value }
    if ($Value -is [ValueType]) { return $Value }
    return [string]$Value
}

function Get-WimDumpProperties {
    param([AllowNull()][object]$InputObject)
    $rows = New-Object System.Collections.ArrayList
    if ($null -eq $InputObject) { return ,$rows.ToArray() }
    foreach ($prop in $InputObject.PSObject.Properties) {
        $value = $prop.Value
        $typeName = '<null>'
        if ($null -ne $value) { $typeName = $value.GetType().FullName }
        [void]$rows.Add([ordered]@{
            name = [string]$prop.Name
            type = $typeName
            value = (ConvertTo-WimDumpValue $value)
        })
    }
    return ,$rows.ToArray()
}

function Write-WimMetadataDump {
    # Writes <kit root>/logs/wim-dump-<stage>.json. Stage is "source", or "export"
    # for the trimmed copy named .trim-<file>. Never fails the build.
    param([string]$Path)
    if (-not (Test-WimDumpEnabled)) { return }
    try {
        $leaf = [System.IO.Path]::GetFileName($Path)
        $stage = 'source'
        if ($leaf.StartsWith('.trim-')) { $stage = 'export' }
        $kit = Get-Variable -Name KitRoot -Scope Script -ValueOnly -ErrorAction SilentlyContinue
        if (-not $kit) { $kit = Split-Path -Parent $PSScriptRoot }
        $logDir = Join-Path $kit 'logs'
        if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
        $outFile = Join-Path $logDir ("wim-dump-$stage.json")
        $record = [ordered]@{
            stage = $stage
            file = $leaf
            provider = ''
            images = @()
        }
        $images = New-Object System.Collections.ArrayList
        $wimlib = Find-Wimlib
        if ($wimlib) {
            $record.provider = 'wimlib'
            $doc = Get-WimXmlDocument -Path $Path
            foreach ($img in $doc.DocumentElement.SelectNodes('IMAGE')) {
                $fields = Get-WimMetadataFields -Image $img
                $ordered = [ordered]@{}
                foreach ($k in @($fields.Keys | Sort-Object)) { $ordered[$k] = [string]$fields[$k] }
                [void]$images.Add([ordered]@{
                    index = $img.GetAttribute('INDEX')
                    xmlFields = $ordered
                })
            }
        }
        elseif (Get-Command 'Get-WindowsImage' -ErrorAction SilentlyContinue) {
            $record.provider = 'dism'
            foreach ($im in @(Get-WindowsImage -ImagePath $Path -ErrorAction Stop)) {
                $idx = Get-ImageProp $im 'ImageIndex'
                $detail = $null
                $detailError = $null
                try { $detail = Get-WindowsImage -ImagePath $Path -Index $idx -ErrorAction Stop }
                catch { $detailError = $_.Exception.Message }
                [void]$images.Add([ordered]@{
                    index = (ConvertTo-WimDumpValue $idx)
                    list = (Get-WimDumpProperties $im)
                    detail = (Get-WimDumpProperties $detail)
                    detailError = $detailError
                })
            }
        }
        else {
            $record.provider = 'none'
        }
        $record.images = $images.ToArray()
        $json = $record | ConvertTo-Json -Depth 8
        [System.IO.File]::WriteAllText($outFile, $json, (New-Object System.Text.UTF8Encoding($false)))
    }
    catch {
        Write-Warning "[Build-Win11MacOSIso] WIM metadata dump failed: $($_.Exception.Message)"
    }
}

function Get-WimXmlDocument {
    # Returns the WIM XML metadata (all images, or one image when -Index is given).
    param([string]$Path, [int]$Index = 0)
    $wimlib = Find-Wimlib
    if ($wimlib) {
        $a = @('info', $Path)
        if ($Index -gt 0) { $a += [string]$Index }
        $a += '--xml'
        $tmp = [System.IO.Path]::GetTempFileName()
        try {
            $a2 = @('info', $Path)
            if ($Index -gt 0) { $a2 += [string]$Index }
            $a2 += @('--extract-xml', $tmp)
            $r = Invoke-Native -Exe $wimlib -Arguments $a2
            if ($r.Code -ne 0) { throw "wimlib-imagex info failed for $Path`: $($r.Text)" }
            $bytes = [System.IO.File]::ReadAllBytes($tmp)
            if ($bytes.Length -ge 2 -and (($bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) -or ($bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF))) {
                $text = [System.Text.Encoding]::Unicode.GetString($bytes)
                if ($bytes[0] -eq 0xFE) { $text = [System.Text.Encoding]::BigEndianUnicode.GetString($bytes) }
            }
            else { $text = [System.Text.Encoding]::UTF8.GetString($bytes) }
            return (ConvertFrom-WimXmlText -Text $text)
        }
        finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
    if (Get-Command 'Get-WindowsImage' -ErrorAction SilentlyContinue) {
        # Build an equivalent XML document from Get-WindowsImage output.
        $doc = New-Object System.Xml.XmlDocument
        $root = $doc.CreateElement('WIM')
        [void]$doc.AppendChild($root)
        $imgs = @(Get-WindowsImage -ImagePath $Path -ErrorAction Stop)
        foreach ($im in $imgs) {
            # The list form returns BasicImageInfoObject; read only its basic fields.
            $basicIndex = ConvertTo-ImageUInt64 -Value (Get-ImageProp $im 'ImageIndex' -Required -Context ' on image list entry') -Field 'ImageIndex'
            if ($null -eq $basicIndex -or $basicIndex -eq '0' -or [uint64]$basicIndex -gt [uint32]::MaxValue) {
                throw "Invalid image list ImageIndex '$(Format-ImageRawValue (Get-ImageProp $im 'ImageIndex'))'."
            }
            $selectedIndex = [uint32]$basicIndex
            if ($Index -gt 0 -and $selectedIndex -ne $Index) { continue }
            $detail = Get-WindowsImage -ImagePath $Path -Index $selectedIndex -ErrorAction Stop
            $imageName = Get-ImageProp $detail 'ImageName'
            $context = " for image index $selectedIndex ('$(Format-ImageRawValue $imageName)')"
            $detailIndex = ConvertTo-ImageUInt64 -Value (Get-ImageProp $detail 'ImageIndex' -Required -Context $context) -Field 'ImageIndex' -Context $context
            if ($detailIndex -ne $basicIndex) {
                throw "Install image$context returned mismatched ImageIndex '$(Format-ImageRawValue $detailIndex)'."
            }
            $imageName = [string](Get-RequiredImageIdentity $detail 'ImageName' -Context $context)
            $imgEl = $doc.CreateElement('IMAGE')
            $imgEl.SetAttribute('INDEX', $detailIndex)
            [void]$root.AppendChild($imgEl)
            $add = {
                param($parent, $name, $value)
                if ($null -ne $value -and "$value" -ne '') {
                    $el = $doc.CreateElement($name)
                    $el.InnerText = "$value"
                    [void]$parent.AppendChild($el)
                }
            }
            & $add $imgEl 'NAME' $imageName
            & $add $imgEl 'DESCRIPTION' (Get-OptionalImageProp $detail 'ImageDescription' -ImagePath $Path -ImageIndex $selectedIndex -ImageName $imageName)
            & $add $imgEl 'DIRCOUNT' (ConvertTo-ImageUInt64 -Value (Get-OptionalImageProp $detail 'DirectoryCount' -ImagePath $Path -ImageIndex $selectedIndex -ImageName $imageName) -Field 'DirectoryCount' -Context $context)
            & $add $imgEl 'FILECOUNT' (ConvertTo-ImageUInt64 -Value (Get-OptionalImageProp $detail 'FileCount' -ImagePath $Path -ImageIndex $selectedIndex -ImageName $imageName) -Field 'FileCount' -Context $context)
            & $add $imgEl 'TOTALBYTES' (ConvertTo-ImageUInt64 -Value (Get-OptionalImageProp $detail 'ImageSize' -ImagePath $Path -ImageIndex $selectedIndex -ImageName $imageName) -Field 'ImageSize' -Context $context)
            $win = $doc.CreateElement('WINDOWS')
            [void]$imgEl.AppendChild($win)
            # EditionId is optional. Selection uses ImageName / ImageIndex. An empty
            # EditionId is omitted on both sides of trim verification; no value is invented.
            & $add $win 'EDITIONID' (Get-OptionalImageProp $detail 'EditionId' -ImagePath $Path -ImageIndex $selectedIndex -ImageName $imageName)
            & $add $win 'INSTALLATIONTYPE' (Get-OptionalImageProp $detail 'InstallationType' -ImagePath $Path -ImageIndex $selectedIndex -ImageName $imageName)
            & $add $win 'PRODUCTTYPE' (Get-OptionalImageProp $detail 'ProductType' -ImagePath $Path -ImageIndex $selectedIndex -ImageName $imageName)
            # Architecture and Version were not observed empty in CI, because the build
            # stopped earlier on EditionId. They are optional anyway: a synthetic capture
            # has no WINDOWS metadata, and keeping them required would risk the next failure.
            # A present but invalid value still fails.
            & $add $win 'ARCH' (ConvertTo-ImageArchitecture -Value (Get-OptionalImageProp $detail 'Architecture' -ImagePath $Path -ImageIndex $selectedIndex -ImageName $imageName) -Context $context)
            $rawVersion = Get-OptionalImageProp $detail 'Version' -ImagePath $Path -ImageIndex $selectedIndex -ImageName $imageName
            if ($null -ne $rawVersion) {
                $ver = $doc.CreateElement('VERSION')
                [void]$win.AppendChild($ver)
                $imageVersion = ConvertTo-ImageVersion -Value $rawVersion -Index $selectedIndex -Name ([string]$imageName)
                & $add $ver 'MAJOR' $imageVersion.Major
                & $add $ver 'MINOR' $imageVersion.Minor
                & $add $ver 'BUILD' $imageVersion.Build
                & $add $ver 'SPBUILD' $imageVersion.Revision
                & $add $ver 'SPLEVEL' (ConvertTo-ImageUInt64 -Value (Get-OptionalImageProp $detail 'SPLevel' -ImagePath $Path -ImageIndex $selectedIndex -ImageName $imageName) -Field 'SPLevel' -Context $context)
            }
            $languageContext = " index $selectedIndex ('$imageName')"
            $defaultLanguage = Get-ImageDefaultLanguage -InputObject $detail -Context $languageContext
            $languageValue = Get-ImageProp $detail 'Languages'
            if ($null -eq $languageValue -or @($languageValue).Count -eq 0) {
                Write-ImageMetadataWarning -ImagePath $Path -ImageIndex $selectedIndex -ImageName $imageName -Field 'Languages' -Message 'no language metadata; omitting LANGUAGES.'
            }
            else {
                if ($null -eq (Get-ImageProp $detail 'DefaultLanguageIndex')) {
                    Write-ImageMetadataWarning -ImagePath $Path -ImageIndex $selectedIndex -ImageName $imageName -Field 'DefaultLanguageIndex' -Message "DefaultLanguageIndex is missing; using the only language '$defaultLanguage'."
                }
                $langs = $doc.CreateElement('LANGUAGES')
                [void]$win.AppendChild($langs)
                foreach ($l in @($languageValue)) { & $add $langs 'LANGUAGE' $l }
                & $add $langs 'DEFAULT' $defaultLanguage
            }
        }
        return $doc
    }
    throw '-Edition / -TrimEditions need the Get-WindowsImage cmdlet (Windows) or wimlib-imagex on PATH to read the image list.'
}

function Get-WimImageList {
    param([string]$Path)
    $doc = Get-WimXmlDocument -Path $Path
    Write-WimMetadataDump -Path $Path
    $list = @()
    foreach ($img in $doc.DocumentElement.SelectNodes('IMAGE')) {
        $nameNode = $img.SelectSingleNode('NAME')
        $name = ''
        if ($nameNode) { $name = $nameNode.InnerText }
        $list += [pscustomobject]@{ Index = [int]$img.GetAttribute('INDEX'); Name = $name; Node = $img }
    }
    return $list
}

function Format-WimImageList {
    param($List)
    return ((@($List) | ForEach-Object { '{0}: {1}' -f $_.Index, $(if ($_.Name) { $_.Name } else { '(unnamed)' }) }) -join '; ')
}

function Resolve-EditionSelection {
    param([string]$Path, [string]$Wanted)
    $imgs = @(Get-WimImageList -Path $Path)
    if ($imgs.Count -eq 0) { throw "No images found in $Path" }
    $leaf = Split-Path -Leaf $Path
    if ($Wanted -match '^[0-9]+$') {
        $idx = [int]$Wanted
        foreach ($im in $imgs) {
            if ($im.Index -eq $idx) {
                if (-not $im.Name) { throw "Image index $idx has no NAME, so /IMAGE/NAME cannot select it." }
                return $im
            }
        }
        throw "-Edition index $idx does not exist in $leaf. Available images: $(Format-WimImageList $imgs)"
    }
    $hits = @($imgs | Where-Object { [string]::Equals($_.Name, $Wanted, [System.StringComparison]::OrdinalIgnoreCase) })
    if ($hits.Count -eq 1) { return $hits[0] }
    if ($hits.Count -gt 1) { throw "-Edition '$Wanted' matches more than one image ($(@($hits | ForEach-Object { $_.Index }) -join ', ')); use a numeric index." }
    throw "-Edition '$Wanted' was not found in $leaf. Available images: $(Format-WimImageList $imgs)"
}

function Get-WimMetadataFields {
    param([System.Xml.XmlElement]$Image)
    $fields = @{}
    foreach ($tag in @('NAME', 'DESCRIPTION', 'DIRCOUNT', 'FILECOUNT', 'TOTALBYTES', 'HARDLINKBYTES', 'FLAGS', 'DISPLAYNAME', 'DISPLAYDESCRIPTION')) {
        $el = $Image.SelectSingleNode($tag)
        if ($el) { $fields[$tag] = $el.InnerText.Trim() }
    }
    $win = $Image.SelectSingleNode('WINDOWS')
    if ($win) {
        $walk = $null
        $walk = {
            param($node, $prefix)
            foreach ($child in $node.ChildNodes) {
                if ($child.NodeType -ne [System.Xml.XmlNodeType]::Element) { continue }
                $p = $prefix + '/' + $child.Name
                $hasElement = $false
                foreach ($g in $child.ChildNodes) { if ($g.NodeType -eq [System.Xml.XmlNodeType]::Element) { $hasElement = $true; break } }
                if ($hasElement) { & $walk $child $p }
                else {
                    $key = $p
                    $n = 1
                    while ($fields.ContainsKey($key)) { $n++; $key = "$p#$n" }
                    $fields[$key] = $child.InnerText.Trim()
                }
            }
        }
        & $walk $win 'WINDOWS'
    }
    return $fields
}

function Get-WimDetailedEntries {
    # Hashtable path -> signature, from wimlib-imagex dir --detailed.
    param([string]$Wimlib, [string]$Path, [int]$Index)
    $r = Invoke-Native -Exe $Wimlib -Arguments @('dir', $Path, [string]$Index, '--detailed')
    if ($r.Code -ne 0) { throw "wimlib-imagex dir failed for $Path`: $($r.Text)" }
    $entries = @{}
    $cur = $null
    foreach ($line in ($r.Text -split "`n")) {
        $eq = $line.IndexOf('=')
        if ($eq -lt 0) { continue }
        $key = $line.Substring(0, $eq).Trim()
        $val = $line.Substring($eq + 1).Trim()
        if ($key -eq 'Full Path') {
            $cur = $val
            $entries[$cur] = @{ 'Full Path' = $val }
        }
        elseif ($null -ne $cur -and @('Attributes', 'Short Name', 'Link Group ID', 'Link Count', 'Hash', 'Uncompressed size') -contains $key) {
            $k = $key
            $n = 1
            while ($entries[$cur].ContainsKey($k)) { $n++; $k = "$key#$n" }
            $entries[$cur][$k] = $val
        }
    }
    return $entries
}

function Test-WindowsImagePathMounted {
    param([string]$MountDir)
    $cmd = Get-Command 'Get-WindowsImage' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd -or -not $cmd.Parameters.ContainsKey('Mounted')) { return $false }
    $target = [System.IO.Path]::GetFullPath($MountDir).TrimEnd('\', '/')
    $mountedList = @()
    try { $mountedList = @(Get-WindowsImage -Mounted -ErrorAction SilentlyContinue) } catch { return $false }
    foreach ($m in $mountedList) {
        if ($null -eq $m -or [string]::IsNullOrWhiteSpace([string]$m.Path)) { continue }
        $mp = [System.IO.Path]::GetFullPath([string]$m.Path).TrimEnd('\', '/')
        if ($mp.Equals($target, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Invoke-CorruptMountCleanup {
    if (Get-Command 'Clear-WindowsCorruptMountPoint' -ErrorAction SilentlyContinue) {
        try { Clear-WindowsCorruptMountPoint -ErrorAction SilentlyContinue | Out-Null } catch { $null = $_ }
        return
    }
    $dism = Get-Command 'dism.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($dism) {
        try { & $dism.Source '/Cleanup-Wim' 2>&1 | Out-Null } catch { $null = $_ }
    }
}

function Dismount-MountedImageSafely {
    param([string]$MountDir)
    $dismountErr = $null
    try {
        Dismount-WindowsImage -Path $MountDir -Discard -ErrorAction Stop | Out-Null
    }
    catch {
        $dismountErr = $_.Exception.Message
    }
    $stillMounted = Test-WindowsImagePathMounted -MountDir $MountDir
    if ($dismountErr -or $stillMounted) {
        Invoke-CorruptMountCleanup
        $stillMounted = Test-WindowsImagePathMounted -MountDir $MountDir
        $reason = if ($dismountErr) { $dismountErr } else { 'mount directory is still reported as mounted by Get-WindowsImage -Mounted' }
        throw "Failed to dismount temporary image at '$MountDir' (stillMounted=$stillMounted): $reason"
    }
}

function Remove-WinMacOSUnmountedTree {
    param([string]$LiteralPath)
    $attrs = [System.IO.File]::GetAttributes($LiteralPath)
    if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing to remove reparse point '$LiteralPath'."
    }
    $pending = New-Object System.Collections.Generic.Stack[string]
    $directories = New-Object System.Collections.Generic.List[string]
    $files = New-Object System.Collections.Generic.List[string]
    $links = New-Object System.Collections.Generic.List[string]
    $pending.Push($LiteralPath)
    while ($pending.Count -gt 0) {
        $currentDir = $pending.Pop()
        $directories.Add($currentDir)
        foreach ($child in [System.IO.Directory]::GetFileSystemEntries($currentDir)) {
            $childAttrs = [System.IO.File]::GetAttributes($child)
            if (($childAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                $links.Add($child)
            }
            elseif (($childAttrs -band [System.IO.FileAttributes]::Directory) -ne 0) {
                $pending.Push($child)
            }
            else {
                $files.Add($child)
            }
        }
    }
    foreach ($link in $links) {
        $linkAttrs = [System.IO.File]::GetAttributes($link)
        if (($linkAttrs -band [System.IO.FileAttributes]::Directory) -ne 0) {
            [System.IO.Directory]::Delete($link, $false)
        }
        else {
            [System.IO.File]::Delete($link)
        }
    }
    foreach ($file in $files) {
        $fileAttrs = [System.IO.File]::GetAttributes($file)
        if (($fileAttrs -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
            [System.IO.File]::SetAttributes($file, ($fileAttrs -band (-bnot [System.IO.FileAttributes]::ReadOnly)))
        }
        [System.IO.File]::Delete($file)
    }
    for ($i = $directories.Count - 1; $i -ge 0; $i--) {
        $removeDir = $directories[$i]
        $removeAttrs = [System.IO.File]::GetAttributes($removeDir)
        if (($removeAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing to remove reparse point '$removeDir'."
        }
        [System.IO.Directory]::Delete($removeDir, $false)
    }
}

function Test-MountCleanupSafe {
    param([string]$MountDir)
    $target = [System.IO.Path]::GetFullPath($MountDir).TrimEnd('\', '/')
    $cmd = Get-Command 'Get-WindowsImage' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd -or -not $cmd.Parameters.ContainsKey('Mounted')) {
        return $false
    }
    try {
        $mountedList = @(Get-WindowsImage -Mounted -ErrorAction Stop)
    }
    catch {
        return $false
    }
    foreach ($m in $mountedList) {
        if ($null -eq $m -or [string]::IsNullOrWhiteSpace([string]$m.Path)) { continue }
        $mp = [System.IO.Path]::GetFullPath([string]$m.Path).TrimEnd('\', '/')
        if ($mp.Equals($target, [System.StringComparison]::OrdinalIgnoreCase) -or
            $mp.StartsWith($target + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $false
        }
    }
    if ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Unix) {
        foreach ($line in [System.IO.File]::ReadAllLines('/proc/self/mountinfo')) {
            $fields = $line.Split(' ')
            if ($fields.Length -lt 5) { return $false }
            $mp = $fields[4].Replace('\040', ' ').Replace('\011', [string][char]9).Replace('\134', '\')
            if ($mp -eq $target -or $mp.StartsWith($target + '/', [System.StringComparison]::Ordinal)) {
                return $false
            }
        }
    }
    return $true
}

function Get-MountedImageEntries {
    # Fallback without wimlib: mount read-only and hash every readable file.
    # Never modifies ACLs or takes ownership of files inside the image.
    param([string]$Path, [int]$Index)
    if (-not (Get-Command 'Mount-WindowsImage' -ErrorAction SilentlyContinue)) {
        throw 'Trim verification needs wimlib-imagex or Mount-WindowsImage to compare file lists.'
    }
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ('win11macos-mnt-' + [guid]::NewGuid().ToString('N'))
    $entries = @{}
    $mounted = $false
    $dismountedCleanly = $false
    $workErr = $null
    try {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Mount-WindowsImage -ImagePath $Path -Index $Index -Path $dir -ReadOnly -ErrorAction Stop | Out-Null
        $mounted = $true
        $stack = New-Object 'System.Collections.Generic.Stack[string]'
        $stack.Push($dir)
        while ($stack.Count -gt 0) {
            $cur = $stack.Pop()
            $children = $null
            try {
                $children = [System.IO.Directory]::GetFileSystemEntries($cur)
            }
            catch [System.UnauthorizedAccessException] {
                if ($cur -ne $dir) {
                    $relCur = '/' + $cur.Substring($dir.Length).TrimStart('\', '/').Replace('\', '/')
                    $entries[$relCur] = 'dir acl-restricted'
                }
                continue
            }
            foreach ($child in $children) {
                $rel = '/' + $child.Substring($dir.Length).TrimStart('\', '/').Replace('\', '/')
                $attrs = $null
                try { $attrs = [System.IO.File]::GetAttributes($child) }
                catch [System.UnauthorizedAccessException] {
                    $entries[$rel] = 'acl-restricted'
                    continue
                }
                $isReparse = (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
                $isDir = (($attrs -band [System.IO.FileAttributes]::Directory) -ne 0)
                if ($isDir) {
                    $entries[$rel] = if ($isReparse) { 'dir reparse' } else { 'dir' }
                    if (-not $isReparse) { $stack.Push($child) }
                }
                else {
                    if ($isReparse) {
                        $entries[$rel] = 'file reparse'
                    }
                    else {
                        try {
                            $fi = New-Object System.IO.FileInfo($child)
                            $entries[$rel] = ('file {0} {1}' -f $fi.Length, (Get-Sha256 $child))
                        }
                        catch [System.UnauthorizedAccessException] {
                            $entries[$rel] = 'file acl-restricted'
                        }
                    }
                }
            }
        }
    }
    catch {
        $workErr = $_
    }
    finally {
        if ($mounted) {
            Dismount-MountedImageSafely -MountDir $dir
            $dismountedCleanly = $true
        }
        $dirExists = $false
        $dirAttrs = [System.IO.FileAttributes]0
        try {
            $dirAttrs = [System.IO.File]::GetAttributes($dir)
            $dirExists = $true
        }
        catch [System.IO.FileNotFoundException] { $dirExists = $false }
        catch [System.IO.DirectoryNotFoundException] { $dirExists = $false }
        if ($dirExists -and ($dirAttrs -band [System.IO.FileAttributes]::Directory) -ne 0 -and
            ($dirAttrs -band [System.IO.FileAttributes]::ReparsePoint) -eq 0 -and
            (-not $mounted -or $dismountedCleanly) -and (Test-MountCleanupSafe -MountDir $dir)) {
            if ($dismountedCleanly) {
                Remove-WinMacOSUnmountedTree -LiteralPath $dir
            }
            elseif (@([System.IO.Directory]::GetFileSystemEntries($dir)).Count -eq 0) {
                # Mounting did not complete; remove only an empty, unmounted directory.
                [System.IO.Directory]::Delete($dir, $false)
            }
        }
    }
    if ($null -ne $workErr) { throw $workErr }
    return $entries
}

function Test-TrimmedImage {
    param([string]$Source, [int]$Index, [string]$Trimmed)
    $problems = New-Object System.Collections.ArrayList
    $dstImgs = @(Get-WimImageList -Path $Trimmed)
    if ($dstImgs.Count -ne 1) { [void]$problems.Add("trimmed image contains $($dstImgs.Count) images, expected exactly 1") }
    $srcImgs = @(Get-WimImageList -Path $Source | Where-Object { $_.Index -eq $Index })
    if ($srcImgs.Count -ne 1) { [void]$problems.Add("source index $Index not found") }
    if ($problems.Count -gt 0) { return @($problems) }
    $a = Get-WimMetadataFields -Image $srcImgs[0].Node
    $b = Get-WimMetadataFields -Image $dstImgs[0].Node
    Add-NormalizedWimVersion -Fields $a -Image $srcImgs[0].Node
    Add-NormalizedWimVersion -Fields $b -Image $dstImgs[0].Node
    # Both sides are read by the same provider (wimlib if present, otherwise DISM).
    # Optional fields missing on both sides compare equal. A field present on only
    # one side is a real difference and fails verification.
    Remove-EmptyOptionalWimFields -Fields $a
    Remove-EmptyOptionalWimFields -Fields $b
    Add-NormalizedWimNumbers -Fields $a -Image $srcImgs[0].Node
    Add-NormalizedWimNumbers -Fields $b -Image $dstImgs[0].Node
    $keys = @(@($a.Keys) + @($b.Keys) | Sort-Object -Unique)
    foreach ($k in $keys) {
        $va = if ($a.ContainsKey($k)) { $a[$k] } else { '(absent)' }
        $vb = if ($b.ContainsKey($k)) { $b[$k] } else { '(absent)' }
        if ($va -cne $vb) { [void]$problems.Add("metadata $k differs: original '$va', trimmed '$vb'") }
    }
    $wimlib = Find-Wimlib
    if ($wimlib) {
        $la = Get-WimDetailedEntries -Wimlib $wimlib -Path $Source -Index $Index
        $lb = Get-WimDetailedEntries -Wimlib $wimlib -Path $Trimmed -Index $dstImgs[0].Index
        $sig = { param($h) (($h.Keys | Sort-Object | ForEach-Object { "$_=$($h[$_])" }) -join '|') }
    }
    else {
        $la = Get-MountedImageEntries -Path $Source -Index $Index
        $lb = Get-MountedImageEntries -Path $Trimmed -Index $dstImgs[0].Index
        $sig = { param($h) [string]$h }
    }
    $missing = @($la.Keys | Where-Object { -not $lb.ContainsKey($_) } | Sort-Object)
    $extra = @($lb.Keys | Where-Object { -not $la.ContainsKey($_) } | Sort-Object)
    if ($missing.Count -gt 0) { [void]$problems.Add('files missing from trimmed image: ' + (($missing | Select-Object -First 10) -join ', ')) }
    if ($extra.Count -gt 0) { [void]$problems.Add('extra files in trimmed image: ' + (($extra | Select-Object -First 10) -join ', ')) }
    $diff = 0
    foreach ($p in @($la.Keys | Where-Object { $lb.ContainsKey($_) } | Sort-Object)) {
        if ((& $sig $la[$p]) -cne (& $sig $lb[$p])) {
            $diff++
            if ($diff -le 10) { [void]$problems.Add("file entry differs: $p") }
        }
    }
    Write-Log ("Trim verification compared {0} metadata fields and {1} file entries." -f $keys.Count, $la.Count)
    return @($problems)
}

function Test-WimSolid {
    param([string]$Path)
    $wimlib = Find-Wimlib
    if ($wimlib) {
        $r = Invoke-Native -Exe $wimlib -Arguments @('info', $Path, '--blobs')
        return ($r.Text -match 'Solid resource')
    }
    return ([System.IO.Path]::GetExtension($Path) -ieq '.esd')
}

function Get-ExportWindowsImageSplat {
    # Build the Export-WindowsImage argument splat from non-empty values only.
    # Exactly one source selector is kept: SourceIndex when it is a positive index,
    # otherwise SourceName. CompressionType is included only when it is one of the
    # values the cmdlet accepts: max, maximum, fast, none. The cmdlet does not
    # support recovery compression; ESD/solid exports use dism.exe /Compress:recovery.
    param(
        [AllowNull()][AllowEmptyString()][string]$SourceImagePath,
        [AllowNull()][object]$SourceIndex,
        [AllowNull()][AllowEmptyString()][string]$SourceName,
        [AllowNull()][AllowEmptyString()][string]$DestinationImagePath,
        [AllowNull()][AllowEmptyString()][string]$CompressionType
    )
    $params = @{}
    if (-not [string]::IsNullOrWhiteSpace($SourceImagePath)) {
        $params['SourceImagePath'] = $SourceImagePath
    }
    $hasIndex = $false
    if ($null -ne $SourceIndex -and "$SourceIndex".Trim() -ne '') {
        $parsed = [uint32]0
        if ([uint32]::TryParse("$SourceIndex".Trim(), [ref]$parsed) -and $parsed -ge 1) {
            $params['SourceIndex'] = $parsed
            $hasIndex = $true
        }
    }
    if (-not $hasIndex -and -not [string]::IsNullOrWhiteSpace($SourceName)) {
        $params['SourceName'] = $SourceName
    }
    if (-not [string]::IsNullOrWhiteSpace($DestinationImagePath)) {
        $params['DestinationImagePath'] = $DestinationImagePath
    }
    if (-not [string]::IsNullOrWhiteSpace($CompressionType)) {
        $compression = $CompressionType.Trim().ToLowerInvariant()
        if (@('max', 'maximum', 'fast', 'none') -contains $compression) {
            $params['CompressionType'] = $compression
        }
    }
    $params['ErrorAction'] = 'Stop'
    return $params
}

function Format-ExportWindowsImageSplat {
    param([hashtable]$Parameters)
    $parts = foreach ($key in @($Parameters.Keys | Sort-Object)) {
        '{0}={1}' -f $key, $Parameters[$key]
    }
    return ($parts -join '; ')
}

function Invoke-DismExportImage {
    # dism.exe /Export-Image. Recovery compression is supported here, unlike Export-WindowsImage.
    param(
        [string]$Source,
        [int]$Index,
        [string]$Destination,
        [ValidateSet('none', 'fast', 'max', 'recovery')][string]$Compress
    )
    $dism = Find-OnPath 'dism'
    if (-not $dism) { return $false }
    if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Force }
    $arguments = @(
        '/Export-Image',
        "/SourceImageFile:$Source",
        "/SourceIndex:$Index",
        "/DestinationImageFile:$Destination",
        "/Compress:$Compress"
    )
    Write-Verbose ("dism.exe arguments: {0}" -f ($arguments -join ' '))
    $result = Invoke-Native -Exe $dism -Arguments $arguments
    if ($result.Code -ne 0) {
        if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue }
        throw ("dism.exe /Export-Image failed with exit code {0}: {1}" -f $result.Code, $result.Text)
    }
    return $true
}

function Get-WimCompression {
    # Same provider order as trim verification and the wim-dump: wimlib first.
    # Get-WindowsImage does not report the compression type, so without wimlib
    # read the compression flags from the WIM header (offset 16, little-endian).
    param([string]$Path)
    $wimlib = Find-Wimlib
    if ($wimlib) {
        try {
            $r = Invoke-Native -Exe $wimlib -Arguments @('info', $Path)
            if ($r.Code -eq 0) {
                foreach ($line in ($r.Text -split "`n")) {
                    if ($line -match '^Compression:\s*(.+?)\s*$') { return $Matches[1].Trim() }
                }
            }
        }
        catch { Write-Verbose ("wimlib could not read the compression of {0}: {1}" -f $Path, $_.Exception.Message) }
    }
    try {
        $header = New-Object byte[] 20
        $count = 0
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            while ($count -lt $header.Length) {
                $n = $stream.Read($header, $count, $header.Length - $count)
                if ($n -le 0) { break }
                $count += $n
            }
        }
        finally { $stream.Dispose() }
        if ($count -lt 20) { return '' }
        if ([System.Text.Encoding]::ASCII.GetString($header, 0, 5) -cne 'MSWIM') { return '' }
        if ($header[5] -ne 0 -or $header[6] -ne 0 -or $header[7] -ne 0) { return '' }
        $flags = [long]$header[16] + ([long]$header[17] * 256) + ([long]$header[18] * 65536) + ([long]$header[19] * 16777216)
        if (($flags -band 0x2) -eq 0) { return 'None' }
        switch ($flags -band 0xF0000) {
            0x20000 { return 'XPRESS' }
            0x40000 { return 'LZX' }
            0x80000 { return 'LZMS' }
            default { return 'unknown header flags' }
        }
    }
    catch {
        Write-Verbose ("Could not read the WIM header of {0}: {1}" -f $Path, $_.Exception.Message)
        return ''
    }
}

function ConvertTo-ExportCompression {
    param(
        [AllowNull()][AllowEmptyString()][string]$Compression,
        [switch]$Recovery,
        [string]$FileName = ''
    )
    if ($Recovery) { return 'recovery' }
    switch (([string]$Compression).Trim().ToUpperInvariant()) {
        'LZX' { return 'max' }
        'XPRESS' { return 'fast' }
        'NONE' { return 'none' }
        'LZMS' { return 'recovery' }
        default {
            Write-Warn2 ("Unknown source compression '{0}' for {1}; using max compression." -f $Compression, $FileName)
            return 'max'
        }
    }
}

function Export-TrimmedImage {
    param([string]$Work, [string]$InstallPath, [int]$Index, [string]$Name)
    $dir = Split-Path -Parent $InstallPath
    $leaf = Split-Path -Leaf $InstallPath
    $tmp = Join-Path $dir ('.trim-' + $leaf)
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
    $before = (Get-Item -LiteralPath $InstallPath).Length
    $isEsd = ($leaf -ieq 'install.esd')
    $solid = Test-WimSolid -Path $InstallPath
    $exported = $false

    $wantRecovery = ($isEsd -or $solid)
    $exportCompression = 'recovery'
    if (-not $wantRecovery -and (Get-Command 'Export-WindowsImage' -ErrorAction SilentlyContinue)) {
        $sourceCompression = [string](Get-WimCompression -Path $InstallPath)
        $exportCompression = ConvertTo-ExportCompression -Compression $sourceCompression -FileName $leaf
        if ($exportCompression -eq 'recovery') { $wantRecovery = $true }
    }

    if ($wantRecovery) {
        # Export-WindowsImage rejects CompressionType Recovery. Keep ESD/solid recovery
        # compression by exporting with dism.exe, which accepts /Compress:recovery.
        Write-Log ("Trim: exporting only index {0} ('{1}') from {2} with dism.exe (recovery compression, ESD)" -f $Index, $Name, $leaf)
        if (Invoke-DismExportImage -Source $InstallPath -Index $Index -Destination $tmp -Compress 'recovery') {
            $exported = $true
        }
    }
    elseif (Get-Command 'Export-WindowsImage' -ErrorAction SilentlyContinue) {
        try {
            # Export-WindowsImage accepts max, fast and none. Its documented default is none.
            $cmdletCompression = ''
            if (@('max', 'fast', 'none') -contains $exportCompression) { $cmdletCompression = $exportCompression }
            $params = Get-ExportWindowsImageSplat -SourceImagePath $InstallPath -SourceIndex $Index -DestinationImagePath $tmp -CompressionType $cmdletCompression
            Write-Log ("Trim: exporting only index {0} ('{1}') from {2} with Export-WindowsImage" -f $Index, $Name, $leaf)
            Write-Verbose ("Export-WindowsImage parameters: {0}" -f (Format-ExportWindowsImageSplat -Parameters $params))
            Export-WindowsImage @params | Out-Null
            $exported = $true
        }
        catch {
            Write-Warn2 ("Export-WindowsImage failed: {0}" -f $_.Exception.Message)
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
            if (Invoke-DismExportImage -Source $InstallPath -Index $Index -Destination $tmp -Compress $exportCompression) {
                $exported = $true
            }
        }
    }
    if (-not $exported) {
        $wimlib = Find-Wimlib
        if (-not $wimlib) { throw '-TrimEditions needs Export-WindowsImage (Windows DISM module), dism.exe, or wimlib-imagex on PATH.' }
        $info = (Invoke-Native -Exe $wimlib -Arguments @('info', $InstallPath)).Text
        $comp = ''
        $chunk = ''
        foreach ($line in ($info -split "`n")) {
            if ($line -match '^Compression:\s*(.+?)\s*$') { $comp = $Matches[1] }
            if ($line -match '^Chunk Size:\s*([0-9]+)') { $chunk = $Matches[1] }
        }
        $a = @('export', $InstallPath, [string]$Index, $tmp)
        switch ($comp) {
            'LZX' { $a += '--compress=LZX' }
            'LZMS' { $a += '--compress=LZMS' }
            'XPRESS' { $a += '--compress=XPRESS' }
            'None' { $a += '--compress=none' }
            default { Write-Warn2 "Unknown source compression '$comp'; keeping the wimlib default." }
        }
        if ($chunk) { $a += "--chunk-size=$chunk" }
        if ($solid) {
            $a += '--solid'
            Write-Log "Trim: source $leaf is solid (ESD); the trimmed file stays solid."
        }
        Write-Log ("Trim: exporting only index {0} ('{1}') from {2} ({3} compression)" -f $Index, $Name, $leaf, $(if ($comp) { $comp } else { 'unknown' }))
        $r = Invoke-Native -Exe $wimlib -Arguments $a
        if ($r.Code -ne 0) { throw "wimlib-imagex export failed for $leaf`: $($r.Text)" }
    }

    # Test-only hook, documented for the test suite: damage the export on purpose.
    if ($env:WIN11MACOS_TEST_CORRUPT_TRIM -eq '1') {
        $wimlib = Find-Wimlib
        if (-not $wimlib) { throw 'TEST ONLY: WIN11MACOS_TEST_CORRUPT_TRIM needs wimlib-imagex.' }
        Write-Warn2 'TEST ONLY: WIN11MACOS_TEST_CORRUPT_TRIM=1 is set; damaging the trimmed image.'
        $junk = Join-Path $Work '.trim-corrupt.txt'
        [System.IO.File]::WriteAllText($junk, "corrupt`n")
        $r = Invoke-Native -Exe $wimlib -Arguments @('update', $tmp, '1', "--command=add $junk /trim-corrupt.txt")
        Remove-Item -LiteralPath $junk -Force -ErrorAction SilentlyContinue
        if ($r.Code -ne 0) { throw 'Test corruption failed.' }
    }

    $problems = @(Test-TrimmedImage -Source $InstallPath -Index $Index -Trimmed $tmp)
    if ($problems.Count -gt 0) {
        foreach ($p in $problems) { Write-Warn2 "Trim verification: $p" }
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw "Trimmed $leaf does not match the original index $Index; build stopped."
    }
    Write-Log 'Trim verification passed: the exported image matches the original index.'
    Move-Item -LiteralPath $tmp -Destination $InstallPath -Force
    $after = (Get-Item -LiteralPath $InstallPath).Length
    Write-Log ("Trim: {0} now has 1 image; size {1} -> {2} bytes (saved {3} bytes)." -f $leaf, $before, $after, ($before - $after))
}

function Set-EditionInUnattend {
    param([string]$Path, [string]$Name)
    $ns = 'urn:schemas-microsoft-com:unattend'
    $wcm = 'http://schemas.microsoft.com/WMIConfig/2002/State'
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $bom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.XmlResolver = $null
    $doc.Load($Path)
    $nsm = New-Object System.Xml.XmlNamespaceManager($doc.NameTable)
    $nsm.AddNamespace('u', $ns)
    $nsm.AddNamespace('wcm', $wcm)
    if (-not $doc.DocumentElement -or $doc.DocumentElement.LocalName -ne 'unattend' -or $doc.DocumentElement.NamespaceURI -ne $ns) {
        throw 'Staged autounattend.xml root is not <unattend> in the unattend namespace.'
    }
    if ($doc.SelectNodes("//*[local-name()='ProductKey']").Count -gt 0) {
        throw 'Staged autounattend.xml contains a ProductKey element; refusing to continue.'
    }
    $settings = $doc.SelectSingleNode("/u:unattend/u:settings[@pass='windowsPE']", $nsm)
    if (-not $settings) { throw 'Staged autounattend.xml has no windowsPE pass.' }
    $comp = $settings.SelectSingleNode("u:component[@name='Microsoft-Windows-Setup']", $nsm)
    if (-not $comp) {
        $comp = $doc.CreateElement('component', $ns)
        $comp.SetAttribute('name', 'Microsoft-Windows-Setup')
        $comp.SetAttribute('processorArchitecture', 'amd64')
        $comp.SetAttribute('publicKeyToken', '31bf3856ad364e35')
        $comp.SetAttribute('language', 'neutral')
        $comp.SetAttribute('versionScope', 'nonSxS')
        [void]$settings.AppendChild($comp)
    }
    if ($comp.SelectSingleNode('u:DiskConfiguration', $nsm)) {
        throw 'Staged autounattend.xml defines DiskConfiguration; -Edition keeps disk selection interactive and will not combine with it.'
    }
    $childIndent = "`n      "
    $imageInstall = $comp.SelectSingleNode('u:ImageInstall', $nsm)
    if (-not $imageInstall) {
        $imageInstall = $doc.CreateElement('ImageInstall', $ns)
        # Schema order: ImageInstall comes before UpgradeData and UserData.
        $before = $null
        foreach ($c in $comp.ChildNodes) {
            if ($c.NodeType -eq [System.Xml.XmlNodeType]::Element -and @('UpgradeData', 'UserData') -contains $c.LocalName) { $before = $c; break }
        }
        if ($before) {
            [void]$comp.InsertBefore($imageInstall, $before)
            [void]$comp.InsertBefore($doc.CreateWhitespace($childIndent), $before)
        }
        else {
            [void]$comp.AppendChild($doc.CreateWhitespace($childIndent))
            [void]$comp.AppendChild($imageInstall)
            [void]$comp.AppendChild($doc.CreateWhitespace("`n    "))
        }
    }
    $osImage = $imageInstall.SelectSingleNode('u:OSImage', $nsm)
    if (-not $osImage) {
        $osImage = $doc.CreateElement('OSImage', $ns)
        [void]$imageInstall.AppendChild($doc.CreateWhitespace("`n        "))
        [void]$imageInstall.AppendChild($osImage)
        [void]$imageInstall.AppendChild($doc.CreateWhitespace("`n      "))
    }
    foreach ($forbidden in @('InstallTo', 'InstallToAvailablePartition')) {
        if ($osImage.SelectSingleNode("u:$forbidden", $nsm)) {
            throw "Staged autounattend.xml sets OSImage/$forbidden, which would automate disk selection; -Edition keeps it interactive."
        }
    }
    $installFrom = $osImage.SelectSingleNode('u:InstallFrom', $nsm)
    if (-not $installFrom) {
        $installFrom = $doc.CreateElement('InstallFrom', $ns)
        $firstEl = $null
        foreach ($c in $osImage.ChildNodes) { if ($c.NodeType -eq [System.Xml.XmlNodeType]::Element) { $firstEl = $c; break } }
        if ($firstEl) {
            [void]$osImage.InsertBefore($installFrom, $firstEl)
            [void]$osImage.InsertBefore($doc.CreateWhitespace("`n          "), $firstEl)
        }
        else {
            [void]$osImage.AppendChild($doc.CreateWhitespace("`n          "))
            [void]$osImage.AppendChild($installFrom)
        }
    }
    $metas = @($installFrom.SelectNodes('u:MetaData', $nsm))
    if ($metas.Count -gt 0) {
        $meta = $metas[0]
        for ($i = 1; $i -lt $metas.Count; $i++) { [void]$installFrom.RemoveChild($metas[$i]) }
    }
    else {
        $meta = $doc.CreateElement('MetaData', $ns)
        [void]$installFrom.AppendChild($doc.CreateWhitespace("`n            "))
        [void]$installFrom.AppendChild($meta)
        [void]$installFrom.AppendChild($doc.CreateWhitespace("`n          "))
    }
    [void]$meta.SetAttribute('action', $wcm, 'add')
    $key = $meta.SelectSingleNode('u:Key', $nsm)
    if (-not $key) {
        $key = $doc.CreateElement('Key', $ns)
        [void]$meta.AppendChild($doc.CreateWhitespace("`n              "))
        [void]$meta.AppendChild($key)
    }
    $key.InnerText = '/IMAGE/NAME'
    $value = $meta.SelectSingleNode('u:Value', $nsm)
    if (-not $value) {
        $value = $doc.CreateElement('Value', $ns)
        [void]$meta.AppendChild($doc.CreateWhitespace("`n              "))
        [void]$meta.AppendChild($value)
        [void]$meta.AppendChild($doc.CreateWhitespace("`n            "))
    }
    $value.InnerText = $Name
    $will = $osImage.SelectSingleNode('u:WillShowUI', $nsm)
    if (-not $will) {
        $will = $doc.CreateElement('WillShowUI', $ns)
        $will.InnerText = 'OnError'
        [void]$osImage.AppendChild($doc.CreateWhitespace("`n          "))
        [void]$osImage.AppendChild($will)
        [void]$osImage.AppendChild($doc.CreateWhitespace("`n        "))
    }
    elseif ($will.InnerText.Trim() -eq 'Never') {
        throw 'Staged autounattend.xml sets OSImage/WillShowUI=Never, which would hide the disk selection UI.'
    }

    $ws = New-Object System.Xml.XmlWriterSettings
    $ws.Encoding = New-Object System.Text.UTF8Encoding($bom)
    $ws.Indent = $false
    $writer = [System.Xml.XmlWriter]::Create($Path, $ws)
    try { $doc.Save($writer) } finally { $writer.Dispose() }
    Write-Log "Staged autounattend.xml selects edition /IMAGE/NAME = $Name (disk selection stays interactive)."
}

$exitCode = 0
$driverScan = $null
$editionName = ''
try {
    if ($TrimEditions -and -not $Edition) { throw '-TrimEditions needs -Edition <name|index>.' }
    if ($PSBoundParameters.ContainsKey('Edition')) {
        $Edition = $Edition.Trim()
        if (-not $Edition) { throw '-Edition needs a non-empty name or index.' }
    }
    $driverScan = Test-DriversPath

    if ($AgentControl -and $NoAgentControl) { throw 'Use either -AgentControl or -NoAgentControl, not both.' }

    $InputIso = Resolve-FullPath $InputIso
    if (-not (Test-Path -LiteralPath $InputIso -PathType Leaf)) { throw "Input ISO not found: $InputIso" }

    if (-not $OutputIso) { $OutputIso = Join-Path $script:KitRoot 'artifacts\Win11-macOS-Edition.iso' }
    $OutputIso = Resolve-FullPath $OutputIso
    if ($OutputIso -ieq $InputIso) { throw 'Output must not overwrite the input ISO.' }
    $outDir = Split-Path -Parent $OutputIso
    if (-not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }

    if (-not $OverlayDir) { $OverlayDir = Join-Path $script:KitRoot 'iso-overlay' }
    $OverlayDir = Resolve-FullPath $OverlayDir
    if (-not (Test-Path -LiteralPath $OverlayDir -PathType Container)) { throw "Overlay directory not found: $OverlayDir" }

    if ($Sha256) {
        $actual = Get-Sha256 $InputIso
        if ($actual -ne $Sha256.ToLowerInvariant()) { throw "Source ISO SHA-256 mismatch: expected $Sha256, got $actual" }
        Write-Log 'Source ISO SHA-256 matches.'
    }

    $selected = Select-Engine -Requested $Engine
    Write-Log ("Engine: {0} ({1})" -f $selected.Name, $selected.Path)

    $script:Work = Join-Path ([System.IO.Path]::GetTempPath()) ('win11macos-build-' + [guid]::NewGuid().ToString('N'))
    Expand-SourceIso -Iso $InputIso -Destination $script:Work

    $install = Find-RelativeCaseInsensitive -Root $script:Work -RelativePath 'sources\install.wim'
    if (-not $install) { $install = Find-RelativeCaseInsensitive -Root $script:Work -RelativePath 'sources\install.esd' }
    if (-not $install) { throw 'Input is not a Windows installation ISO: sources\install.wim or sources\install.esd not found.' }
    if (-not (Find-RelativeCaseInsensitive -Root $script:Work -RelativePath 'boot\etfsboot.com')) {
        throw 'Input ISO is missing boot\etfsboot.com (BIOS boot image).'
    }
    if (-not (Find-RelativeCaseInsensitive -Root $script:Work -RelativePath 'efi\microsoft\boot\efisys.bin')) {
        throw 'Input ISO is missing efi\microsoft\boot\efisys.bin (UEFI boot image).'
    }
    Write-Log ("Input looks like a Windows installation ISO ({0})." -f (Split-Path -Leaf $install))

    $editionIndex = 0
    if ($Edition) {
        $sel = Resolve-EditionSelection -Path $install -Wanted $Edition
        $editionIndex = [int]$sel.Index
        $editionName = [string]$sel.Name
        Write-Log ("Edition selected: index {0}, name '{1}' (from -Edition '{2}')." -f $editionIndex, $editionName, $Edition)
        if ($TrimEditions) {
            Export-TrimmedImage -Work $script:Work -InstallPath $install -Index $editionIndex -Name $editionName
        }
    }

    if ($NoPrompt) {
        $noPromptImage = Find-RelativeCaseInsensitive -Root $script:Work -RelativePath 'efi\microsoft\boot\efisys_noprompt.bin'
        if (-not $noPromptImage) { throw '-NoPrompt requested but efi\microsoft\boot\efisys_noprompt.bin is not in the source ISO.' }
        $script:EfiImageRel = 'efi\microsoft\boot\efisys_noprompt.bin'
        Write-Log 'UEFI boot image: efisys_noprompt.bin (no prompt).'
    }

    Merge-Overlay -Work $script:Work -Overlay $OverlayDir
    if ($Edition) { Set-EditionInUnattend -Path (Join-Path $script:Work 'autounattend.xml') -Name $editionName }
    Copy-DriversToWinPEDriver -Work $script:Work -Scan $driverScan
    Invoke-Repack -SelectedEngine $selected -Work $script:Work -Out $OutputIso

    # Verification always runs; -Verify is kept for explicitness and compatibility.
    $problems = Test-OutputIso -Out $OutputIso -ReferenceWork $script:Work -Overlay $OverlayDir -EngineName $selected.Name
    if ($problems -gt 0) {
        Remove-Item -LiteralPath $OutputIso -Force -ErrorAction SilentlyContinue
        throw "Verification failed with $problems problem(s); output removed."
    }
    if ($Verify) { Write-Log 'Verification passed.' }

    $sum = Get-Sha256 $OutputIso
    Set-Content -LiteralPath ($OutputIso + '.sha256') -Value ("{0}  {1}" -f $sum, (Split-Path -Leaf $OutputIso)) -Encoding ASCII
    Write-Log "Wrote $OutputIso"
    Write-Log "SHA-256 $sum (saved to $OutputIso.sha256)"
    Write-Log 'Done. Flash with Rufus/Ventoy or boot it in a VM.'
}
catch {
    Write-Error ("[Build-Win11MacOSIso] ERROR: {0}" -f $_.Exception.Message) -ErrorAction Continue
    $exitCode = 1
}
finally {
    foreach ($iso in @($script:MountedImages)) {
        Dismount-DiskImage -ImagePath $iso -ErrorAction SilentlyContinue | Out-Null
    }
    if ($script:Work -and (Test-Path -LiteralPath $script:Work)) {
        Clear-ReadOnlyRecursive -Path $script:Work
        Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode
