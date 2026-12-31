# Unit and mocked full-builder tests for image version parsing.
# -RunBuilder is an internal child-process mode used by the end-to-end mock.
param(
    [string]$Builder = (Join-Path $PSScriptRoot '../../scripts/Build-Win11MacOSIso.ps1'),
    [string]$TempDir,
    [switch]$RunBuilder
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($RunBuilder) {
    function global:Get-WindowsImage {
        param([string]$ImagePath, [int]$Index, $ErrorAction)
        Add-Content -LiteralPath (Join-Path $env:VFIX_TMP 'calls.txt') -Value "Get-WindowsImage $ImagePath $Index"
        $trimmed = ((Split-Path -Leaf $ImagePath) -like '.trim-*')
        if (-not $PSBoundParameters.ContainsKey('Index')) {
            if ($trimmed) { return [pscustomobject]@{ ImageIndex = 1; ImageName = 'Windows 11 Pro' } }
            return @(
                [pscustomobject]@{ ImageIndex = 1; ImageName = 'Windows 11 Home' }
                [pscustomobject]@{ ImageIndex = 6; ImageName = 'Windows 11 Pro' }
            )
        }
        $name = if ($Index -eq 6 -or $trimmed) { 'Windows 11 Pro' } else { 'Windows 11 Home' }
        $v = $env:VFIX_VERSION
        if ($env:VFIX_NULL -eq '1') { $v = $null }
        if ($trimmed) { $v = $env:VFIX_TRIM_VERSION }
        return [pscustomobject]@{
            ImageIndex = $Index; ImageName = $name; ImageDescription = $name
            DirectoryCount = 1; FileCount = 1; ImageSize = 10
            EditionId = 'Professional'; InstallationType = 'Client'; ProductType = 'WinNT'
            Architecture = 9; Version = $v; Languages = @('en-US'); DefaultLanguage = 'en-US'
        }
    }
    function global:Export-WindowsImage {
        param([string]$SourceImagePath, [int]$SourceIndex, [string]$DestinationImagePath, [string]$CompressionType, $ErrorAction)
        Copy-Item -LiteralPath $SourceImagePath -Destination $DestinationImagePath
    }
    function global:Mount-WindowsImage {
        param([string]$ImagePath, [int]$Index, [string]$Path, [switch]$ReadOnly, $ErrorAction)
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $Path 'content.txt'), 'same content')
    }
    function global:Dismount-WindowsImage {
        param([string]$Path, $ErrorAction)
    }
    $builderArgs = @{
        InputIso = (Join-Path $env:VFIX_TMP 'input.iso')
        OutputIso = (Join-Path $env:VFIX_TMP 'output.iso')
        Engine = 'oscdimg'
        Edition = 'Windows 11 Pro'
        DriversPath = (Join-Path $env:VFIX_TMP 'drivers')
    }
    if ($env:VFIX_TRIM -eq '1') { $builderArgs['TrimEditions'] = $true }
    & $Builder @builderArgs
    exit $LASTEXITCODE
}

$script:failures = 0
function Test-Case {
    param([string]$Description, [scriptblock]$Body)
    try {
        & $Body
        Write-Output "[v12] PASS: version: $Description"
    }
    catch {
        $script:failures++
        Write-Output "[v12] FAIL: version: $Description -- $($_.Exception.Message)"
    }
}

$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path -LiteralPath $Builder).Path, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw "Could not parse $Builder" }
foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    . ([scriptblock]::Create($fn.Extent.Text))
}

function Assert-Version {
    param($InputValue, [string]$Expected)
    $v = ConvertTo-ImageVersion -Value $InputValue -Index 6 -Name 'Windows 11 Pro'
    $actual = '{0}.{1}.{2}.{3}' -f $v.Major, $v.Minor, $v.Build, $v.Revision
    if ($actual -cne $Expected) { throw "expected $Expected, got $actual" }
}

Test-Case 'four-part string parses into Major, Minor, Build and Revision' {
    $v = ConvertTo-ImageVersion -Value '10.0.26100.1' -Index 6 -Name 'Windows 11 Pro'
    if ($v.Major -ne 10 -or $v.Minor -ne 0 -or $v.Build -ne 26100 -or $v.Revision -ne 1) { throw "unexpected version $v" }
}
Test-Case '[version] object works' { Assert-Version ([version]'10.0.26300.9457') '10.0.26300.9457' }
Test-Case 'three-part string normalizes missing Revision to 0' {
    Assert-Version '10.0.26100' '10.0.26100.0'
    Assert-Version ([version]'10.0.26100') '10.0.26100.0'
}
Test-Case 'surrounding whitespace is trimmed' { Assert-Version '  10.0.26100.1  ' '10.0.26100.1' }

