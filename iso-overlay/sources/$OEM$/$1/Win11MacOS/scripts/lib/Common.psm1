#Requires -Version 5.1
Set-StrictMode -Version Latest

$script:KitRoot = 'C:\Win11MacOS'
$script:BackupDir = Join-Path $script:KitRoot 'backup'
$script:LogDir = Join-Path $script:KitRoot 'logs'
$script:StateDir = Join-Path $script:KitRoot 'state'
$script:StateFile = Join-Path $script:BackupDir 'state.json'
$script:AgentRoot = Join-Path $script:KitRoot 'agent-control'

function Initialize-WinMacOSDirectories {
    [CmdletBinding()]
    param()
    $createdBackup = -not (Test-Path -LiteralPath $script:BackupDir)
    foreach ($dir in @($script:KitRoot, $script:BackupDir, $script:LogDir, $script:StateDir)) {
        if (-not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
    }
    if ($createdBackup) {
        Protect-WinMacOSBackupDirectory
    }
}

function Protect-WinMacOSBackupDirectory {
    [CmdletBinding()]
    param()
    $dir = Get-Item -LiteralPath $script:BackupDir -Force -ErrorAction Stop
    if (($dir.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing to use backup directory that is a reparse point: $($script:BackupDir)"
    }
    # Administrators and SYSTEM only. The current user is not granted access.
    if (Test-WinMacOSIsWindows) {
        Set-WinMacOSDirectoryAcl -Path $script:BackupDir -Mode AdminOnly
    }
    if (Test-Path -LiteralPath $script:StateFile) {
        $item = Get-Item -LiteralPath $script:StateFile -Force -ErrorAction Stop
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing to use backup state that is a reparse point: $($script:StateFile)"
        }
    }
}

function Write-WinMacOSAtomicText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content
    )
    $dir = Split-Path -Parent $Path
    $tmp = Join-Path $dir ('.' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [System.IO.File]::WriteAllText($tmp, $Content, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $Path -Force -ErrorAction Stop
    } finally {
        if ([System.IO.File]::Exists($tmp)) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    }
}

function Write-WinMacOSLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string]$Level = 'INFO',
        [string]$LogName = 'win11-macos.log'
    )
    Initialize-WinMacOSDirectories
    $ts = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $line = "[$ts] [$Level] $Message"
    try {
        # Append relative to an opened kit-root handle so a planted logs junction
        # cannot redirect the write. The log line includes its own newline.
        Write-WinMacOSHandleRelativeText -Directory $script:KitRoot -CreateChildDirectory 'logs' -FileName $LogName -Content ($line + [char]10) -Append -ErrorAction Stop
    } catch {
        # Fallback if log file is locked or the handle-relative write is refused.
    }
    Write-Host $line
}

function Get-KitConfig {
    [CmdletBinding()]
    param()
    $path = Join-Path $script:KitRoot 'kit.json'
    if (Test-Path -LiteralPath $path) {
        return (Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json)
    }
    return [PSCustomObject]@{
        name         = 'win11-macos-edition'
        version      = '1.1.0'
        theme        = 'dark'
        locale       = 'en-US'
        agentControl = [PSCustomObject]@{
            enabled    = $true
            host       = '127.0.0.1'
            port       = 8765
            lanEnabled = $false
        }
        openSsh      = [PSCustomObject]@{
            enabled = $true
        }
    }
}

function Update-SessionPath {
    [CmdletBinding()]
    param()
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $parts = @()
    if ($machinePath) { $parts += $machinePath }
    if ($userPath) { $parts += $userPath }
    $env:Path = ($parts -join ';')
    return $env:Path
}

function Set-RestrictedAcl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [string]$OwnerAccount = "$env:USERDOMAIN\$env:USERNAME",
        [ValidateSet('R', 'M', 'F')]
        [string]$OwnerPermission = 'R',
        [switch]$IncludeAdministrators
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Path does not exist for ACL lock: $Path"
    }
    $inherit = ''
    if ($IncludeAdministrators -and (Test-Path -LiteralPath $Path -PathType Container)) {
        $inherit = '(OI)(CI)'
    }
    $grantOwner = "$($OwnerAccount):$($inherit)($OwnerPermission)"
    $grantSystem = "SYSTEM:$($inherit)(F)"
    $grants = @('/grant:r', $grantOwner, '/grant:r', $grantSystem)
    if ($IncludeAdministrators) {
        $grants += @('/grant:r', "*S-1-5-32-544:$($inherit)(F)")
    }
    & icacls.exe $Path /inheritance:r @grants | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "icacls failed for $Path (exit $LASTEXITCODE)"
    }
    if ($IncludeAdministrators) {
        # Remove explicit permissions left for any other principal on an existing folder.
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        $allowedSids = @(
            'S-1-5-18',
            'S-1-5-32-544',
            ([System.Security.Principal.NTAccount]$OwnerAccount).Translate([System.Security.Principal.SecurityIdentifier]).Value
        )
        $changed = $false
        foreach ($rule in @($acl.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]))) {
            if ($allowedSids -notcontains $rule.IdentityReference.Value) {
                [void]$acl.RemoveAccessRuleSpecific($rule)
                $changed = $true
            }
        }
        if ($changed) { Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop }
    }
}

function Get-WinMacOSTrustRecords {
    [CmdletBinding()]
    param()
    # Process-wide so that reimporting this module during setup keeps the results.
    $domain = [AppDomain]::CurrentDomain
    $key = 'Win11MacOS.TrustVerificationRecords'
    $records = $domain.GetData($key)
    if ($null -eq $records) {
        $records = @{}
        $domain.SetData($key, $records)
    }
    return ,$records
}

function Set-WinMacOSCursorVerification {
    [CmdletBinding()]
    param(
        [switch]$Clear,
        [AllowEmptyString()][string]$Url = '',
        [AllowEmptyString()][string]$Sha256 = '',
        [ValidateSet('PASS', 'FAIL', 'not performed')][string]$HashCheck = 'not performed',
        [AllowEmptyString()][string]$Result = ''
    )
    $records = Get-WinMacOSTrustRecords
    if ($Clear) {
        $records.Remove('cursor-verification')
        return
    }
    $records['cursor-verification'] = @{
        Url = $Url; Sha256 = $Sha256; HashCheck = $HashCheck; Result = $Result
    }
}

function Get-WinMacOSCursorVerification {
    [CmdletBinding()]
    param()
    $records = Get-WinMacOSTrustRecords
    if ($records.ContainsKey('cursor-verification')) {
        $record = $records['cursor-verification']
        return [PSCustomObject]@{
            Url       = [string]$record.Url
            Sha256    = [string]$record.Sha256
            HashCheck = [string]$record.HashCheck
            Result    = [string]$record.Result
        }
    }
}

function Test-FileSha256 {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [Parameter(Mandatory = $true)]
        [string]$ExpectedSha256
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        return $false
    }
    $actual = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    return ($actual -eq $ExpectedSha256.Trim().ToLowerInvariant())
}

function New-WinMacOSVerificationException {
    # Typed marker for hash / signer / trust-policy failures (possible tampering).
    # Plain network or download failures stay ordinary exceptions.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [Parameter(Mandatory = $true)][ValidateSet('hash', 'signer', 'policy', 'staging', 'dependency')][string]$Kind
    )
    $ex = New-Object System.Security.SecurityException($Message)
    $ex.Data['WinMacOSVerificationFailure'] = $Kind
    return $ex
}

function Test-WinMacOSVerificationFailure {
    # True when an error record (or any inner exception) carries the verification marker.
    [CmdletBinding()]
    param([AllowNull()][object]$ErrorRecord)
    if ($null -eq $ErrorRecord) { return $false }
    $starts = New-Object System.Collections.Generic.List[object]
    $starts.Add($ErrorRecord)
    if ($ErrorRecord -is [System.Management.Automation.ErrorRecord] -and $null -ne $ErrorRecord.Exception) {
        $starts.Add($ErrorRecord.Exception)
    }
    foreach ($start in $starts) {
        $e = $start
        $depth = 0
        while ($null -ne $e -and $depth -lt 16) {
            if ($e -is [System.Exception] -and $null -ne $e.Data -and $e.Data.Contains('WinMacOSVerificationFailure')) {
                return $true
            }
            if ($e -is [System.Exception]) { $e = $e.InnerException } else { break }
            $depth++
        }
    }
    return $false
}

function Invoke-SafeHttpsDownload {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Url,
        [Parameter(Mandatory = $true)]
        [string]$Destination,
        [Parameter(Mandatory = $true)]
        [string]$ExpectedSha256
    )
    (Get-WinMacOSTrustRecords).Remove('current')
    $uri = [System.Uri]$Url
    if ($uri.Scheme -ne 'https') {
        throw (New-WinMacOSVerificationException -Kind policy -Message ("Refusing non-HTTPS download URL: $Url"))
    }
    if ($Url -match '(?i)/releases/latest(/|$|\?)') {
        throw (New-WinMacOSVerificationException -Kind policy -Message ("Refusing unpinned 'releases/latest' download URL: $Url"))
    }
    $cleanSha = if ($ExpectedSha256) { $ExpectedSha256.Trim().ToLowerInvariant() } else { '' }
    if ($cleanSha -notmatch '^[0-9a-f]{64}$') {
        throw (New-WinMacOSVerificationException -Kind policy -Message ("Refusing download without a valid 64-hex pinned SHA-256 for $Url"))
    }
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $forbiddenRoots = @(
        $env:TEMP,
        $env:TMP,
        $env:LOCALAPPDATA,
        $(if ($env:USERPROFILE) { Join-Path $env:USERPROFILE 'Downloads' } else { $null })
    ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    $destFull = [System.IO.Path]::GetFullPath($Destination)
    foreach ($badRoot in $forbiddenRoots) {
        $badFull = [System.IO.Path]::GetFullPath($badRoot).TrimEnd([char]'\', [char]'/')
        if ($destFull.StartsWith($badFull + [System.IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -or
            [string]::Equals($destFull, $badFull, [StringComparison]::OrdinalIgnoreCase)) {
            throw (New-WinMacOSVerificationException -Kind policy -Message ("Refusing to download into user-writable path: $Destination"))
        }
    }
    $stagingDir = Initialize-WinMacOSStagingDirectory
    $parent = Split-Path -Parent $Destination
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $stageFile = Join-Path $stagingDir ('dl-' + [guid]::NewGuid().ToString('N') + '.tmp')
    $records = Get-WinMacOSTrustRecords
    $record = @{ HashCheck = 'FAIL'; SignatureCheck = 'not performed'; Signer = 'not checked'; ActualSha256 = ''; FilePath = $destFull; Url = $Url }
    $records['url:' + $Url] = $record
    $records['current'] = $record
    $downloadCompleted = $false
    try {
        $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest -Uri $Url -OutFile $stageFile -UseBasicParsing -UserAgent 'Win11MacOS-ISO-Kit/1.2 (+https://github.com/xBandaku/win11-macos-iso-kit)' -ErrorAction Stop
        if (-not (Test-FileSha256 -Path $stageFile -ExpectedSha256 $cleanSha)) {
            throw (New-WinMacOSVerificationException -Kind hash -Message ("SHA-256 verification failed for $Url (expected $cleanSha)"))
        }
        $record.ActualSha256 = (Get-FileHash -LiteralPath $stageFile -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
        if ($record.ActualSha256 -ne $cleanSha) {
            throw (New-WinMacOSVerificationException -Kind hash -Message ("SHA-256 verification failed for $Url (expected $cleanSha)"))
        }
        $record.HashCheck = 'PASS'
        Move-Item -LiteralPath $stageFile -Destination $Destination -Force
        $downloadCompleted = $true
    } finally {
        if (-not $downloadCompleted) {
            $records.Remove('current')
        }
        if (Test-Path -LiteralPath $stageFile) {
            Remove-Item -LiteralPath $stageFile -Force -ErrorAction SilentlyContinue
        }
    }
}
function Test-WingetPackageInstalled {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$PackageId
    )
    try {
        $output = & winget list --id $PackageId --exact --accept-source-agreements 2>&1
        if ($LASTEXITCODE -eq 0 -and ($output -join "`n") -match [regex]::Escape($PackageId)) {
            return $true
        }
    } catch {
        return $false
    }
    return $false
}

$script:PinnedWingetPackages = [PSCustomObject]@{
    Runtime = @(
        'Microsoft.WindowsTerminal',
        'Git.Git',
        'Python.Python.3.12',
        'OpenJS.NodeJS.LTS'
    )
    Desktop = @(
        'Seelen.SeelenUI',
        'Flow-Launcher.Flow-Launcher',
        'Microsoft.PowerToys',
        'ArminOsaj.AutoDarkMode',
        'Flameshot.Flameshot',
        'voidtools.Everything',
        'Klocman.BulkCrapUninstaller',
        'JanDeDobbeleer.OhMyPosh',
        'M2Team.NanaZip',
        'QL-Win.QuickLook',
        'ModernFlyouts.ModernFlyouts',
        'FilesCommunity.Files',
        'LocalSend.LocalSend',
        'Ditto.Ditto',
        'MicaForEveryone.MicaForEveryone',
        'DuongDieuPhap.ImageGlass'
    )
}

function Get-WinMacOSPinnedPackages {
    [CmdletBinding()]
    param([ValidateSet('All', 'Runtime', 'Desktop')][string]$Group = 'All')
    switch ($Group) {
        'Runtime' { return @($script:PinnedWingetPackages.Runtime) }
        'Desktop' { return @($script:PinnedWingetPackages.Desktop) }
        default   { return @(@($script:PinnedWingetPackages.Runtime) + @($script:PinnedWingetPackages.Desktop)) }
    }
}

function Get-WinMacOSReparseTag {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not ('WinMacOSReparseInfo' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public static class WinMacOSReparseInfo {
    [StructLayout(LayoutKind.Sequential)]
    private struct AttributeTagInfo {
        public uint FileAttributes;
        public uint ReparseTag;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFileW(
        string fileName, uint desiredAccess, uint shareMode, IntPtr securityAttributes,
        uint creationDisposition, uint flagsAndAttributes, IntPtr templateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetFileInformationByHandleEx(
        SafeFileHandle file, int informationClass, out AttributeTagInfo information, uint bufferSize);

    public static uint GetTag(string path) {
        string nativePath = path;
        if (!nativePath.StartsWith(@"\\?\")) {
            if (nativePath.StartsWith(@"\\")) {
                nativePath = @"\\?\UNC\" + nativePath.Substring(2);
            } else {
                nativePath = @"\\?\" + nativePath;
            }
        }
        // Read attributes only, and open the reparse point itself, even if its target is missing.
        const uint FILE_READ_ATTRIBUTES = 0x80;
        const uint FILE_SHARE_ALL = 0x7;
        const uint OPEN_EXISTING = 3;
        const uint FILE_FLAG_OPEN_REPARSE_POINT = 0x00200000;
        const uint FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;
        using (SafeFileHandle handle = CreateFileW(nativePath, FILE_READ_ATTRIBUTES, FILE_SHARE_ALL,
            IntPtr.Zero, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS, IntPtr.Zero)) {
            if (handle.IsInvalid) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
            AttributeTagInfo info;
            if (!GetFileInformationByHandleEx(handle, 9, out info, (uint)Marshal.SizeOf(typeof(AttributeTagInfo)))) {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            if ((info.FileAttributes & 0x400) == 0) {
                throw new InvalidOperationException("The path changed while its reparse tag was being read.");
            }
            return info.ReparseTag;
        }
    }
}
'@ -ErrorAction Stop
    }
    return [WinMacOSReparseInfo]::GetTag($Path)
}

function Assert-WinMacOSNotLink {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)
    $linkType = ''
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($null -ne $item) {
            $property = $item.PSObject.Properties['LinkType']
            if ($null -ne $property -and $null -ne $property.Value) {
                $linkType = [string]$property.Value
            }
        }
    } catch {
        # Dangling links may not be returned by Get-Item; inspect the reparse tag instead.
    }

    $message = ''
    if ($linkType -in @('SymbolicLink', 'Junction')) {
        $message = "Rejected restore destination because it or a parent is a junction or symbolic link: $Path"
    } else {
        $tag = [uint32]0
        try {
            $result = Get-WinMacOSReparseTag -Path $Path -ErrorAction Stop
            if ($null -eq $result) { throw 'No reparse tag was returned.' }
            $tag = [uint32]$result
            if ($tag -eq 0) { throw 'The reparse tag is empty.' }
        } catch {
            $message = "Rejected restore destination because its reparse tag could not be determined; treating it as a junction or symbolic link: $Path ($($_.Exception.Message))"
        }
        # IO_REPARSE_TAG_SYMLINK = 0xA000000C; IO_REPARSE_TAG_MOUNT_POINT (junction) = 0xA0000003.
        if (-not $message -and ($tag -eq [uint32]0xA000000CL -or $tag -eq [uint32]0xA0000003L)) {
            $message = "Rejected restore destination because it or a parent is a junction or symbolic link: $Path"
        }
    }
    if ($message) {
        Write-WinMacOSLog -Message $message -Level 'ERROR' -LogName 'uninstall.log' | Out-Null
        throw $message
    }
    # Other reparse points, such as OneDrive cloud placeholders, are allowed.
}

function Assert-WinMacOSNoReparsePoint {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)
    $full = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($Path))
    $current = $full
    while (-not [string]::IsNullOrEmpty($current)) {
        $attributes = $null
        try {
            # GetAttributes reads the attributes of the link itself.
            $attributes = [IO.File]::GetAttributes($current)
        } catch {
            $ex = $_.Exception
            while ($null -ne $ex.InnerException) { $ex = $ex.InnerException }
            if (-not ($ex -is [IO.FileNotFoundException] -or $ex -is [IO.DirectoryNotFoundException])) {
                throw "Could not inspect restore path $current : $($ex.Message)"
            }
        }
        if ($null -ne $attributes -and ($attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            Assert-WinMacOSNotLink -Path $current -ErrorAction Stop
        }
        $current = [IO.Path]::GetDirectoryName($current)
    }
}

function Protect-WinMacOSScriptsDirectory {
    [CmdletBinding()]
    param()
    $dir = Join-Path $script:KitRoot 'scripts'
    Assert-WinMacOSNoReparsePoint -Path $dir
    # Check descendants before applying inherited permissions, without following links.
    $children = New-Object System.Collections.Generic.List[string]
    $pending = New-Object System.Collections.Generic.Queue[string]
    $pending.Enqueue($dir)
    while ($pending.Count -gt 0) {
        $folder = $pending.Dequeue()
        foreach ($child in [IO.Directory]::GetFileSystemEntries($folder)) {
            $attrs = [IO.File]::GetAttributes($child)
            if (($attrs -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                Assert-WinMacOSNotLink -Path $child -ErrorAction Stop
            }
            $children.Add($child)
            if (($attrs -band [IO.FileAttributes]::Directory) -ne 0) { $pending.Enqueue($child) }
        }
    }

    # Administrators and SYSTEM full control, Users read and execute. The current user is not granted full control.
    & icacls.exe $dir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)(F)' /grant:r '*S-1-5-32-544:(OI)(CI)(F)' /grant:r '*S-1-5-32-545:(OI)(CI)(RX)' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not secure scripts directory: $dir" }
    & icacls.exe $dir /setowner '*S-1-5-32-544' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not set the scripts directory owner: $dir" }

    # Replace any explicit permissions on existing children with inherited ones.
    foreach ($child in $children) {
        & icacls.exe $child /reset | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "icacls failed to reset permissions for $child (exit $LASTEXITCODE)"
        }
    }
}

function Get-WinMacOSInstalledPythonDetails {
    [CmdletBinding()]
    param()
    $versions = New-Object System.Collections.Generic.List[string]
    $scopes = New-Object System.Collections.Generic.List[string]
    $registryFound = $false
    $machineRegistryFound = $false
    $userRegistryFound = $false
    $wingetFound = [bool](Test-WingetPackageInstalled -PackageId 'Python.Python.3.12')

    if ($wingetFound) {
        try {
            $output = @(& winget list --id 'Python.Python.3.12' --exact --accept-source-agreements 2>&1)
            foreach ($line in $output) {
                if (([string]$line) -match '(?:^|\s)Python\.Python\.3\.12\s+(\S+)') {
                    $value = $Matches[1]
                    if (-not $versions.Contains($value)) { $versions.Add($value) }
                }
            }
        } catch {}
    }

    $locations = @(
        @('HKLM:\SOFTWARE\Python\PythonCore\3.12', 'machine'),
        @('HKLM:\SOFTWARE\WOW6432Node\Python\PythonCore\3.12', 'machine'),
        @('HKCU:\Software\Python\PythonCore\3.12', 'user'),
        @('HKCU:\Software\Python\PythonCore\3.12-32', 'user')
    )
    if ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT) {
        foreach ($location in $locations) {
            try {
                $key = [string]$location[0]
                if (Test-Path -LiteralPath $key) {
                    $registryFound = $true
                    if ([string]$location[1] -eq 'machine') { $machineRegistryFound = $true } else { $userRegistryFound = $true }
                    $item = Get-Item -LiteralPath $key -ErrorAction Stop
                    $version = [string]$item.GetValue('Version')
                    $installPath = ''
                    if (Test-Path -LiteralPath ($key + '\InstallPath')) {
                        $installKey = Get-Item -LiteralPath ($key + '\InstallPath') -ErrorAction Stop
                        $installPath = [string]$installKey.GetValue('')
                    }
                    if (-not $version -and $installPath) {
                        $exe = Join-Path $installPath 'python.exe'
                        if (Test-Path -LiteralPath $exe -PathType Leaf) {
                            $fileVersion = (Get-Item -LiteralPath $exe -ErrorAction Stop).VersionInfo
                            $version = '{0}.{1}.{2}' -f $fileVersion.FileMajorPart, $fileVersion.FileMinorPart, $fileVersion.FileBuildPart
                        }
                    }
                    if ($version -and -not $versions.Contains($version)) { $versions.Add($version) }
                    $scope = [string]$location[1]
                    if (-not $scopes.Contains($scope)) { $scopes.Add($scope) }
                }
            } catch {
                if (-not $scopes.Contains('unknown')) { $scopes.Add('unknown') }
            }
        }
    }
    $versionText = if ($versions.Count) { $versions -join ', ' } else { 'unknown' }
    $scopeText = if ($scopes.Count) { $scopes -join ', ' } else { 'unknown' }
    $matchesExpected = ($versions.Count -eq 1 -and $versions[0] -eq '3.12.10' -and
                        $scopes.Count -eq 1 -and $scopes[0] -eq 'machine')
    return [PSCustomObject]@{
        Installed = (($wingetFound -or $registryFound) -and -not ($userRegistryFound -and -not $machineRegistryFound))
        UserScopeOnly = [bool]($userRegistryFound -and -not $machineRegistryFound)
        Version = [string]$versionText
        Scope = [string]$scopeText
        MatchesExpected = [bool]$matchesExpected
    }
}

function Get-WinMacOSAgentPathState {
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        $attributes = [System.IO.File]::GetAttributes($Path)
    } catch {
        $ex = $_.Exception
        while ($null -ne $ex.InnerException) { $ex = $ex.InnerException }
        if ($ex -is [System.IO.FileNotFoundException] -or $ex -is [System.IO.DirectoryNotFoundException]) {
            return 'Missing'
        }
        return 'Unknown'
    }
    if (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { return 'Link' }
    if (($attributes -band [System.IO.FileAttributes]::Directory) -ne 0) { return 'Directory' }
    return 'File'
}

function Get-WinMacOSAgentEnableBlockReason {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Root)
    try {
        $agent = Join-Path $Root 'agent-control'
        $venv = Join-Path $agent 'venv'
        $scripts = Join-Path $venv 'Scripts'
        $python = Join-Path $scripts 'python.exe'
        $pythonw = Join-Path $scripts 'pythonw.exe'
        $marker = Join-Path $agent 'install-failed'
        if ((Get-WinMacOSAgentPathState -Path $agent) -ne 'Directory') {
            return "Agent Control directory is missing, linked, or unreadable: $agent"
        }
        if ((Get-WinMacOSAgentPathState -Path $marker) -ne 'Missing') {
            return "A previous Agent Control installation did not complete successfully ($marker). Rerun Install-AgentControl.ps1 as administrator."
        }
        foreach ($directory in @($venv, $scripts)) {
            if ((Get-WinMacOSAgentPathState -Path $directory) -ne 'Directory') {
                return "Agent Control virtual environment directory is missing, linked, or unreadable: $directory"
            }
        }
        foreach ($file in @($python, $pythonw)) {
            if ((Get-WinMacOSAgentPathState -Path $file) -ne 'File') {
                return "Agent Control Python executable is missing, linked, or unreadable: $file"
            }
        }
        $success = Join-Path $agent 'install-succeeded'
        if ((Get-WinMacOSAgentPathState -Path $success) -ne 'File') {
            return "Agent Control installation success record is missing, linked, or unreadable: $success. Rerun Install-AgentControl.ps1 as administrator."
        }
        if ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT) {
            $successAcl = Get-Acl -LiteralPath $success -ErrorAction Stop
            $successOwner = $successAcl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
            if ($script:WinMacOSTrustedOwnerSids -notcontains $successOwner) {
                return "Agent Control installation success record is not administrator-owned: $success"
            }
            if (Test-WinMacOSAclHasUsersWrite -Acl $successAcl) {
                return "Agent Control installation success record is writable by a non-administrator: $success"
            }
        }
        $cfg = Join-Path $venv 'pyvenv.cfg'
        if ((Get-WinMacOSAgentPathState -Path $cfg) -ne 'File') {
            return "Agent Control virtual environment configuration is missing, linked, or unreadable: $cfg"
        }
        $versionLine = $null
        foreach ($line in [System.IO.File]::ReadAllLines($cfg)) {
            if ([string]$line -match '^\s*version\s*=\s*(\S+)\s*$') {
                $versionLine = $Matches[1]
            }
        }
        if (-not $versionLine -or $versionLine -notmatch '^3\.12\.\d+') {
            return "Agent Control Python must be version 3.12: $cfg"
        }
        return ''
    } catch {
        return "Could not verify the Agent Control virtual environment: $($_.Exception.Message)"
    }
}

function Invoke-WinMacOSLimitedWingetInstall {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('FilesCommunity.Files', 'MicaForEveryone.MicaForEveryone')]
        [string]$PackageId,
        [string]$LogName = 'first-logon.log'
    )
    $taskName = 'Win11MacOS Limited Winget Install ' + [guid]::NewGuid().ToString('N')
    $registered = $false
    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $principalCheck = New-Object System.Security.Principal.WindowsPrincipal($identity)
        if ($identity.User.Value -eq 'S-1-5-18' -or
            -not $principalCheck.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)) {
            throw 'The current session cannot start a separate non-elevated user installation.'
        }
        $command = @'
$ErrorActionPreference = 'Stop'
try {
    $id = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object System.Security.Principal.WindowsPrincipal($id)
    if ($principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)) { exit 1 }
    $wg = [IO.Path]::Combine($env:LOCALAPPDATA, 'Microsoft', 'WindowsApps', 'winget.exe')
    if (-not (Test-Path -LiteralPath $wg)) {
        $found = Get-Command winget.exe -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $found) { exit 1 }
        $wg = $found.Source
    }
    & $wg install --id '__PACKAGE__' --exact --accept-package-agreements --accept-source-agreements --silent --disable-interactivity | Out-Null
    exit $LASTEXITCODE
} catch {
    exit 1
}
'@
        $command = $command.Replace('__PACKAGE__', $PackageId)
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $action = New-ScheduledTaskAction -Execute $psExe -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -EncodedCommand $encoded" -ErrorAction Stop
        $principal = New-ScheduledTaskPrincipal -UserId $identity.User.Value -LogonType Interactive -RunLevel Limited -ErrorAction Stop
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -ErrorAction Stop
        Register-ScheduledTask -TaskName $taskName -TaskPath '\' -Action $action -Principal $principal -Settings $settings -ErrorAction Stop | Out-Null
        $registered = $true
        $startedAt = Get-Date
        Start-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction Stop
        $deadline = (Get-Date).AddMinutes(5)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 1
            $task = Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue
            if ($null -eq $task) { throw 'The non-elevated installation task disappeared.' }
            if ([string]$task.State -in @('Running', 'Queued')) { continue }
            $info = Get-ScheduledTaskInfo -TaskName $taskName -TaskPath '\' -ErrorAction Stop
            if ($info.LastRunTime -lt $startedAt.AddSeconds(-5)) { continue }
            $raw = [long]$info.LastTaskResult
            if ($raw -in @(267009, 267011, 267045)) { continue }
            if ($raw -gt [int]::MaxValue) { $raw -= 4294967296 }
            return [int]$raw
        }
        throw 'The non-elevated installation did not finish in time.'
    } catch {
        Write-WinMacOSLog -Message "Non-elevated winget installation for $PackageId failed: $($_.Exception.Message)" -Level 'WARN' -LogName $LogName
        return -1
    } finally {
        if ($registered) {
            Stop-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $taskName -TaskPath '\' -Confirm:$false -ErrorAction SilentlyContinue
        }
    }
}

