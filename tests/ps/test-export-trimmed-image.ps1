# Plain PowerShell tests for trim export parameter binding and the dism.exe fallback.
param(
    [string]$Builder = (Join-Path $PSScriptRoot '../../scripts/Build-Win11MacOSIso.ps1'),
    [string]$TempDir
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:failures = 0
$script:passes = 0

function Pass([string]$Name) {
    $script:passes++
    Write-Output ("[v12] PASS: {0}" -f $Name)
}
function Fail([string]$Name, [string]$Detail) {
    $script:failures++
    Write-Output ("[v12] FAIL: {0}: {1}" -f $Name, $Detail)
}

# Always use a private directory. -TempDir is accepted for compatibility with the runner;
# the test never writes into a caller-supplied directory.
$TempDir = Join-Path ([IO.Path]::GetTempPath()) ('export-trim-' + [guid]::NewGuid().ToString('N'))
$script:MockCreatedMountDirs = New-Object System.Collections.Generic.List[string]
$script:MockDismountShouldFail = $false
$script:MockDismountLeavesMounted = $false
$script:TestTempDir = [IO.Path]::GetFullPath($TempDir)
$script:SavedEnvironment = @{}
foreach ($envName in @('PATH', 'DISM_MOCK_LOG', 'DISM_MOCK_EXIT', 'DISM_MOCK_WRITE')) {
    $script:SavedEnvironment[$envName] = [Environment]::GetEnvironmentVariable($envName)
}

function Assert-TestTempPath {
    param([AllowNull()][AllowEmptyString()][string]$FilePath)
    if ([string]::IsNullOrWhiteSpace($FilePath)) { throw 'Mock write path is empty.' }
    $comparison = [StringComparison]::Ordinal
    if ([IO.Path]::DirectorySeparatorChar -eq [char]92) { $comparison = [StringComparison]::OrdinalIgnoreCase }
    $full = [IO.Path]::GetFullPath($FilePath)
    $prefix = $script:TestTempDir.TrimEnd([char[]]@([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)) + [IO.Path]::DirectorySeparatorChar
    if (-not [IO.Path]::IsPathRooted($FilePath) -or -not $full.StartsWith($prefix, $comparison)) {
        throw ("Refusing to write outside the test temp directory: {0}" -f $FilePath)
    }
}

# Recorded Export-WindowsImage parameter sets from Microsoft Learn (DISM module).
# Path And Name: SourceImagePath, SourceName, DestinationImagePath
# Path And Index: SourceImagePath, SourceIndex, DestinationImagePath
# CompressionType accepts max, maximum, fast, none. Recovery is not supported by the cmdlet.
function Export-WindowsImage {
    [CmdletBinding(DefaultParameterSetName = 'Path And Index')]
    param(
        [Parameter(Mandatory = $true, ParameterSetName = 'Path And Name')]
        [Parameter(Mandatory = $true, ParameterSetName = 'Path And Index')]
        [string]$SourceImagePath,
        [Parameter(Mandatory = $true, ParameterSetName = 'Path And Name')]
        [string]$SourceName,
        [Parameter(Mandatory = $true, ParameterSetName = 'Path And Index')]
        [uint32]$SourceIndex,
        [Parameter(Mandatory = $true)]
        [string]$DestinationImagePath,
        [ValidateSet('max', 'maximum', 'fast', 'none')]
        [string]$CompressionType,
        [switch]$CheckIntegrity,
        [string]$DestinationName
    )
    $script:LastExportSet = $PSCmdlet.ParameterSetName
    $script:LastExportBound = @{}
    foreach ($k in $PSBoundParameters.Keys) { $script:LastExportBound[$k] = $PSBoundParameters[$k] }
    if ($script:ExportShouldThrow) { throw 'mock Export-WindowsImage failure' }
    Assert-TestTempPath -FilePath $DestinationImagePath
    [IO.File]::WriteAllText($DestinationImagePath, 'exported-by-cmdlet')
    return [pscustomobject]@{ Path = $DestinationImagePath }
}

function Test-SplatAgainstStub {
    param([string]$Label, [hashtable]$Splat)
    $problems = New-Object System.Collections.ArrayList
    foreach ($key in @($Splat.Keys)) {
        if ($null -eq $key -or [string]::IsNullOrWhiteSpace([string]$key)) { [void]$problems.Add('empty key') }
        $val = $Splat[$key]
        if ($null -eq $val -or ([string]$val).Trim() -eq '') { [void]$problems.Add("null or empty value for $key") }
    }
    $selectors = @(@('SourceIndex', 'SourceName') | Where-Object { $Splat.ContainsKey($_) })
    if ($selectors.Count -ne 1) { [void]$problems.Add("source selectors: $($selectors.Count)") }
    if ($Splat.ContainsKey('CompressionType')) {
        $c = [string]$Splat['CompressionType']
        if (@('max', 'maximum', 'fast', 'none') -notcontains $c) { [void]$problems.Add("invalid CompressionType '$c'") }
    }
    $allowed = @('SourceImagePath', 'SourceIndex', 'SourceName', 'DestinationImagePath', 'CompressionType', 'ErrorAction', 'CheckIntegrity', 'DestinationName')
    foreach ($key in @($Splat.Keys)) {
        if ($allowed -notcontains $key) { [void]$problems.Add("unexpected key $key") }
    }
    $script:ExportShouldThrow = $false
    try {
        $null = Export-WindowsImage @Splat
        if ($script:LastExportSet -ne 'Path And Index' -and $script:LastExportSet -ne 'Path And Name') {
            [void]$problems.Add("bound set '$($script:LastExportSet)'")
        }
    }
    catch {
        [void]$problems.Add($_.Exception.Message)
    }
    if ($problems.Count -eq 0) { Pass $Label }
    else { Fail $Label (($problems | ForEach-Object { $_ }) -join '; ') }
}

try {
    New-Item -ItemType Directory -Path $TempDir | Out-Null
    $srcText = Get-Content -LiteralPath $Builder -Raw
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($srcText, [ref]$null, [ref]$null)
    $funcs = $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)
    foreach ($f in $funcs) { . ([scriptblock]::Create($f.Extent.Text)) }

    function Write-WimMetadataDump { param([string]$Path) Assert-TestTempPath -FilePath $Path }
    $splatDir = Join-Path $TempDir 'splat'
    New-Item -ItemType Directory -Path $splatDir | Out-Null
    $splatWim = Join-Path $splatDir 'install.wim'
    $splatEsd = Join-Path $splatDir 'install.esd'
    $splatTrimWim = Join-Path $splatDir '.trim-install.wim'
    $splatTrimEsd = Join-Path $splatDir '.trim-install.esd'

    $wim = Get-ExportWindowsImageSplat -SourceImagePath $splatWim -SourceIndex 2 -DestinationImagePath $splatTrimWim
    Test-SplatAgainstStub -Label 'WIM export splat binds to one Export-WindowsImage parameter set' -Splat $wim

    $esd = Get-ExportWindowsImageSplat -SourceImagePath $splatEsd -SourceIndex 2 -DestinationImagePath $splatTrimEsd -CompressionType 'Recovery'
    Test-SplatAgainstStub -Label 'ESD export splat omits unsupported recovery CompressionType and binds' -Splat $esd
    if ($esd.ContainsKey('CompressionType')) { Fail 'ESD splat has no recovery CompressionType' ([string]$esd['CompressionType']) }
    else { Pass 'ESD splat has no recovery CompressionType' }

    $solid = Get-ExportWindowsImageSplat -SourceImagePath $splatWim -SourceIndex 1 -SourceName 'Windows 11 Pro' -DestinationImagePath $splatTrimWim -CompressionType 'recovery'
    Test-SplatAgainstStub -Label 'solid export splat keeps one selector and binds' -Splat $solid
    if ($solid.ContainsKey('SourceName')) { Fail 'solid splat uses exactly one source selector' 'SourceName was kept together with SourceIndex' }
    else { Pass 'solid splat uses exactly one source selector' }

    $named = Get-ExportWindowsImageSplat -SourceImagePath $splatWim -SourceName 'Windows 11 Pro' -DestinationImagePath $splatTrimWim -CompressionType 'fast'
    Test-SplatAgainstStub -Label 'name-only export splat binds to the name parameter set' -Splat $named

    $empty = Get-ExportWindowsImageSplat -SourceImagePath $splatWim -SourceIndex $null -SourceName '' -DestinationImagePath $splatTrimWim -CompressionType ''
    if ($empty.ContainsKey('SourceIndex') -or $empty.ContainsKey('SourceName') -or $empty.ContainsKey('CompressionType')) {
        Fail 'empty selector and compression values are omitted' (($empty.Keys | Sort-Object) -join ',')
    }
    else { Pass 'empty selector and compression values are omitted' }

    $dismount = [regex]::Match($srcText, 'Dismount-WindowsImage[^\r\n]*')
    if ($dismount.Success -and $dismount.Value -match '-Discard') { Pass 'trim verification dismounts with -Discard' }
    else { Fail 'trim verification dismounts with -Discard' $dismount.Value }

    # Fallback path: cmdlet throws, dism.exe is mocked.
    $bin = Join-Path $TempDir 'bin'
    New-Item -ItemType Directory -Path $bin -Force | Out-Null
    $log = Join-Path $TempDir 'dism-args.txt'
    $mock = Join-Path $bin 'dism.exe'
    $mockBody = @'
#!/bin/sh
printf '%s\n' "$@" > "$DISM_MOCK_LOG"
if [ -n "$DISM_MOCK_WRITE" ]; then
  dest=""
  for a in "$@"; do
    case "$a" in
      /DestinationImageFile:*) dest=${a#/DestinationImageFile:} ;;
    esac
  done
  if [ -n "$dest" ]; then printf 'partial' > "$dest"; fi
fi
exit "${DISM_MOCK_EXIT:-0}"
'@
    [IO.File]::WriteAllText($mock, $mockBody.Replace("\r\n", "\n"))
    & chmod +x $mock
    $savedPath = $env:PATH
    $env:PATH = $bin + [IO.Path]::PathSeparator + $savedPath
    $env:DISM_MOCK_LOG = $log

    function Find-Wimlib { return $null }
    function Test-TrimmedImage { param($Source, $Index, $Trimmed) $null = $Source, $Index, $Trimmed; return @() }
    function Test-WimSolid { param([string]$Path) return ([IO.Path]::GetExtension($Path) -ieq '.esd') }

    function Save-TestWimHeader {
        param([string]$FilePath, [int]$Flags)
        Assert-TestTempPath -FilePath $FilePath
        $bytes = New-Object byte[] 208
        [System.Text.Encoding]::ASCII.GetBytes('MSWIM').CopyTo($bytes, 0)
        $bytes[8] = 208
        [System.BitConverter]::GetBytes($Flags).CopyTo($bytes, 16)
        [IO.File]::WriteAllBytes($FilePath, $bytes)
    }
    $work = Join-Path $TempDir 'work'
    New-Item -ItemType Directory -Path (Join-Path $work 'sources') -Force | Out-Null
    $install = Join-Path $work 'sources/install.wim'
    Save-TestWimHeader -FilePath $install -Flags 0x80
    $dest = Join-Path $work 'sources/.trim-install.wim'

    $script:ExportShouldThrow = $true
    $env:DISM_MOCK_EXIT = '0'
    $env:DISM_MOCK_WRITE = '1'
    try {
        Export-TrimmedImage -Work $work -InstallPath $install -Index 2 -Name 'Windows 11 Pro'
        $argsText = @(Get-Content -LiteralPath $log)
        $expected = @(
            '/Export-Image',
            "/SourceImageFile:$install",
            '/SourceIndex:2',
            "/DestinationImageFile:$dest",
            '/Compress:none'
        )
        if (($argsText -join '|') -eq ($expected -join '|')) { Pass 'dism.exe fallback arguments after Export-WindowsImage throws' }
        else { Fail 'dism.exe fallback arguments after Export-WindowsImage throws' ($argsText -join ' ') }
        if (Test-Path -LiteralPath $install) { Pass 'dism.exe fallback success keeps the trimmed image in place' }
        else { Fail 'dism.exe fallback success keeps the trimmed image in place' 'install.wim missing' }
    }
    catch {
        Fail 'dism.exe fallback succeeds when exit code is 0' $_.Exception.Message
    }

    Save-TestWimHeader -FilePath $install -Flags 0x80
    if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Force }
    $env:DISM_MOCK_EXIT = '5'
    $env:DISM_MOCK_WRITE = '1'
    $failed = $false
    $message = ''
    try {
        Export-TrimmedImage -Work $work -InstallPath $install -Index 2 -Name 'Windows 11 Pro'
    }
    catch {
        $failed = $true
        $message = $_.Exception.Message
    }
    if ($failed -and $message -match 'dism\.exe /Export-Image failed with exit code 5') { Pass 'dism.exe fallback throws a clear error on non-zero exit' }
    else { Fail 'dism.exe fallback throws a clear error on non-zero exit' $message }
    if (-not (Test-Path -LiteralPath $dest)) { Pass 'dism.exe fallback deletes a partial destination after non-zero exit' }
    else { Fail 'dism.exe fallback deletes a partial destination after non-zero exit' 'partial file remains' }

    # Compression mapping through both the cmdlet and the dism.exe fallback.
    $cases = @(
        @{ Label = 'LZX'; Leaf = 'install.wim'; Flags = 0x40082; Compression = 'LZX'; Expected = 'max' },
        @{ Label = 'XPRESS'; Leaf = 'install.wim'; Flags = 0x20082; Compression = 'XPRESS'; Expected = 'fast' },
        @{ Label = 'None'; Leaf = 'install.wim'; Flags = 0x80; Compression = 'None'; Expected = 'none' },
        @{ Label = 'LZMS'; Leaf = 'install.wim'; Flags = 0x80082; Compression = 'LZMS'; Expected = 'recovery' },
        @{ Label = 'ESD'; Leaf = 'install.esd'; Flags = 0x80082; Compression = 'LZMS'; Expected = 'recovery' },
        @{ Label = 'solid WIM'; Leaf = 'install.wim'; Flags = 0x80082; Compression = 'LZMS'; Expected = 'recovery'; Solid = $true },
        @{ Label = 'unknown header flags'; Leaf = 'install.wim'; Flags = 0x82; Compression = 'Mystery'; Expected = 'max'; Unknown = $true },
        @{ Label = 'unreadable compression'; Leaf = 'install.wim'; Flags = -1; Compression = ''; Expected = 'max'; Unknown = $true }
    )
    $script:CapturedWarnings = New-Object System.Collections.ArrayList
    function Write-Warn2 { param([string]$Message) [void]$script:CapturedWarnings.Add($Message) }
    $script:MockCompression = ''
    $script:UseMockWimlib = $false
    $script:MockSolid = $false
    function Find-Wimlib { if ($script:UseMockWimlib) { return 'mock-wimlib' }; return $null }
    function Test-WimSolid { param([string]$Path) return ($script:MockSolid -or ([IO.Path]::GetExtension($Path) -ieq '.esd')) }
    $nativeAst = @($funcs | Where-Object { $_.Name -eq 'Invoke-Native' })[0]
    Set-Item -Path Function:Invoke-OriginalNative -Value ([scriptblock]::Create($nativeAst.Body.Extent.Text.Trim().TrimStart('{').TrimEnd('}')))
    function Invoke-Native {
        param([string]$Exe, [string[]]$Arguments)
        if ($Exe -eq 'mock-wimlib') {
            if ($script:MockCompression) { return @{ Code = 0; Text = ("Compression:    {0}" -f $script:MockCompression) } }
            return @{ Code = 1; Text = 'unreadable' }
        }
        foreach ($argument in $Arguments) {
            if ($argument.StartsWith('/DestinationImageFile:')) {
                Assert-TestTempPath -FilePath $argument.Substring('/DestinationImageFile:'.Length)
            }
        }
        return (Invoke-OriginalNative -Exe $Exe -Arguments $Arguments)
    }

    $env:DISM_MOCK_EXIT = '0'
    $env:DISM_MOCK_WRITE = '1'
    foreach ($provider in @('header', 'wimlib')) {
        $script:UseMockWimlib = ($provider -eq 'wimlib')
        foreach ($case in $cases) {
            foreach ($mode in @('cmdlet', 'fallback')) {
                $label = ('{0} compression, {1}, {2} path -> {3}' -f $case.Label, $provider, $mode, $case.Expected)
                try {
                    $caseDir = Join-Path $TempDir ('compression-' + [guid]::NewGuid().ToString('N'))
                    New-Item -ItemType Directory -Path $caseDir -Force | Out-Null
                    $caseFile = Join-Path $caseDir $case.Leaf
                    $caseDest = Join-Path $caseDir ('.trim-' + $case.Leaf)
                    Assert-TestTempPath -FilePath $caseFile
                    Assert-TestTempPath -FilePath $caseDest
                    if ($case.Flags -eq -1) { [IO.File]::WriteAllText($caseFile, 'not a wim') }
                    else { Save-TestWimHeader -FilePath $caseFile -Flags $case.Flags }
                    $script:MockCompression = $case.Compression
                    $script:MockSolid = $case.ContainsKey('Solid')
                    $script:ExportShouldThrow = ($mode -eq 'fallback')
                    $script:LastExportBound = @{}
                    $script:LastExportSet = ''
                    $script:CapturedWarnings.Clear()
                    if (Test-Path -LiteralPath $log) { Remove-Item -LiteralPath $log -Force }

                    Export-TrimmedImage -Work $caseDir -InstallPath $caseFile -Index 2 -Name 'Windows 11 Pro' 6>$null

                    $errorsFound = New-Object System.Collections.ArrayList
                    if ($case.Expected -eq 'recovery') {
                        if ($script:LastExportSet) { [void]$errorsFound.Add('recovery export called Export-WindowsImage') }
                        $mappedSplat = Get-ExportWindowsImageSplat -SourceImagePath $caseFile -SourceIndex 2 -DestinationImagePath $caseDest -CompressionType 'recovery'
                        if ($mappedSplat.ContainsKey('CompressionType')) { [void]$errorsFound.Add('recovery CompressionType was included in the cmdlet splat') }
                        $usedDism = $true
                    }
                    else {
                        if (-not $script:LastExportBound.ContainsKey('CompressionType') -or $script:LastExportBound['CompressionType'] -ne $case.Expected) {
                            [void]$errorsFound.Add(('cmdlet CompressionType was ''{0}''' -f $script:LastExportBound['CompressionType']))
                        }
                        $usedDism = ($mode -eq 'fallback')
                    }
                    if ($usedDism) {
                        if (-not (Test-Path -LiteralPath $log)) { [void]$errorsFound.Add('dism.exe was not called') }
                        else {
                            $dismArgs = @(Get-Content -LiteralPath $log)
                            if ($dismArgs -notcontains ('/Compress:' + $case.Expected)) { [void]$errorsFound.Add(('dism.exe arguments: ' + ($dismArgs -join ' '))) }
                        }
                    }
                    elseif (Test-Path -LiteralPath $log) { [void]$errorsFound.Add('unexpected dism.exe call') }

                    $unknownWarnings = @($script:CapturedWarnings | Where-Object { $_ -match 'Unknown source compression' })
                    if ($case.ContainsKey('Unknown')) {
                        if ($unknownWarnings.Count -ne 1 -or $unknownWarnings[0] -notmatch 'using max compression') {
                            [void]$errorsFound.Add(('expected one unknown-compression warning; got: ' + (@($script:CapturedWarnings) -join ' | ')))
                        }
                    }
                    elseif ($unknownWarnings.Count -ne 0) { [void]$errorsFound.Add('unexpected unknown-compression warning') }
                    if ($errorsFound.Count -eq 0) { Pass $label }
                    else { Fail $label ($errorsFound -join '; ') }
                }
                catch { Fail $label $_.Exception.Message }
                finally {
                    if ($caseDir -and (Test-Path -LiteralPath $caseDir)) { Remove-Item -LiteralPath $caseDir -Recurse -Force -ErrorAction SilentlyContinue }
                }
            }
        }
    }
    $script:UseMockWimlib = $false


    # Fast 4MB buffered Get-Sha256 matches known SHA-256 vector.
    $shaFile = Join-Path $TempDir 'sha-vec.txt'
    [IO.File]::WriteAllText($shaFile, 'abc', (New-Object System.Text.UTF8Encoding($false)))
    $gotSha = Get-Sha256 $shaFile
    if ($gotSha -eq 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad') { Pass 'Get-Sha256 matches known SHA-256 vector' }
    else { Fail 'Get-Sha256 matches known SHA-256 vector' $gotSha }

    # Safe mount/dismount: verify Dismount-WindowsImage -Discard + Get-WindowsImage -Mounted check + corrupt cleanup on failure.
    $script:MockMountedDirs = New-Object System.Collections.ArrayList
    $script:MockDismountShouldFail = $false
    $script:MockDismountLeavesMounted = $false
    $script:MockCorruptCleanupCalled = 0
    $script:MockLastMountDir = ''
    function Mount-WindowsImage {
        param([string]$ImagePath, [int]$Index, [string]$Path, [switch]$ReadOnly)
        $script:MockLastMountDir = $Path
        $script:MockCreatedMountDirs.Add($Path)
        [void]$script:MockMountedDirs.Add($Path)
        [IO.File]::WriteAllText((Join-Path $Path 'sample.txt'), 'hello', (New-Object System.Text.UTF8Encoding($false)))
    }
    function Get-WindowsImage {
        param([switch]$Mounted)
        if ($Mounted) {
            return @($script:MockMountedDirs | ForEach-Object { [PSCustomObject]@{ Path = $_ } })
        }
        return @()
    }
    function Dismount-WindowsImage {
        [CmdletBinding(DefaultParameterSetName = 'Discard')]
        param(
            [Parameter(Mandatory = $true)][string]$Path,
            [Parameter(ParameterSetName = 'Discard', Mandatory = $true)][switch]$Discard,
            [Parameter(ParameterSetName = 'Save', Mandatory = $true)][switch]$Save
        )
        if ($script:MockDismountShouldFail) { throw 'simulated dismount failure' }
        if (-not $script:MockDismountLeavesMounted) {
            $script:MockMountedDirs.Remove($Path)
            Remove-Item -LiteralPath (Join-Path $Path 'sample.txt') -Force -ErrorAction SilentlyContinue
        }
    }
    function Clear-WindowsCorruptMountPoint {
        $script:MockCorruptCleanupCalled++
    }

    $entriesOk = Get-MountedImageEntries -Path (Join-Path $TempDir 'fake.wim') -Index 1
    if ($entriesOk.ContainsKey('/sample.txt') -and -not (Test-Path -LiteralPath $script:MockLastMountDir)) {
        Pass 'Get-MountedImageEntries dismounts cleanly and removes empty mount directory'
    } else {
        Fail 'Get-MountedImageEntries dismounts cleanly and removes empty mount directory' ("exists=" + (Test-Path -LiteralPath $script:MockLastMountDir))
    }

    # Simulate dismount failure: must run Clear-WindowsCorruptMountPoint, NOT delete mounted dir, and surface the error.
    $script:MockDismountShouldFail = $true
    $script:MockDismountLeavesMounted = $true
    $script:MockCorruptCleanupCalled = 0
    $dismountFailed = $false
    $dismountMsg = ''
    try {
        $null = Get-MountedImageEntries -Path (Join-Path $TempDir 'fake.wim') -Index 1
    } catch {
        $dismountFailed = $true
        $dismountMsg = $_.Exception.Message
    }
    $stillExists = (Test-Path -LiteralPath $script:MockLastMountDir)
    if ($dismountFailed -and $dismountMsg -match 'Failed to dismount temporary image') {
        Pass 'Get-MountedImageEntries surfaces dismount error when dismount fails'
    } else {
        Fail 'Get-MountedImageEntries surfaces dismount error when dismount fails' $dismountMsg
    }
    if ($script:MockCorruptCleanupCalled -ge 1) {
        Pass 'Get-MountedImageEntries runs Clear-WindowsCorruptMountPoint on dismount failure'
    } else {
        Fail 'Get-MountedImageEntries runs Clear-WindowsCorruptMountPoint on dismount failure' 'cleanup not called'
    }
    if ($stillExists -and (Test-Path -LiteralPath (Join-Path $script:MockLastMountDir 'sample.txt'))) {
        Pass 'Get-MountedImageEntries refuses to delete a still-mounted directory'
    } else {
        Fail 'Get-MountedImageEntries refuses to delete a still-mounted directory' 'mounted content was removed'
    }
    # Clean up the simulated mount dir after asserting it was preserved.
    if ($stillExists) { Remove-Item -LiteralPath $script:MockLastMountDir -Recurse -Force -ErrorAction SilentlyContinue }
    $script:MockMountedDirs.Clear()

    $env:PATH = $savedPath
}
finally {
    foreach ($mockMount in $script:MockCreatedMountDirs) {
        if ($mockMount -and (Test-Path -LiteralPath $mockMount)) {
            $mockAttrs = [System.IO.File]::GetAttributes($mockMount)
            if (($mockAttrs -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                Remove-Item -LiteralPath $mockMount -Recurse -Force -ErrorAction Stop
            }
            else {
                [System.IO.Directory]::Delete($mockMount, $false)
            }
        }
    }
    foreach ($envName in @($script:SavedEnvironment.Keys)) {
        [Environment]::SetEnvironmentVariable($envName, $script:SavedEnvironment[$envName])
    }
    if (Test-Path -LiteralPath $TempDir) { Remove-Item -LiteralPath $TempDir -Recurse -Force -ErrorAction SilentlyContinue }
}

$mockMountLeaks = @($script:MockCreatedMountDirs | Where-Object { Test-Path -LiteralPath $_ })
if ($script:MockCreatedMountDirs.Count -gt 0 -and $mockMountLeaks.Count -eq 0) {
    Pass 'no win11macos-mnt-* directories created by the mount tests remain'
}
else {
    Fail 'no win11macos-mnt-* directories created by the mount tests remain' ($mockMountLeaks -join ', ')
}

if (-not (Test-Path -LiteralPath $TempDir)) { Pass 'export test temp directory was removed' }
else { Fail 'export test temp directory was removed' ("still exists: {0}" -f $TempDir) }

Write-Output ("[v12] export-trim tests: {0} passed, {1} failed" -f $script:passes, $script:failures)
if ($script:failures -gt 0) { exit 1 }
exit 0