$invalid = @('', $null, 'abc', '10.x')
$labels = @("''", '$null', "'abc'", "'10.x'")
for ($i = 0; $i -lt $invalid.Count; $i++) {
    $badValue = $invalid[$i]
    $label = $labels[$i]
    $shown = if ($null -eq $badValue) { '<null>' } else { [string]$badValue }
    Test-Case "invalid value $label throws a clear error" {
        $message = ''
        try { $null = ConvertTo-ImageVersion -Value $badValue -Index 6 -Name 'Windows 11 Pro' }
        catch { $message = $_.Exception.Message }
        $expected = "Install image index 6 ('Windows 11 Pro') reported an unparseable Version '$shown'."
        if ($message -cne $expected) { throw "expected '$expected', got '$message'" }
    }
}

Test-Case 'structured and dotted XML versions normalize consistently' {
    $a = ConvertFrom-WimXmlText '<WIM><IMAGE INDEX="6"><NAME>Windows 11 Pro</NAME><WINDOWS><VERSION><MAJOR>10</MAJOR><MINOR>0</MINOR><BUILD>26100</BUILD></VERSION></WINDOWS></IMAGE></WIM>'
    $b = ConvertFrom-WimXmlText '<WIM><IMAGE INDEX="1"><NAME>Windows 11 Pro</NAME><WINDOWS><VERSION>10.0.26100.0</VERSION></WINDOWS></IMAGE></WIM>'
    $ai = $a.DocumentElement.SelectSingleNode('IMAGE')
    $bi = $b.DocumentElement.SelectSingleNode('IMAGE')
    $af = Get-WimMetadataFields -Image $ai
    $bf = Get-WimMetadataFields -Image $bi
    Add-NormalizedWimVersion -Fields $af -Image $ai
    Add-NormalizedWimVersion -Fields $bf -Image $bi
    if ($af['WINDOWS/VERSION'] -isnot [string] -or $af['WINDOWS/VERSION'] -cne '10.0.26100.0' -or $bf['WINDOWS/VERSION'] -cne $af['WINDOWS/VERSION']) {
        throw 'structured and dotted versions did not normalize to the same string'
    }
    $c = ConvertFrom-WimXmlText '<WIM><IMAGE INDEX="6"><NAME>Windows 11 Pro</NAME><WINDOWS><VERSION><MAJOR>10</MAJOR><MINOR>x</MINOR></VERSION></WINDOWS></IMAGE></WIM>'
    $ci = $c.DocumentElement.SelectSingleNode('IMAGE')
    $message = ''
    try { Add-NormalizedWimVersion -Fields (Get-WimMetadataFields -Image $ci) -Image $ci }
    catch { $message = $_.Exception.Message }
    if ($message -notlike "Install image index 6 ('Windows 11 Pro') reported an unparseable Version*") { throw "unexpected error: $message" }
}

# Run the complete builder in a child process with Windows DISM cmdlets mocked.
# The fake PATH hides wimlib so the builder takes the same branch as on Windows.
$ownTemp = $false
if (-not $TempDir) {
    $TempDir = Join-Path ([System.IO.Path]::GetTempPath()) ('vfix-' + [guid]::NewGuid().ToString('N'))
    $ownTemp = $true
}
$root = Join-Path $TempDir 'version-mock'
$savedEnv = @{}
foreach ($key in @('PATH', 'VFIX_TMP', 'VFIX_VERSION', 'VFIX_TRIM_VERSION', 'VFIX_NULL', 'VFIX_TRIM')) {
    $savedEnv[$key] = [Environment]::GetEnvironmentVariable($key)
}

function New-Executable {
    param([string]$Path, [string]$Content)
    [System.IO.File]::WriteAllText($Path, $Content.Replace([string][char]13, ''))
    & /bin/chmod 755 $Path
    if ($LASTEXITCODE -ne 0) { throw "chmod failed for $Path" }
}

function Invoke-MockBuild {
    param([string]$Version = '10.0.26100.1', [string]$TrimVersion = '10.0.26100.1', [switch]$Trim, [switch]$NullVersion)
    foreach ($n in @('output.iso', 'captured', 'calls.txt')) {
        $p = Join-Path $root $n
        if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force }
    }
    $env:VFIX_VERSION = $Version
    $env:VFIX_TRIM_VERSION = $TrimVersion
    $env:VFIX_NULL = if ($NullVersion) { '1' } else { '0' }
    $env:VFIX_TRIM = if ($Trim) { '1' } else { '0' }
    $pwshExe = (Get-Process -Id $PID).Path
    $log = & $pwshExe -NoLogo -NoProfile -NonInteractive -File $PSCommandPath -Builder $Builder -RunBuilder 2>&1 | Out-String
    return @{ Code = $LASTEXITCODE; Log = $log }
}