function Install-PinnedWingetPackage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$PackageId,
        [string]$LogName = 'first-logon.log'
    )
    if ($PackageId -eq 'Python.Python.3.12') {
        $pythonDetails = Get-WinMacOSInstalledPythonDetails
        if ($pythonDetails.Installed) {
            if (-not $pythonDetails.MatchesExpected) {
                $detail = "Existing Python.Python.3.12 left unchanged: installed version $($pythonDetails.Version), scope $($pythonDetails.Scope); expected version 3.12.10, scope machine. No upgrade or removal was performed."
                Write-WinMacOSLog -Message $detail -Level 'WARN' -LogName $LogName
                return [PSCustomObject]@{
                    PackageId = $PackageId; InstalledNow = $false; Success = $true
                    PythonMismatch = $true; PythonDetails = $detail
                }
            }
            Write-WinMacOSLog -Message "Package already installed: $PackageId (version 3.12.10, scope machine)" -LogName $LogName
            return [PSCustomObject]@{ PackageId = $PackageId; InstalledNow = $false; Success = $true }
        }
        Write-WinMacOSLog -Message "Installing pinned winget package: $PackageId (version 3.12.10, scope machine)" -LogName $LogName
        & winget install --id $PackageId --exact --version 3.12.10 --scope machine --accept-package-agreements --accept-source-agreements --silent --disable-interactivity | Out-Host
        $exitCode = $LASTEXITCODE
        if ($exitCode -eq 0 -or $exitCode -eq -1978335189) {
            $pythonDetails = Get-WinMacOSInstalledPythonDetails
            if (-not $pythonDetails.MatchesExpected) {
                $detail = "Python.Python.3.12 after installation: installed version $($pythonDetails.Version), scope $($pythonDetails.Scope); expected version 3.12.10, scope machine. No additional upgrade or removal was performed."
                Write-WinMacOSLog -Message $detail -Level 'WARN' -LogName $LogName
                return [PSCustomObject]@{
                    PackageId = $PackageId; InstalledNow = ($exitCode -eq 0); Success = $true
                    PythonMismatch = $true; PythonDetails = $detail
                }
            }
            Write-WinMacOSLog -Message "Installed $PackageId (version 3.12.10, scope machine, exit=$exitCode)" -LogName $LogName
            return [PSCustomObject]@{ PackageId = $PackageId; InstalledNow = ($exitCode -eq 0); Success = $true }
        }
        Write-WinMacOSLog -Message "winget install failed for $PackageId (version 3.12.10, scope machine, exit=$exitCode)" -Level 'WARN' -LogName $LogName
        return [PSCustomObject]@{ PackageId = $PackageId; InstalledNow = $false; Success = $false }
    }

    if (Test-WingetPackageInstalled -PackageId $PackageId) {
        Write-WinMacOSLog -Message "Package already installed: $PackageId" -LogName $LogName
        return [PSCustomObject]@{ PackageId = $PackageId; InstalledNow = $false; Success = $true }
    }

    Write-WinMacOSLog -Message "Installing pinned winget package: $PackageId" -LogName $LogName
    & winget install --id $PackageId --exact --accept-package-agreements --accept-source-agreements --silent --disable-interactivity | Out-Host
    $exitCode = $LASTEXITCODE
    # 0x8A150110 = dependency installation failed; 0x8A15007D = administrator context prohibited.
    # Windows App Runtime can be user-scoped, which an elevated winget process cannot update.
    if ($PackageId -in @('FilesCommunity.Files', 'MicaForEveryone.MicaForEveryone') -and
        ($exitCode -eq -1978334960 -or $exitCode -eq -1978335107)) {
        Write-WinMacOSLog -Message "winget could not install $PackageId or its dependencies in the administrator context (exit=$exitCode); retrying as the current user without elevation." -Level 'WARN' -LogName $LogName
        $limitedExit = Invoke-WinMacOSLimitedWingetInstall -PackageId $PackageId -LogName $LogName
        if ($limitedExit -eq 0 -or $limitedExit -eq -1978335189) {
            if (Test-WingetPackageInstalled -PackageId $PackageId) {
                $exitCode = $limitedExit
            } else {
                Write-WinMacOSLog -Message "Non-elevated winget installation reported success, but $PackageId was not found." -Level 'WARN' -LogName $LogName
            }
        } else {
            Write-WinMacOSLog -Message "Non-elevated winget retry for $PackageId failed (exit=$limitedExit)." -Level 'WARN' -LogName $LogName
        }
    }
    # -1978335189 (0x8A15002B) = already installed / no applicable update
    if ($exitCode -eq 0 -or $exitCode -eq -1978335189) {
        Write-WinMacOSLog -Message "Installed $PackageId (exit=$exitCode)" -LogName $LogName
        return [PSCustomObject]@{ PackageId = $PackageId; InstalledNow = ($exitCode -eq 0); Success = $true }
    }

    Write-WinMacOSLog -Message "winget install failed for $PackageId (exit=$exitCode)" -Level 'WARN' -LogName $LogName
    return [PSCustomObject]@{ PackageId = $PackageId; InstalledNow = $false; Success = $false }
}

function Uninstall-PinnedWingetPackage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$PackageId,
        [string]$LogName = 'uninstall.log'
    )
    if (@(Get-WinMacOSPinnedPackages) -notcontains $PackageId) {
        Write-WinMacOSLog -Message "Rejected uninstall of package that is not in the kit's pinned list: $PackageId" -Level 'ERROR' -LogName $LogName
        return $false
    }
    Write-WinMacOSLog -Message "Uninstalling winget package: $PackageId" -LogName $LogName
    & winget uninstall --id $PackageId --exact --accept-source-agreements --silent --disable-interactivity | Out-Host
    return ($LASTEXITCODE -eq 0)
}

function Get-RegistryValueOrAbsent {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Name
    )
    $lookupName = if ($Name -eq '(Default)') { '' } else { $Name }
    if (-not (Test-Path -LiteralPath $Path)) {
        return [PSCustomObject]@{ Exists = $false; Value = $null; Kind = $null }
    }
    try {
        $key = Get-Item -LiteralPath $Path -ErrorAction Stop
        $val = $key.GetValue($lookupName, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        if ($null -eq $val) {
            return [PSCustomObject]@{ Exists = $false; Value = $null; Kind = $null }
        }
        $kind = $key.GetValueKind($lookupName).ToString()
        if ($val -is [byte[]]) {
            $val = [Convert]::ToBase64String($val)
        }
        return [PSCustomObject]@{ Exists = $true; Value = $val; Kind = $kind }
    } catch {
        return [PSCustomObject]@{ Exists = $false; Value = $null; Kind = $null }
    }
}

function Remove-WinMacOSRegistryValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Name
    )
    if ($Name -eq '(Default)') { $Name = '' }
    if (-not (Test-Path -LiteralPath $Path -ErrorAction Stop)) { return }
    $readKey = Get-Item -LiteralPath $Path -ErrorAction Stop
    if (@($readKey.GetValueNames()) -notcontains $Name) { return }

    if ([string]::IsNullOrEmpty($Name)) {
        # The registry provider returns read-only keys. Open a separate writable
        # handle to delete the key's default value.
        $p = $Path -replace '^Registry::', ''
        if ($p -match '^(?i)(HKCU:|HKEY_CURRENT_USER|HKCU)\\(.*)$') {
            $base = [Microsoft.Win32.Registry]::CurrentUser
        } elseif ($p -match '^(?i)(HKLM:|HKEY_LOCAL_MACHINE|HKLM)\\(.*)$') {
            $base = [Microsoft.Win32.Registry]::LocalMachine
        } else {
            throw "Unsupported registry path: $Path"
        }
        $sub = $Matches[2]
        $key = $base.OpenSubKey($sub, $true)
        if ($null -ne $key) {
            try {
                $key.DeleteValue('', $false)
            } finally {
                $key.Dispose()
            }
        }
    } else {
        Remove-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop
    }
}

function Restore-RegistryValueFromSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        $Entry,
        [switch]$ThrowOnError
    )
    if ($Name -eq '(Default)') { $Name = '' }
    if (-not $Entry -or -not $Entry.Exists) {
        if (Test-Path -LiteralPath $Path) {
            if ($ThrowOnError) {
                Remove-WinMacOSRegistryValue -Path $Path -Name $Name -ErrorAction Stop
            } elseif ([string]::IsNullOrEmpty($Name)) {
                try {
                    Remove-WinMacOSRegistryValue -Path $Path -Name '' -ErrorAction Stop
                } catch {
                    Write-Verbose "Could not remove default registry value at $Path : $_"
                }
            } else {
                Remove-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue
            }
        }
        return
    }
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -Path $Path -Force | Out-Null
    }
    $value = $Entry.Value
    $propType = 'String'
    switch ($Entry.Kind) {
        'DWord'        { $propType = 'DWord'; $value = [int]$value }
        'QWord'        { $propType = 'QWord'; $value = [long]$value }
        'ExpandString' { $propType = 'ExpandString' }
        'MultiString'  { $propType = 'MultiString' }
        'Binary'       { $propType = 'Binary'; $value = [Convert]::FromBase64String([string]$value) }
        default        { $propType = 'String' }
    }
    if ([string]::IsNullOrEmpty($Name)) {
        # Restore the default value through a writable registry handle.
        $p = $Path -replace '^Registry::', ''
        if ($p -match '^(?i)(HKCU:|HKEY_CURRENT_USER|HKCU)\\(.*)$') {
            $base = [Microsoft.Win32.Registry]::CurrentUser
        } elseif ($p -match '^(?i)(HKLM:|HKEY_LOCAL_MACHINE|HKLM)\\(.*)$') {
            $base = [Microsoft.Win32.Registry]::LocalMachine
        } else {
            throw "Unsupported registry path: $Path"
        }
        $key = $base.OpenSubKey($Matches[2], $true)
        if ($null -eq $key) { throw "Cannot open registry key for writing: $Path" }
        try {
            $kind = [Microsoft.Win32.RegistryValueKind]$propType
            if ($propType -eq 'MultiString') { $value = [string[]]@($value) }
            $key.SetValue('', $value, $kind)
        } finally {
            $key.Dispose()
        }
        return
    }
    if ($ThrowOnError) {
        Set-ItemProperty -LiteralPath $Path -Name $Name -Value $value -Type $propType -Force -ErrorAction Stop
    } else {
        Set-ItemProperty -LiteralPath $Path -Name $Name -Value $value -Type $propType -Force
    }
}

function Read-BackupState {
    [CmdletBinding()]
    param()
    if (-not (Test-Path -LiteralPath $script:StateFile)) {
        return $null
    }
    return (Get-Content -LiteralPath $script:StateFile -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Save-BackupState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $State
    )
    Initialize-WinMacOSDirectories
    Protect-WinMacOSBackupDirectory
    $json = ConvertTo-Json -InputObject $State -Depth 40
    Write-WinMacOSAtomicText -Path $script:StateFile -Content $json
}

function Export-RegistryKeyBackup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RegPath,
        [Parameter(Mandatory = $true)]
        [string]$FileName
    )
    Initialize-WinMacOSDirectories
    Protect-WinMacOSBackupDirectory
    $dest = Join-Path $script:BackupDir $FileName
    if (Test-Path -LiteralPath $dest) {
        return $dest
    }
    & reg.exe export $RegPath $dest /y 2>&1 | Out-Null
    return $dest
}

function Get-WinMacOSThemeConfigPattern {
    [CmdletBinding()]
    param()
    return [PSCustomObject]@{
        PackagesRoot = Join-Path $env:LOCALAPPDATA 'Packages'
        PackageName  = '*ModernFlyouts*'
        RelativeFile = 'LocalState\config.json'
        EntryPrefix  = 'modernFlyoutsPkg'
    }
}

function Get-WinMacOSThemeConfigTargets {
    [CmdletBinding()]
    param()
    $configTargets = @{
        seelen            = Join-Path $env:APPDATA 'com.seelen.seelen-ui\settings.json'
        flowLauncher      = Join-Path $env:APPDATA 'FlowLauncher\Settings\Settings.json'
        flowExplorer      = Join-Path $env:APPDATA 'FlowLauncher\Settings\Plugins\Flow.Launcher.Plugin.Explorer\Settings.json'
        powerToys         = Join-Path $env:LOCALAPPDATA 'Microsoft\PowerToys\settings.json'
        fancyZones        = Join-Path $env:LOCALAPPDATA 'Microsoft\PowerToys\FancyZones\settings.json'
        fancyZonesCustom  = Join-Path $env:LOCALAPPDATA 'Microsoft\PowerToys\FancyZones\custom-layouts.json'
        fancyZonesApplied = Join-Path $env:LOCALAPPDATA 'Microsoft\PowerToys\FancyZones\applied-layouts.json'
        autoDarkMode      = Join-Path $env:APPDATA 'AutoDarkMode\config.yaml'
        flameshot         = Join-Path $env:APPDATA 'flameshot\flameshot.ini'
        windowsTerminal   = Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState\settings.json'
        powershellProfile = $PROFILE
        filesSettings     = Join-Path $env:LOCALAPPDATA 'Packages\Files_1y0xx7n9077q4\LocalState\settings\user_settings.json'
        modernFlyouts     = Join-Path $env:LOCALAPPDATA 'ModernFlyouts\config.json'
    }
    $mfPattern = Get-WinMacOSThemeConfigPattern
    $mfPackages = $mfPattern.PackagesRoot
    if (Test-Path -LiteralPath $mfPackages) {
        $mfIndex = 0
        Get-ChildItem -LiteralPath $mfPackages -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like $mfPattern.PackageName } |
            ForEach-Object {
                $configTargets["$($mfPattern.EntryPrefix)$mfIndex"] = Join-Path $_.FullName $mfPattern.RelativeFile
                $mfIndex++
            }
    }
    return $configTargets
}

function ConvertTo-WinMacOSSafePath {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw 'Restore path is empty.'
    }
    # Check before normalization so GetFullPath cannot hide traversal.
    $expanded = [Environment]::ExpandEnvironmentVariables($Path)
    foreach ($candidate in @($Path, $expanded)) {
        foreach ($segment in ($candidate -split '[\\/]')) {
            if ($segment -match '^\.{1,2}[ .]*$') {
                throw "Restore path contains a relative or traversal segment: $Path"
            }
        }
    }
    if ($expanded -match '%[^%]+%') {
        throw "Restore path contains an unresolved environment variable: $Path"
    }
    if ([IO.Path]::DirectorySeparatorChar -eq [char]'\') {
        if ($expanded -notmatch '^[A-Za-z]:[\\/]' -and $expanded -notmatch '^\\\\[^\\]+\\[^\\]+') {
            throw "Restore path is not an absolute Windows path: $Path"
        }
        if ($expanded.Substring(2).Contains(':')) {
            throw "Restore path contains an alternate data stream or invalid colon: $Path"
        }
    } elseif (-not $expanded.StartsWith('/')) {
        throw "Restore path is not absolute: $Path"
    }
    return [IO.Path]::GetFullPath($expanded)
}

function Resolve-WinMacOSThemeConfigRestore {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [AllowNull()]$Entry
    )
    if ($null -eq $Entry) { throw "Rejected baseline configuration restore '$Name': empty snapshot entry." }

    $targetProp = $Entry.PSObject.Properties['Target']
    $existedProp = $Entry.PSObject.Properties['Existed']
    $backupProp = $Entry.PSObject.Properties['Backup']
    if (-not $targetProp -or -not $existedProp) {
        throw "Rejected baseline configuration restore '$Name': incomplete snapshot entry."
    }
    $target = ConvertTo-WinMacOSSafePath -Path ([string]$targetProp.Value)

    $allowed = Get-WinMacOSThemeConfigTargets
    $pattern = Get-WinMacOSThemeConfigPattern
    $isAllowed = $false

    # Match discovered packages by pattern, including when a package has been removed.
    if ($Name -cmatch ('^' + [regex]::Escape($pattern.EntryPrefix) + '\d+$')) {
        $packages = ConvertTo-WinMacOSSafePath -Path ([string]$pattern.PackagesRoot)
        $sep = [regex]::Escape([string][IO.Path]::DirectorySeparatorChar)
        $wild = [regex]::Escape([string]$pattern.PackageName).Replace('\*', '[^\\/]*')
        $relativeFile = ([string]$pattern.RelativeFile).Replace('\', [string][IO.Path]::DirectorySeparatorChar)
        $relative = [regex]::Escape($relativeFile)
        $rx = '^' + [regex]::Escape($packages) + $sep + $wild + $sep + $relative + '$'
        $isAllowed = [regex]::IsMatch($target, $rx, [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    } elseif ($allowed.ContainsKey($Name) -and $allowed[$Name]) {
        $expected = ConvertTo-WinMacOSSafePath -Path ([string]$allowed[$Name])
        $isAllowed = [string]::Equals($target, $expected, [StringComparison]::OrdinalIgnoreCase)
    }
    if (-not $isAllowed) {
        throw "Rejected baseline configuration restore '$Name': target is not managed by the kit: $target"
    }

    $backup = $null
    $backupRaw = $null
    if ($backupProp) { $backupRaw = $backupProp.Value }
    if ($existedProp.Value -isnot [bool]) {
        throw "Rejected baseline configuration restore '$Name': invalid existence flag."
    }
    if ($existedProp.Value -or -not [string]::IsNullOrEmpty([string]$backupRaw)) {
        $backup = ConvertTo-WinMacOSSafePath -Path ([string]$backupRaw)
        $backupRoot = (ConvertTo-WinMacOSSafePath -Path $script:BackupDir).TrimEnd([char]'\', [char]'/')
        $backupPrefix = $backupRoot + [IO.Path]::DirectorySeparatorChar
        if (-not $backup.StartsWith($backupPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Rejected baseline configuration restore '$Name': backup is outside $backupRoot : $backup"
        }

        # Do not follow links that could redirect a backup outside the protected folder.
        $check = $backup
        while ($check) {
            if ([IO.File]::Exists($check) -or [IO.Directory]::Exists($check)) {
                if (([IO.File]::GetAttributes($check) -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                    throw "Rejected baseline configuration restore '$Name': backup path is a reparse point: $check"
                }
            }
            if ([string]::Equals($check, $backupRoot, [StringComparison]::OrdinalIgnoreCase)) { break }
            $check = [IO.Path]::GetDirectoryName($check)
        }
    }

    Assert-WinMacOSNoReparsePoint -Path $target
    return [PSCustomObject]@{
        Target  = $target
        Backup  = $backup
        Existed = [bool]$existedProp.Value
    }
}

function New-DesktopShortcut {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [string]$TargetPath,
        [string]$Arguments = '',
        [string]$Description = '',
        [switch]$StartMenuAlso,
        [switch]$RunAsAdministrator
    )
    $wsh = New-Object -ComObject WScript.Shell
    $desktopPath = [Environment]::GetFolderPath('Desktop')
    $targets = @((Join-Path $desktopPath "$Name.lnk"))
    if ($StartMenuAlso) {
        $startDir = Join-Path ([Environment]::GetFolderPath('Programs')) 'Win11 macOS'
        if (-not (Test-Path -LiteralPath $startDir)) {
            New-Item -ItemType Directory -Path $startDir -Force | Out-Null
        }
        $targets += (Join-Path $startDir "$Name.lnk")
    }
    foreach ($lnkPath in $targets) {
        $shortcut = $wsh.CreateShortcut($lnkPath)
        $shortcut.TargetPath = $TargetPath
        $shortcut.Arguments = $Arguments
        $shortcut.Description = $Description
        $shortcut.Save()
        if ($RunAsAdministrator) {
            # MS-SHLLINK ShellLinkHeader.LinkFlags: set RunAsUser (0x00002000).
            $bytes = [System.IO.File]::ReadAllBytes([string]$lnkPath)
            if ($bytes.Length -lt 0x4C -or [BitConverter]::ToUInt32($bytes, 0) -ne 0x4C) {
                throw "Could not mark shortcut to run as administrator: $lnkPath"
            }
            $bytes[0x15] = [byte]($bytes[0x15] -bor 0x20)
            [System.IO.File]::WriteAllBytes([string]$lnkPath, $bytes)
        }
    }
}

# --- Safe deletion (H3) -------------------------------------------------------
# Every file-system delete performed by the theme uninstall goes through
# Remove-WinMacOSSafeItem. It never follows junctions or symbolic links:
#   * the path is resolved lexically and must stay strictly inside an expected root;
#   * the expected root, the target and every directory between them are checked
#     for the ReparsePoint attribute, and any reparse point there refuses the delete;
#   * directories are walked by hand, and a reparse point found inside is removed
#     only as a link (non-recursive), never entered.
#   * on Windows the delete is handle-based: every component from the drive root to
#     the target is opened relative to its parent's handle with
#     FILE_FLAG_OPEN_REPARSE_POINT, attributes are read from the open handle,
#     directories are listed through the open handle, and entries are deleted
#     through their own handle (FileDispositionInfo). A folder swapped for a
#     junction between a check and a listing therefore cannot redirect the delete.
#     Other platforms use the path-based implementation with the same checks.

function Write-WinMacOSSafeDeleteLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [string]$Level = 'INFO',
        [string]$LogName = 'uninstall.log'
    )
    try {
        Write-WinMacOSLog -Message $Message -Level $Level -LogName $LogName | Out-Null
    } catch {
        # Logging must never decide whether a delete happens.
    }
}

function ConvertTo-WinMacOSComparablePath {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'Refusing delete: empty path.' }
    if ($Path.IndexOf([char]0) -ge 0) { throw "Refusing delete: path contains a NUL character." }
    $expanded = [Environment]::ExpandEnvironmentVariables($Path)
    if ($expanded -match '%[^%]+%') { throw "Refusing delete: path contains an unresolved environment variable: $Path" }
    if ($expanded.StartsWith('\\?\') -or $expanded.StartsWith('\\.\')) {
        throw "Refusing delete: device paths are not allowed: $Path"
    }
    # Reject alternate data streams such as file.txt:stream.
    $withoutDrive = $expanded
    if ($withoutDrive -match '^[A-Za-z]:') { $withoutDrive = $withoutDrive.Substring(2) }
    if ($withoutDrive.Contains(':')) { throw "Refusing delete: alternate data streams are not allowed: $Path" }

    # Lexical normalization only; reparse points are deliberately not resolved here.
    $full = [System.IO.Path]::GetFullPath($expanded)
    $separators = [char[]]@([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar, [char]'\', [char]'/')
    $full = $full.TrimEnd($separators)
    if ($full -match '^[A-Za-z]$') { $full = $full + ':' }
    return $full
}

function Get-WinMacOSPathEntryKind {
    # Returns 'Missing', 'File', 'Directory', 'Link' (reparse point) or 'Unknown'.
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        # GetAttributes reports the attributes of a link itself, not its target.
        $attributes = [System.IO.File]::GetAttributes($Path)
    } catch {
        $ex = $_.Exception
        while ($null -ne $ex.InnerException) { $ex = $ex.InnerException }
        if ($ex -is [System.IO.FileNotFoundException] -or $ex -is [System.IO.DirectoryNotFoundException]) {
            return 'Missing'
        }
        return 'Unknown'
    }
    if (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { return 'Link' }
    if (($attributes -band [System.IO.FileAttributes]::Directory) -ne 0) { return 'Directory' }
    return 'File'
}

function Test-WinMacOSPathWithinRoot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$FullPath,
        [Parameter(Mandatory = $true)][string]$FullRoot
    )
    # The root plus a separator is required, so C:\...\Foo2 is not inside C:\...\Foo,
    # and the root itself is never a deletable target.
    foreach ($sep in @([string][System.IO.Path]::DirectorySeparatorChar, '\', '/')) {
        if ($FullPath.StartsWith($FullRoot + $sep, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    return $false
}

function Assert-WinMacOSSafeDeletePath {
    <#
    .SYNOPSIS
        Resolves Path and Root lexically, confirms Path is strictly inside Root, and
        confirms that Root, Path and every directory between them is not a reparse point.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Path,
        [Parameter(Mandatory = $true)][string[]]$Root
    )
    $full = ConvertTo-WinMacOSComparablePath -Path $Path
    $roots = @($Root | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object {
        ConvertTo-WinMacOSComparablePath -Path $_
    })
    if ($roots.Count -eq 0) { throw "Refusing delete: no expected root was given for $Path" }

    $matchedRoot = $null
    foreach ($candidate in $roots) {
        if (Test-WinMacOSPathWithinRoot -FullPath $full -FullRoot $candidate) {
            if ($null -eq $matchedRoot -or $candidate.Length -gt $matchedRoot.Length) { $matchedRoot = $candidate }
        }
    }
    if ($null -eq $matchedRoot) {
        throw "Refusing delete: $full is not inside the expected root ($($roots -join '; '))"
    }

    $rootKind = Get-WinMacOSPathEntryKind -Path $matchedRoot
    if ($rootKind -eq 'Link') { throw "Refusing delete: expected root is a junction or symbolic link: $matchedRoot" }
    if ($rootKind -eq 'Unknown') { throw "Refusing delete: could not inspect expected root $matchedRoot" }

    # Walk from the parent of the target up to and including the expected root.
    $current = [System.IO.Path]::GetDirectoryName($full)
    $guard = 0
    while (-not [string]::IsNullOrEmpty($current)) {
        $guard++
        if ($guard -gt 512) { throw "Refusing delete: path is too deep: $full" }
        $trimmed = $current.TrimEnd([char]'\', [char]'/')
        $kind = Get-WinMacOSPathEntryKind -Path $current
        if ($kind -eq 'Link') {
            throw "Refusing delete: $current is a junction, symbolic link or other reparse point (target $full)"
        }
        if ($kind -eq 'Unknown') { throw "Refusing delete: could not inspect $current" }
        if ($trimmed.Equals($matchedRoot, [System.StringComparison]::OrdinalIgnoreCase)) { break }
        if (-not (Test-WinMacOSPathWithinRoot -FullPath $trimmed -FullRoot $matchedRoot) -and
            -not $trimmed.Equals($matchedRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Refusing delete: $full is not inside the expected root $matchedRoot"
        }
        $parent = [System.IO.Path]::GetDirectoryName($current)
        if ($parent -eq $current) { break }
        $current = $parent
    }
    return [PSCustomObject]@{ FullPath = $full; Root = $matchedRoot }
}

function Test-WinMacOSSafeDeleteHandleMode {
    # Windows uses the handle-based implementation below. Other platforms (the Linux
    # test harness) keep the path-based implementation, which has the same checks.
    return ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
}

function Initialize-WinMacOSSafeDeleteNative {
    if ('WinMacOSSafeDelete.Ops' -as [type]) { return }
    $source = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace WinMacOSSafeDelete
{
    [StructLayout(LayoutKind.Sequential)]
    public struct UNICODE_STRING { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }

    [StructLayout(LayoutKind.Sequential)]
    public struct OBJECT_ATTRIBUTES
    {
        public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public uint Attributes;
        public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct IO_STATUS_BLOCK { public IntPtr Status; public IntPtr Information; }

    [StructLayout(LayoutKind.Sequential)]
    public struct FILE_ATTRIBUTE_TAG_INFO { public uint FileAttributes; public uint ReparseTag; }

    public static class Native
    {
        public const uint DELETE = 0x00010000;
        public const uint FILE_LIST_DIRECTORY = 0x0001;
        public const uint FILE_READ_ATTRIBUTES = 0x0080;
        public const uint FILE_WRITE_ATTRIBUTES = 0x0100;
        public const uint SYNCHRONIZE = 0x00100000;
        public const uint FILE_SHARE_READ = 1, FILE_SHARE_WRITE = 2, FILE_SHARE_DELETE = 4;
        public const uint OPEN_EXISTING = 3;
        public const uint FILE_FLAG_OPEN_REPARSE_POINT = 0x00200000;
        public const uint FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;
        public const uint FILE_ATTRIBUTE_READONLY = 0x1;
        public const uint FILE_ATTRIBUTE_DIRECTORY = 0x10;
        public const uint FILE_ATTRIBUTE_REPARSE_POINT = 0x400;
        public const uint FILE_ATTRIBUTE_NORMAL = 0x80;
        public const int FileAttributeTagInfo = 9;
        public const int FileBasicInfo = 0;
        public const int FileDispositionInfo = 4;
        public const int FileIdBothDirectoryInfo = 10;
        public const int FileIdBothDirectoryRestartInfo = 11;
        public const int ERROR_NO_MORE_FILES = 18;
        public const int ERROR_FILE_NOT_FOUND = 2;
        public const int ERROR_PATH_NOT_FOUND = 3;
        public const uint FILE_OPEN = 1;
        public const uint FILE_OPEN_REPARSE_POINT = 0x00200000;
        public const uint FILE_OPEN_FOR_BACKUP_INTENT = 0x00004000;
        public const uint FILE_SYNCHRONOUS_IO_NONALERT = 0x00000020;
        public const uint OBJ_CASE_INSENSITIVE = 0x40;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        public static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr templ);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool GetFileInformationByHandleEx(SafeFileHandle h, int cls, IntPtr info, uint size);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool SetFileInformationByHandle(SafeFileHandle h, int cls, IntPtr info, uint size);

        [DllImport("ntdll.dll")]
        public static extern int NtCreateFile(out SafeFileHandle handle, uint access, ref OBJECT_ATTRIBUTES oa, out IO_STATUS_BLOCK iosb,
            IntPtr alloc, uint attrs, uint share, uint disposition, uint options, IntPtr ea, uint eaLen);

        [DllImport("ntdll.dll")]
        public static extern uint RtlNtStatusToDosError(int status);
    }

    public class Entry
    {
        public SafeFileHandle Handle;
        public uint Attributes;
        public uint ReparseTag;
        public string Name;
        public bool IsReparse { get { return (Attributes & Native.FILE_ATTRIBUTE_REPARSE_POINT) != 0; } }
        public bool IsDirectory { get { return (Attributes & Native.FILE_ATTRIBUTE_DIRECTORY) != 0; } }
    }

    public static class Ops
    {
        public static int LastError;

        static uint Access(bool directory)
        {
            uint a = Native.DELETE | Native.FILE_READ_ATTRIBUTES | Native.FILE_WRITE_ATTRIBUTES | Native.SYNCHRONIZE;
            if (directory) a |= Native.FILE_LIST_DIRECTORY;
            return a;
        }

        static uint TraverseAccess()
        {
            return Native.FILE_READ_ATTRIBUTES | Native.SYNCHRONIZE;
        }

        public static Entry OpenPathTraverse(string path, bool shareDelete)
        {
            uint share = Native.FILE_SHARE_READ | Native.FILE_SHARE_WRITE | (shareDelete ? Native.FILE_SHARE_DELETE : 0u);
            SafeFileHandle h = Native.CreateFileW(path, TraverseAccess(), share, IntPtr.Zero,
                Native.OPEN_EXISTING, Native.FILE_FLAG_OPEN_REPARSE_POINT | Native.FILE_FLAG_BACKUP_SEMANTICS, IntPtr.Zero);
            if (h.IsInvalid)
            {
                int err = Marshal.GetLastWin32Error();
                h.Dispose();
                if (err == Native.ERROR_FILE_NOT_FOUND || err == Native.ERROR_PATH_NOT_FOUND) return null;
                throw new IOException("Could not open " + path + " (error " + err + ")");
            }
            return Wrap(h, path);
        }

        public static Entry OpenPath(string path)
        {
            SafeFileHandle h = Native.CreateFileW(path, Access(true), Native.FILE_SHARE_READ | Native.FILE_SHARE_WRITE, IntPtr.Zero,
                Native.OPEN_EXISTING, Native.FILE_FLAG_OPEN_REPARSE_POINT | Native.FILE_FLAG_BACKUP_SEMANTICS, IntPtr.Zero);
            if (h.IsInvalid)
            {
                int err = Marshal.GetLastWin32Error();
                h.Dispose();
                if (err == Native.ERROR_FILE_NOT_FOUND || err == Native.ERROR_PATH_NOT_FOUND) return null;
                // Retry without directory listing rights (a file, or listing denied).
                h = Native.CreateFileW(path, Access(false), Native.FILE_SHARE_READ | Native.FILE_SHARE_WRITE, IntPtr.Zero,
                    Native.OPEN_EXISTING, Native.FILE_FLAG_OPEN_REPARSE_POINT | Native.FILE_FLAG_BACKUP_SEMANTICS, IntPtr.Zero);
                if (h.IsInvalid)
                {
                    err = Marshal.GetLastWin32Error();
                    h.Dispose();
                    if (err == Native.ERROR_FILE_NOT_FOUND || err == Native.ERROR_PATH_NOT_FOUND) return null;
                    throw new IOException("Could not open " + path + " (error " + err + ")");
                }
            }
            return Wrap(h, path);
        }

        public static Entry OpenChild(SafeFileHandle parent, string name)
        {
            return OpenChild(parent, name, true);
        }

        public static Entry OpenChild(SafeFileHandle parent, string name, bool forDelete)
        {
            if (string.IsNullOrEmpty(name) || name == "." || name == ".." || name.IndexOf('\\') >= 0 || name.IndexOf('/') >= 0 || name.IndexOf(':') >= 0)
                throw new IOException("Refusing delete: invalid child name");
            int maxAttempts = forDelete ? 2 : 1;
            for (int attempt = 0; attempt < maxAttempts; attempt++)
            {
                IntPtr nameBuf = Marshal.StringToHGlobalUni(name);
                IntPtr usBuf = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(UNICODE_STRING)));
                try
                {
                    UNICODE_STRING us = new UNICODE_STRING();
                    us.Length = (ushort)(name.Length * 2);
                    us.MaximumLength = (ushort)(name.Length * 2 + 2);
                    us.Buffer = nameBuf;
                    Marshal.StructureToPtr(us, usBuf, false);
                    OBJECT_ATTRIBUTES oa = new OBJECT_ATTRIBUTES();
                    oa.Length = Marshal.SizeOf(typeof(OBJECT_ATTRIBUTES));
                    oa.RootDirectory = parent.DangerousGetHandle();
                    oa.ObjectName = usBuf;
                    oa.Attributes = Native.OBJ_CASE_INSENSITIVE;
                    IO_STATUS_BLOCK iosb;
                    SafeFileHandle h;
                    uint access = forDelete ? Access(attempt == 0) : TraverseAccess();
                    int status = Native.NtCreateFile(out h, access, ref oa, out iosb, IntPtr.Zero, 0,
                        Native.FILE_SHARE_READ | Native.FILE_SHARE_WRITE, Native.FILE_OPEN,
                        Native.FILE_OPEN_REPARSE_POINT | Native.FILE_OPEN_FOR_BACKUP_INTENT | Native.FILE_SYNCHRONOUS_IO_NONALERT,
                        IntPtr.Zero, 0);
                    if (status >= 0) return Wrap(h, name);
                    uint err = Native.RtlNtStatusToDosError(status);
                    if (h != null) h.Dispose();
                    if (err == Native.ERROR_FILE_NOT_FOUND || err == Native.ERROR_PATH_NOT_FOUND) return null;
                    if (attempt == maxAttempts - 1) throw new IOException("Could not open " + name + " relative to its parent (error " + err + ")");
                }
                finally
                {
                    Marshal.FreeHGlobal(usBuf);
                    Marshal.FreeHGlobal(nameBuf);
                }
            }
            return null;
        }

        static Entry Wrap(SafeFileHandle h, string name)
        {
            int size = Marshal.SizeOf(typeof(FILE_ATTRIBUTE_TAG_INFO));
            IntPtr buf = Marshal.AllocHGlobal(size);
            try
            {
                if (!Native.GetFileInformationByHandleEx(h, Native.FileAttributeTagInfo, buf, (uint)size))
                {
                    int err = Marshal.GetLastWin32Error();
                    h.Dispose();
                    throw new IOException("Could not read attributes of " + name + " (error " + err + ")");
                }
                FILE_ATTRIBUTE_TAG_INFO info = (FILE_ATTRIBUTE_TAG_INFO)Marshal.PtrToStructure(buf, typeof(FILE_ATTRIBUTE_TAG_INFO));
                Entry e = new Entry();
                e.Handle = h; e.Attributes = info.FileAttributes; e.ReparseTag = info.ReparseTag; e.Name = name;
                return e;
            }
            finally { Marshal.FreeHGlobal(buf); }
        }

        public static List<string> List(SafeFileHandle dir)
        {
            List<string> names = new List<string>();
            int size = 64 * 1024;
            IntPtr buf = Marshal.AllocHGlobal(size);
            try
            {
                bool restart = true;
                while (true)
                {
                    int cls = restart ? Native.FileIdBothDirectoryRestartInfo : Native.FileIdBothDirectoryInfo;
                    restart = false;
                    if (!Native.GetFileInformationByHandleEx(dir, cls, buf, (uint)size))
                    {
                        int err = Marshal.GetLastWin32Error();
                        if (err == Native.ERROR_NO_MORE_FILES) break;
                        throw new IOException("Could not list directory through its handle (error " + err + ")");
                    }
                    int off = 0;
                    while (true)
                    {
                        IntPtr p = new IntPtr(buf.ToInt64() + off);
                        int next = Marshal.ReadInt32(p, 0);
                        int nameLen = Marshal.ReadInt32(p, 60);
                        string name = Marshal.PtrToStringUni(new IntPtr(p.ToInt64() + 104), nameLen / 2);
                        if (name != "." && name != "..") names.Add(name);
                        if (next == 0) break;
                        off += next;
                    }
                }
            }
            finally { Marshal.FreeHGlobal(buf); }
            return names;
        }

        public static void ClearReadOnly(Entry e)
        {
            if ((e.Attributes & Native.FILE_ATTRIBUTE_READONLY) == 0) return;
            // FILE_BASIC_INFO: 4 LARGE_INTEGER times, then DWORD FileAttributes.
            IntPtr buf = Marshal.AllocHGlobal(40);
            try
            {
                for (int i = 0; i < 40; i += 8) Marshal.WriteInt64(buf, i, 0);
                uint attrs = e.Attributes & ~Native.FILE_ATTRIBUTE_READONLY;
                if (attrs == 0) attrs = Native.FILE_ATTRIBUTE_NORMAL;
                Marshal.WriteInt32(buf, 32, (int)attrs);
                if (!Native.SetFileInformationByHandle(e.Handle, Native.FileBasicInfo, buf, 40))
                    throw new IOException("Could not clear the read-only attribute on " + e.Name + " (error " + Marshal.GetLastWin32Error() + ")");
            }
            finally { Marshal.FreeHGlobal(buf); }
        }

        public static void Delete(Entry e)
        {
            IntPtr buf = Marshal.AllocHGlobal(4);
            try
            {
                Marshal.WriteByte(buf, 0, 1);
                if (!Native.SetFileInformationByHandle(e.Handle, Native.FileDispositionInfo, buf, 1))
                    throw new IOException("Could not delete " + e.Name + " (error " + Marshal.GetLastWin32Error() + ")");
            }
            finally { Marshal.FreeHGlobal(buf); }
        }

        public static void Close(Entry e)
        {
            if (e != null && e.Handle != null && !e.Handle.IsClosed) e.Handle.Dispose();
        }
    }
}
'@
    Add-Type -TypeDefinition $source -ErrorAction Stop
}

function Get-WinMacOSSafeDeleteRelativeParts {
    # Splits an absolute local path into its drive root and the components below it.
    param([Parameter(Mandatory = $true)][string]$FullPath)
    if ($FullPath -notmatch '^[A-Za-z]:\\') {
        throw "Refusing delete: handle-based delete requires a local drive path: $FullPath"
    }
    $parts = @($FullPath.Substring(3).Split([char]'\') | Where-Object { $_ -ne '' })
    return [PSCustomObject]@{ DriveRoot = $FullPath.Substring(0, 3); Parts = $parts }
}

function Open-WinMacOSSafeDeleteChain {
    # Opens DriveRoot, then each component in Parts relative to the handle of its
    # parent (NtCreateFile with RootDirectory), with FILE_OPEN_REPARSE_POINT, so no
    # component can be redirected by a junction or symbolic link. Every opened
    # handle is checked for the ReparsePoint attribute. Returns the opened entries;
    # the last one is the target. Returns $null when a component does not exist.
    # With -AllowFinalReparse the last component may be a reparse point (it is then
    # removed as a link by the caller); every earlier component must not be one.
    param(
        [Parameter(Mandatory = $true)][string]$DriveRoot,
        [AllowEmptyCollection()][string[]]$Parts = @(),
        [switch]$AllowFinalReparse,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Opened
    )
    $entry = [WinMacOSSafeDelete.Ops]::OpenPathTraverse($DriveRoot, $true)
    if ($null -eq $entry) { return $null }
    $Opened.Add($entry)
    if ($entry.IsReparse) { throw "Refusing delete: $DriveRoot is a junction, symbolic link or other reparse point" }
    $current = $DriveRoot.TrimEnd([char]'\')
    for ($i = 0; $i -lt $Parts.Count; $i++) {
        $name = [string]$Parts[$i]
        $current = $current + '\' + $name
        $isFinal = ($i -eq $Parts.Count - 1)
        $child = [WinMacOSSafeDelete.Ops]::OpenChild($entry.Handle, $name, $isFinal)
        if ($null -eq $child) { return $null }
        $Opened.Add($child)
        if ($child.IsReparse -and -not ($isFinal -and $AllowFinalReparse)) {
            throw "Refusing delete: $current is a junction, symbolic link or other reparse point"
        }
        if (-not $isFinal -and -not $child.IsDirectory) {
            throw "Refusing delete: $current is not a directory"
        }
        $entry = $child
    }
    return $entry
}

function Close-WinMacOSSafeDeleteEntries {
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Opened)
    foreach ($e in $Opened) { [WinMacOSSafeDelete.Ops]::Close($e) }
    $Opened.Clear()
}

function Remove-WinMacOSHandleChildren {
    # Lists the directory through its own open handle and opens every child relative
    # to that handle, so the listing and the deletes cannot be redirected by swapping
    # the directory for a junction. Reparse points are removed only as links.
    param(
        [Parameter(Mandatory = $true)]$Directory,
        [Parameter(Mandatory = $true)][string]$DirectoryPath,
        [Parameter(Mandatory = $true)][string]$Root,
        [switch]$FileOnly,
        [string]$LogName = 'uninstall.log'
    )
    if ($Directory.IsReparse -or -not $Directory.IsDirectory) {
        throw "Refusing delete: $DirectoryPath is not a plain directory"
    }
    foreach ($name in @([WinMacOSSafeDelete.Ops]::List($Directory.Handle))) {
        $childPath = $DirectoryPath.TrimEnd([char]'\') + '\' + $name
        if (-not (Test-WinMacOSPathWithinRoot -FullPath $childPath -FullRoot $Root)) {
            throw "Refusing delete: $childPath is not inside the expected root $Root"
        }
        $child = [WinMacOSSafeDelete.Ops]::OpenChild($Directory.Handle, $name)
        if ($null -eq $child) { continue }
        try {
            if ($child.IsReparse) {
                [WinMacOSSafeDelete.Ops]::Delete($child)
                Write-WinMacOSSafeDeleteLog -Message "Removed junction or symbolic link without following it: $childPath" -LogName $LogName
            } elseif ($child.IsDirectory) {
                if ($FileOnly) { throw "Refusing to remove directory where only a file was expected: $childPath" }
                Remove-WinMacOSHandleChildren -Directory $child -DirectoryPath $childPath -Root $Root -LogName $LogName
                [WinMacOSSafeDelete.Ops]::Delete($child)
            } else {
                [WinMacOSSafeDelete.Ops]::ClearReadOnly($child)
                [WinMacOSSafeDelete.Ops]::Delete($child)
            }
        } finally {
            [WinMacOSSafeDelete.Ops]::Close($child)
        }
    }
}

function Remove-WinMacOSSafeItemHandle {
    # Windows implementation of Remove-WinMacOSSafeItem. The expected root and every
    # component down to the target are opened relative to their parent's handle with
    # FILE_OPEN_REPARSE_POINT (plus backup semantics), attributes are read from the
    # open handle, directories are listed through the open handle, and entries are
    # deleted through their own handle (FileDispositionInfo). Handles are opened
    # without FILE_SHARE_DELETE, so an opened directory cannot be renamed or replaced
    # while it is in use.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$FullPath,
        [Parameter(Mandatory = $true)][string]$MatchedRoot,
        [switch]$FileOnly,
        [string]$LogName = 'uninstall.log'
    )
    Initialize-WinMacOSSafeDeleteNative
    $rootSplit = Get-WinMacOSSafeDeleteRelativeParts -FullPath $MatchedRoot
    $targetSplit = Get-WinMacOSSafeDeleteRelativeParts -FullPath $FullPath
    $rootParts = @($rootSplit.Parts)
    $targetParts = @($targetSplit.Parts)
    if ($targetParts.Count -le $rootParts.Count) {
        throw "Refusing delete: $FullPath is not inside the expected root $MatchedRoot"
    }
    for ($i = 0; $i -lt $rootParts.Count; $i++) {
        if (-not ([string]$targetParts[$i]).Equals([string]$rootParts[$i], [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Refusing delete: $FullPath is not inside the expected root $MatchedRoot"
        }
    }
    $opened = New-Object System.Collections.Generic.List[object]
    try {
        $target = Open-WinMacOSSafeDeleteChain -DriveRoot $rootSplit.DriveRoot -Parts $targetParts -AllowFinalReparse -Opened $opened
        if ($null -eq $target) { return $true }
        if ($opened.Count -ne $targetParts.Count + 1) {
            throw "Refusing delete: could not open every component of $FullPath"
        }
        if ($target.IsReparse) {
            [WinMacOSSafeDelete.Ops]::Delete($target)
            Write-WinMacOSSafeDeleteLog -Message "Removed junction or symbolic link without following it: $FullPath" -LogName $LogName
        } elseif ($target.IsDirectory) {
            if ($FileOnly) { throw "Refusing to remove directory where only a file was expected: $FullPath" }
            Remove-WinMacOSHandleChildren -Directory $target -DirectoryPath $FullPath -Root $MatchedRoot -LogName $LogName
            [WinMacOSSafeDelete.Ops]::Delete($target)
        } else {
            [WinMacOSSafeDelete.Ops]::ClearReadOnly($target)
            [WinMacOSSafeDelete.Ops]::Delete($target)
        }
    } finally {
        Close-WinMacOSSafeDeleteEntries -Opened $opened
    }
    $after = [WinMacOSSafeDelete.Ops]::OpenPathTraverse($FullPath, $true)
    if ($null -eq $after) { return $true }
    [WinMacOSSafeDelete.Ops]::Close($after)
    return $false
}

function Remove-WinMacOSLinkOnly {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)
    if (Test-WinMacOSSafeDeleteHandleMode) {
        # Open the link itself and delete it through its handle.
        Initialize-WinMacOSSafeDeleteNative
        $link = [WinMacOSSafeDelete.Ops]::OpenPath([System.IO.Path]::GetFullPath($Path))
        if ($null -eq $link) { return }
        try {
            if (-not $link.IsReparse) {
                throw "Refusing to remove $Path as a link because it is no longer a reparse point"
            }
            [WinMacOSSafeDelete.Ops]::Delete($link)
        } finally {
            [WinMacOSSafeDelete.Ops]::Close($link)
        }
        return
    }
    $attributes = [System.IO.File]::GetAttributes($Path)
    if (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
        throw "Refusing to remove $Path as a link because it is no longer a reparse point"
    }
    if (($attributes -band [System.IO.FileAttributes]::Directory) -ne 0) {
        # Non-recursive: removes the junction or directory symbolic link itself.
        [System.IO.Directory]::Delete($Path, $false)
    } else {
        [System.IO.File]::Delete($Path)
    }
}

function Remove-WinMacOSSafeChildren {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Directory,
        [Parameter(Mandatory = $true)][string]$Root,
        [switch]$FileOnly
    )
    if (Test-WinMacOSSafeDeleteHandleMode) {
        # Windows: open the directory itself (never following a link) and work only
        # through that handle.
        Initialize-WinMacOSSafeDeleteNative
        $dirFull = ConvertTo-WinMacOSComparablePath -Path $Directory
        $dirEntry = [WinMacOSSafeDelete.Ops]::OpenPath($dirFull)
        if ($null -eq $dirEntry) { return }
        try {
            if ($dirEntry.IsReparse -or -not $dirEntry.IsDirectory) {
                throw "Refusing delete: $Directory changed while it was being removed"
            }
            Remove-WinMacOSHandleChildren -Directory $dirEntry -DirectoryPath $dirFull -Root $Root -FileOnly:$FileOnly
        } finally {
            [WinMacOSSafeDelete.Ops]::Close($dirEntry)
        }
        return
    }
    # Re-check right before listing, so a directory swapped for a link is not entered.
    if ((Get-WinMacOSPathEntryKind -Path $Directory) -ne 'Directory') {
        throw "Refusing delete: $Directory changed while it was being removed"
    }
    foreach ($child in [System.IO.Directory]::GetFileSystemEntries($Directory)) {
        $childFull = ConvertTo-WinMacOSComparablePath -Path $child
        if (-not (Test-WinMacOSPathWithinRoot -FullPath $childFull -FullRoot $Root)) {
            throw "Refusing delete: $childFull is not inside the expected root $Root"
        }
        $kind = Get-WinMacOSPathEntryKind -Path $child
        switch ($kind) {
            'Missing' { }
            'Link' {
                Remove-WinMacOSLinkOnly -Path $child
                Write-WinMacOSSafeDeleteLog -Message "Removed junction or symbolic link without following it: $child"
            }
            'Directory' {
                if ($FileOnly) { throw "Refusing to remove directory where only a file was expected: $child" }
                Remove-WinMacOSSafeChildren -Directory $child -Root $Root
                if ((Get-WinMacOSPathEntryKind -Path $child) -ne 'Directory') {
                    throw "Refusing delete: $child changed while it was being removed"
                }
                [System.IO.Directory]::Delete($child, $false)
            }
            'File' {
                $attrs = [System.IO.File]::GetAttributes($child)
                if (($attrs -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
                    [System.IO.File]::SetAttributes($child, ($attrs -band (-bnot [System.IO.FileAttributes]::ReadOnly)))
                }
                [System.IO.File]::Delete($child)
            }
            default { throw "Refusing delete: could not inspect $child" }
        }
    }
}

function Remove-WinMacOSSafeItem {
    <#
    .SYNOPSIS
        Deletes a file or directory tree inside an expected root without following
        junctions or symbolic links. Returns $true when the path is gone afterwards.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Path,
        [Parameter(Mandatory = $true)][string[]]$Root,
        [switch]$FileOnly,
        [string]$LogName = 'uninstall.log'
    )
    try {
        $checked = Assert-WinMacOSSafeDeletePath -Path $Path -Root $Root
    } catch {
        Write-WinMacOSSafeDeleteLog -Message $_.Exception.Message -Level 'ERROR' -LogName $LogName
        throw
    }
    $targetFull = [string]$checked.FullPath
    $matchedRoot = [string]$checked.Root
    if (Test-WinMacOSSafeDeleteHandleMode) {
        try {
            return (Remove-WinMacOSSafeItemHandle -FullPath $targetFull -MatchedRoot $matchedRoot -FileOnly:$FileOnly -LogName $LogName)
        } catch {
            Write-WinMacOSSafeDeleteLog -Message "Could not safely delete $($targetFull): $($_.Exception.Message)" -Level 'ERROR' -LogName $LogName
            throw
        }
    }
    try {
        $kind = Get-WinMacOSPathEntryKind -Path $targetFull
        switch ($kind) {
            'Missing' { return $true }
            'Link' {
                Remove-WinMacOSLinkOnly -Path $targetFull
                Write-WinMacOSSafeDeleteLog -Message "Removed junction or symbolic link without following it: $targetFull" -LogName $LogName
            }
            'File' {
                $attrs = [System.IO.File]::GetAttributes($targetFull)
                if (($attrs -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
                    [System.IO.File]::SetAttributes($targetFull, ($attrs -band (-bnot [System.IO.FileAttributes]::ReadOnly)))
                }
                [System.IO.File]::Delete($targetFull)
            }
            'Directory' {
                if ($FileOnly) { throw "Refusing to remove directory where only a file was expected: $targetFull" }
                Remove-WinMacOSSafeChildren -Directory $targetFull -Root $matchedRoot -FileOnly:$FileOnly
                if ((Get-WinMacOSPathEntryKind -Path $targetFull) -ne 'Directory') {
                    throw "Refusing delete: $targetFull changed while it was being removed"
                }
                [System.IO.Directory]::Delete($targetFull, $false)
            }
            default { throw "Refusing delete: could not inspect $targetFull" }
        }
    } catch {
        Write-WinMacOSSafeDeleteLog -Message "Could not safely delete $($targetFull): $($_.Exception.Message)" -Level 'ERROR' -LogName $LogName
        throw
    }
    return ((Get-WinMacOSPathEntryKind -Path $targetFull) -eq 'Missing')
}

function Get-WinMacOSUserDeleteRoots {
    # Per-user locations the theme kit writes to.
    [CmdletBinding()]
    param()
    $roots = New-Object System.Collections.Generic.List[string]
    foreach ($value in @(
        $env:LOCALAPPDATA,
        $env:APPDATA,
        [Environment]::GetFolderPath('Desktop'),
        [Environment]::GetFolderPath('Programs'),
        [Environment]::GetFolderPath('StartMenu'),
        [Environment]::GetFolderPath('MyDocuments'),
        [Environment]::GetFolderPath('UserProfile')
    )) {
        if (-not [string]::IsNullOrWhiteSpace([string]$value)) { $roots.Add([string]$value) }
    }
    return $roots.ToArray()
}

function Get-WinMacOSKitDeleteRoots {
    [CmdletBinding()]
    param()
    return [string[]]@($script:KitRoot)
}


function Get-WinMacOSStagingDirectory {
    [CmdletBinding()]
    param()
    $pd = if ($env:ProgramData) { $env:ProgramData } else { 'C:\ProgramData' }
    return (Join-Path $pd 'Win11MacOS\staging')
}

function Get-WinMacOSStagingEntryState {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path)
    $current = $full
    $exists = $true
    while (-not [string]::IsNullOrEmpty($current)) {
        try {
            $attributes = [IO.File]::GetAttributes($current)
        } catch {
            $inner = $_.Exception
            while ($null -ne $inner.InnerException) { $inner = $inner.InnerException }
            if ($inner -is [IO.FileNotFoundException] -or $inner -is [IO.DirectoryNotFoundException]) {
                if ($current -eq $full) { $exists = $false }
                $attributes = $null
            } else {
                throw
            }
        }
        if ($null -ne $attributes) {
            if (($attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw (New-WinMacOSVerificationException -Kind staging -Message ("Refusing staging path: $current is a reparse point or link"))
            }
            if ($current -eq $full -and ($attributes -band [IO.FileAttributes]::Directory) -eq 0) {
                throw (New-WinMacOSVerificationException -Kind staging -Message ("Refusing staging path: $current is not a directory"))
            }
        }
        $current = [IO.Path]::GetDirectoryName($current)
    }
    return $exists
}

function New-WinMacOSStagingSecurity {
    [CmdletBinding()]
    param()
    $admins = New-WinMacOSSidObject 'S-1-5-32-544'
    $system = New-WinMacOSSidObject 'S-1-5-18'
    $users = New-WinMacOSSidObject 'S-1-5-32-545'
    $inherit = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
    $security = New-Object System.Security.AccessControl.DirectorySecurity
    $security.SetOwner($admins)
    $security.SetAccessRuleProtection($true, $false)
    foreach ($entry in @(
        @($system, [System.Security.AccessControl.FileSystemRights]::FullControl),
        @($admins, [System.Security.AccessControl.FileSystemRights]::FullControl),
        @($users, [System.Security.AccessControl.FileSystemRights]::ReadAndExecute)
    )) {
        $rule = [System.Security.AccessControl.FileSystemAccessRule]::new(
            [System.Security.Principal.SecurityIdentifier]$entry[0],
            [System.Security.AccessControl.FileSystemRights]$entry[1],
            $inherit,
            [System.Security.AccessControl.PropagationFlags]::None,
            [System.Security.AccessControl.AccessControlType]::Allow
        )
        $security.AddAccessRule($rule)
    }
    return $security
}

function Assert-WinMacOSTrustedStagingDirectory {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Get-WinMacOSStagingEntryState -Path $Path)) {
        throw "Refusing staging path: $Path does not exist"
    }
    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    $owner = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    if ($owner -ne 'S-1-5-32-544') {
        throw (New-WinMacOSVerificationException -Kind staging -Message ("Refusing staging path $Path : owner is $owner, expected Administrators (S-1-5-32-544). The folder was not changed."))
    }
    if (-not $acl.AreAccessRulesProtected) {
        throw (New-WinMacOSVerificationException -Kind staging -Message ("Refusing staging path $Path : permission inheritance is enabled. The folder was not changed."))
    }
    $raw = [System.Security.AccessControl.RawSecurityDescriptor]::new([byte[]]$acl.GetSecurityDescriptorBinaryForm(), 0)
    if ($null -eq $raw.DiscretionaryAcl) {
        throw (New-WinMacOSVerificationException -Kind staging -Message ("Refusing staging path $Path : it has no access control list. The folder was not changed."))
    }
    # Windows NTFS unconditionally sets Synchronize (0x00100000) on ReadAndExecute Allow ACEs (0x001200A9).
    $readExecute = [int64][int]([System.Security.AccessControl.FileSystemRights]::ReadAndExecute -bor [System.Security.AccessControl.FileSystemRights]::Synchronize)
    $fullControl = [int64][int][System.Security.AccessControl.FileSystemRights]::FullControl
    $control = @{}
    foreach ($rule in @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))) {
        $sid = $rule.IdentityReference.Value
        if ($rule.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Deny) { continue }
        $rights = [int64][BitConverter]::ToUInt32([BitConverter]::GetBytes([int]$rule.FileSystemRights), 0)
        if ($sid -in @('S-1-5-18', 'S-1-5-32-544')) {
            if (($rights -band $fullControl) -eq $fullControl) { $control[$sid] = $true }
        } elseif ($sid -eq 'S-1-5-32-545') {
            if (($rights -band (-bnot $readExecute)) -ne 0) {
                throw (New-WinMacOSVerificationException -Kind staging -Message ("Refusing staging path $Path : Users have permissions beyond read and execute. The folder was not changed."))
            }
        } else {
            throw (New-WinMacOSVerificationException -Kind staging -Message ("Refusing staging path $Path : unexpected permission for $sid. The folder was not changed."))
        }
    }
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        if (-not $control.ContainsKey($sid)) {
            throw (New-WinMacOSVerificationException -Kind staging -Message ("Refusing staging path $Path : $sid does not have full control. The folder was not changed."))
        }
    }
}

function Initialize-WinMacOSStagingDirectory {
    [CmdletBinding()]
    param()
    $pd = if ($env:ProgramData) { $env:ProgramData } else { 'C:\ProgramData' }
    $pdRoot = Join-Path $pd 'Win11MacOS'
    $stagingDir = Join-Path $pdRoot 'staging'
    $dirs = @($pdRoot, $stagingDir)

    # Inspect both folders before creating anything. Never repair an existing untrusted folder.
    $existing = @{}
    foreach ($d in $dirs) {
        $existing[$d] = [bool](Get-WinMacOSStagingEntryState -Path $d)
        if ($existing[$d]) { Assert-WinMacOSTrustedStagingDirectory -Path $d }
    }
    foreach ($d in $dirs) {
        if (-not $existing[$d]) {
            if (Get-WinMacOSStagingEntryState -Path $d) {
                throw (New-WinMacOSVerificationException -Kind staging -Message ("Refusing staging path $d : it appeared while staging was being created"))
            }
            # Create each folder with its final owner and locked ACL already applied.
            $security = New-WinMacOSStagingSecurity
            $info = New-Object System.IO.DirectoryInfo($d)
            if ($PSVersionTable.PSEdition -eq 'Desktop') {
                $info.Create($security)
            } else {
                [System.IO.FileSystemAclExtensions]::Create($info, $security)
            }
        }
        Assert-WinMacOSTrustedStagingDirectory -Path $d
    }
    return $stagingDir
}

function Clear-WinMacOSStagingDirectory {
    [CmdletBinding()]
    param(
        [switch]$RemoveDirectory
    )
    $stagingDir = Get-WinMacOSStagingDirectory
    $parentDir = Split-Path -Parent $stagingDir
    if (-not (Get-WinMacOSStagingEntryState -Path $parentDir)) { return }
    if (-not (Get-WinMacOSStagingEntryState -Path $stagingDir)) {
        if ($RemoveDirectory) {
            Assert-WinMacOSTrustedStagingDirectory -Path $parentDir
            if (@([IO.Directory]::GetFileSystemEntries($parentDir)).Count -eq 0) {
                [IO.Directory]::Delete($parentDir, $false)
            }
        }
        return
    }
    Assert-WinMacOSTrustedStagingDirectory -Path $parentDir
    Assert-WinMacOSTrustedStagingDirectory -Path $stagingDir
    foreach ($child in [System.IO.Directory]::GetFileSystemEntries($stagingDir)) {
        $attrs = [System.IO.File]::GetAttributes($child)
        if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            if (($attrs -band [System.IO.FileAttributes]::Directory) -ne 0) {
                [System.IO.Directory]::Delete($child, $false)
            } else {
                [System.IO.File]::Delete($child)
            }
        } elseif (($attrs -band [System.IO.FileAttributes]::Directory) -ne 0) {
            Remove-WinMacOSSafeItem -Path $child -Root @($stagingDir) -LogName 'first-logon.log' -ErrorAction SilentlyContinue | Out-Null
        } else {
            Remove-Item -LiteralPath $child -Force -ErrorAction SilentlyContinue
        }
    }
    if ($RemoveDirectory) {
        try { [System.IO.Directory]::Delete($stagingDir, $false) } catch {}
        $pdRoot = Split-Path -Parent $stagingDir
        if ($pdRoot -and (Test-Path -LiteralPath $pdRoot)) {
            try {
                if (@([System.IO.Directory]::GetFileSystemEntries($pdRoot)).Count -eq 0) {
                    [System.IO.Directory]::Delete($pdRoot, $false)
                }
            } catch {}
        }
    }
}

function Get-WinMacOSDownloadPins {
    [CmdletBinding()]
    param(
        [string]$ManifestPath = (Join-Path $script:KitRoot 'scripts\download-pins.json')
    )
    if (-not (Test-Path -LiteralPath $ManifestPath)) {
        throw "Download pins manifest not found: $ManifestPath"
    }
    $raw = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $raw -or -not $raw.downloads) {
        throw "Download pins manifest is empty or malformed: $ManifestPath"
    }
    $byId = @{}
    foreach ($entry in @($raw.downloads)) {
        if (-not $entry.id -or -not $entry.url -or -not $entry.sha256) {
            throw "Download pin entry missing required fields (id, url, sha256) in $ManifestPath"
        }
        if ([string]$entry.url -match '(?i)/releases/latest(/|$|\?)') {
            throw "Download pin '$($entry.id)' uses forbidden releases/latest URL"
        }
        if (([string]$entry.sha256).Trim().ToLowerInvariant() -notmatch '^[0-9a-f]{64}$') {
            throw "Download pin '$($entry.id)' does not have a valid 64-hex SHA-256"
        }
        if ([string]$entry.signaturePolicy -notin @('require-valid', 'hash-only')) {
            throw "Download pin '$($entry.id)' has invalid signaturePolicy: $($entry.signaturePolicy)"
        }
        $thumbProp = $entry.PSObject.Properties['expectedThumbprint']
        $hasPinnedThumb = ($null -ne $thumbProp -and $null -ne $thumbProp.Value)
        if ($hasPinnedThumb) {
            $thumb = ([string]$thumbProp.Value).Replace(' ', '').ToUpperInvariant()
            if ($thumb -cnotmatch '^[0-9A-F]{40}$') {
                throw "Download pin '$($entry.id)' has an invalid expectedThumbprint (expected 40-hex SHA-1)"
            }
        }
        if ([string]$entry.signaturePolicy -eq 'require-valid') {
            $signerProp = $entry.PSObject.Properties['expectedSigner']
            $hasPinnedSigner = ($null -ne $signerProp -and -not [string]::IsNullOrWhiteSpace([string]$signerProp.Value))
            if (-not $hasPinnedSigner -and -not $hasPinnedThumb) {
                throw "Download pin '$($entry.id)' requires expectedSigner or expectedThumbprint"
            }
        }
        $byId[[string]$entry.id] = $entry
    }
    return $byId
}
function Test-WinMacOSSameTrustPath {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Left, [AllowEmptyString()][string]$Right)
    if ([string]::IsNullOrWhiteSpace($Left) -or [string]::IsNullOrWhiteSpace($Right)) { return $false }
    try {
        $leftFull = [System.IO.Path]::GetFullPath($Left)
        $rightFull = [System.IO.Path]::GetFullPath($Right)
    } catch {
        return $false
    }
    $comparison = [System.StringComparison]::Ordinal
    if ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT) {
        $comparison = [System.StringComparison]::OrdinalIgnoreCase
    }
    return [string]::Equals($leftFull, $rightFull, $comparison)
}