function Assert-Captured {
    param($Result)
    $captured = Join-Path $root 'captured'
    if (-not (Test-Path -LiteralPath $captured)) { throw ('builder did not reach oscdimg.exe:' + [Environment]::NewLine + $Result.Log) }
    if (-not (Test-Path -LiteralPath (Join-Path $captured '$WinPEDriver$/net/net.inf'))) { throw 'driver was not copied' }
    [xml]$xml = Get-Content -LiteralPath (Join-Path $captured 'autounattend.xml') -Raw
    $values = @($xml.SelectNodes("//*[local-name()='ImageInstall']//*[local-name()='MetaData']/*[local-name()='Value']") | ForEach-Object { $_.InnerText })
    if ($values -notcontains 'Windows 11 Pro') { throw ('unattend does not select Windows 11 Pro: ' + ($values -join ', ')) }
    if ($Result.Log -notmatch "Edition selected: index 6, name 'Windows 11 Pro'") { throw ('edition selection missing:' + [Environment]::NewLine + $Result.Log) }
    if (-not (Test-Path -LiteralPath (Join-Path $root 'calls.txt'))) { throw 'mocked Get-WindowsImage was not called' }
}

try {
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    foreach ($d in @('bin', 'source/sources', 'source/boot', 'source/efi/microsoft/boot', 'drivers/net')) {
        New-Item -ItemType Directory -Path (Join-Path $root $d) -Force | Out-Null
    }
    [System.IO.File]::WriteAllText((Join-Path $root 'input.iso'), 'mock iso')
    foreach ($f in @('source/sources/install.wim', 'source/boot/etfsboot.com', 'source/efi/microsoft/boot/efisys.bin')) {
        [System.IO.File]::WriteAllText((Join-Path $root $f), 'mock')
    }
    [System.IO.File]::WriteAllText((Join-Path $root 'drivers/net/net.inf'), "[Version]" + [Environment]::NewLine + "Signature=test" + [Environment]::NewLine)
    New-Executable (Join-Path $root 'bin/7z') @'
#!/bin/bash
for arg in "$@"; do
  case "$arg" in
    -o*) /bin/cp -a "$VFIX_TMP/source/." "${arg#-o}/"; exit $? ;;
  esac
done
exit 2
'@
    New-Executable (Join-Path $root 'bin/oscdimg.exe') @'
#!/bin/bash
args=("$@")
n=${#args[@]}
/bin/cp -a "${args[n-2]}" "$VFIX_TMP/captured" || exit 1
# Stop here: the Linux test only needs to prove the oscdimg engine was reached.
exit 42
'@
    $env:PATH = Join-Path $root 'bin'
    $env:VFIX_TMP = $root

    Test-Case 'mocked Windows -Edition + -DriversPath with string Version reaches oscdimg' {
        Assert-Captured (Invoke-MockBuild -Version '10.0.26100.1')
    }
    Test-Case 'mocked Windows trim treats three-part and equivalent four-part versions as equal' {
        $r = Invoke-MockBuild -Version '10.0.26100' -TrimVersion '10.0.26100.0' -Trim
        Assert-Captured $r
        if ($r.Log -notmatch 'Trim verification passed') { throw ('trim verification did not pass:' + [Environment]::NewLine + $r.Log) }
    }
    Test-Case 'mocked Windows trim rejects a changed version' {
        $r = Invoke-MockBuild -Version '10.0.26100.1' -TrimVersion '10.0.26100.2' -Trim
        if ($r.Code -eq 0 -or (Test-Path -LiteralPath (Join-Path $root 'captured')) -or $r.Log -notmatch 'WINDOWS/VERSION differs') {
            throw ('changed version was not rejected:' + [Environment]::NewLine + $r.Log)
        }
    }
    Test-Case 'mocked Windows build rejects a missing Version with a clear error' {
        $r = Invoke-MockBuild -NullVersion
        if ($r.Code -eq 0 -or (Test-Path -LiteralPath (Join-Path $root 'captured')) -or $r.Log -notlike "*reported an unparseable Version '<null>'*") {
            throw ('missing version was not rejected:' + [Environment]::NewLine + $r.Log)
        }
    }
}
finally {
    foreach ($key in $savedEnv.Keys) { [Environment]::SetEnvironmentVariable($key, $savedEnv[$key]) }
    if ($ownTemp -and (Test-Path -LiteralPath $TempDir)) { Remove-Item -LiteralPath $TempDir -Recurse -Force }
}
if ($script:failures -gt 0) { exit 1 }
exit 0