function Clear-WinMacOSCurrentTrustRecord {
    [CmdletBinding()]
    param()
    (Get-WinMacOSTrustRecords).Remove('current')
}

function Test-WinMacOSAuthenticodeSignature {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [ValidateSet('require-valid', 'hash-only')]
        [string]$SignaturePolicy = 'require-valid',
        [AllowNull()]
        [string]$ExpectedSigner = $null,
        [AllowNull()]
        [string]$ExpectedThumbprint = $null,
        [AllowNull()]
        [object]$Pin = $null,
        [switch]$FailClosed
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Cannot verify Authenticode signature; file not found: $Path"
    }
    $records = Get-WinMacOSTrustRecords
    $activeRecord = $null
    $matchesCurrentPath = $false
    $completeCurrent = $false
    if ($records.ContainsKey('current') -and $records['current'] -is [System.Collections.IDictionary]) {
        $activeRecord = $records['current']
        if ($activeRecord.Contains('FilePath')) {
            $matchesCurrentPath = Test-WinMacOSSameTrustPath -Left ([string]$activeRecord['FilePath']) -Right $Path
        }
        if ($matchesCurrentPath) {
            $completeCurrent = $true
        } elseif ($null -ne $Pin) {
            # An explicit pin may verify a file extracted from the downloaded archive.
            $pinUrl = $Pin.PSObject.Properties['url']
            if ($activeRecord.Contains('Url') -and $null -ne $pinUrl -and
                [string]::Equals([string]$activeRecord['Url'], [string]$pinUrl.Value, [System.StringComparison]::Ordinal)) {
                $completeCurrent = $true
            }
        }
    }

    try {
        # Infer a pin only for the exact file verified by the current download, so that
        # an expectedThumbprint in the manifest is still enforced.
        if ($null -eq $Pin -and $matchesCurrentPath) {
            $manifestPath = Join-Path $script:KitRoot 'scripts\download-pins.json'
            if (Test-Path -LiteralPath $manifestPath) {
                $pins = Get-WinMacOSDownloadPins -ManifestPath $manifestPath
                foreach ($candidate in $pins.Values) {
                    $k = 'url:' + [string]$candidate.url
                    if ($records.ContainsKey($k) -and [object]::ReferenceEquals($records[$k], $records['current'])) {
                        $Pin = $candidate
                        break
                    }
                }
            }
        }
        if ($null -ne $Pin) {
            $pinPolicy = [string]$Pin.signaturePolicy
            if ($pinPolicy -notin @('require-valid', 'hash-only')) {
                throw (New-WinMacOSVerificationException -Kind policy -Message ("Invalid signature policy in download pin for $Path"))
            }
            if ($pinPolicy -ne $SignaturePolicy) {
                throw (New-WinMacOSVerificationException -Kind policy -Message ("Signature policy does not match the download pin for $Path"))
            }
            $pinSigner = $Pin.PSObject.Properties['expectedSigner']
            $manifestSigner = if ($null -ne $pinSigner) { [string]$pinSigner.Value } else { '' }
            if (-not [string]::IsNullOrEmpty($ExpectedSigner) -and
                -not [string]::Equals($ExpectedSigner, $manifestSigner, [StringComparison]::Ordinal)) {
                throw (New-WinMacOSVerificationException -Kind signer -Message ("Expected signer does not match the download pin for $Path"))
            }
            $ExpectedSigner = $manifestSigner
            $pinThumb = $Pin.PSObject.Properties['expectedThumbprint']
            if ($null -ne $pinThumb -and $null -ne $pinThumb.Value) {
                $manifestThumb = ([string]$pinThumb.Value).Replace(' ', '').ToUpperInvariant()
                if (-not [string]::IsNullOrEmpty($ExpectedThumbprint) -and
                    $ExpectedThumbprint.Replace(' ', '').ToUpperInvariant() -cne $manifestThumb) {
                    throw (New-WinMacOSVerificationException -Kind signer -Message ("Expected certificate thumbprint does not match the download pin for $Path"))
                }
                $ExpectedThumbprint = $manifestThumb
            }
        }

        $sig = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
        $timestampSigner = 'none'
        if ($sig) {
            $tsProp = $sig.PSObject.Properties['TimeStamperCertificate']
            if ($null -ne $tsProp -and $null -ne $tsProp.Value) {
                $timestampSigner = [string]$tsProp.Value.Subject
            }
        }
        $cert = if ($sig) { $sig.SignerCertificate } else { $null }
        $status = if ($sig) { [string]$sig.Status } else { 'Unknown' }
        $signer = if ($cert) { [string]$cert.Subject } else { 'Unsigned' }
        $thumbprint = if ($cert) { ([string]$cert.Thumbprint).Replace(' ', '').ToUpperInvariant() } else { '' }

        $hasSigner = -not [string]::IsNullOrWhiteSpace($ExpectedSigner)
        $hasThumb = -not [string]::IsNullOrEmpty($ExpectedThumbprint)
        if ($SignaturePolicy -eq 'hash-only' -and -not $hasThumb) {
            $result = [PSCustomObject]@{
                Passed = $true; Policy = 'hash-only'; Status = $status
                Signer = if ($signer -eq 'Unsigned') { 'Unsigned (explicit hash-only policy)' } else { $signer }
                Thumbprint = $thumbprint
                Reason = 'Allowed by explicit hash-only manifest policy after SHA-256 verification'
                TimestampSigner = $timestampSigner
            }
            $signatureCheck = "not required (hash-only; observed status: $status)"
        } else {
            $passed = ($status -eq 'Valid' -and $null -ne $cert)
            $reason = if ($passed) { 'Valid Authenticode signature' } else { "Authenticode status is '$status' (expected Valid)" }
            if ($passed -and -not $hasSigner -and -not $hasThumb) {
                $passed = $false
                $reason = 'No expected signer or certificate thumbprint was provided'
            }
            if ($passed -and $hasThumb) {
                $wantedThumb = $ExpectedThumbprint.Replace(' ', '').ToUpperInvariant()
                if ($wantedThumb -cnotmatch '^[0-9A-F]{40}$') {
                    $passed = $false
                    $reason = 'Expected certificate thumbprint is not a valid 40-hex SHA-1 thumbprint'
                } elseif (-not [string]::Equals($thumbprint, $wantedThumb, [StringComparison]::Ordinal)) {
                    $passed = $false
                    $reason = "Certificate thumbprint '$thumbprint' does not match the expected thumbprint '$wantedThumb'"
                }
            }
            # A thumbprint identifies one certificate. Without one, the full subject must match exactly.
            # If both are supplied, both must match.
            if ($passed -and $hasSigner) {
                if (-not [string]::Equals($signer, $ExpectedSigner, [StringComparison]::Ordinal)) {
                    $passed = $false
                    $reason = "Signer '$signer' does not exactly match the expected publisher '$ExpectedSigner'"
                }
            }
            $result = [PSCustomObject]@{
                Passed = $passed; Policy = $SignaturePolicy; Status = $status
                Signer = $signer; Thumbprint = $thumbprint; Reason = $reason
                TimestampSigner = $timestampSigner
            }
            $signatureCheck = if ($passed) { 'PASS' } else { "FAIL ($reason)" }
        }

        if ($completeCurrent -and $null -ne $activeRecord) {
            $record = $activeRecord
            if (-not ([string]$record.SignatureCheck).StartsWith('FAIL')) {
                $record.SignatureCheck = $signatureCheck
                $record.Signer = [string]$result.Signer
                if ($thumbprint) { $record.Signer = "$($result.Signer) (thumbprint $thumbprint)" }
            }
        }
        if (-not $result.Passed -and $FailClosed) {
            throw (New-WinMacOSVerificationException -Kind signer -Message ("Authenticode verification failed for $Path : $($result.Reason)"))
        }
        return $result
    } finally {
        if ($completeCurrent -and $records.ContainsKey('current') -and
            [object]::ReferenceEquals($records['current'], $activeRecord)) {
            $records.Remove('current')
        }
    }
}

function Protect-WinMacOSToolsDirectory {
    [CmdletBinding()]
    param()
    $dir = Join-Path $script:KitRoot 'tools'
    if (-not (Test-Path -LiteralPath $dir)) { return }
    Assert-WinMacOSNoReparsePoint -Path $dir
    $children = New-Object System.Collections.Generic.List[string]
    $pending = New-Object System.Collections.Generic.Queue[string]
    $pending.Enqueue($dir)
    while ($pending.Count -gt 0) {
        $folder = $pending.Dequeue()
        foreach ($child in [IO.Directory]::GetFileSystemEntries($folder)) {
            $attrs = [IO.File]::GetAttributes($child)
            if (($attrs -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                Assert-WinMacOSNotLink -Path $child -ErrorAction Stop
            }
            $children.Add($child)
            if (($attrs -band [IO.FileAttributes]::Directory) -ne 0) { $pending.Enqueue($child) }
        }
    }
    & icacls.exe $dir /inheritance:r /grant:r 'SYSTEM:(OI)(CI)(F)' /grant:r '*S-1-5-32-544:(OI)(CI)(F)' /grant:r '*S-1-5-32-545:(OI)(CI)(RX)' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not secure tools directory: $dir" }
    foreach ($child in $children) {
        & icacls.exe $child /reset | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "icacls failed to reset permissions for $child (exit $LASTEXITCODE)"
        }
    }
}

function Get-WingetPackageTrustInfo {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$PackageId
    )
    $version = 'Unknown'
    try {
        $lines = @(& winget list --id $PackageId --exact --accept-source-agreements 2>&1)
        if ($LASTEXITCODE -eq 0 -and $null -ne $lines) {
            foreach ($line in $lines) {
                if ($null -eq $line) { continue }
                $text = [string]$line
                if ($text -match ([regex]::Escape($PackageId) + '\s+(\S+)') -and $Matches.ContainsKey(1)) {
                    $version = [string]$Matches[1]
                    break
                }
            }
        }
    } catch {}
    return [PSCustomObject]@{
        Version        = $version
        Hash           = 'not available (winget-managed)'
        HashCheck      = 'not performed (winget-managed)'
        SignatureCheck = 'not performed (winget-managed)'
        Signer         = 'not checked (winget-managed)'
    }
}

function Assert-WinMacOSTrustReportPath {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path)
    $current = $full
    while (-not [string]::IsNullOrEmpty($current)) {
        $attributes = $null
        try {
            $attributes = [IO.File]::GetAttributes($current)
        } catch {
            $inner = $_.Exception
            while ($null -ne $inner.InnerException) { $inner = $inner.InnerException }
            if (-not ($inner -is [IO.FileNotFoundException] -or $inner -is [IO.DirectoryNotFoundException])) {
                throw "Could not inspect Trust Report path $current : $($inner.Message)"
            }
        }
        if ($null -ne $attributes) {
            if (($attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refusing to write Trust Report through a reparse point or link: $current"
            }
            if ($current -eq $full -and ($attributes -band [IO.FileAttributes]::Directory) -ne 0) {
                throw "Refusing to overwrite a directory with the Trust Report: $current"
            }
        }
        $current = [IO.Path]::GetDirectoryName($current)
    }
}

function Write-WinMacOSCheckedTrustFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content
    )
    Assert-WinMacOSTrustReportPath -Path $Path
    $dir = Split-Path -Parent $Path
    $tmp = Join-Path $dir ('.win11macos-' + [guid]::NewGuid().ToString('N') + '.tmp')
    $created = $false
    try {
        $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($Content)
        Assert-WinMacOSTrustReportPath -Path $Path
        # CreateNew never opens or truncates an existing file or link.
        $stream = New-Object System.IO.FileStream($tmp, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $created = $true
        try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
        Assert-WinMacOSTrustReportPath -Path $Path
        # Rename the new file into place instead of writing into an existing file.
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($tmp, $Path, [NullString]::Value)
        } else {
            [IO.File]::Move($tmp, $Path)
        }
        $created = $false
    } finally {
        if ($created -and [IO.File]::Exists($tmp)) {
            try { [IO.File]::Delete($tmp) } catch {}
        }
    }
}

function Write-WinMacOSTrustReport {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object[]]$Entries,
        [switch]$LogsOnly
    )
    Initialize-WinMacOSDirectories
    $timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz')
    $records = Get-WinMacOSTrustRecords
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('========================================================================')
    [void]$sb.AppendLine('Win11 macOS-Edition v1.2 - Application & Download Trust Report')
    [void]$sb.AppendLine("Generated: $timestamp")
    [void]$sb.AppendLine('========================================================================')
    [void]$sb.AppendLine('')

    # Hash and signature results come from this module's own checks, or from files
    # checked here. Text supplied by a caller (HashCheck, Signer) is not used.
    foreach ($e in @($Entries)) {
        $fields = @{}
        foreach ($name in @('Name','Source','Staging','Version','Sha256','Policy','Result','FilePath','SignaturePath')) {
            $prop = $e.PSObject.Properties[$name]
            $fields[$name] = if ($null -ne $prop -and $null -ne $prop.Value) { [string]$prop.Value } else { '' }
        }
        $stagingVal = if ($fields.Staging) { $fields.Staging } else { 'N/A' }
        $shaVal = $fields.Sha256
        $hashCheckVal = 'not performed'
        $signatureCheckVal = 'not performed'
        $signerVal = 'not checked'
        $resultVal = $fields.Result

        if ($fields.Source -like 'winget:*' -or $fields.Policy -eq 'winget-pinned-id') {
            $shaVal = 'not available (winget-managed)'
            $hashCheckVal = 'not performed (winget-managed)'
            $signatureCheckVal = 'not performed (winget-managed)'
            $signerVal = 'not checked (winget-managed)'
            if ($resultVal -like 'PASS*') {
                $resultVal = 'INSTALLED (winget-managed; not verified by kit)'
                if ($fields.Result -eq 'PASS (already installed)') {
                    $resultVal = 'ALREADY INSTALLED (winget-managed; not verified by kit)'
                }
            }
        } else {
            $expected = $shaVal.Trim().ToLowerInvariant()
            if ($records.ContainsKey('url:' + $fields.Source)) {
                $record = $records['url:' + $fields.Source]
                $hashCheckVal = [string]$record.HashCheck
                if ($hashCheckVal -eq 'PASS' -and [string]$record.ActualSha256 -ne $expected) {
                    $hashCheckVal = 'FAIL (recorded hash differs from reported SHA-256)'
                }
                $signatureCheckVal = [string]$record.SignatureCheck
                $signerVal = [string]$record.Signer
            }

            $filePath = $fields.FilePath
            $signaturePath = $fields.SignaturePath
            # Cursor archives remain in the kit after installation.
            if (-not $filePath -and $fields.Source -match '^https://github\.com/ful1e5/apple_cursor/releases/download/[^/]+/(macOS-Windows\.zip|macOS-White-Windows\.zip)$') {
                $candidate = Join-Path (Join-Path $script:KitRoot 'assets\cursors') $Matches[1]
                if ([IO.File]::Exists($candidate)) { $filePath = $candidate }
            }
            if ($filePath) {
                try {
                    if ($expected -cnotmatch '^[0-9a-f]{64}$') { throw 'No valid expected SHA-256' }
                    Assert-WinMacOSTrustReportPath -Path $filePath
                    $actual = (Get-FileHash -LiteralPath $filePath -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
                    if ($actual -eq $expected) { $hashCheckVal = 'PASS' }
                    else { $hashCheckVal = "FAIL (actual SHA-256 $actual)" }
                } catch {
                    $hashCheckVal = "FAIL ($($_.Exception.Message))"
                }
            }
            if (-not $signaturePath -and $filePath -and $fields.Policy -eq 'require-valid') {
                $signaturePath = $filePath
            }
            if ($signaturePath -and $hashCheckVal -eq 'PASS') {
                $isolated = @{ HashCheck = $hashCheckVal; SignatureCheck = 'not performed'; Signer = 'not checked'; ActualSha256 = $expected; FilePath = $signaturePath }
                $savedCurrent = $records.ContainsKey('current')
                $previous = $null
                if ($savedCurrent) { $previous = $records['current'] }
                try {
                    $pythonSource = 'HKLM:\\SOFTWARE\\Python\\PythonCore\\3.12\\InstallPath'
                    if ($fields.Source -ceq $pythonSource) {
                        # Same explicit publisher policy that Get-WinMacOSMachinePython uses at install time.
                        if ($fields.Policy -ne 'require-valid') {
                            throw 'Machine-wide Python requires a valid Python Software Foundation signature'
                        }
                        $pythonLeaf = ($signaturePath -split '[\\/]')[-1]
                        if ($pythonLeaf -notin @('python.exe', 'pythonw.exe')) {
                            throw "Unexpected machine-wide Python file: $signaturePath"
                        }
                        if (-not (Test-WinMacOSSameTrustPath -Left $filePath -Right $signaturePath)) {
                            throw 'Python signature path does not match the hash-checked file'
                        }
                        $records['current'] = $isolated
                        $verification = Test-WinMacOSAuthenticodeSignature -Path $signaturePath -SignaturePolicy 'require-valid' -ExpectedSigner $script:WinMacOSPsfSubject
                        if ($verification.Passed) {
                            $signatureCheckVal = 'PASS'
                            $signerVal = [string]$isolated.Signer
                            if (-not $signerVal -or $signerVal -eq 'not checked') { $signerVal = [string]$verification.Signer }
                        } else {
                            $signatureCheckVal = "FAIL ($($verification.Reason))"
                            $signerVal = 'not verified'
                        }
                    } else {
                        $pins = Get-WinMacOSDownloadPins
                        $matched = @($pins.Values | Where-Object { [string]$_.url -ceq $fields.Source })
                        if ($matched.Count -gt 1) { throw 'Multiple download pins match this source' }
                        if ($matched.Count -eq 1) {
                            $records['current'] = $isolated
                            [void](Test-WinMacOSAuthenticodeSignature -Path $signaturePath -SignaturePolicy $fields.Policy -Pin $matched[0])
                            $signatureCheckVal = [string]$isolated.SignatureCheck
                            $signerVal = [string]$isolated.Signer
                        } elseif ($fields.Policy -eq 'hash-only') {
                            $signatureCheckVal = 'not performed (explicit hash-only policy)'
                        } elseif ($fields.Policy -eq 'require-valid') {
                            # No download pin: check the signature, but do not claim publisher verification
                            # when the kit defines no trusted publisher for this source.
                            $observed = Get-AuthenticodeSignature -LiteralPath $signaturePath -ErrorAction Stop
                            $observedStatus = if ($observed) { [string]$observed.Status } else { 'Unknown' }
                            if ($observedStatus -ne 'Valid' -or $null -eq $observed.SignerCertificate) {
                                $signatureCheckVal = "FAIL (Authenticode status is '$observedStatus' (expected Valid))"
                                $signerVal = 'not verified'
                            } else {
                                $signatureCheckVal = 'NOT VERIFIED (valid signature; no expected publisher defined)'
                                $signerVal = [string]$observed.SignerCertificate.Subject
                            }
                        } else {
                            $signatureCheckVal = 'NOT VERIFIED (unknown signature policy)'
                        }
                    }
                } catch {
                    $signatureCheckVal = "FAIL ($($_.Exception.Message))"
                    $signerVal = 'not verified'
                } finally {
                    if ($savedCurrent) { $records['current'] = $previous }
                    else { $records.Remove('current') }
                }
            }
            if ($fields.Policy -eq 'hash-only' -and $signatureCheckVal -eq 'not performed' -and $hashCheckVal -eq 'PASS') {
                $signatureCheckVal = 'not performed (explicit hash-only policy)'
            }

            if ($fields.Policy -eq 'hash-locked' -and $fields.Name -eq 'Agent Control (hash-locked pip installation)') {
                $pipEvidence = [AppDomain]::CurrentDomain.GetData('Win11MacOS.AgentPipHashVerification')
                $pipAgent = Join-Path $script:KitRoot 'agent-control'
                $pipMarkerState = Get-WinMacOSAgentPathState -Path (Join-Path $pipAgent 'install-failed')
                $pipSuccessState = Get-WinMacOSAgentPathState -Path (Join-Path $pipAgent 'install-succeeded')
                if ($resultVal -like 'FAIL*') {
                    $hashCheckVal = 'FAIL (Agent Control installation failed)'
                } elseif ($pipMarkerState -ne 'Missing') {
                    $hashCheckVal = 'FAIL (Agent Control installation failed or incomplete)'
                    $resultVal = 'FAIL (Agent Control installation failed or incomplete)'
                } elseif ($pipEvidence -is [System.Collections.IDictionary] -and $pipEvidence['Result'] -eq 'FAIL') {
                    $hashCheckVal = 'FAIL (hash-locked pip installation failed)'
                    $resultVal = 'FAIL (hash-locked pip installation failed)'
                } elseif ($pipEvidence -is [System.Collections.IDictionary] -and $pipEvidence['Result'] -eq 'PASS' -and
                          $pipEvidence['RequireHashes'] -eq $true -and $pipEvidence['Index'] -eq 'https://pypi.org/simple' -and
                          $pipEvidence['Locks'] -is [System.Collections.IDictionary]) {
                    $locksMatch = ($pipEvidence['Locks'].Count -eq 3)
                    foreach ($lockName in @('pip.lock', 'build-requirements.lock', 'requirements.lock')) {
                        try {
                            $lockPath = Join-Path $pipAgent $lockName
                            Assert-WinMacOSTrustReportPath -Path $lockPath
                            $lockHash = (Get-FileHash -LiteralPath $lockPath -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
                            if (-not $pipEvidence['Locks'].Contains($lockName) -or [string]$pipEvidence['Locks'][$lockName] -ne $lockHash) {
                                $locksMatch = $false
                            }
                        } catch { $locksMatch = $false }
                    }
                    if (-not $locksMatch) {
                        $hashCheckVal = 'FAIL (lock files differ from the hash-locked pip installation)'
                        $resultVal = 'FAIL (lock files differ from the hash-locked pip installation)'
                    } elseif ($pipSuccessState -ne 'File') {
                        $hashCheckVal = 'FAIL (Agent Control installation success record is missing or linked)'
                        $resultVal = 'FAIL (Agent Control installation success record is missing or linked)'
                    } else {
                        $hashCheckVal = 'PASS (pip --require-hashes; three lock files; pip check)'
                        $signatureCheckVal = 'not performed (hash-locked pip policy)'
                        if ($resultVal -eq '') { $resultVal = 'PASS' }
                    }
                }
            }

            if ($hashCheckVal -like 'FAIL*' -and $fields.Policy -eq 'hash-locked' -and
                $fields.Name -eq 'Agent Control (hash-locked pip installation)' -and $resultVal -like 'FAIL*') {
                # Preserve the specific Agent Control failure.
            } elseif ($hashCheckVal -like 'FAIL*' -or $signatureCheckVal -like 'FAIL*') {
                $resultVal = 'FAIL (verification failed)'
            } elseif ($resultVal -like 'PASS*' -or $resultVal -eq '') {
                if ($hashCheckVal -ne 'PASS' -and
                    -not ($fields.Policy -eq 'hash-locked' -and $fields.Name -eq 'Agent Control (hash-locked pip installation)' -and
                          $hashCheckVal -eq 'PASS (pip --require-hashes; three lock files; pip check)')) {
                    $resultVal = 'NOT VERIFIED (no successful hash check recorded)'
                } elseif ($fields.Policy -eq 'require-valid' -and $signatureCheckVal -ne 'PASS') {
                    $resultVal = 'NOT VERIFIED (no successful signature check recorded)'
                } elseif ($fields.Policy -notin @('require-valid', 'hash-only') -and
                          -not ($fields.Policy -eq 'hash-locked' -and $fields.Name -eq 'Agent Control (hash-locked pip installation)')) {
                    $resultVal = 'NOT VERIFIED (unknown signature policy)'
                } elseif ($resultVal -eq '') {
                    $resultVal = 'PASS'
                }
            }
        }

        [void]$sb.AppendLine("Name            : $($fields.Name)")
        [void]$sb.AppendLine("Source          : $($fields.Source)")
        [void]$sb.AppendLine("Staging         : $stagingVal")
        [void]$sb.AppendLine("Version         : $($fields.Version)")
        [void]$sb.AppendLine("SHA-256         : $shaVal")
        [void]$sb.AppendLine("Hash Check      : $hashCheckVal")
        [void]$sb.AppendLine("Policy          : $($fields.Policy)")
        [void]$sb.AppendLine("Signature Check : $signatureCheckVal")
        [void]$sb.AppendLine("Signer          : $signerVal")
        [void]$sb.AppendLine("Result          : $resultVal")
        [void]$sb.AppendLine('------------------------------------------------------------------------')
    }

    try {
        foreach ($profileMessage in @(Get-WinMacOSOpenSshSavedProfileMessage -ErrorAction Stop)) {
            [void]$sb.AppendLine([string]$profileMessage)
        }
    } catch {
        [void]$sb.AppendLine("OpenSSH original saved firewall profile could not be read: $($_.Exception.Message)")
    }

    $content = $sb.ToString()
    $logReport = Join-Path $script:LogDir 'trust-report.txt'
    Write-WinMacOSCheckedTrustFile -Path $logReport -Content $content

    if (-not $LogsOnly) {
        $elevated = $true
        try {
            $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
            $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
            $elevated = $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator) -or
                        ($identity.User.Value -eq 'S-1-5-18')
        } catch {
            # Treat an unknown elevation state as elevated.
            $elevated = $true
        }
        try {
            $desktop = [Environment]::GetFolderPath('Desktop')
            if ($desktop) {
                $desktopReport = Join-Path $desktop 'Win11MacOS Trust Report.txt'
                Assert-WinMacOSTrustReportPath -Path $desktopReport
                if (Test-Path -LiteralPath $desktop -PathType Container) {
                    Write-WinMacOSCheckedTrustFile -Path $desktopReport -Content $content
                }
            }
        } catch {
            $context = if ($elevated) { 'elevated' } else { 'non-elevated' }
            Write-WinMacOSLog -Message "Desktop copy of Trust Report was not written ($context process): $_ . Primary report: $logReport" -Level 'WARN' -LogName 'first-logon.log'
        }
    }
    return $logReport
}


# --- Round 5: kit ACL hardening, HKLM Python selection, protected install record ---

$script:WinMacOSPsfSubject = 'CN=Python Software Foundation, O=Python Software Foundation, L=Beaverton, S=Oregon, C=US'
$script:WinMacOSTrustedOwnerSids = @(
    'S-1-5-18',
    'S-1-5-32-544',
    'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
)

function Test-WinMacOSIsWindows {
    if ($env:WINMACOS_TEST_WINDOWS -eq '1') { return $true }
    return ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
}

function Get-WinMacOSAclSnapshotPath {
    return (Join-Path $script:BackupDir 'acl-snapshot.json')
}

function Get-WinMacOSPathAclRecord {
    param([Parameter(Mandatory = $true)][string]$Path)
    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    $owner = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    $sddl = $acl.GetSecurityDescriptorSddlForm([System.Security.AccessControl.AccessControlSections]::All)
    return [PSCustomObject]@{ Path = $Path; Owner = [string]$owner; Sddl = [string]$sddl }
}

function Test-WinMacOSSecretsPath {
    param([Parameter(Mandatory = $true)][string]$Path)
    $secrets = Join-Path (Join-Path $script:KitRoot 'agent-control') 'secrets'
    return ($Path -eq $secrets -or $Path.StartsWith($secrets + '\', [System.StringComparison]::OrdinalIgnoreCase) -or $Path.StartsWith($secrets + '/', [System.StringComparison]::OrdinalIgnoreCase))
}

function Get-WinMacOSAclTargets {
    $kit = $script:KitRoot
    $agent = Join-Path $kit 'agent-control'
    $secrets = Join-Path $agent 'secrets'
    if ([System.IO.Directory]::Exists($secrets) -or [System.IO.File]::Exists($secrets)) {
        $secretAttrs = [System.IO.File]::GetAttributes($secrets)
        if (($secretAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing to change ACLs because agent-control\secrets is a reparse point: $secrets"
        }
    }
    $targets = New-Object System.Collections.Generic.List[string]
    if ([System.IO.Directory]::Exists($kit)) { $targets.Add($kit) }
    $pending = New-Object System.Collections.Generic.Queue[string]
    $pending.Enqueue($kit)
    while ($pending.Count -gt 0) {
        $folder = $pending.Dequeue()
        if (-not [System.IO.Directory]::Exists($folder)) { continue }
        foreach ($child in [System.IO.Directory]::GetFileSystemEntries($folder)) {
            if (Test-WinMacOSSecretsPath -Path $child) { continue }
            $attrs = [System.IO.File]::GetAttributes($child)
            if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refusing to change ACLs because a reparse point is present: $child"
            }
            if (-not $targets.Contains($child)) { $targets.Add($child) }
            if (($attrs -band [System.IO.FileAttributes]::Directory) -ne 0) { $pending.Enqueue($child) }
        }
    }
    return @($targets)
}

function Save-WinMacOSAclSnapshot {
    [CmdletBinding()]
    param([string]$LogName = 'agent-install.log')
    if (-not (Test-WinMacOSIsWindows)) { return }
    $snapshotPath = Get-WinMacOSAclSnapshotPath
    if ([System.IO.File]::Exists($snapshotPath)) {
        $existing = Get-Item -LiteralPath $snapshotPath -Force -ErrorAction Stop
        if (($existing.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing ACL snapshot that is a reparse point: $snapshotPath"
        }
        return
    }
    if (-not [System.IO.Directory]::Exists($script:BackupDir)) {
        [void][System.IO.Directory]::CreateDirectory($script:BackupDir)
    }
    $entries = @()
    foreach ($path in @(Get-WinMacOSAclTargets)) {
        $entries += Get-WinMacOSPathAclRecord -Path $path
    }
    $payload = [PSCustomObject]@{ version = 1; entries = @($entries) }
    $json = ConvertTo-Json -InputObject $payload -Depth 6
    $stream = [System.IO.File]::Open($snapshotPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
        $stream.Write($bytes, 0, $bytes.Length)
    } finally {
        $stream.Dispose()
    }
    Write-WinMacOSLog -Message "Saved original owner and SDDL for $($entries.Count) path(s) to $snapshotPath" -LogName $LogName | Out-Null
}


function New-WinMacOSSidObject {
    param([Parameter(Mandatory = $true)][string]$Sid)
    return (New-Object System.Security.Principal.SecurityIdentifier($Sid))
}

function New-WinMacOSDirectorySecurityObject {
    return (New-Object System.Security.AccessControl.DirectorySecurity)
}
function New-WinMacOSFileSecurityObject {
    return (New-Object System.Security.AccessControl.FileSecurity)
}
function New-WinMacOSAccessRuleObject {
    param($Sid, $Rights, $Inheritance, $Propagation, $Type)
    if ($null -eq $Inheritance) {
        return (New-Object System.Security.AccessControl.FileSystemAccessRule($Sid, $Rights, $Type))
    }
    return (New-Object System.Security.AccessControl.FileSystemAccessRule($Sid, $Rights, $Inheritance, $Propagation, $Type))
}

function Set-WinMacOSDirectoryAcl {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][ValidateSet('UsersRead', 'AdminOnly')][string]$Mode
    )
    if (-not [System.IO.Directory]::Exists($Path)) {
        [void][System.IO.Directory]::CreateDirectory($Path)
    }
    $attrs = [System.IO.File]::GetAttributes($Path)
    if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing to change ACL of a reparse point: $Path"
    }
    $admin = New-WinMacOSSidObject 'S-1-5-32-544'
    $system = New-WinMacOSSidObject 'S-1-5-18'
    $users = New-WinMacOSSidObject 'S-1-5-32-545'
    $inherit = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
    $none = [System.Security.AccessControl.PropagationFlags]::None
    $acl = New-WinMacOSDirectorySecurityObject
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner($admin)
    foreach ($sid in @($admin, $system)) {
        [void]$acl.AddAccessRule((New-WinMacOSAccessRuleObject -Sid $sid -Rights ([System.Security.AccessControl.FileSystemRights]::FullControl) -Inheritance $inherit -Propagation $none -Type ([System.Security.AccessControl.AccessControlType]::Allow)))
    }
    if ($Mode -eq 'UsersRead') {
        [void]$acl.AddAccessRule((New-WinMacOSAccessRuleObject -Sid $users -Rights ([System.Security.AccessControl.FileSystemRights]::ReadAndExecute) -Inheritance $inherit -Propagation $none -Type ([System.Security.AccessControl.AccessControlType]::Allow)))
    }
    Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
}

function Reset-WinMacOSInheritedAcl {
    param([Parameter(Mandatory = $true)][string]$Path)
    $attrs = [System.IO.File]::GetAttributes($Path)
    if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing to reset ACL of a reparse point: $Path"
    }
    $admin = New-WinMacOSSidObject 'S-1-5-32-544'
    $isDir = ($attrs -band [System.IO.FileAttributes]::Directory) -ne 0
    if ($isDir) {
        $acl = New-WinMacOSDirectorySecurityObject
    } else {
        $acl = New-WinMacOSFileSecurityObject
    }
    $acl.SetAccessRuleProtection($false, $false)
    $acl.SetOwner($admin)
    Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
}

function Protect-WinMacOSKitAcl {
    [CmdletBinding()]
    param([string]$LogName = 'agent-install.log')
    if (-not (Test-WinMacOSIsWindows)) { return }
    foreach ($required in @($script:KitRoot, (Join-Path $script:KitRoot 'agent-control'))) {
        if (-not [System.IO.Directory]::Exists($required)) {
            [void][System.IO.Directory]::CreateDirectory($required)
        }
    }
    foreach ($optional in @('logs', 'state', 'backup')) {
        $path = Join-Path $script:KitRoot $optional
        if (-not [System.IO.Directory]::Exists($path)) {
            [void][System.IO.Directory]::CreateDirectory($path)
        }
    }
    # Secure backup\ before the ACL snapshot is written into it.
    Protect-WinMacOSBackupDirectory
    Save-WinMacOSAclSnapshot -LogName $LogName
    Protect-WinMacOSAclSnapshotFile

    $kit = $script:KitRoot
    $agent = Join-Path $kit 'agent-control'
    Set-WinMacOSDirectoryAcl -Path $kit -Mode UsersRead
    Set-WinMacOSDirectoryAcl -Path $agent -Mode UsersRead
    foreach ($name in @('logs', 'state', 'backup')) {
        Set-WinMacOSDirectoryAcl -Path (Join-Path $kit $name) -Mode AdminOnly
    }

    foreach ($path in @(Get-WinMacOSAclTargets)) {
        if ($path -eq $kit -or $path -eq $agent) { continue }
        if ($path -eq (Join-Path $kit 'logs') -or $path -eq (Join-Path $kit 'state') -or $path -eq (Join-Path $kit 'backup')) { continue }
        $marker = Join-Path $agent 'install-failed'
        if ($path -eq $marker) { continue }
        Reset-WinMacOSInheritedAcl -Path $path
    }
    Write-WinMacOSLog -Message 'Applied administrator-owned ACLs to the kit root, agent-control, logs, state and backup.' -LogName $LogName | Out-Null
}

function Test-WinMacOSAclHasUsersWrite {
    param([Parameter(Mandatory = $true)]$Acl)
    [long]$writeMask = 0x2 -bor 0x4 -bor 0x10 -bor 0x40 -bor 0x100 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x40000000 -bor 0x10000000
    foreach ($rule in @($Acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))) {
        if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { continue }
        $sid = [string]$rule.IdentityReference.Value
        if ($script:WinMacOSTrustedOwnerSids -contains $sid) { continue }
        [long]$rights = [int64]$rule.FileSystemRights
        if ($rights -lt 0) { $rights += [long]4294967296 }
        if (($rights -band $writeMask) -ne 0) { return $true }
    }
    return $false
}

function Assert-WinMacOSKitAcl {
    [CmdletBinding()]
    param([string]$LogName = 'agent-install.log')
    if (-not (Test-WinMacOSIsWindows)) { return }
    $kit = $script:KitRoot
    $agent = Join-Path $kit 'agent-control'
    foreach ($path in @($kit, $agent)) {
        $acl = Get-Acl -LiteralPath $path -ErrorAction Stop
        $owner = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
        if ($owner -ne 'S-1-5-32-544') {
            throw "ACL drift: $path is not owned by Administrators (owner $owner)"
        }
        if (-not $acl.AreAccessRulesProtected) {
            throw "ACL drift: $path still inherits permissions"
        }
        if (Test-WinMacOSAclHasUsersWrite -Acl $acl) {
            throw "ACL drift: $path is writable by a non-administrator"
        }
    }
    $agentPrefix = $agent.TrimEnd('\') + '\'
    $secrets = Join-Path $agent 'secrets'
    foreach ($path in @(Get-WinMacOSAclTargets)) {
        if ($path -eq $secrets -or $path.StartsWith($secrets + '\', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        if (-not ($path -eq $agent -or $path.StartsWith($agentPrefix, [System.StringComparison]::OrdinalIgnoreCase) -or $path -eq $kit)) { continue }
        $acl = Get-Acl -LiteralPath $path -ErrorAction Stop
        if (Test-WinMacOSAclHasUsersWrite -Acl $acl) {
            throw "ACL drift: $path is writable by a non-administrator"
        }
    }
    foreach ($name in @('logs', 'state', 'backup')) {
        $path = Join-Path $kit $name
        if (-not [System.IO.Directory]::Exists($path)) { continue }
        $acl = Get-Acl -LiteralPath $path -ErrorAction Stop
        if (Test-WinMacOSAclHasUsersWrite -Acl $acl) {
            throw "ACL drift: $path is writable by a non-administrator"
        }
    }
    Write-WinMacOSLog -Message 'Verified kit and agent-control ACLs after the virtual environment build.' -LogName $LogName | Out-Null
}

function Protect-WinMacOSAclSnapshotFile {
    $snapshotPath = Get-WinMacOSAclSnapshotPath
    if (-not [System.IO.File]::Exists($snapshotPath)) { return }
    $item = Get-Item -LiteralPath $snapshotPath -Force -ErrorAction Stop
    if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing ACL snapshot that is a reparse point: $snapshotPath"
    }
    if (-not (Test-WinMacOSIsWindows)) { return }
    $admin = New-WinMacOSSidObject 'S-1-5-32-544'
    $system = New-WinMacOSSidObject 'S-1-5-18'
    $acl = New-WinMacOSFileSecurityObject
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner($admin)
    foreach ($sid in @($admin, $system)) {
        [void]$acl.AddAccessRule((New-WinMacOSAccessRuleObject -Sid $sid -Rights ([System.Security.AccessControl.FileSystemRights]::FullControl) -Inheritance $null -Propagation $null -Type ([System.Security.AccessControl.AccessControlType]::Allow)))
    }
    Set-Acl -LiteralPath $snapshotPath -AclObject $acl -ErrorAction Stop
}

function Assert-WinMacOSAdminOnlyAcl {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Description
    )
    $attrs = [System.IO.File]::GetAttributes($Path)
    if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "$Description is a reparse point: $Path"
    }
    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    $owner = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    if ($owner -ne 'S-1-5-32-544' -and $owner -ne 'S-1-5-18') {
        throw "$Description is not owned by Administrators or SYSTEM: $Path (owner $owner)"
    }
    if (Test-WinMacOSAclHasUsersWrite -Acl $acl) {
        throw "$Description is writable by a non-administrator: $Path"
    }
}

function Assert-WinMacOSRestoreParentChain {
    param([Parameter(Mandatory = $true)][string]$Path)
    $current = [System.IO.Path]::GetDirectoryName($Path)
    while ($current) {
        if ([System.IO.Directory]::Exists($current) -or [System.IO.File]::Exists($current)) {
            $attrs = [System.IO.File]::GetAttributes($current)
            if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refusing ACL restore because a parent path is a reparse point: $current"
            }
        }
        $root = [System.IO.Path]::GetPathRoot($current)
        if ($current.TrimEnd('\') -eq $root.TrimEnd('\')) { break }
        $parent = [System.IO.Path]::GetDirectoryName($current)
        if (-not $parent -or $parent -eq $current) { break }
        $current = $parent
    }
}

function Resolve-WinMacOSRestorePath {
    param([Parameter(Mandatory = $true)][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'ACL snapshot contains an empty path.' }
    if ($Path -match '(^|[\\/])\.\.([\\/]|$)') {
        throw "ACL snapshot path contains '..': $Path"
    }
    $original = [System.IO.Path]::GetFullPath($Path)
    $full = $original.Replace('/', '\')
    $kit = [System.IO.Path]::GetFullPath($script:KitRoot).Replace('/', '\').TrimEnd('\')
    if (-not ($full.TrimEnd('\') -eq $kit -or $full.StartsWith($kit + '\', [System.StringComparison]::OrdinalIgnoreCase))) {
        throw "ACL snapshot path is outside C:\Win11MacOS: $Path"
    }
    if ((Test-WinMacOSSecretsPath -Path $original) -or (Test-WinMacOSSecretsPath -Path $full)) {
        throw "ACL snapshot path is under agent-control\secrets and was not restored: $original"
    }
    return $original
}

function Restore-WinMacOSAclSnapshot {
    [CmdletBinding()]
    param(
        [string]$LogName = 'uninstall.log',
        [ValidateSet('Full', 'AgentControl')][string]$Scope = 'Full'
    )
    if (-not (Test-WinMacOSIsWindows)) { return }
    $snapshotPath = Get-WinMacOSAclSnapshotPath
    if (-not [System.IO.File]::Exists($snapshotPath)) {
        Write-WinMacOSLog -Message "No ACL snapshot found at $snapshotPath; original permissions were not changed or were already restored." -LogName $LogName | Out-Null
        return
    }
    try {
        Assert-WinMacOSRestoreParentChain -Path $snapshotPath
        Assert-WinMacOSAdminOnlyAcl -Path $script:BackupDir -Description 'Backup directory'
        Assert-WinMacOSAdminOnlyAcl -Path $snapshotPath -Description 'ACL snapshot'
        $payload = Get-Content -LiteralPath $snapshotPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $payload -or [int]$payload.version -ne 1) {
            throw 'ACL snapshot version is not 1.'
        }
        $agent = [System.IO.Path]::GetFullPath((Join-Path $script:KitRoot 'agent-control')).TrimEnd('\')
        $prepared = New-Object System.Collections.Generic.List[object]
        foreach ($entry in @($payload.entries)) {
            $path = Resolve-WinMacOSRestorePath -Path ([string]$entry.Path)
            if ($Scope -eq 'AgentControl') {
                $scopePath = $path.Replace('/', '\')
                $scopeAgent = $agent.Replace('/', '\')
                if (-not ($scopePath.TrimEnd('\') -eq $scopeAgent -or $scopePath.StartsWith($scopeAgent + '\', [System.StringComparison]::OrdinalIgnoreCase))) { continue }
            }
            if (-not ([System.IO.Directory]::Exists($path) -or [System.IO.File]::Exists($path))) { continue }
            $attrs = [System.IO.File]::GetAttributes($path)
            if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refusing to restore ACL of a reparse point: $path"
            }
            Assert-WinMacOSRestoreParentChain -Path $path
            $prepared.Add([PSCustomObject]@{ Path = $path; Sddl = [string]$entry.Sddl })
        }
    } catch {
        Write-WinMacOSLog -Message "ACL snapshot restore refused: $($_.Exception.Message)" -Level 'ERROR' -LogName $LogName | Out-Null
        throw
    }
    # Deepest paths first so parent permissions are restored last.
    foreach ($entry in @($prepared | Sort-Object { ([string]$_.Path).Length } -Descending)) {
        $acl = Get-Acl -LiteralPath $entry.Path -ErrorAction Stop
        $acl.SetSecurityDescriptorSddlForm([string]$entry.Sddl)
        Set-Acl -LiteralPath $entry.Path -AclObject $acl -ErrorAction Stop
    }
    Write-WinMacOSLog -Message "Restored original owner and SDDL ($Scope) from $snapshotPath" -LogName $LogName | Out-Null
}

function Remove-WinMacOSAgentBytecodeCache {
    [CmdletBinding()]
    param([string]$LogName = 'agent-install.log')
    $agent = Join-Path $script:KitRoot 'agent-control'
    foreach ($folderName in @('agent_control', 'hud')) {
        $root = Join-Path $agent $folderName
        if (-not [System.IO.Directory]::Exists($root)) { continue }
        $rootAttrs = [System.IO.File]::GetAttributes($root)
        if (($rootAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing to clean bytecode because the source directory is a reparse point: $root"
        }
        $pending = New-Object System.Collections.Generic.Queue[string]
        $pending.Enqueue($root)
        $caches = New-Object System.Collections.Generic.List[string]
        while ($pending.Count -gt 0) {
            $current = $pending.Dequeue()
            foreach ($child in [System.IO.Directory]::GetFileSystemEntries($current)) {
                $attrs = [System.IO.File]::GetAttributes($child)
                $isDir = ($attrs -band [System.IO.FileAttributes]::Directory) -ne 0
                $isLink = ($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0
                if ($isDir -and [System.IO.Path]::GetFileName($child) -eq '__pycache__') {
                    if ($isLink) {
                        throw "Refusing linked bytecode cache: $child"
                    }
                    $caches.Add($child)
                    continue
                }
                if ($isLink) {
                    throw "Refusing to clean bytecode because a reparse point is present: $child"
                }
                if ($isDir) { $pending.Enqueue($child) }
            }
        }
        foreach ($cache in $caches) {
            if (-not (Remove-WinMacOSSafeItem -Path $cache -Root $root -LogName $LogName -ErrorAction Stop)) {
                throw "Could not safely remove bytecode cache: $cache"
            }
            Write-WinMacOSLog -Message "Removed bytecode cache: $cache" -LogName $LogName | Out-Null
        }
    }
}

function Test-WinMacOSAgentIntegrityPathAllowed {
    param([Parameter(Mandatory = $true)][string]$Relative)
    if ($Relative -in @(
        'agent-control/requirements.lock',
        'agent-control/build-requirements.lock',
        'agent-control/pip.lock',
        'agent-control/config.default.json'
    )) { return $true }
    return ($Relative.StartsWith('agent-control/agent_control/', [System.StringComparison]::Ordinal) -or
            $Relative.StartsWith('agent-control/hud/', [System.StringComparison]::Ordinal))
}

function Assert-WinMacOSAgentSourceIntegrity {
    [CmdletBinding()]
    param([string]$LogName = 'agent-install.log')
    $manifest = Join-Path $script:KitRoot 'agent-integrity.sha256'
    if (-not [System.IO.File]::Exists($manifest)) {
        throw "Agent integrity manifest is missing: $manifest"
    }
    $manifestAttrs = [System.IO.File]::GetAttributes($manifest)
    if (($manifestAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing linked agent integrity manifest: $manifest"
    }
    $expected = @{}
    $previous = $null
    foreach ($line in [System.IO.File]::ReadAllLines($manifest)) {
        if ($line.Length -lt 67 -or $line.Substring(64, 2) -ne '  ') {
            throw "Agent integrity manifest line is not '<sha256>  <path>': $line"
        }
        $hash = $line.Substring(0, 64)
        $rel = $line.Substring(66)
        if ($hash -cnotmatch '^[0-9a-f]{64}$' -or -not $rel) {
            throw "Agent integrity manifest line is not '<sha256>  <path>': $line"
        }
        if ($rel.Contains('\')) {
            throw "Agent integrity manifest path contains a backslash: $rel"
        }
        if ($rel.StartsWith('/') -or $rel -match '^[A-Za-z]:') {
            throw "Agent integrity manifest path is absolute: $rel"
        }
        if ($rel -match '(^|/)\.\.(/|$)') {
            throw "Agent integrity manifest path contains '..': $rel"
        }
        if ($rel.Contains('//') -or $rel.EndsWith('/')) {
            throw "Agent integrity manifest path is not normalized: $rel"
        }
        if (-not (Test-WinMacOSAgentIntegrityPathAllowed -Relative $rel)) {
            throw "Agent integrity manifest entry is outside the allowed set: $rel"
        }
        if ($rel -match '(^|/)__pycache__(/|$)' -or $rel.EndsWith('.pyc')) {
            throw "Agent integrity manifest must not list bytecode: $rel"
        }
        if ($expected.ContainsKey($rel)) {
            throw "Agent integrity manifest contains a duplicate entry: $rel"
        }
        if ($null -ne $previous -and [string]::CompareOrdinal($previous, $rel) -ge 0) {
            throw "Agent integrity manifest entries are not sorted: $rel"
        }
        $previous = $rel
        $expected[$rel] = $hash
    }
    if ($expected.Count -eq 0) {
        throw "Agent integrity manifest has no entries: $manifest"
    }
    foreach ($required in @(
        'agent-control/requirements.lock',
        'agent-control/build-requirements.lock',
        'agent-control/pip.lock',
        'agent-control/config.default.json'
    )) {
        if (-not $expected.ContainsKey($required)) {
            throw "Agent integrity manifest is missing required entry: $required"
        }
    }
    foreach ($rel in @($expected.Keys)) {
        $path = Join-Path $script:KitRoot ($rel.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar))
        if (-not [System.IO.File]::Exists($path)) {
            throw "Agent Control file listed in the agent integrity manifest is missing: $path"
        }
        $attrs = [System.IO.File]::GetAttributes($path)
        if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Agent Control file is a reparse point: $path"
        }
        $actual = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -ne $expected[$rel]) {
            throw "Agent Control file does not match the agent integrity manifest: $path"
        }
    }
    $agent = Join-Path $script:KitRoot 'agent-control'
    foreach ($folderName in @('agent_control', 'hud')) {
        $folder = Join-Path $agent $folderName
        if (-not [System.IO.Directory]::Exists($folder)) {
            throw "Agent Control source directory is missing: $folder"
        }
        $folderAttrs = [System.IO.File]::GetAttributes($folder)
        if (($folderAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Agent Control source directory is a reparse point: $folder"
        }
        $pending = New-Object System.Collections.Generic.Queue[string]
        $pending.Enqueue($folder)
        while ($pending.Count -gt 0) {
            $current = $pending.Dequeue()
            foreach ($child in [System.IO.Directory]::GetFileSystemEntries($current)) {
                $attrs = [System.IO.File]::GetAttributes($child)
                if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    throw "Agent Control source contains a reparse point: $child"
                }
                if (($attrs -band [System.IO.FileAttributes]::Directory) -ne 0) {
                    if ([System.IO.Path]::GetFileName($child) -eq '__pycache__') {
                        throw "Agent Control source contains a bytecode cache: $child"
                    }
                    $pending.Enqueue($child)
                    continue
                }
                if ([System.IO.Path]::GetFileName($child).EndsWith('.pyc')) {
                    throw "Agent Control source contains bytecode: $child"
                }
                $relative = $child.Substring($script:KitRoot.TrimEnd('\', '/').Length).TrimStart('\', '/').Replace('\', '/')
                if (-not $expected.ContainsKey($relative)) {
                    throw "Agent Control source file is not listed in the agent integrity manifest: $child"
                }
            }
        }
    }
    Write-WinMacOSLog -Message "Verified agent-control source and lock files against $manifest ($($expected.Count) entries)." -LogName $LogName | Out-Null
}

function Assert-WinMacOSTrustedPathChain {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Description
    )
    $full = [System.IO.Path]::GetFullPath($Path)
    $current = $full
    $writeMask = [int64](0x2 -bor 0x4 -bor 0x10 -bor 0x40 -bor 0x100 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x40000000 -bor 0x10000000)
    while ($current) {
        if (-not ([System.IO.File]::Exists($current) -or [System.IO.Directory]::Exists($current))) {
            throw "$Description path does not exist: $current"
        }
        $attrs = [System.IO.File]::GetAttributes($current)
        if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "$Description uses a reparse point and was refused: $current"
        }
        $acl = Get-Acl -LiteralPath $current -ErrorAction Stop
        $owner = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
        if ($script:WinMacOSTrustedOwnerSids -notcontains $owner) {
            throw "$Description is not owned by Administrators, SYSTEM, or TrustedInstaller and was refused: $current (owner $owner)"
        }
        $root = [System.IO.Path]::GetPathRoot($current)
        $isDriveRoot = $current.TrimEnd('\') -eq $root.TrimEnd('\')
        foreach ($rule in @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))) {
            if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { continue }
            if (([int]$rule.PropagationFlags -band [int][System.Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0) { continue }
            $sid = [string]$rule.IdentityReference.Value
            if ($script:WinMacOSTrustedOwnerSids -contains $sid) { continue }
            [long]$rights = [int64]$rule.FileSystemRights
            if ($rights -lt 0) { $rights += [long]4294967296 }
            $mask = $writeMask
            if ($isDriveRoot) {
                # Creating a new folder on the drive root is normal and is not treated as write access.
                $mask = $mask -band (-bnot [int64]0x4)
            }
            if (($rights -band $mask) -ne 0) {
                throw "$Description is writable by a non-administrator and was refused: $current (SID $sid)"
            }
        }
        if ($isDriveRoot) { break }
        $parent = [System.IO.Path]::GetDirectoryName($current)
        if (-not $parent -or $parent -eq $current) { break }
        $current = $parent
    }
}

function Get-WinMacOSPythonInstallRegistration {
    # Reads only the 64-bit HKLM view. HKCU, PATH, and the py launcher are never consulted.
    $result = [PSCustomObject]@{ Found = $false; WowOnly = $false; ExecutablePath = ''; InstallPath = '' }
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        $key = $base.OpenSubKey('SOFTWARE\Python\PythonCore\3.12\InstallPath')
        if ($null -eq $key) {
            $wow = $base.OpenSubKey('SOFTWARE\WOW6432Node\Python\PythonCore\3.12\InstallPath')
            if ($null -ne $wow) {
                $wow.Dispose()
                $result.WowOnly = $true
            }
            return $result
        }
        try {
            $result.Found = $true
            $result.ExecutablePath = [string]$key.GetValue('ExecutablePath')
            $result.InstallPath = [string]$key.GetValue('')
        } finally {
            $key.Dispose()
        }
    } finally {
        $base.Dispose()
    }
    return $result
}

function Get-WinMacOSMachinePython {
    [CmdletBinding()]
    param([string]$LogName = 'agent-install.log')
    if (-not (Test-WinMacOSIsWindows)) {
        throw 'Machine-wide Python can only be selected from the Windows HKLM registry.'
    }
    $registration = Get-WinMacOSPythonInstallRegistration
    if (-not $registration.Found) {
        if ($registration.WowOnly) {
            throw 'HKLM 64-bit Python 3.12 InstallPath is missing. A 32-bit registration under WOW6432Node was ignored.'
        }
        throw 'HKLM\SOFTWARE\Python\PythonCore\3.12\InstallPath is missing. Per-user Python and the py launcher are not used.'
    }
    $executable = [string]$registration.ExecutablePath
    $installPath = [string]$registration.InstallPath
    if ([string]::IsNullOrWhiteSpace($executable)) {
        if ([string]::IsNullOrWhiteSpace($installPath)) {
            throw 'HKLM Python 3.12 InstallPath has neither ExecutablePath nor a default install directory.'
        }
        $executable = Join-Path $installPath 'python.exe'
    }
    if (-not [System.IO.Path]::IsPathRooted($executable)) {
        throw "HKLM Python 3.12 path is not absolute: $executable"
    }
    $executable = [System.IO.Path]::GetFullPath($executable)
    if ([System.IO.Path]::GetFileName($executable) -ine 'python.exe') {
        throw "HKLM Python 3.12 executable is not python.exe: $executable"
    }
    Assert-WinMacOSTrustedPathChain -Path $executable -Description 'Machine-wide Python'
    $installDir = [System.IO.Path]::GetDirectoryName($executable)
    foreach ($child in @('Lib', 'DLLs', 'pythonw.exe')) {
        $candidate = Join-Path $installDir $child
        if (-not ([System.IO.File]::Exists($candidate) -or [System.IO.Directory]::Exists($candidate))) {
            throw "Machine-wide Python $child is missing: $candidate"
        }
        Assert-WinMacOSTrustedPathChain -Path $candidate -Description "Machine-wide Python $child"
    }
    foreach ($child in [System.IO.Directory]::GetFileSystemEntries($installDir)) {
        $attrs = [System.IO.File]::GetAttributes($child)
        if (($attrs -band [System.IO.FileAttributes]::Directory) -eq 0) {
            Assert-WinMacOSTrustedPathChain -Path $child -Description 'Machine-wide Python install file'
        }
    }
    foreach ($folderName in @('Lib', 'DLLs')) {
        $pending = New-Object System.Collections.Generic.Queue[string]
        $pending.Enqueue((Join-Path $installDir $folderName))
        while ($pending.Count -gt 0) {
            $folder = $pending.Dequeue()
            foreach ($child in [System.IO.Directory]::GetFileSystemEntries($folder)) {
                if ([System.IO.Path]::GetFileName($child) -ieq 'site-packages') { continue }
                Assert-WinMacOSTrustedPathChain -Path $child -Description "Machine-wide Python $folderName content"
                $attrs = [System.IO.File]::GetAttributes($child)
                if (($attrs -band [System.IO.FileAttributes]::Directory) -ne 0) { $pending.Enqueue($child) }
            }
        }
    }
    $sitePackages = Join-Path (Join-Path $installDir 'Lib') 'site-packages'
    if ([System.IO.Directory]::Exists($sitePackages)) {
        Assert-WinMacOSTrustedPathChain -Path $sitePackages -Description 'Machine-wide Python site-packages'
    }
    $pythonw = Join-Path $installDir 'pythonw.exe'
    foreach ($signed in @($executable, $pythonw)) {
        if (-not [System.IO.File]::Exists($signed)) {
            throw "Machine-wide Python file is missing: $signed"
        }
        $signature = Test-WinMacOSAuthenticodeSignature -Path $signed -SignaturePolicy 'require-valid' -ExpectedSigner $script:WinMacOSPsfSubject -FailClosed
        if (-not $signature.Passed) {
            throw "Machine-wide Python Authenticode check failed for $signed : $($signature.Reason)"
        }
    }
    Write-WinMacOSLog -Message "Selected machine-wide Python from HKLM: $executable (Authenticode subject $($script:WinMacOSPsfSubject))" -LogName $LogName | Out-Null
    return [PSCustomObject]@{
        Executable = $executable
        Arguments = [string[]]@()
        Description = 'Machine-wide Python from HKLM'
    }
}

function Set-WinMacOSAgentInstallSuccess {
    param([Parameter(Mandatory = $true)][string]$AgentRoot)
    $record = Join-Path $AgentRoot 'install-succeeded'
    if ([System.IO.File]::Exists($record) -or [System.IO.Directory]::Exists($record)) {
        $attrs = [System.IO.File]::GetAttributes($record)
        if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing linked installation success record: $record"
        }
    }
    [System.IO.File]::WriteAllText($record, "Agent Control installation completed successfully." + [char]10)
    if (Test-WinMacOSIsWindows) {
        $admin = New-WinMacOSSidObject 'S-1-5-32-544'
        $system = New-WinMacOSSidObject 'S-1-5-18'
        $users = New-WinMacOSSidObject 'S-1-5-32-545'
        $acl = New-WinMacOSFileSecurityObject
        $acl.SetAccessRuleProtection($true, $false)
        $acl.SetOwner($admin)
        foreach ($allowed in @($admin, $system)) {
            [void]$acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                $allowed, [System.Security.AccessControl.FileSystemRights]::FullControl,
                [System.Security.AccessControl.AccessControlType]::Allow)))
        }
        [void]$acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
            $users, [System.Security.AccessControl.FileSystemRights]::Read,
            [System.Security.AccessControl.AccessControlType]::Allow)))
        Set-Acl -LiteralPath $record -AclObject $acl -ErrorAction Stop
    }
}

function Remove-WinMacOSAgentInstallSuccess {
    param([Parameter(Mandatory = $true)][string]$AgentRoot)
    $record = Join-Path $AgentRoot 'install-succeeded'
    if (-not ([System.IO.File]::Exists($record) -or [System.IO.Directory]::Exists($record))) { return }
    $attrs = [System.IO.File]::GetAttributes($record)
    if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing linked installation success record: $record"
    }
    [System.IO.File]::Delete($record)
}


function Initialize-WinMacOSHandleWriteNative {
    if ('WinMacOSHandleWrite.Ops' -as [type]) { return }
    $source = @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace WinMacOSHandleWrite
{
    [StructLayout(LayoutKind.Sequential)]
    public struct UNICODE_STRING { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }

    [StructLayout(LayoutKind.Sequential)]
    public struct OBJECT_ATTRIBUTES
    {
        public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public uint Attributes;
        public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct IO_STATUS_BLOCK { public IntPtr Status; public IntPtr Information; }

    [StructLayout(LayoutKind.Sequential)]
    public struct FILE_ATTRIBUTE_TAG_INFO { public uint FileAttributes; public uint ReparseTag; }

    public static class Native
    {
        public const uint FILE_READ_ATTRIBUTES = 0x0080;
        public const uint FILE_WRITE_DATA = 0x0002;
        public const uint FILE_APPEND_DATA = 0x0004;
        public const uint FILE_ADD_FILE = 0x0002;
        public const uint FILE_ADD_SUBDIRECTORY = 0x0004;
        public const uint FILE_LIST_DIRECTORY = 0x0001;
        public const uint SYNCHRONIZE = 0x00100000;
        public const uint FILE_SHARE_READ = 1;
        public const uint FILE_SHARE_WRITE = 2;
        public const uint OPEN_EXISTING = 3;
        public const uint FILE_FLAG_OPEN_REPARSE_POINT = 0x00200000;
        public const uint FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;
        public const uint FILE_ATTRIBUTE_DIRECTORY = 0x10;
        public const uint FILE_ATTRIBUTE_REPARSE_POINT = 0x400;
        public const int FileAttributeTagInfo = 9;
        public const uint FILE_OPEN_IF = 3;
        public const uint FILE_OVERWRITE_IF = 5;
        public const uint FILE_DIRECTORY_FILE = 0x00000001;
        public const uint FILE_NON_DIRECTORY_FILE = 0x00000040;
        public const uint FILE_OPEN_REPARSE_POINT = 0x00200000;
        public const uint FILE_OPEN_FOR_BACKUP_INTENT = 0x00004000;
        public const uint FILE_SYNCHRONOUS_IO_NONALERT = 0x00000020;
        public const uint OBJ_CASE_INSENSITIVE = 0x40;
        public const uint FILE_BEGIN = 0;
        public const uint FILE_END = 2;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        public static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr templ);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool GetFileInformationByHandleEx(SafeFileHandle h, int cls, IntPtr info, uint size);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool WriteFile(SafeFileHandle h, byte[] buffer, uint count, out uint written, IntPtr overlapped);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool SetFilePointerEx(SafeFileHandle h, long distance, out long newPointer, uint method);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool SetEndOfFile(SafeFileHandle h);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool FlushFileBuffers(SafeFileHandle h);

        [DllImport("ntdll.dll")]
        public static extern int NtCreateFile(out SafeFileHandle handle, uint access, ref OBJECT_ATTRIBUTES oa, out IO_STATUS_BLOCK iosb,
            IntPtr alloc, uint attrs, uint share, uint disposition, uint options, IntPtr ea, uint eaLen);

        [DllImport("ntdll.dll")]
        public static extern uint RtlNtStatusToDosError(int status);
    }

    public static class Ops
    {
        static void CheckName(string name)
        {
            if (string.IsNullOrEmpty(name) || name == "." || name == ".." || name.IndexOf('\\') >= 0 || name.IndexOf('/') >= 0 || name.IndexOf(':') >= 0)
                throw new IOException("Refusing handle-relative write: invalid child name");
        }

        static void RequireNotReparse(SafeFileHandle h, string name, bool mustBeDirectory)
        {
            int size = Marshal.SizeOf(typeof(FILE_ATTRIBUTE_TAG_INFO));
            IntPtr buf = Marshal.AllocHGlobal(size);
            try
            {
                if (!Native.GetFileInformationByHandleEx(h, Native.FileAttributeTagInfo, buf, (uint)size))
                {
                    int err = Marshal.GetLastWin32Error();
                    throw new IOException("Could not read attributes of " + name + " (error " + err + ")");
                }
                FILE_ATTRIBUTE_TAG_INFO info = (FILE_ATTRIBUTE_TAG_INFO)Marshal.PtrToStructure(buf, typeof(FILE_ATTRIBUTE_TAG_INFO));
                if ((info.FileAttributes & Native.FILE_ATTRIBUTE_REPARSE_POINT) != 0)
                    throw new IOException("Refusing handle-relative write: " + name + " is a reparse point");
                bool isDir = (info.FileAttributes & Native.FILE_ATTRIBUTE_DIRECTORY) != 0;
                if (mustBeDirectory && !isDir)
                    throw new IOException("Refusing handle-relative write: " + name + " is not a directory");
                if (!mustBeDirectory && isDir)
                    throw new IOException("Refusing handle-relative write: " + name + " is a directory");
            }
            finally
            {
                Marshal.FreeHGlobal(buf);
            }
        }

        public static SafeFileHandle OpenDirectory(string path)
        {
            uint access = Native.FILE_LIST_DIRECTORY | Native.FILE_ADD_FILE | Native.FILE_ADD_SUBDIRECTORY | Native.FILE_READ_ATTRIBUTES | Native.SYNCHRONIZE;
            SafeFileHandle h = Native.CreateFileW(path, access, Native.FILE_SHARE_READ | Native.FILE_SHARE_WRITE, IntPtr.Zero,
                Native.OPEN_EXISTING, Native.FILE_FLAG_OPEN_REPARSE_POINT | Native.FILE_FLAG_BACKUP_SEMANTICS, IntPtr.Zero);
            if (h.IsInvalid)
            {
                int err = Marshal.GetLastWin32Error();
                h.Dispose();
                throw new IOException("Could not open directory " + path + " (error " + err + ")");
            }
            try { RequireNotReparse(h, path, true); }
            catch { h.Dispose(); throw; }
            return h;
        }

        static SafeFileHandle OpenChild(SafeFileHandle parent, string name, uint access, uint disposition, uint options)
        {
            CheckName(name);
            IntPtr nameBuf = Marshal.StringToHGlobalUni(name);
            IntPtr usBuf = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(UNICODE_STRING)));
            try
            {
                UNICODE_STRING us = new UNICODE_STRING();
                us.Length = (ushort)(name.Length * 2);
                us.MaximumLength = (ushort)(name.Length * 2 + 2);
                us.Buffer = nameBuf;
                Marshal.StructureToPtr(us, usBuf, false);
                OBJECT_ATTRIBUTES oa = new OBJECT_ATTRIBUTES();
                oa.Length = Marshal.SizeOf(typeof(OBJECT_ATTRIBUTES));
                oa.RootDirectory = parent.DangerousGetHandle();
                oa.ObjectName = usBuf;
                oa.Attributes = Native.OBJ_CASE_INSENSITIVE;
                IO_STATUS_BLOCK iosb;
                SafeFileHandle h;
                int status = Native.NtCreateFile(out h, access, ref oa, out iosb, IntPtr.Zero, 0,
                    Native.FILE_SHARE_READ | Native.FILE_SHARE_WRITE, disposition, options, IntPtr.Zero, 0);
                if (status < 0)
                {
                    uint err = Native.RtlNtStatusToDosError(status);
                    if (h != null) h.Dispose();
                    throw new IOException("Could not open " + name + " relative to its parent (error " + err + ")");
                }
                return h;
            }
            finally
            {
                Marshal.FreeHGlobal(usBuf);
                Marshal.FreeHGlobal(nameBuf);
            }
        }

        public static SafeFileHandle OpenOrCreateDirectory(SafeFileHandle parent, string name)
        {
            uint access = Native.FILE_LIST_DIRECTORY | Native.FILE_ADD_FILE | Native.FILE_ADD_SUBDIRECTORY | Native.FILE_READ_ATTRIBUTES | Native.SYNCHRONIZE;
            SafeFileHandle h = OpenChild(parent, name, access, Native.FILE_OPEN_IF,
                Native.FILE_DIRECTORY_FILE | Native.FILE_OPEN_REPARSE_POINT | Native.FILE_OPEN_FOR_BACKUP_INTENT | Native.FILE_SYNCHRONOUS_IO_NONALERT);
            try { RequireNotReparse(h, name, true); }
            catch { h.Dispose(); throw; }
            return h;
        }

        public static void WriteFileRelative(SafeFileHandle parent, string name, string content, bool append, bool flush)
        {
            uint access = Native.FILE_READ_ATTRIBUTES | Native.SYNCHRONIZE | (append ? Native.FILE_APPEND_DATA : Native.FILE_WRITE_DATA);
            uint disposition = append ? Native.FILE_OPEN_IF : Native.FILE_OVERWRITE_IF;
            SafeFileHandle h = OpenChild(parent, name, access, disposition,
                Native.FILE_NON_DIRECTORY_FILE | Native.FILE_OPEN_REPARSE_POINT | Native.FILE_SYNCHRONOUS_IO_NONALERT);
            try
            {
                RequireNotReparse(h, name, false);
                byte[] bytes = new UTF8Encoding(false).GetBytes(content ?? "");
                if (!append)
                {
                    long pos;
                    if (!Native.SetFilePointerEx(h, 0, out pos, Native.FILE_BEGIN))
                        throw new IOException("Could not seek " + name);
                }
                uint written;
                if (bytes.Length > 0 && !Native.WriteFile(h, bytes, (uint)bytes.Length, out written, IntPtr.Zero))
                    throw new IOException("Could not write " + name + " (error " + Marshal.GetLastWin32Error() + ")");
                if (!append && !Native.SetEndOfFile(h))
                    throw new IOException("Could not truncate " + name + " (error " + Marshal.GetLastWin32Error() + ")");
                if (flush && !Native.FlushFileBuffers(h))
                    throw new IOException("Could not flush " + name + " (error " + Marshal.GetLastWin32Error() + ")");
            }
            finally
            {
                h.Dispose();
            }
        }
    }
}
'@
    Add-Type -TypeDefinition $source -Language CSharp -ErrorAction Stop
}

function Write-WinMacOSHandleRelativeText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Directory,
        [Parameter(Mandatory = $true)][string]$FileName,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content,
        [switch]$Append,
        [switch]$Flush,
        [string]$CreateChildDirectory
    )
    if (-not (Test-WinMacOSSafeDeleteHandleMode)) {
        $targetDir = $Directory
        if ($CreateChildDirectory) {
            $targetDir = Join-Path $Directory $CreateChildDirectory
            if (-not (Test-Path -LiteralPath $targetDir)) {
                New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
            }
        }
        $path = Join-Path $targetDir $FileName
        $mode = if ($Append) { [System.IO.FileMode]::Append } else { [System.IO.FileMode]::Create }
        $stream = New-Object System.IO.FileStream($path, $mode, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
        try {
            $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($Content)
            $stream.Write($bytes, 0, $bytes.Length)
            if ($Flush) { $stream.Flush($true) } else { $stream.Flush() }
        } finally {
            $stream.Dispose()
        }
        return
    }
    Initialize-WinMacOSHandleWriteNative
    $dirHandle = [WinMacOSHandleWrite.Ops]::OpenDirectory($Directory)
    $childHandle = $null
    try {
        $parent = $dirHandle
        if ($CreateChildDirectory) {
            $childHandle = [WinMacOSHandleWrite.Ops]::OpenOrCreateDirectory($dirHandle, $CreateChildDirectory)
            $parent = $childHandle
        }
        [WinMacOSHandleWrite.Ops]::WriteFileRelative($parent, $FileName, $Content, [bool]$Append, [bool]$Flush)
    } finally {
        if ($null -ne $childHandle) { $childHandle.Dispose() }
        $dirHandle.Dispose()
    }
}


function Get-WinMacOSOpenSshProperty {
    param($Object, [string]$Name)
    if ($null -ne $Object) {
        $prop = $Object.PSObject.Properties[$Name]
        if ($null -ne $prop) { return $prop.Value }
    }
    return $null
}

function Invoke-WinMacOSOpenSshFirewallQuery {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Command,
        $InputObject
    )
    $queryErrors = @()
    $result = @()
    if ($PSBoundParameters.ContainsKey('InputObject')) {
        $result = @($InputObject | & $Command -ErrorAction SilentlyContinue -ErrorVariable +queryErrors)
    } else {
        $result = @(& $Command -ErrorAction SilentlyContinue -ErrorVariable +queryErrors)
    }
    foreach ($qe in $queryErrors) {
        $isMissing = ([string]$qe.CategoryInfo.Category -eq 'ObjectNotFound') -or
            ([string]$qe.FullyQualifiedErrorId -like '*NoMatching*') -or
            ([string]$qe.Exception.Message -like 'No MSFT_* objects found*')
        if (-not $isMissing) { throw $qe }
    }
    foreach ($item in $result) {
        if ($null -ne $item) { $item }
    }
}

function Test-WinMacOSOpenSshSshdProgram {
    param([string]$Program)
    if ([string]::IsNullOrWhiteSpace($Program)) { return $false }
    $candidate = $Program.Trim().Trim([char]34).Trim()
    $accepted = @('%SystemRoot%\System32\OpenSSH\sshd.exe', '%windir%\System32\OpenSSH\sshd.exe')
    if ($env:SystemRoot) {
        $accepted += ($env:SystemRoot.TrimEnd([char]92) + '\System32\OpenSSH\sshd.exe')
    }
    foreach ($a in $accepted) {
        if ([string]::Equals($candidate, $a, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Test-WinMacOSOpenSshPort22 {
    param($PortFilter)
    $protocol = [string](Get-WinMacOSOpenSshProperty -Object $PortFilter -Name 'Protocol')
    if ($protocol -notin @('TCP', '6', 'Any', '256', '')) { return $false }
    $ports = Get-WinMacOSOpenSshProperty -Object $PortFilter -Name 'LocalPort'
    foreach ($entry in @($ports)) {
        foreach ($part in ([string]$entry -split ',')) {
            $p = $part.Trim()
            if ($p -eq '22') { return $true }
            if ($p -match '^(\d{1,5})\s*-\s*(\d{1,5})$') {
                if ([int]$Matches[1] -le 22 -and [int]$Matches[2] -ge 22) { return $true }
            }
        }
    }
    return $false
}

function Get-WinMacOSOpenSshAdditionalFirewallRules {
    [CmdletBinding()]
    param()
    if (-not (Get-Command Get-NetFirewallRule -ErrorAction SilentlyContinue)) { return }
    $hasApp = [bool](Get-Command Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue)
    $hasPort = [bool](Get-Command Get-NetFirewallPortFilter -ErrorAction SilentlyContinue)
    if (-not $hasApp -or -not $hasPort) {
        if (Get-Command Test-WinMacOSIsWindows -ErrorAction SilentlyContinue) {
            if (-not (Test-WinMacOSIsWindows)) { return }
        } else {
            return
        }
        throw 'Windows Firewall application or port filters are unavailable.'
    }

    $matchesByName = @{}
    $ordered = New-Object System.Collections.Generic.List[object]
    $candidates = New-Object System.Collections.Generic.List[object]

    foreach ($filter in @(Invoke-WinMacOSOpenSshFirewallQuery -Command 'Get-NetFirewallApplicationFilter')) {
        $program = [string](Get-WinMacOSOpenSshProperty -Object $filter -Name 'Program')
        if (Test-WinMacOSOpenSshSshdProgram -Program $program) {
            foreach ($rule in @(Invoke-WinMacOSOpenSshFirewallQuery -Command 'Get-NetFirewallRule' -InputObject $filter)) {
                $candidates.Add($rule)
            }
        }
    }
    foreach ($filter in @(Invoke-WinMacOSOpenSshFirewallQuery -Command 'Get-NetFirewallPortFilter')) {
        if (Test-WinMacOSOpenSshPort22 -PortFilter $filter) {
            foreach ($rule in @(Invoke-WinMacOSOpenSshFirewallQuery -Command 'Get-NetFirewallRule' -InputObject $filter)) {
                $labels = @(
                    [string](Get-WinMacOSOpenSshProperty -Object $rule -Name 'DisplayName'),
                    [string](Get-WinMacOSOpenSshProperty -Object $rule -Name 'Group'),
                    [string](Get-WinMacOSOpenSshProperty -Object $rule -Name 'DisplayGroup')
                )
                foreach ($label in $labels) {
                    if ($label -match '(?i)OpenSSH') {
                        $candidates.Add($rule)
                        break
                    }
                }
            }
        }
    }

    foreach ($rule in $candidates) {
        $name = [string](Get-WinMacOSOpenSshProperty -Object $rule -Name 'Name')
        if (-not $name -or $name -ieq 'OpenSSH-Server-In-TCP') { continue }
        $direction = [string](Get-WinMacOSOpenSshProperty -Object $rule -Name 'Direction')
        $action = [string](Get-WinMacOSOpenSshProperty -Object $rule -Name 'Action')
        if ($direction -notin @('Inbound', '1')) { continue }
        if ($action -notin @('Allow', '2')) { continue }
        $key = $name.ToLowerInvariant()
        if (-not $matchesByName.ContainsKey($key)) {
            $matchesByName[$key] = $true
            $ordered.Add($rule)
        }
    }
    foreach ($rule in $ordered) { $rule }
}

function Save-WinMacOSOpenSshAdditionalRuleSnapshot {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)]$Rule)
    $state = Read-BackupState -ErrorAction Stop
    if (-not $state) {
        $state = [PSCustomObject]@{
            schemaVersion = 1
            timestamp     = (Get-Date).ToUniversalTime().ToString('o')
        }
    }
    $saved = @()
    $existing = $state.PSObject.Properties['openSshAdditionalFirewallRules']
    if ($existing -and $null -ne $existing.Value) { $saved = @($existing.Value) }
    $name = [string]$Rule.Name
    foreach ($item in $saved) {
        if ([string]$item.name -ieq $name) { return }
    }
    $saved += [PSCustomObject]@{
        name    = $name
        enabled = [string](Get-WinMacOSOpenSshProperty -Object $Rule -Name 'Enabled')
        profile = [string](Get-WinMacOSOpenSshProperty -Object $Rule -Name 'Profile')
    }
    $state | Add-Member -NotePropertyName 'openSshAdditionalFirewallRules' -NotePropertyValue @($saved) -Force
    Save-BackupState -State $state -ErrorAction Stop
}

function Get-WinMacOSOpenSshKeysAcl {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)
    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    $entries = New-Object System.Collections.Generic.List[object]
    foreach ($ace in @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))) {
        $entries.Add([PSCustomObject]@{
            Sid       = [string]$ace.IdentityReference.Value
            Type      = [string]$ace.AccessControlType
            Inherited = [bool]$ace.IsInherited
        })
    }
    return [PSCustomObject]@{
        Protected = [bool]$acl.AreAccessRulesProtected
        Entries   = $entries.ToArray()
    }
}

function Get-WinMacOSOpenSshSavedProfileMessage {
    [CmdletBinding()]
    param()
    $state = Read-BackupState -ErrorAction Stop
    if (-not $state) { return }
    $messages = New-Object System.Collections.Generic.List[string]
    $snap = Get-WinMacOSOpenSshProperty -Object $state -Name 'openSsh'
    if ($snap) {
        $profile = [string](Get-WinMacOSOpenSshProperty -Object $snap -Name 'firewallRuleProfile')
        $existed = Get-WinMacOSOpenSshProperty -Object $snap -Name 'firewallRuleExisted'
        if ($profile) {
            $messages.Add("Original saved firewallRuleProfile for OpenSSH-Server-In-TCP: $profile. The kit uses Private only and does not automatically restore the earlier profile; restore it by hand if you want it back.")
        } elseif ($existed -is [bool] -and -not $existed) {
            $messages.Add('Original saved firewallRuleProfile for OpenSSH-Server-In-TCP: none (the rule did not exist before the kit ran).')
        } else {
            $messages.Add('Original saved firewallRuleProfile for OpenSSH-Server-In-TCP: not recorded in this snapshot.')
        }
    }
    $additional = Get-WinMacOSOpenSshProperty -Object $state -Name 'openSshAdditionalFirewallRules'
    foreach ($item in @($additional)) {
        if ($null -ne $item) {
            $messages.Add("Additional OpenSSH firewall rule '$($item.name)' was disabled by containment. Original saved state: Enabled=$($item.enabled), Profile=$($item.profile). It remains disabled; re-enable it by hand if you want it back.")
        }
    }
    foreach ($m in $messages) { $m }
}

function Test-WinMacOSOpenSshExistingExposure {
    [CmdletBinding()]
    param()
    # Used when the reconcile task cannot be registered and Enable-OpenSSH is not started.
    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' -ErrorAction Stop
    if ($cap -and ([string]$cap.State -ne 'NotPresent')) { return $true }
    $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    if ($svc) { return $true }
    if (Get-Command Get-NetFirewallRule -ErrorAction SilentlyContinue) {
        $rule = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
        if ($rule) { return $true }
        if (@(Get-WinMacOSOpenSshAdditionalFirewallRules -ErrorAction Stop).Count -gt 0) { return $true }
    }
    return $false
}

function Test-WinMacOSOpenSshHardened {
    [CmdletBinding()]
    param(
        [string]$KitRoot = 'C:\Win11MacOS'
    )
    $markerPath = Join-Path (Join-Path $KitRoot 'state') 'openssh-hardened.marker'
    if (-not (Test-Path -LiteralPath $markerPath)) {
        return $false
    }
    try {
        Assert-WinMacOSNoReparsePoint -Path $markerPath -ErrorAction Stop
    } catch {
        return $false
    }
    $sshdConfig = Join-Path (Join-Path $env:ProgramData 'ssh') 'sshd_config'
    if (-not (Test-Path -LiteralPath $sshdConfig)) {
        return $false
    }
    try {
        $cfgText = [System.IO.File]::ReadAllText($sshdConfig)
        if (-not (($cfgText -match '(?m)^\s*PasswordAuthentication\s+no\s*$') -and ($cfgText -match '(?m)^\s*PubkeyAuthentication\s+yes\s*$'))) {
            return $false
        }

        $rule = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
        if (-not $rule) { return $false }
        if ([string]$rule.Enabled -notin @('True', '1')) { return $false }
        if ([string]$rule.Profile -ine 'Private') { return $false }

        $service = Get-Service -Name sshd -ErrorAction SilentlyContinue
        if (-not $service) { return $false }
        if ([string]$service.StartType -ine 'Automatic') { return $false }

        foreach ($extra in @(Get-WinMacOSOpenSshAdditionalFirewallRules -ErrorAction Stop)) {
            # Containment disables every additional OpenSSH rule; only the main rule is re-enabled.
            if ([string]$extra.Enabled -notin @('False', '0')) { return $false }
        }

        $adminKeys = Join-Path (Join-Path $env:ProgramData 'ssh') 'administrators_authorized_keys'
        if (-not (Test-Path -LiteralPath $adminKeys -PathType Leaf)) {
            return $false
        }
        Assert-WinMacOSNoReparsePoint -Path $adminKeys -ErrorAction Stop
        $keysAcl = Get-WinMacOSOpenSshKeysAcl -Path $adminKeys -ErrorAction Stop
        if (-not $keysAcl.Protected) { return $false }
        foreach ($entry in @($keysAcl.Entries)) {
            if ($entry.Inherited) { return $false }
            if ([string]$entry.Sid -notin @('S-1-5-32-544', 'S-1-5-18')) { return $false }
        }
        return $true
    } catch {
        return $false
    }
}

function Invoke-WinMacOSOpenSshContainment {
    [CmdletBinding()]
    param(
        [string]$KitRoot = 'C:\Win11MacOS',
        [string]$LogName = 'openssh.log'
    )
    $capName = 'OpenSSH.Server~~~~0.0.1.0'
    $fwRuleName = 'OpenSSH-Server-In-TCP'
    $errors = New-Object System.Collections.Generic.List[string]

    # Determine whether the firewall rule existed before the kit ran.
    $ruleWasPreExisting = $false
    try {
        $snap = Read-BackupState
        if ($snap -and $snap.PSObject.Properties['openSsh'] -and $snap.openSsh -and
            $snap.openSsh.PSObject.Properties['firewallRuleExisted'] -and
            $snap.openSsh.firewallRuleExisted -is [bool] -and $snap.openSsh.firewallRuleExisted) {
            $ruleWasPreExisting = $true
        }
    } catch {}

    # 1. Disable OpenSSH-Server-In-TCP (and restrict kit-added rule to Private).
    try {
        if (Get-Command Get-NetFirewallRule -ErrorAction SilentlyContinue) {
            $fwRule = Get-NetFirewallRule -Name $fwRuleName -ErrorAction SilentlyContinue
            if ($fwRule) {
                if ($ruleWasPreExisting) {
                    Disable-NetFirewallRule -Name $fwRuleName -ErrorAction Stop
                } else {
                    Set-NetFirewallRule -Name $fwRuleName -Profile Private -Enabled False -ErrorAction Stop
                }
                Write-WinMacOSLog -Message "Contained firewall rule $fwRuleName (disabled)." -LogName $LogName
            }
        }
    } catch {
        $errors.Add("firewall containment failed: $($_.Exception.Message)")
    }

    # 1b. Disable other inbound allow rules tied to sshd.exe or to OpenSSH on TCP 22.
    #     Save each rule's prior state first so it can be reported on revert.
    try {
        foreach ($extraRule in @(Get-WinMacOSOpenSshAdditionalFirewallRules -ErrorAction Stop)) {
            try {
                if ([string]$extraRule.Enabled -notin @('False', '0')) {
                    try {
                        Save-WinMacOSOpenSshAdditionalRuleSnapshot -Rule $extraRule -ErrorAction Stop
                    } catch {
                        $errors.Add("could not save prior state of additional OpenSSH firewall rule $($extraRule.Name): $($_.Exception.Message)")
                    }
                    Disable-NetFirewallRule -InputObject $extraRule -ErrorAction Stop
                    Write-WinMacOSLog -Message "Contained additional OpenSSH firewall rule $($extraRule.Name) (disabled)." -LogName $LogName
                }
            } catch {
                $errors.Add("additional OpenSSH firewall rule $($extraRule.Name) containment failed: $($_.Exception.Message)")
            }
        }
    } catch {
        $errors.Add("additional OpenSSH firewall discovery failed: $($_.Exception.Message)")
    }

    # 2. Set sshd service to Disabled and stop it if present.
    try {
        $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
        if ($svc) {
            Set-Service -Name sshd -StartupType Disabled -ErrorAction Stop
            if ($svc.Status -ne 'Stopped') {
                Stop-Service -Name sshd -Force -ErrorAction Stop
            }
            Write-WinMacOSLog -Message 'Contained sshd service (Disabled and Stopped).' -LogName $LogName
        }
    } catch {
        $errors.Add("sshd containment failed: $($_.Exception.Message)")
    }

    # 3. Remove any hardening-confirmed marker so reconcile knows hardening is pending.
    $markerPath = Join-Path (Join-Path $KitRoot 'state') 'openssh-hardened.marker'
    if (Test-Path -LiteralPath $markerPath) {
        try {
            [void](Remove-WinMacOSSafeItem -Path $markerPath -Root $KitRoot -FileOnly -LogName $LogName -ErrorAction Stop)
        } catch {
            $errors.Add("marker cleanup failed: $($_.Exception.Message)")
        }
    }

    # Verify containment actually took effect.
    try {
        if (Get-Command Get-NetFirewallRule -ErrorAction SilentlyContinue) {
            $fwAfter = Get-NetFirewallRule -Name $fwRuleName -ErrorAction SilentlyContinue
            if ($fwAfter -and ([string]$fwAfter.Enabled -ne 'False')) {
                $errors.Add("firewall rule $fwRuleName is still enabled after containment")
            }
        }
    } catch {
        $errors.Add("firewall containment verification failed: $($_.Exception.Message)")
    }
    try {
        foreach ($extraAfter in @(Get-WinMacOSOpenSshAdditionalFirewallRules -ErrorAction Stop)) {
            if ([string]$extraAfter.Enabled -notin @('False', '0')) {
                $errors.Add("additional OpenSSH firewall rule $($extraAfter.Name) is still enabled after containment")
            }
        }
    } catch {
        $errors.Add("additional OpenSSH firewall verification failed: $($_.Exception.Message)")
    }
    try {
        $svcAfter = Get-Service -Name sshd -ErrorAction SilentlyContinue
        if ($svcAfter) {
            if (([string]$svcAfter.StartType -ne 'Disabled') -or ([string]$svcAfter.Status -ne 'Stopped')) {
                $errors.Add("sshd is $($svcAfter.StartType)/$($svcAfter.Status) after containment")
            }
        }
    } catch {
        $errors.Add("sshd containment verification failed: $($_.Exception.Message)")
    }

    if ($errors.Count -gt 0) {
        $msg = 'OpenSSH containment failed: ' + ($errors -join '; ')
        Write-WinMacOSLog -Message $msg -Level 'ERROR' -LogName $LogName
        throw $msg
    }
}

function Register-WinMacOSOpenSshReconcileTask {
    [CmdletBinding()]
    param(
        [string]$KitRoot = 'C:\Win11MacOS',
        [string]$TargetUser = '',
        [string]$LogName = 'openssh.log'
    )
    $taskName = 'Win11MacOS OpenSSH Reconcile'
    $scriptPath = Join-Path (Join-Path $KitRoot 'scripts') 'Enable-OpenSSH.ps1'
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$scriptPath`" -Reconcile"
    if ($TargetUser -and ($TargetUser -match '^[A-Za-z0-9._\-\\]+$')) {
        $argList = "$argList -TargetUser `"$TargetUser`""
    }
    $action = New-ScheduledTaskAction -Execute $psExe -Argument $argList
    $delayedRetry = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(5)) -RepetitionInterval (New-TimeSpan -Minutes 15) -RepetitionDuration (New-TimeSpan -Hours 2)
    $triggers = @(
        (New-ScheduledTaskTrigger -AtStartup),
        (New-ScheduledTaskTrigger -AtLogOn),
        $delayedRetry
    )
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
    Write-WinMacOSLog -Message "Registered elevated reconcile scheduled task '$taskName'." -LogName $LogName
}

function Unregister-WinMacOSOpenSshReconcileTask {
    [CmdletBinding()]
    param(
        [string]$LogName = 'openssh.log'
    )
    $taskName = 'Win11MacOS OpenSSH Reconcile'
    try {
        $existing = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        if ($existing) {
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop
            Write-WinMacOSLog -Message "Removed reconcile scheduled task '$taskName'." -LogName $LogName
        }
    } catch {
        Write-WinMacOSLog -Message "Could not remove reconcile scheduled task '$taskName': $($_.Exception.Message)" -Level 'WARN' -LogName $LogName
    }
}


function Register-WinMacOSFirstLogonResumeTask {
    [CmdletBinding()]
    param(
        [string]$KitRoot = 'C:\Win11MacOS',
        [string]$TargetUser = '',
        [string]$LogName = 'first-logon.log'
    )
    $taskName = 'Win11MacOS FirstLogon Resume'
    $scriptPath = Join-Path (Join-Path $KitRoot 'scripts') 'FirstLogon-Setup.ps1'
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$scriptPath`""
    $user = $TargetUser
    if (-not $user -and $env:USERNAME) { $user = [string]$env:USERNAME }
    if (-not $user -or ($user -ieq 'SYSTEM') -or ($user -like '*$') -or ($user -notmatch '^[A-Za-z0-9._\-\\]+$')) {
        throw "Invalid target user for FirstLogon resume task: '$user'"
    }
    $action = New-ScheduledTaskAction -Execute $psExe -Argument $argList
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 2)
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
    Write-WinMacOSLog -Message "Registered elevated FirstLogon resume task '$taskName' for '$user'." -LogName $LogName
}

function Unregister-WinMacOSFirstLogonResumeTask {
    [CmdletBinding()]
    param(
        [string]$LogName = 'first-logon.log',
        [switch]$Stop,
        [switch]$ConsoleOnly
    )
    # Only uninstall passes -Stop; FirstLogon-Setup removes its own task when it finishes.
    $taskName = 'Win11MacOS FirstLogon Resume'
    $stopError = $null
    try {
        $existing = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        if ($existing) {
            if ($Stop) {
                try {
                    Stop-ScheduledTask -TaskName $taskName -ErrorAction Stop
                } catch {
                    $stopError = $_.Exception.Message
                }
            }
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop
            if ($ConsoleOnly) {
                Write-Host "Removed FirstLogon resume task '$taskName'."
            } else {
                Write-WinMacOSLog -Message "Removed FirstLogon resume task '$taskName'." -LogName $LogName
            }
        }
        if ($Stop) {
            if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
                throw "Task '$taskName' is still registered."
            }
            if ($stopError) { throw "Could not stop task '$taskName': $stopError" }
        }
    } catch {
        if ($ConsoleOnly) {
            Write-Host "Could not remove FirstLogon resume task '$taskName': $($_.Exception.Message)"
        } else {
            Write-WinMacOSLog -Message "Could not remove FirstLogon resume task '$taskName': $($_.Exception.Message)" -Level 'WARN' -LogName $LogName
        }
        if ($Stop) { throw }
    }
}

function New-WinMacOSSecureMutex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('Global\Win11MacOS-OpenSSH', 'Global\Win11MacOS-FirstLogon-Uninstall')]
        [string]$Name
    )
    $mutex = $null
    try {
        # Windows ACLs do not exist on the non-Windows hosts used by local tests.
        if ([System.Environment]::OSVersion.Platform -ne [System.PlatformID]::Win32NT) {
            return (New-Object System.Threading.Mutex($false, $Name))
        }
        $desktop = $PSVersionTable.PSEdition -eq 'Desktop'
        if (-not $desktop) {
            Add-Type -AssemblyName System.Security.AccessControl -ErrorAction Stop
            Add-Type -AssemblyName System.Threading.AccessControl -ErrorAction Stop
        }
        $allowed = @('S-1-5-18', 'S-1-5-32-544')
        $security = New-Object System.Security.AccessControl.MutexSecurity
        foreach ($sid in $allowed) {
            $identity = New-Object System.Security.Principal.SecurityIdentifier($sid)
            $rule = New-Object System.Security.AccessControl.MutexAccessRule(
                $identity,
                [System.Security.AccessControl.MutexRights]::FullControl,
                [System.Security.AccessControl.AccessControlType]::Allow
            )
            $security.AddAccessRule($rule)
        }
        # Set an administrator-owned descriptor even when Windows defaults the owner to the creating user.
        $currentIdentity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        try {
            $ownerSid = 'S-1-5-32-544'
            if ([string]$currentIdentity.User.Value -eq 'S-1-5-18') {
                $ownerSid = 'S-1-5-18'
            }
        } finally {
            $currentIdentity.Dispose()
        }
        $security.SetOwner((New-Object System.Security.Principal.SecurityIdentifier($ownerSid)))
        $securityType = [System.Security.AccessControl.MutexSecurity]
        [bool]$createdNew = $false
        if ($desktop) {
            $types = [type[]]@([bool], [string], [bool].MakeByRefType(), $securityType)
            $constructor = [System.Threading.Mutex].GetConstructor($types)
            if ($null -eq $constructor) { throw 'The secured Mutex constructor is unavailable.' }
            $arguments = New-Object object[] 4
            $arguments[0] = $false
            $arguments[1] = $Name
            $arguments[2] = $false
            $arguments[3] = $security.psobject.BaseObject
            $mutex = $constructor.Invoke($arguments)
        } else {
            $mutex = [System.Threading.MutexAcl]::Create($false, $Name, [ref]$createdNew, $security)
        }
        if ($null -eq $mutex) { throw 'The secured mutex could not be created.' }

        # Opening an existing named mutex keeps its existing ACL; reject any broader ACL.
        if ($desktop) {
            $actual = $mutex.GetAccessControl()
        } else {
            $actual = [System.Threading.ThreadingAclExtensions]::GetAccessControl($mutex)
        }
        $owner = $actual.GetOwner([System.Security.Principal.SecurityIdentifier])
        if ($null -eq $owner -or $allowed -notcontains [string]$owner.Value) {
            throw "The mutex $Name is not owned by SYSTEM or Administrators."
        }
        $rules = @($actual.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
        if ($rules.Count -ne 2) { throw "The mutex $Name does not have the required access rules." }
        foreach ($entry in $rules) {
            if ([string]$entry.AccessControlType -ne 'Allow' -or
                $allowed -notcontains $entry.IdentityReference.Value) {
                throw "The mutex $Name grants access outside SYSTEM and Administrators."
            }
        }
        $seen = @($rules | ForEach-Object { $_.IdentityReference.Value } | Select-Object -Unique)
        if ($seen.Count -ne 2) { throw "The mutex $Name does not have the required access rules." }
        return $mutex
    } catch {
        if ($null -ne $mutex) {
            try { $mutex.Dispose() } catch {}
        }
        throw "Could not create the secured mutex $Name; stopping. $($_.Exception.Message)"
    }
}

function Get-WinMacOSOpenSshObservedState {
    [CmdletBinding()]
    param([string]$KitRoot = 'C:\Win11MacOS')
    try {
        if ([bool](Test-WinMacOSOpenSshHardened -KitRoot $KitRoot -ErrorAction Stop)) {
            return 'hardened'
        }
        if (-not [bool](Test-WinMacOSOpenSshExistingExposure -ErrorAction Stop)) {
            return 'absent'
        }
        $services = @(Get-Service -ErrorAction Stop | Where-Object { $_.Name -eq 'sshd' })
        foreach ($service in $services) {
            if ([string]$service.Status -ne 'Stopped' -or [string]$service.StartType -ne 'Disabled') {
                return 'exposed'
            }
        }
        if (Get-Command Get-NetFirewallRule -ErrorAction SilentlyContinue) {
            $rules = @(Invoke-WinMacOSOpenSshFirewallQuery -Command 'Get-NetFirewallRule' -ErrorAction Stop |
                Where-Object { $_.Name -eq 'OpenSSH-Server-In-TCP' })
            $rules += @(Get-WinMacOSOpenSshAdditionalFirewallRules -ErrorAction Stop)
            foreach ($rule in $rules) {
                if ($null -ne $rule -and [string]$rule.Enabled -ne 'False') {
                    return 'exposed'
                }
            }
        }
        return 'disabled'
    } catch {
        return 'unknown'
    }
}

function Remove-WinMacOSLeftoverWingetTasks {
    [CmdletBinding()]
    param()
    $failures = New-Object System.Collections.Generic.List[string]
    $removed = 0
    $tasks = @(Get-ScheduledTask -TaskPath '\' -ErrorAction Stop)
    foreach ($task in $tasks) {
        if ($null -eq $task) { continue }
        $name = [string]$task.TaskName
        if ([string]$task.TaskPath -cne '\' -or
            $name -cnotmatch '\AWin11MacOS Limited Winget Install [a-f0-9]{32}\z') {
            continue
        }
        try {
            if ([string]$task.State -in @('Running', 'Queued')) {
                Stop-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction Stop
            }
            Unregister-ScheduledTask -TaskName $name -TaskPath '\' -Confirm:$false -ErrorAction Stop
            $removed++
        } catch {
            $failures.Add("Could not remove leftover task '$name': $($_.Exception.Message)")
        }
    }
    if ($failures.Count -gt 0) { throw ($failures -join '; ') }
    return $removed
}

function Get-WinMacOSFirstLogonMutexState {
    [CmdletBinding()]
    param()
    $domain = [AppDomain]::CurrentDomain
    $lockState = $domain.GetData('Win11MacOS.FirstLogonMutex')
    if ($null -eq $lockState) {
        $lockState = New-Object PSObject -Property @{ Mutex = $null; Depth = 0 }
        $domain.SetData('Win11MacOS.FirstLogonMutex', $lockState)
    }
    return $lockState
}

function Enter-WinMacOSFirstLogonMutex {
    [CmdletBinding()]
    param([ValidateRange(1, 300)][int]$TimeoutSeconds = 30)
    $lockState = Get-WinMacOSFirstLogonMutexState
    $mutex = $lockState.Mutex
    try {
        if ($null -eq $mutex) {
            $mutex = New-WinMacOSSecureMutex -Name 'Global\Win11MacOS-FirstLogon-Uninstall' -ErrorAction Stop
        }
        if (-not $mutex.WaitOne([TimeSpan]::FromSeconds($TimeoutSeconds))) {
            throw "Timed out after $TimeoutSeconds seconds waiting for the FirstLogon/uninstall mutex."
        }
        $lockState.Mutex = $mutex
        $lockState.Depth = [int]$lockState.Depth + 1
    } catch {
        $message = $_.Exception.Message
        $cause = $_.Exception
        while ($null -ne $cause) {
            if ($cause -is [System.Threading.AbandonedMutexException]) {
                try { $mutex.ReleaseMutex() } catch {}
                $message = 'The previous FirstLogon/uninstall process ended while holding the mutex.'
                break
            }
            $cause = $cause.InnerException
        }
        if (($null -ne $mutex) -and ([int]$lockState.Depth -eq 0)) {
            try { $mutex.Dispose() } catch {}
            $lockState.Mutex = $null
        }
        throw "Could not acquire the FirstLogon/uninstall mutex; stopping. $message"
    }
}

function Exit-WinMacOSFirstLogonMutex {
    [CmdletBinding()]
    param([switch]$All)
    $lockState = [AppDomain]::CurrentDomain.GetData('Win11MacOS.FirstLogonMutex')
    if ($null -eq $lockState) { return }
    while ([int]$lockState.Depth -gt 0) {
        try {
            $lockState.Mutex.ReleaseMutex()
        } finally {
            $lockState.Depth = [int]$lockState.Depth - 1
            if ([int]$lockState.Depth -eq 0) {
                $lockState.Mutex.Dispose()
                $lockState.Mutex = $null
            }
        }
        if (-not $All) { break }
    }
}

function Write-WinMacOSUninstalledMarker {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$KitRoot)
    $state = Join-Path $KitRoot 'state'
    $marker = Join-Path $state 'first-logon.uninstalled'
    Assert-WinMacOSNoReparsePoint -Path $marker -ErrorAction Stop
    $content = "status=uninstalled`nat=$((Get-Date).ToUniversalTime().ToString('o'))`n"
    Write-WinMacOSHandleRelativeText -Directory $KitRoot -CreateChildDirectory 'state' -FileName 'first-logon.uninstalled' -Content $content -ErrorAction Stop
}

function Stop-WinMacOSFirstLogonResumeForUninstall {
    # Returns the number of cleanup failures. Each step runs even if an earlier one fails.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$KitRoot,
        [string]$LogName = 'uninstall.log'
    )
    $failures = 0
    Enter-WinMacOSFirstLogonMutex -ErrorAction Stop
    try {
        try {
            Write-WinMacOSUninstalledMarker -KitRoot $KitRoot -ErrorAction Stop
        } catch {
            $failures++
            Write-WinMacOSLog -Message "Could not record the uninstall marker: $($_.Exception.Message)" -Level 'ERROR' -LogName $LogName
        }
        try {
            Unregister-WinMacOSFirstLogonResumeTask -Stop -LogName $LogName -ErrorAction Stop
        } catch {
            $failures++
            Write-WinMacOSLog -Message "Could not stop and remove the FirstLogon resume task: $($_.Exception.Message)" -Level 'ERROR' -LogName $LogName
        }
        try {
            $pending = Join-Path (Join-Path $KitRoot 'state') 'first-logon.in-progress'
            if (-not (Remove-WinMacOSSafeItem -Path $pending -Root @($KitRoot) -FileOnly -LogName $LogName -ErrorAction Stop)) {
                throw "Path still exists after deletion: $pending"
            }
        } catch {
            $failures++
            Write-WinMacOSLog -Message "Could not safely remove first-logon.in-progress: $($_.Exception.Message)" -Level 'ERROR' -LogName $LogName
        }
    } finally {
        Exit-WinMacOSFirstLogonMutex
    }
    return $failures
}

function Test-WinMacOSFirstLogonUninstalled {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$KitRoot)
    $uninstalledMarker = Join-Path (Join-Path $KitRoot 'state') 'first-logon.uninstalled'
    $kitUninstalled = $false
    try {
        [void][System.IO.File]::GetAttributes($uninstalledMarker)
        $kitUninstalled = $true
    } catch {
        $markerError = $_.Exception
        while ($null -ne $markerError.InnerException) { $markerError = $markerError.InnerException }
        if (-not ($markerError -is [System.IO.FileNotFoundException] -or $markerError -is [System.IO.DirectoryNotFoundException])) {
            $kitUninstalled = $true
        }
    }
    return $kitUninstalled
}

function Write-WinMacOSUninstalledNotice {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$KitRoot)
    Write-Host 'The kit was uninstalled; FirstLogon-Setup will not reapply it (use -Force to reapply).'
    Unregister-WinMacOSFirstLogonResumeTask -ConsoleOnly
}

function Test-WinMacOSFirstLogonContinue {
    # Returns true when setup may continue. With -KeepLock the caller releases the mutex.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$KitRoot,
        [switch]$KeepLock,
        [switch]$ClearForForce
    )
    Enter-WinMacOSFirstLogonMutex -ErrorAction Stop
    $retained = $false
    try {
        if (Test-WinMacOSFirstLogonUninstalled -KitRoot $KitRoot) {
            if ($ClearForForce) {
                $marker = Join-Path (Join-Path $KitRoot 'state') 'first-logon.uninstalled'
                if (-not (Remove-WinMacOSSafeItem -Path $marker -Root @($KitRoot) -FileOnly -LogName 'first-logon.log' -ErrorAction Stop)) {
                    throw "Could not remove the uninstall marker: $marker"
                }
            } else {
                Write-WinMacOSUninstalledNotice -KitRoot $KitRoot
                return $false
            }
        }
        if ($KeepLock) { $retained = $true }
        return $true
    } finally {
        if (-not $retained) { Exit-WinMacOSFirstLogonMutex }
    }
}

function Initialize-WinMacOSFirstLogonDirectories {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$KitRoot)
    if (Test-WinMacOSFirstLogonContinue -KitRoot $KitRoot -KeepLock -ErrorAction Stop) {
        try {
            Initialize-WinMacOSDirectories
        } finally {
            Exit-WinMacOSFirstLogonMutex
        }
        return $true
    }
    return $false
}


function Stop-WinMacOSVerifiedProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][int]$ProcessId,
        [string]$ExpectedPath = '',
        [object]$ExpectedStartTime = $null,
        [object]$Process = $null
    )
    if ($ProcessId -le 0 -or $ProcessId -eq $PID) { return $false }
    if (-not $ExpectedPath -or $null -eq $ExpectedStartTime) { return $false }
    $proc = $Process
    try {
        if ($null -eq $proc) { $proc = Get-Process -Id $ProcessId -ErrorAction Stop }
        if ([int]$proc.Id -ne $ProcessId) { return $false }
        # Accessing Handle caches the OS handle on the Process object.
        $held = $proc.Handle
        if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and $null -eq $held) { return $false }
        if ($proc.HasExited) { return $false }
        $path = [string]$proc.Path
        if (-not $path) { return $false }
        if (-not [string]::Equals([IO.Path]::GetFullPath($path), [IO.Path]::GetFullPath($ExpectedPath), [StringComparison]::OrdinalIgnoreCase)) {
            return $false
        }
        $started = ([datetime]$proc.StartTime).ToUniversalTime()
        $expected = ([datetime]$ExpectedStartTime).ToUniversalTime()
        if ([math]::Abs(($started - $expected).TotalSeconds) -gt 2) { return $false }
        $proc.Kill()
        [void]$proc.WaitForExit(5000)
        return $true
    } catch {
        return $false
    }
}

function Stop-WinMacOSProcessesByName {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string[]]$Names)
    foreach ($name in $Names) {
        foreach ($proc in @(Get-Process -Name $name -ErrorAction SilentlyContinue)) {
            $path = ''
            $started = $null
            try { $null = $proc.Handle } catch {}
            try { $path = [string]$proc.Path } catch {}
            try { $started = $proc.StartTime } catch {}
            if (-not $path -or $null -eq $started) { continue }
            if ($name -eq 'explorer') {
                $windowsExplorer = [IO.Path]::Combine([string]$env:SystemRoot, 'explorer.exe')
                if (-not [string]::Equals([IO.Path]::GetFullPath($path), [IO.Path]::GetFullPath($windowsExplorer), [StringComparison]::OrdinalIgnoreCase)) { continue }
            }
            [void](Stop-WinMacOSVerifiedProcess -ProcessId $proc.Id -ExpectedPath $path -ExpectedStartTime $started -Process $proc)
        }
    }
}


$script:OpenSshPrefetchMarkerName = 'openssh-prefetch-started-not-contained'

function Get-WinMacOSOpenSshPrefetchMarkerPath {
    return (Join-Path $script:BackupDir $script:OpenSshPrefetchMarkerName)
}

function Set-WinMacOSOpenSshPrefetchMarker {
    [CmdletBinding()]
    param()
    Initialize-WinMacOSDirectories
    Protect-WinMacOSBackupDirectory
    $content = "prefetch-started-not-contained" + [Environment]::NewLine + "written=" + (Get-Date).ToUniversalTime().ToString('o') + [Environment]::NewLine
    Write-WinMacOSHandleRelativeText -Directory $script:BackupDir -FileName $script:OpenSshPrefetchMarkerName -Content $content -Flush
    $path = Get-WinMacOSOpenSshPrefetchMarkerPath
    $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
    if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing OpenSSH prefetch state that is a reparse point: $path"
    }
}

function Test-WinMacOSOpenSshPrefetchMarker {
    [CmdletBinding()]
    param()
    $path = Get-WinMacOSOpenSshPrefetchMarkerPath
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
    if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing OpenSSH prefetch state that is a reparse point: $path"
    }
    return $true
}

function Clear-WinMacOSOpenSshPrefetchMarker {
    [CmdletBinding()]
    param()
    $path = Get-WinMacOSOpenSshPrefetchMarkerPath
    if (Test-Path -LiteralPath $path) {
        Assert-WinMacOSNoReparsePoint -Path $path -ErrorAction Stop
        Remove-Item -LiteralPath $path -Force -ErrorAction Stop
    }
}

# Marker lifetime.
# The marker backup\openssh-prefetch-started-not-contained means a capability install may still
# start or finish and Windows may still enable sshd. It is written by the prefetch parent before
# the worker starts. It is cleared only when servicing is idle and OpenSSH is hardened or contained,
# and no prefetch parent or worker process is still running, so the worker cannot start servicing
# afterwards. Servicing that has not started yet reads idle with the capability
# NotPresent, so the marker is also kept until the capability is Installed, unless it is older
# than 24 hours. Callers: the prefetch parent in its finally block (after it stopped its worker),
# prefetch recovery in reconcile, Enable-OpenSSH after hardening is confirmed, uninstall at its end
# after servicing finished, and the containment guard. A marker older than 24 hours is treated as
# abandoned: the worker is bounded to 1200s and servicing is checked separately, so the guard can
# clear it once servicing is idle and OpenSSH is contained. The marker therefore cannot keep the
# guard polling forever.
$script:OpenSshPrefetchMarkerMaxAgeHours = 24

function Test-WinMacOSOpenSshPrefetchProcessRunning {
    [CmdletBinding()]
    param()
    # Used only to delay clearing the marker, never to skip containment.
    try {
        $found = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
            $_.Name -in @('powershell.exe', 'pwsh.exe') -and $_.CommandLine -and
            $_.CommandLine.IndexOf('Start-OpenSSHCapabilityPrefetch.ps1', [StringComparison]::OrdinalIgnoreCase) -ge 0 -and
            $_.CommandLine.IndexOf('-ContainmentGuard', [StringComparison]::OrdinalIgnoreCase) -lt 0
        })
        return ($found.Count -gt 0)
    } catch {
        return $true
    }
}

function Test-WinMacOSOpenSshPrefetchMarkerExpired {
    [CmdletBinding()]
    param()
    try {
        $path = Get-WinMacOSOpenSshPrefetchMarkerPath
        if (-not (Test-Path -LiteralPath $path)) { return $false }
        $written = (Get-Item -LiteralPath $path -Force -ErrorAction Stop).LastWriteTimeUtc
        return ((Get-Date).ToUniversalTime() - $written).TotalHours -ge $script:OpenSshPrefetchMarkerMaxAgeHours
    } catch {
        return $false
    }
}

function Clear-WinMacOSOpenSshPrefetchMarkerIfSafe {
    [CmdletBinding()]
    param(
        [string]$KitRoot = 'C:\Win11MacOS',
        [switch]$PrefetchProcessesStopped
    )
    if (-not (Test-WinMacOSOpenSshPrefetchMarker)) { return $true }
    if (Test-WinMacOSOpenSshServicingActive) { return $false }
    # NotPresent while idle can mean servicing has not started yet. Only an installed
    # capability, or an abandoned marker older than 24 hours, counts as finished.
    $capState = Get-WinMacOSOpenSshCapabilityState
    if ($capState -ne 'Installed' -and -not (Test-WinMacOSOpenSshPrefetchMarkerExpired)) { return $false }
    $hardened = $false
    try { $hardened = [bool](Test-WinMacOSOpenSshHardened -KitRoot $KitRoot) } catch { $hardened = $false }
    if (-not $hardened -and -not (Test-WinMacOSOpenSshContained)) { return $false }
    if (-not $PrefetchProcessesStopped -and -not (Test-WinMacOSOpenSshPrefetchMarkerExpired) -and (Test-WinMacOSOpenSshPrefetchProcessRunning)) { return $false }
    Clear-WinMacOSOpenSshPrefetchMarker
    return $true
}

function Get-WinMacOSOpenSshCapabilityState {
    [CmdletBinding()]
    param()
    try {
        $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' -ErrorAction Stop
        if ($cap) { return [string]$cap.State }
        return 'NotPresent'
    } catch {
        return 'Unknown'
    }
}

function Test-WinMacOSOpenSshServicingActive {
    [CmdletBinding()]
    param()
    $state = Get-WinMacOSOpenSshCapabilityState
    if ($state -eq 'InstallPending' -or $state -eq 'UninstallPending' -or $state -eq 'Unknown') { return $true }
    if ($state -eq 'Installed') { return $false }
    # TiWorker performs servicing. TrustedInstaller can remain running while idle.
    if (Get-Process -Name 'TiWorker' -ErrorAction SilentlyContinue) { return $true }
    if (Get-Process -Name 'Dism' -ErrorAction SilentlyContinue) { return $true }
    return $false
}

function Wait-WinMacOSOpenSshServicing {
    [CmdletBinding()]
    param([int]$TimeoutSec = 1200)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-WinMacOSOpenSshServicingActive)) { return $true }
        Start-Sleep -Seconds 10
    }
    return (-not (Test-WinMacOSOpenSshServicingActive))
}

function Invoke-WinMacOSOpenSshPrefetchRecovery {
    [CmdletBinding()]
    param(
        [string]$KitRoot = 'C:\Win11MacOS',
        [string]$LogName = 'openssh.log',
        [int]$WaitSec = 180,
        [switch]$ForceContain
    )
    if (-not $ForceContain -and -not (Test-WinMacOSOpenSshPrefetchMarker)) { return $false }
    if (Test-WinMacOSOpenSshHardened -KitRoot $KitRoot) {
        Clear-WinMacOSOpenSshPrefetchMarker
        return $false
    }
    # Contain before waiting: servicing may finish at any moment and enable sshd.
    Invoke-WinMacOSOpenSshContainment -KitRoot $KitRoot -LogName $LogName -ErrorAction Stop
    $settled = $true
    if ($WaitSec -gt 0) {
        $settled = Wait-WinMacOSOpenSshServicing -TimeoutSec $WaitSec
    } else {
        $settled = -not (Test-WinMacOSOpenSshServicingActive)
    }
    Invoke-WinMacOSOpenSshContainment -KitRoot $KitRoot -LogName $LogName -ErrorAction Stop
    if ($settled -and (Clear-WinMacOSOpenSshPrefetchMarkerIfSafe -KitRoot $KitRoot)) {
        Write-WinMacOSLog -Message 'Contained OpenSSH after an unfinished capability prefetch; prefetch state cleared if servicing is idle and no prefetch process remains.' -LogName $LogName
    } else {
        Write-WinMacOSLog -Message 'Contained OpenSSH, but capability servicing is still active; prefetch state kept so the next boot or reconcile contains it again.' -Level 'WARN' -LogName $LogName
    }
    return $true
}


$script:OpenSshGuardTaskName = 'Win11MacOS OpenSSH Containment Guard'
$script:OpenSshGuardStopName = 'openssh-containment-guard-stop'
$script:OpenSshUninstallingName = 'openssh-uninstall-in-progress'

function Get-WinMacOSOpenSshGuardStatePath {
    param([Parameter(Mandatory = $true)][string]$Name)
    return (Join-Path $script:BackupDir $Name)
}

function Set-WinMacOSOpenSshGuardState {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][ValidateSet('openssh-containment-guard-stop', 'openssh-uninstall-in-progress')][string]$Name)
    Initialize-WinMacOSDirectories
    Protect-WinMacOSBackupDirectory
    $content = $Name + [Environment]::NewLine + 'written=' + (Get-Date).ToUniversalTime().ToString('o') + [Environment]::NewLine
    if ($Name -eq 'openssh-uninstall-in-progress') {
        $self = Get-Process -Id $PID -ErrorAction Stop
        $content += 'pid=' + [string]$PID + [Environment]::NewLine
        $content += 'start=' + $self.StartTime.ToUniversalTime().Ticks.ToString([Globalization.CultureInfo]::InvariantCulture) + [Environment]::NewLine
    }
    Write-WinMacOSHandleRelativeText -Directory $script:BackupDir -FileName $Name -Content $content -Flush
    $path = Get-WinMacOSOpenSshGuardStatePath -Name $Name
    $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
    if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing OpenSSH guard state that is a reparse point: $path"
    }
}

function Test-WinMacOSOpenSshGuardState {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][ValidateSet('openssh-containment-guard-stop', 'openssh-uninstall-in-progress')][string]$Name)
    $path = Get-WinMacOSOpenSshGuardStatePath -Name $Name
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
    if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing OpenSSH guard state that is a reparse point: $path"
    }
    return $true
}

function Clear-WinMacOSOpenSshGuardState {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][ValidateSet('openssh-containment-guard-stop', 'openssh-uninstall-in-progress')][string]$Name)
    $path = Get-WinMacOSOpenSshGuardStatePath -Name $Name
    if (Test-Path -LiteralPath $path) {
        Assert-WinMacOSNoReparsePoint -Path $path -ErrorAction Stop
        Remove-Item -LiteralPath $path -Force -ErrorAction Stop
    }
}

function Register-WinMacOSOpenSshContainmentGuardTask {
    [CmdletBinding()]
    param(
        [string]$KitRoot = 'C:\Win11MacOS',
        [string]$LogName = 'openssh.log'
    )
    $scriptPath = Join-Path (Join-Path $KitRoot 'scripts') 'Start-OpenSSHCapabilityPrefetch.ps1'
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $q = [string][char]34
    $argList = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File $q$scriptPath$q -ContainmentGuard"
    $action = New-ScheduledTaskAction -Execute $psExe -Argument $argList
    # Defense in depth: repeat every minute for 7 days so the guard restarts if its process dies
    # or reaches its runtime limit while containment is still needed. The guard unregisters the
    # task only when it is finished. MultipleInstances IgnoreNew prevents overlapping guards.
    $repeat = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddSeconds(5)) -RepetitionInterval (New-TimeSpan -Minutes 1) -RepetitionDuration (New-TimeSpan -Days 7)
    $triggers = @(
        (New-ScheduledTaskTrigger -AtStartup),
        $repeat
    )
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)
    Register-ScheduledTask -TaskName $script:OpenSshGuardTaskName -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
    Start-ScheduledTask -TaskName $script:OpenSshGuardTaskName -ErrorAction Stop
    Write-WinMacOSLog -Message "Registered and started SYSTEM containment guard task '$($script:OpenSshGuardTaskName)'." -LogName $LogName
}

function Unregister-WinMacOSOpenSshContainmentGuardTask {
    [CmdletBinding()]
    param([string]$LogName = 'openssh.log')
    try {
        $existing = Get-ScheduledTask -TaskName $script:OpenSshGuardTaskName -ErrorAction SilentlyContinue
        if ($existing) {
            Unregister-ScheduledTask -TaskName $script:OpenSshGuardTaskName -Confirm:$false -ErrorAction Stop
            Write-WinMacOSLog -Message "Removed containment guard task '$($script:OpenSshGuardTaskName)'." -LogName $LogName
        }
    } catch {
        Write-WinMacOSLog -Message "Could not remove containment guard task '$($script:OpenSshGuardTaskName)': $($_.Exception.Message)" -Level 'WARN' -LogName $LogName
    }
}

function Test-WinMacOSOpenSshContainmentGuardTask {
    [CmdletBinding()]
    param()
    try {
        return [bool](Get-ScheduledTask -TaskName $script:OpenSshGuardTaskName -ErrorAction SilentlyContinue)
    } catch {
        return $true
    }
}

function Test-WinMacOSOpenSshReconcileTask {
    [CmdletBinding()]
    param()
    try {
        return [bool](Get-ScheduledTask -TaskName 'Win11MacOS OpenSSH Reconcile' -ErrorAction SilentlyContinue)
    } catch {
        return $true
    }
}

function Test-WinMacOSOpenSshContained {
    [CmdletBinding()]
    param()
    # True only when sshd is not running and not Automatic, and no OpenSSH inbound rule is enabled.
    try {
        $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
        if ($svc) {
            if ([string]$svc.Status -ne 'Stopped') { return $false }
            if ([string]$svc.StartType -eq 'Automatic') { return $false }
        }
        if (Get-Command Get-NetFirewallRule -ErrorAction SilentlyContinue) {
            $rule = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
            if ($rule -and [string]$rule.Enabled -notin @('False', '0')) { return $false }
            foreach ($extra in @(Get-WinMacOSOpenSshAdditionalFirewallRules -ErrorAction Stop)) {
                if ([string]$extra.Enabled -notin @('False', '0')) { return $false }
            }
        }
        return $true
    } catch {
        return $false
    }
}

function Test-WinMacOSOpenSshUninstallRunning {
    [CmdletBinding()]
    param()
    # True only when the exact uninstall process recorded in admin-only state is still running:
    # same PID and same start time. Command lines are not used.
    try {
        $path = Get-WinMacOSOpenSshGuardStatePath -Name $script:OpenSshUninstallingName
        if (-not (Test-Path -LiteralPath $path)) { return $false }
        Assert-WinMacOSNoReparsePoint -Path $path -ErrorAction Stop
        $text = [System.IO.File]::ReadAllText($path)
        $pidMatch = [regex]::Match($text, '(?m)^pid=(\d+)\s*$')
        $startMatch = [regex]::Match($text, '(?m)^start=(\d+)\s*$')
        if (-not $pidMatch.Success -or -not $startMatch.Success) { return $false }
        $recordedPid = [int]$pidMatch.Groups[1].Value
        $recordedStart = [long]$startMatch.Groups[1].Value
        $proc = Get-Process -Id $recordedPid -ErrorAction SilentlyContinue
        if (-not $proc) { return $false }
        $actual = $proc.StartTime.ToUniversalTime().Ticks
        return ([math]::Abs($actual - $recordedStart) -lt 10000000)
    } catch {
        return $false
    }
}

function Invoke-WinMacOSOpenSshContainmentGuard {
    [CmdletBinding()]
    param(
        [string]$KitRoot = 'C:\Win11MacOS',
        [string]$LogName = 'openssh.log',
        [int]$PollSec = 5,
        [int]$MaxRuntimeSec = 86400,
        [int]$MaxIterations = 0
    )
    # Independent SYSTEM loop. While OpenSSH is not hardened and uninstall has not finished,
    # contain it whenever it is exposed. The guard never enables sshd or any firewall rule.
    $deadline = (Get-Date).AddSeconds($MaxRuntimeSec)
    $iterations = 0
    $loggedContain = $false
    while ($true) {
        $iterations++
        $done = $false
        $mutex = $null
        try {
            $mutex = New-WinMacOSSecureMutex -Name 'Global\Win11MacOS-OpenSSH' -ErrorAction Stop
            $got = $false
            try {
                $got = $mutex.WaitOne(0)
            } catch [System.Threading.AbandonedMutexException] {
                $got = $true
            } catch {
                if ($_.Exception.InnerException -is [System.Threading.AbandonedMutexException]) { $got = $true } else { throw }
            }
            if ($got) {
                try {
                    $hardened = $false
                    try { $hardened = [bool](Test-WinMacOSOpenSshHardened -KitRoot $KitRoot) } catch { $hardened = $false }
                    $uninstalling = Test-WinMacOSOpenSshGuardState -Name $script:OpenSshUninstallingName
                    $stop = Test-WinMacOSOpenSshGuardState -Name $script:OpenSshGuardStopName
                    if ($stop) {
                        # Uninstall recorded completion after servicing finished.
                        $done = $true
                    } elseif ($uninstalling -and (Test-WinMacOSOpenSshUninstallRunning)) {
                        # The recorded uninstall process is still running and decides the final state. Keep watching.
                    } elseif ($hardened) {
                        [void](Clear-WinMacOSOpenSshPrefetchMarkerIfSafe -KitRoot $KitRoot)
                        $done = $true
                    } else {
                        if (-not (Test-WinMacOSOpenSshContained)) {
                            Invoke-WinMacOSOpenSshContainment -KitRoot $KitRoot -LogName $LogName -ErrorAction Stop
                            if (-not $loggedContain) {
                                Write-WinMacOSLog -Message 'Containment guard contained OpenSSH that was not hardened.' -Level 'WARN' -LogName $LogName
                                $loggedContain = $true
                            }
                        }
                        # While the prefetch marker exists, servicing may not have started yet.
                        # Keep polling. The marker is cleared only when servicing is idle, OpenSSH is
                        # contained, and no prefetch process remains (or the marker is older than 24 hours).
                        if (Test-WinMacOSOpenSshPrefetchMarker) {
                            [void](Clear-WinMacOSOpenSshPrefetchMarkerIfSafe -KitRoot $KitRoot)
                        }
                        if (-not (Test-WinMacOSOpenSshPrefetchMarker) -and -not (Test-WinMacOSOpenSshServicingActive) -and (Test-WinMacOSOpenSshContained)) {
                            $done = $true
                        }
                    }
                    if ($done) {
                        Unregister-WinMacOSOpenSshContainmentGuardTask -LogName $LogName
                    }
                } finally {
                    try { $mutex.ReleaseMutex() } catch {}
                }
            }
        } catch {
            try { Write-WinMacOSLog -Message ("Containment guard check failed: " + $_.Exception.Message) -Level 'WARN' -LogName $LogName } catch {}
        } finally {
            if ($null -ne $mutex) { try { $mutex.Dispose() } catch {} }
        }
        if ($done) { return 'done' }
        if ($MaxIterations -gt 0 -and $iterations -ge $MaxIterations) { return 'iteration-limit' }
        if ((Get-Date) -ge $deadline) {
            try { Write-WinMacOSLog -Message 'Containment guard reached its runtime limit; the reconcile task remains responsible for containment.' -Level 'WARN' -LogName $LogName } catch {}
            return 'runtime-limit'
        }
        Start-Sleep -Seconds $PollSec
    }
}

Export-ModuleMember -Function @(
    'Initialize-WinMacOSDirectories',
    'Write-WinMacOSLog',
    'Get-KitConfig',
    'Update-SessionPath',
    'Set-RestrictedAcl',
    'Protect-WinMacOSBackupDirectory',
    'Write-WinMacOSAtomicText',
    'Write-WinMacOSHandleRelativeText',
    'Test-FileSha256',
    'Set-WinMacOSCursorVerification',
    'Get-WinMacOSCursorVerification',
    'Invoke-SafeHttpsDownload',
    'Test-WinMacOSVerificationFailure',
    'Test-WingetPackageInstalled',
    'Get-WinMacOSAgentEnableBlockReason',
    'Protect-WinMacOSKitAcl',
    'Assert-WinMacOSKitAcl',
    'Restore-WinMacOSAclSnapshot',
    'Assert-WinMacOSAgentSourceIntegrity',
    'Remove-WinMacOSAgentBytecodeCache',
    'Get-WinMacOSMachinePython',
    'Set-WinMacOSAgentInstallSuccess',
    'Remove-WinMacOSAgentInstallSuccess',
    'Get-WinMacOSPinnedPackages',
    'Assert-WinMacOSNoReparsePoint',
    'Remove-WinMacOSSafeItem',
    'Assert-WinMacOSSafeDeletePath',
    'Test-WinMacOSSafeDeleteHandleMode',
    'Get-WinMacOSUserDeleteRoots',
    'Get-WinMacOSKitDeleteRoots',
    'Protect-WinMacOSScriptsDirectory',
    'Install-PinnedWingetPackage',
    'Uninstall-PinnedWingetPackage',
    'Get-RegistryValueOrAbsent',
    'Restore-RegistryValueFromSnapshot',
    'Remove-WinMacOSRegistryValue',
    'Read-BackupState',
    'Save-BackupState',
    'Export-RegistryKeyBackup',
    'New-DesktopShortcut',
    'Get-WinMacOSThemeConfigPattern',
    'Get-WinMacOSThemeConfigTargets',
    'Resolve-WinMacOSThemeConfigRestore',
    'Get-WinMacOSDownloadPins',
    'Test-WinMacOSAuthenticodeSignature',
    'Clear-WinMacOSCurrentTrustRecord',
    'Protect-WinMacOSToolsDirectory',
    'Get-WingetPackageTrustInfo',
    'Write-WinMacOSTrustReport',
    'Get-WinMacOSStagingDirectory',
    'Initialize-WinMacOSStagingDirectory',
    'Clear-WinMacOSStagingDirectory',
    'Test-WinMacOSOpenSshHardened',
    'Invoke-WinMacOSOpenSshContainment',
    'Register-WinMacOSOpenSshReconcileTask',
    'Unregister-WinMacOSOpenSshReconcileTask',
    'Get-WinMacOSOpenSshAdditionalFirewallRules',
    'Test-WinMacOSOpenSshExistingExposure',
    'Get-WinMacOSOpenSshSavedProfileMessage',
    'Register-WinMacOSFirstLogonResumeTask',
    'Unregister-WinMacOSFirstLogonResumeTask',
    'Stop-WinMacOSFirstLogonResumeForUninstall',
    'Write-WinMacOSUninstalledMarker',
    'Test-WinMacOSFirstLogonUninstalled',
    'Enter-WinMacOSFirstLogonMutex',
    'Exit-WinMacOSFirstLogonMutex',
    'Test-WinMacOSFirstLogonContinue',
    'Initialize-WinMacOSFirstLogonDirectories',
    'New-WinMacOSSecureMutex',
    'Get-WinMacOSOpenSshObservedState',
    'Remove-WinMacOSLeftoverWingetTasks',
    'Stop-WinMacOSVerifiedProcess',
    'Stop-WinMacOSProcessesByName',
    'Set-WinMacOSOpenSshPrefetchMarker',
    'Test-WinMacOSOpenSshPrefetchMarker',
    'Clear-WinMacOSOpenSshPrefetchMarker',
    'Clear-WinMacOSOpenSshPrefetchMarkerIfSafe',
    'Get-WinMacOSOpenSshCapabilityState',
    'Test-WinMacOSOpenSshServicingActive',
    'Wait-WinMacOSOpenSshServicing',
    'Invoke-WinMacOSOpenSshPrefetchRecovery',
    'Set-WinMacOSOpenSshGuardState',
    'Test-WinMacOSOpenSshGuardState',
    'Clear-WinMacOSOpenSshGuardState',
    'Register-WinMacOSOpenSshContainmentGuardTask',
    'Unregister-WinMacOSOpenSshContainmentGuardTask',
    'Test-WinMacOSOpenSshContainmentGuardTask',
    'Test-WinMacOSOpenSshReconcileTask',
    'Test-WinMacOSOpenSshContained',
    'Invoke-WinMacOSOpenSshContainmentGuard'
)
