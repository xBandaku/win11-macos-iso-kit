#Requires -Version 5.1
# Reversible snapshots and configuration for the additional desktop features.
Set-StrictMode -Version Latest
$script:XDirectoryReparseFailures = 0

$script:Root = 'C:\Win11MacOS'
$script:Bak = Join-Path $script:Root 'backup\extras'
Import-Module (Join-Path $PSScriptRoot 'Common.psm1')

# Managed targets shared by apply and restore code.
$script:XImageExtensions = @('.jpg', '.jpeg', '.png', '.gif', '.bmp', '.webp', '.tif', '.tiff', '.heic', '.avif')
$script:XDittoKey = 'HKCU\Software\Ditto'
$script:XDittoValues = @('DittoHotKey', 'CheckForMaxEntries', 'MaxEntries', 'MaxClipSizeInBytes', 'CheckForExpiredEntries', 'ExpiredEntries', 'CopyAppExclude', 'CopyAppSeparator')
$script:XRunKey = 'HKCU\Software\Microsoft\Windows\CurrentVersion\Run'
$script:XTouchKey = 'HKCU\Software\Microsoft\Windows\CurrentVersion\PrecisionTouchPad'
$script:XHidKey = 'HKLM\SYSTEM\CurrentControlSet\Enum\HID'
$script:XRegisteredApps = 'Software\RegisteredApplications'
$script:XImageCapabilities = 'Software\ImageGlass\Capabilities'
$script:XImageGlassPackage = 'DuongDieuPhap.ImageGlass'
$script:XMicaPackage = '*MicaForEveryone*'

function Write-XLog {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Message, [string]$Level = 'INFO')
    $text = $Message
    if ([string]::IsNullOrEmpty($text)) { $text = '(empty message)' }
    # Logging must not become part of a function's return value.
    Write-WinMacOSLog -Message $text -Level $Level -LogName 'extras.log' | Out-Host
}

function Get-XP {
    param($Object, [string]$Name = '', $Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        foreach ($k in $Object.Keys) {
            if ([string]$k -eq $Name) { return ,$Object[$k] }
        }
        return $Default
    }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -ne $p) { return ,$p.Value }
    return $Default
}

function Set-XP {
    param([Parameter(Mandatory = $true)]$Object, [Parameter(Mandatory = $true)][string]$Name, $Value)
    if ($Object.PSObject.Properties[$Name]) {
        $Object.$Name = $Value
    } else {
        $Object | Add-Member -MemberType NoteProperty -Name $Name -Value $Value -Force
    }
}

function New-XState {
    return [PSCustomObject]@{
        version  = 1
        files    = @()
        registry = @()
        values   = @()
        firewall = @()
        dirs     = @()
        flags    = [PSCustomObject]@{}
    }
}

function Get-XBackup {
    param([switch]$Create)
    $state = Read-BackupState
    if (-not $state -or -not $state.PSObject.Properties['extras'] -or -not $state.extras) {
        if (-not $Create) { return $null }
        if (-not $state) {
            $state = [PSCustomObject]@{
                schemaVersion = 1
                timestamp = (Get-Date).ToUniversalTime().ToString('o')
                userSid = ([System.Security.Principal.WindowsIdentity]::GetCurrent()).User.Value
                username = $env:USERNAME
                installedByKit = @()
                extrasOnly = $true
            }
        }
        Set-XP -Object $state -Name 'extras' -Value (New-XState)
        Save-BackupState -State $state
    }
    return $state
}

function Add-XEntry {
    param($State, [string]$List, $Entry)
    $current = @()
    if ($null -ne $State.extras.$List) { $current = @($State.extras.$List) }
    $State.extras.$List = @($current) + @($Entry)
    Save-BackupState -State $State
}

function Ensure-XDir {
    param([string]$Path)
    if ($Path -and -not [System.IO.Directory]::Exists($Path)) {
        [System.IO.Directory]::CreateDirectory($Path) | Out-Null
    }
}

function Get-XSource {
    param([Parameter(Mandatory = $true)][string]$Relative, [switch]$Quiet)
    $path = Join-Path $script:Root ('assets\configs\' + $Relative)
    if (Test-Path -LiteralPath $path) { return $path }
    if (-not $Quiet) { Write-XLog -Message "Frontend config not found (skipping): $path" -Level 'WARN' }
    return $null
}

function Read-XJson {
    param([string]$Path)
    return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop)
}

function Write-XJson {
    param([string]$Path, $Data)
    Ensure-XDir (Split-Path -Parent $Path)
    $json = ConvertTo-Json -InputObject $Data -Depth 40
    Write-WinMacOSAtomicText -Path $Path -Content ($json + [Environment]::NewLine)
}

function Convert-XRegPath {
    param([string]$Path)
    $p = $Path -replace '^Registry::', ''
    $p = $p -replace '^(HKCU:|HKEY_CURRENT_USER)', 'HKCU'
    $p = $p -replace '^(HKLM:|HKEY_LOCAL_MACHINE)', 'HKLM'
    return $p.TrimEnd('\')
}

function Get-XHive {
    param([string]$Path)
    $p = Convert-XRegPath $Path
    $i = $p.IndexOf('\')
    $hiveName = $p.Substring(0, $i)
    $sub = $p.Substring($i + 1)
    if ($hiveName -eq 'HKCU') {
        $hive = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::CurrentUser, [Microsoft.Win32.RegistryView]::Registry64)
    } elseif ($hiveName -eq 'HKLM') {
        $hive = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    } else {
        throw "Unsupported registry path: $Path"
    }
    return [PSCustomObject]@{ Hive = $hive; Sub = $sub; Path = $p }
}

function Read-XKeyNodes {
    param($Key, [string]$Relative, $List)
    $vals = @()
    foreach ($n in $Key.GetValueNames()) {
        $kind = $Key.GetValueKind($n).ToString()
        $v = $Key.GetValue($n, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        if ($v -is [byte[]]) { $v = [Convert]::ToBase64String($v) }
        $vals += [PSCustomObject]@{ Name = $n; Kind = $kind; Data = $v }
    }
    $List.Add([PSCustomObject]@{ Relative = $Relative; Values = @($vals) }) | Out-Null
    foreach ($child in $Key.GetSubKeyNames()) {
        $ck = $Key.OpenSubKey($child, $false)
        if ($null -eq $ck) { throw "Cannot read registry subkey: $child" }
        try {
            $rel = if ($Relative) { "$Relative\$child" } else { $child }
            Read-XKeyNodes -Key $ck -Relative $rel -List $List
        } finally { $ck.Dispose() }
    }
}

function Read-XTree {
    param([string]$Path)
    $r = Get-XHive $Path
    try {
        $key = $r.Hive.OpenSubKey($r.Sub, $false)
        if ($null -eq $key) {
            return [PSCustomObject]@{ Existed = $false; Nodes = @() }
        }
        try {
            $list = New-Object System.Collections.ArrayList
            Read-XKeyNodes -Key $key -Relative '' -List $list
            return [PSCustomObject]@{ Existed = $true; Nodes = @($list.ToArray()) }
        } finally { $key.Dispose() }
    } finally { $r.Hive.Dispose() }
}

function Set-XNativeValue {
    param($Key, [AllowEmptyString()][string]$Name, [string]$Kind, $Data)
    switch ($Kind) {
        'DWord' {
            $l = [long]$Data
            if ($l -gt [int]::MaxValue) {
                $l = [BitConverter]::ToInt32([BitConverter]::GetBytes([uint32]$l), 0)
            }
            $Key.SetValue($Name, [int]$l, [Microsoft.Win32.RegistryValueKind]::DWord)
        }
        'QWord' { $Key.SetValue($Name, [long]$Data, [Microsoft.Win32.RegistryValueKind]::QWord) }
        { $_ -in @('Binary', 'None', 'Unknown') } {
            $Key.SetValue($Name, [byte[]][Convert]::FromBase64String([string]$Data), [Microsoft.Win32.RegistryValueKind]$Kind)
        }
        'MultiString' { $Key.SetValue($Name, [string[]]@($Data), [Microsoft.Win32.RegistryValueKind]::MultiString) }
        'ExpandString' { $Key.SetValue($Name, [string]$Data, [Microsoft.Win32.RegistryValueKind]::ExpandString) }
        default { $Key.SetValue($Name, [string]$Data, [Microsoft.Win32.RegistryValueKind]::String) }
    }
}

function Write-XValue {
    param([string]$Path, [AllowEmptyString()][string]$Name, [string]$Kind, $Data)
    $r = Get-XHive $Path
    try {
        $key = $r.Hive.CreateSubKey($r.Sub)
        try { Set-XNativeValue -Key $key -Name $Name -Kind $Kind -Data $Data }
        finally { $key.Dispose() }
    } finally { $r.Hive.Dispose() }
}

function Find-XEntry {
    param($State, [string]$List, [string]$Target)
    if (-not $State) { return $null }
    foreach ($e in @($State.extras.$List)) {
        if ($null -ne $e -and [string]$e.Target -eq $Target) { return $e }
    }
    return $null
}

function Save-XRegistryTree {
    param([Parameter(Mandatory = $true)][string]$Path, [string]$Group = 'general')
    $p = Convert-XRegPath $Path
    $state = Get-XBackup -Create
    if ($null -ne (Find-XEntry -State $state -List 'registry' -Target $p)) { return }
    $tree = Read-XTree -Path $p
    $regFile = $null
    if ($tree.Existed) {
        Protect-WinMacOSBackupDirectory
        Ensure-XDir $script:Bak
        $regFile = Join-Path $script:Bak ([guid]::NewGuid().ToString('N') + '.reg')
        $old = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            & reg.exe export $p $regFile /y /reg:64 2>&1 | Out-Null
            $code = $LASTEXITCODE
        } finally { $ErrorActionPreference = $old }
        if ($code -ne 0 -or -not (Test-Path -LiteralPath $regFile)) {
            throw "reg.exe export failed for $p (exit=$code); no change will be made."
        }
    }
    Add-XEntry -State $state -List 'registry' -Entry ([PSCustomObject]@{
        Target = $p; Existed = $tree.Existed; Nodes = @($tree.Nodes); RegFile = $regFile; Group = $Group
    })
}

function ConvertTo-XComparable {
    param($Existed, $Nodes)
    $out = @([string][bool]$Existed)
    foreach ($node in @($Nodes | Sort-Object -Property Relative)) {
        if ($null -eq $node) { continue }
        $out += "KEY:$($node.Relative)"
        foreach ($v in @($node.Values | Sort-Object -Property Name)) {
            if ($null -eq $v) { continue }
            $out += ConvertTo-Json -InputObject @([string]$v.Name, [string]$v.Kind, $v.Data) -Depth 10 -Compress
        }
    }
    return ($out -join [char]10)
}

function Get-XPackageFamilies {
    param([ValidateSet('mica', 'imageglass')][string]$App)
    $families = @()
    $pattern = if ($App -eq 'mica') { $script:XMicaPackage } else { $script:XImageGlassPackage }
    $baseName = if ($App -eq 'mica') { 'MicaForEveryone.MicaForEveryone2' } else { $script:XImageGlassPackage }
    try {
        foreach ($p in @(Get-AppxPackage -Name $pattern -ErrorAction SilentlyContinue)) {
            if ($p -and $p.PackageFamilyName) { $families += [string]$p.PackageFamilyName }
        }
    } catch {}
    # If the package was already removed, recognize only folders using this package's
    # fixed family identity (13-character publisher id).
    $packages = Join-Path $env:LOCALAPPDATA 'Packages'
    if ([System.IO.Directory]::Exists($packages)) {
        foreach ($d in [System.IO.Directory]::GetDirectories($packages)) {
            $n = [System.IO.Path]::GetFileName($d)
            if ($n -match ('^' + [regex]::Escape($baseName) + '_[a-z0-9]{13}$')) { $families += $n }
        }
    }
    return @($families | Select-Object -Unique)
}

function Get-XAllowedFiles {
    param([string]$Group)
    $pt = Join-Path $env:LOCALAPPDATA 'Microsoft\PowerToys'
    $paths = @()
    switch -Exact ($Group) {
        'awake' { $paths += (Join-Path $pt 'Awake\settings.json') }
        'keyboard' { $paths += (Join-Path $pt 'Keyboard Manager\default.json') }
        'keyboard-powertoys' { $paths += (Join-Path $pt 'settings.json') }
        'mica' {
            foreach ($family in @(Get-XPackageFamilies -App 'mica')) {
                if ($family) { $paths += (Join-Path $env:LOCALAPPDATA "Packages\$family\LocalState\settings.json") }
            }
        }
        'imageglass' {
            foreach ($root in @(Get-XImageGlassConfigRoots)) {
                if ($root) { $paths += (Join-Path $root 'igconfig.json') }
            }
        }
        'shortcuts' {
            $dir = Join-Path ([Environment]::GetFolderPath('Programs')) 'Win11 macOS'
            foreach ($name in @('Toggle Cmd Shortcuts', 'Toggle Hot Corners')) {
                $paths += (Join-Path $dir "$name.lnk")
            }
        }
        'hotcorners' { $paths += (Join-Path $script:Root 'hotcorners\config.json') }
    }
    return $paths
}

function Get-XImageGlassConfigRoots {
    $roots = @()
    foreach ($family in @(Get-XPackageFamilies -App 'imageglass')) {
        if ($family) { $roots += (Join-Path $env:LOCALAPPDATA "Packages\$family\LocalCache\Local\ImageGlass") }
    }
    $roots += (Join-Path $env:LOCALAPPDATA 'ImageGlass')
    return $roots
}

function Test-XAllowedRestore {
    param([ValidateSet('registry', 'values', 'files', 'dirs')][string]$Type, $Entry)
    $group = [string](Get-XP $Entry 'Group' '')
    if ($Type -eq 'registry' -or $Type -eq 'values') {
        $path = if ($Type -eq 'registry') { [string](Get-XP $Entry 'Target' '') } else { [string](Get-XP $Entry 'Path' '') }
        $name = [string](Get-XP $Entry 'Name' '')
    } else {
        $path = [string](Get-XP $Entry 'Target' '')
        $name = ''
    }
    if ([string]::IsNullOrWhiteSpace($path)) { return $false }
    if ($path -match '(^|[\\/])\.\.?([\\/]|$)' -or $path.Contains('/')) { return $false }

    if ($Type -eq 'registry') {
        if ($group -ne 'imageglass') { return $false }
        $allowed = @(
            'HKCU\Software\ImageGlass',
            'HKCU\Software\Classes\imageglass',
            'HKLM\SOFTWARE\ImageGlass'
        )
        foreach ($ext in $script:XImageExtensions) {
            $prog = 'ImageGlass.AssocFile.' + $ext.TrimStart('.').ToUpperInvariant()
            $allowed += @(
                "HKCU\Software\Classes\$ext",
                "HKCU\Software\Classes\$prog",
                "HKLM\SOFTWARE\Classes\$prog"
            )
        }
        return ($allowed -contains $path)
    }

    if ($Type -eq 'values') {
        if ([string](Get-XP $Entry 'Target' '') -ne "$path|$name") { return $false }
        switch -Exact ($group) {
            'scroll' {
                if ($name -eq 'FlipFlopWheel' -and
                    $path -match ('^' + [regex]::Escape($script:XHidKey) + '\\[^\\]+\\[^\\]+\\Device Parameters$')) { return $true }
                return ($path -eq $script:XTouchKey -and $name -eq 'ScrollDirection')
            }
            'ditto' {
                if ($path -eq $script:XDittoKey) { return ($script:XDittoValues -contains $name) }
                return ($path -eq $script:XRunKey -and $name -eq 'Ditto')
            }
            'mica' { return ($path -eq $script:XRunKey -and $name -eq 'Win11MacOS-MicaForEveryone') }
            'imageglass' {
                return ($name -eq 'ImageGlass' -and
                    ($path -eq "HKCU\$($script:XRegisteredApps)" -or $path -eq "HKLM\$($script:XRegisteredApps)"))
            }
        }
        return $false
    }

    if ($Type -eq 'files') {
        if (@(Get-XAllowedFiles -Group $group) -contains $path) { return $true }
        if ($group -eq 'imageglass') {
            foreach ($root in @(Get-XImageGlassConfigRoots)) {
                $prefix = $root + '\Themes\'
                if ($path.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase) -and
                    $path.Length -gt $prefix.Length -and
                    $path.Substring($prefix.Length) -notmatch '[:*?"<>|]') {
                    return $true
                }
            }
        }
        return $false
    }

    if ($Type -eq 'dirs') {
        # Only empty parent directories of managed files may be removed.
        $managed = @(Get-XAllowedFiles -Group $group)
        foreach ($file in $managed) {
            if ($file -and $file.StartsWith($path.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
                return $true
            }
        }
        if ($group -eq 'imageglass') {
            foreach ($root in @(Get-XImageGlassConfigRoots)) {
                $prefix = $root + '\Themes'
                if ($path.Equals($prefix, [System.StringComparison]::OrdinalIgnoreCase) -or
                    $path.StartsWith($prefix + '\', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
            }
        }
    }
    return $false
}

function Assert-XAllowedRestore {
    param([string]$Type, $Entry)
    if (-not (Test-XAllowedRestore -Type $Type -Entry $Entry)) {
        $target = [string](Get-XP $Entry 'Target' '(missing)')
        $group = [string](Get-XP $Entry 'Group' '(missing)')
        Write-XLog -Message "Rejected restore of unmanaged $Type target '$target' (group '$group')." -Level 'ERROR'
        throw "Restore target is not allowed: $target"
    }
}

function Assert-XBackupFile {
    param([string]$Path)
    $full = [System.IO.Path]::GetFullPath($Path)
    $parent = [System.IO.Path]::GetDirectoryName($full)
    $expected = [System.IO.Path]::GetFullPath($script:Bak).TrimEnd('\', '/')
    if (-not $parent.TrimEnd('\', '/').Equals($expected, [System.StringComparison]::OrdinalIgnoreCase)) {
        Write-XLog -Message "Rejected backup file outside the kit backup folder: $Path" -Level 'ERROR'
        throw "Backup file is outside the kit backup folder: $Path"
    }
    foreach ($p in @($expected, $full)) {
        if ([System.IO.File]::Exists($p) -or [System.IO.Directory]::Exists($p)) {
            if (([System.IO.File]::GetAttributes($p) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refusing to use backup reparse point: $p"
            }
        }
    }
}

function Restore-XRegistryTree {
    param($Entry)
    Assert-XAllowedRestore -Type 'registry' -Entry $Entry
    $target = [string]$Entry.Target

    $b = ConvertTo-XComparable -Existed $Entry.Existed -Nodes @($Entry.Nodes)
    $before = Read-XTree -Path $target
    if ((ConvertTo-XComparable -Existed $before.Existed -Nodes @($before.Nodes)) -ceq $b) { return }

    $r = Get-XHive $Entry.Target
    try {
        if (-not $Entry.Existed) {
            $i = $r.Sub.LastIndexOf('\')
            $parent = $r.Hive.OpenSubKey($r.Sub.Substring(0, $i), $true)
            if ($null -ne $parent) {
                try { $parent.DeleteSubKeyTree($r.Sub.Substring($i + 1), $false) }
                finally { $parent.Dispose() }
            }
        } else {
            $desired = @{}
            foreach ($node in @($Entry.Nodes)) {
                if ($null -eq $node) { continue }
                $relative = [string]$node.Relative
                if ($relative -match '(^|\\)\.\.?(\\|$)' -or $relative.StartsWith('\') -or $relative.EndsWith('\')) {
                    throw "Invalid registry subkey in snapshot for $target"
                }
                $desired[$relative] = $node
            }
            if (-not $desired.ContainsKey('')) { throw "Registry snapshot has no root key: $target" }

            # Remove current child keys and values that were absent from the snapshot.
            $currentNodes = @($before.Nodes | Where-Object { $null -ne $_ })
            foreach ($node in $currentNodes) {
                $relative = [string]$node.Relative
                $sub = if ($relative) { "$($r.Sub)\$relative" } else { $r.Sub }
                if (-not $desired.ContainsKey($relative)) {
                    $i = $sub.LastIndexOf('\')
                    $parent = $r.Hive.OpenSubKey($sub.Substring(0, $i), $true)
                    if ($null -ne $parent) {
                        try { $parent.DeleteSubKeyTree($sub.Substring($i + 1), $false) }
                        finally { $parent.Dispose() }
                    }
                    continue
                }
                $keepNames = @($desired[$relative].Values | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Name })
                $key = $r.Hive.OpenSubKey($sub, $true)
                if ($null -ne $key) {
                    try {
                        foreach ($n in @($key.GetValueNames())) {
                            if ($keepNames -notcontains [string]$n) { $key.DeleteValue([string]$n, $false) }
                        }
                    } finally { $key.Dispose() }
                }
            }

            # Write each original value with its original type.
            foreach ($node in @($Entry.Nodes)) {
                if ($null -eq $node) { continue }
                $sub = if ([string]$node.Relative) { "$($r.Sub)\$([string]$node.Relative)" } else { $r.Sub }
                $key = $r.Hive.CreateSubKey($sub)
                try {
                    foreach ($v in @($node.Values)) {
                        if ($null -eq $v) { continue }
                        Set-XNativeValue -Key $key -Name ([string]$v.Name) -Kind ([string]$v.Kind) -Data $v.Data
                    }
                } finally { $key.Dispose() }
            }
        }
    } finally { $r.Hive.Dispose() }

    $after = Read-XTree -Path $target
    if ((ConvertTo-XComparable -Existed $after.Existed -Nodes @($after.Nodes)) -cne $b) {
        throw "Registry restore verification failed: $target"
    }
}

function Read-XValue {
    param([string]$Path, [AllowEmptyString()][string]$Name)
    $r = Get-XHive $Path
    try {
        $key = $r.Hive.OpenSubKey($r.Sub, $false)
        if ($null -eq $key) {
            return [PSCustomObject]@{ KeyExisted = $false; Exists = $false; Kind = $null; Data = $null }
        }
        try {
            if (@($key.GetValueNames()) -notcontains $Name) {
                return [PSCustomObject]@{ KeyExisted = $true; Exists = $false; Kind = $null; Data = $null }
            }
            $v = $key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            if ($v -is [byte[]]) { $v = [Convert]::ToBase64String($v) }
            return [PSCustomObject]@{ KeyExisted = $true; Exists = $true; Kind = $key.GetValueKind($Name).ToString(); Data = $v }
        } finally { $key.Dispose() }
    } finally { $r.Hive.Dispose() }
}

function Save-XValue {
    param([string]$Path, [AllowEmptyString()][string]$Name, [string]$Group = 'general', [switch]$RemoveEmptyKey)
    $p = Convert-XRegPath $Path
    $target = "$p|$Name"
    $state = Get-XBackup -Create
    if ($null -ne (Find-XEntry -State $state -List 'values' -Target $target)) { return }
    $before = Read-XValue -Path $p -Name $Name
    Add-XEntry -State $state -List 'values' -Entry ([PSCustomObject]@{
        Target = $target; Path = $p; Name = $Name; KeyExisted = $before.KeyExisted
        Exists = $before.Exists; Kind = $before.Kind; Data = $before.Data
        Group = $Group; RemoveEmptyKey = [bool]$RemoveEmptyKey
    })
}

function Test-XSame {
    param($A, $B)
    return ((ConvertTo-Json -InputObject $A -Compress -Depth 10) -ceq (ConvertTo-Json -InputObject $B -Compress -Depth 10))
}

function Set-XValue {
    param([string]$Path, [AllowEmptyString()][string]$Name, [string]$Kind, $Data, [string]$Group = 'general', [switch]$RemoveEmptyKey)
    Save-XValue -Path $Path -Name $Name -Group $Group -RemoveEmptyKey:$RemoveEmptyKey
    $current = Read-XValue -Path $Path -Name $Name
    if ($current.Exists -and $current.Kind -eq $Kind -and (Test-XSame $current.Data $Data)) { return }
    Write-XValue -Path $Path -Name $Name -Kind $Kind -Data $Data
}

function Split-XDittoList {
    param([AllowEmptyString()][AllowNull()][string]$Text, [string]$Separator)
    $out = @()
    if ([string]::IsNullOrEmpty($Text)) { return }
    foreach ($part in $Text.Split([string[]]@($Separator), [System.StringSplitOptions]::None)) {
        if ($part.Trim().Length -gt 0) { $out += $part.Trim() }
    }
    return $out
}

function Get-XDittoSeparator {
    $sep = Read-XValue -Path $script:XDittoKey -Name 'CopyAppSeparator'
    if ($sep.Exists -and -not [string]::IsNullOrEmpty([string]$sep.Data)) { return [string]$sep.Data }
    return ';'
}

function Merge-XDittoExclusions {
    param(
        [AllowEmptyString()][AllowNull()][string]$Existing,
        [AllowEmptyString()][AllowNull()][string]$Kit,
        [string]$Separator = ';',
        [string]$KitSeparator = ';'
    )
    $merged = New-Object System.Collections.Generic.List[string]
    $added = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($item in @(Split-XDittoList -Text $Existing -Separator $Separator)) {
        if ($null -ne $item -and $seen.Add([string]$item)) { $merged.Add([string]$item) }
    }
    foreach ($item in @(Split-XDittoList -Text $Kit -Separator $KitSeparator)) {
        if ($null -ne $item -and $seen.Add([string]$item)) {
            $merged.Add([string]$item)
            $added.Add([string]$item)
        }
    }
    return [PSCustomObject]@{
        Value = ($merged.ToArray() -join $Separator)
        Added = @($added.ToArray())
    }
}

function Restore-XDittoExclusions {
    param($Entry)
    $record = Get-XFlag 'DittoExclusions' $null
    if ($null -eq $record) { return $false }
    $now = Read-XValue -Path $Entry.Path -Name $Entry.Name
    if ($now.Exists -and [string]$now.Data -ceq [string]$record.Applied) {
        return $false  # unchanged: caller restores the original snapshot
    }
    if (-not $now.Exists) {
        Write-XLog -Message 'Ditto exclusions were removed by the user; leaving the value absent.'
        return $true
    }

    $separator = [string]$record.Separator
    if ([string]::IsNullOrEmpty($separator)) { $separator = ';' }
    $remaining = New-Object System.Collections.Generic.List[string]
    $added = @($record.Added | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
    foreach ($item in @(Split-XDittoList -Text ([string]$now.Data) -Separator $separator)) {
        if ($null -eq $item) { continue }
        $remove = $false
        foreach ($a in $added) {
            if ([string]::Equals([string]$item, [string]$a, [System.StringComparison]::OrdinalIgnoreCase)) {
                $remove = $true
                break
            }
        }
        if (-not $remove) { $remaining.Add([string]$item) }
    }
    if ($remaining.Count -eq 0 -and -not $Entry.Exists) {
        $r = Get-XHive $Entry.Path
        try {
            $key = $r.Hive.OpenSubKey($r.Sub, $true)
            if ($null -ne $key) {
                try { $key.DeleteValue([string]$Entry.Name, $false) } finally { $key.Dispose() }
            }
        } finally { $r.Hive.Dispose() }
    } else {
        Write-XValue -Path $Entry.Path -Name $Entry.Name -Kind ([string]$now.Kind) -Data ($remaining.ToArray() -join $separator)
    }
    return $true
}

function Restore-XValue {
    param($Entry)
    Assert-XAllowedRestore -Type 'values' -Entry $Entry

    if ([string]$Entry.Name -eq 'FlipFlopWheel' -and [string]$Entry.Group -eq 'scroll') {
        if (-not (Test-XAdmin)) {
            throw "Administrator elevation is required to restore FlipFlopWheel at $($Entry.Path); snapshot retained."
        }
        $device = Get-XHive $Entry.Path
        try {
            $deviceKey = $device.Hive.OpenSubKey($device.Sub, $true)
            if ($null -eq $deviceKey) {
                Write-XLog -Message "HID device no longer exists; skipping restore of $($Entry.Path)."
                return
            }
            try {
                if ($Entry.Exists) {
                    Set-XNativeValue -Key $deviceKey -Name 'FlipFlopWheel' -Kind ([string]$Entry.Kind) -Data $Entry.Data
                } else {
                    $deviceKey.DeleteValue('FlipFlopWheel', $false)
                }
            } finally { $deviceKey.Dispose() }
        } finally { $device.Hive.Dispose() }
        return
    }

    if ([string]$Entry.Group -eq 'ditto' -and [string]$Entry.Path -eq $script:XDittoKey -and
        [string]$Entry.Name -eq 'CopyAppExclude') {
        if (Restore-XDittoExclusions -Entry $Entry) { return }
    }

    $now = Read-XValue -Path $Entry.Path -Name $Entry.Name
    $same = ($now.Exists -eq $Entry.Exists)
    if ($same -and $now.Exists) {
        $same = ($now.Kind -eq $Entry.Kind -and (Test-XSame $now.Data $Entry.Data))
    }
    if (-not $same) {
        $r = Get-XHive $Entry.Path
        try {
            if ($Entry.Exists) {
                $key = $r.Hive.CreateSubKey($r.Sub)
                try { Set-XNativeValue -Key $key -Name ([string]$Entry.Name) -Kind ([string]$Entry.Kind) -Data $Entry.Data }
                finally { $key.Dispose() }
            } else {
                $key = $r.Hive.OpenSubKey($r.Sub, $true)
                if ($null -ne $key) {
                    try { $key.DeleteValue([string]$Entry.Name, $false) } finally { $key.Dispose() }
                }
            }
        } finally { $r.Hive.Dispose() }
    }
    if ($Entry.RemoveEmptyKey -and -not $Entry.KeyExisted) {
        $r = Get-XHive $Entry.Path
        try {
            $key = $r.Hive.OpenSubKey($r.Sub, $false)
            $empty = $false
            if ($null -ne $key) {
                try { $empty = ($key.ValueCount -eq 0 -and $key.SubKeyCount -eq 0) } finally { $key.Dispose() }
            }
            if ($empty) { $r.Hive.DeleteSubKey($r.Sub, $false) }
        } finally { $r.Hive.Dispose() }
    }
}

function Save-XParents {
    param([string]$Path, [string]$Group)
    $missing = @()
    $dir = Split-Path -Parent $Path
    while ($dir -and -not [System.IO.Directory]::Exists($dir)) {
        $missing += $dir
        $dir = Split-Path -Parent $dir
    }
    if ($missing.Count -eq 0) { return }
    foreach ($d in $missing) {
        $state = Get-XBackup -Create
        if ($null -eq (Find-XEntry -State $state -List 'dirs' -Target $d)) {
            Add-XEntry -State $state -List 'dirs' -Entry ([PSCustomObject]@{ Target = $d; Group = $Group })
        }
    }
}

function Save-XFile {
    param([Parameter(Mandatory = $true)][string]$Path, [string]$Group = 'general')
    $state = Get-XBackup -Create
    if ($null -ne (Find-XEntry -State $state -List 'files' -Target $Path)) { return }
    Save-XParents -Path $Path -Group $Group
    $state = Get-XBackup -Create
    Protect-WinMacOSBackupDirectory
    Ensure-XDir $script:Bak
    $exists = [System.IO.File]::Exists($Path)
    $backup = $null
    if ($exists) {
        $backup = Join-Path $script:Bak ([guid]::NewGuid().ToString('N') + '.bak')
        [System.IO.File]::Copy($Path, $backup, $false)
    }
    Add-XEntry -State $state -List 'files' -Entry ([PSCustomObject]@{
        Target = $Path; Existed = $exists; Backup = $backup; Group = $Group
    })
}

# --- H3: user-folder deletes never run elevated -------------------------------
# Deletes under the user's profile run only in a non-elevated process. When this
# module is loaded by an elevated process, the operation is handed to
# Uninstall-MacOSTheme.ps1 -UserFileCleanup, started as the signed-in user at
# RunLevel Limited. The result is judged only by the scheduled task's
# LastTaskResult. No result file is used, and there is no elevated fallback.
$script:XLimitedStepActive = $false

function Test-XElevatedProcess {
    try {
        return [bool](Test-XAdmin)
    } catch {
        return $false
    }
}

# Test-only injection point for the Linux harness. Windows never reads this value.
$script:XLimitedStepIntegrityTestQuery = $null

function Get-XLimitedStepIntegritySource {
    return @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

public static class WinMacOSExtrasTokenIntegrity
{
    private const uint TOKEN_QUERY = 0x0008;
    private const int TokenIntegrityLevel = 25;
    private const int ERROR_INSUFFICIENT_BUFFER = 122;

    [StructLayout(LayoutKind.Sequential)]
    private struct SID_AND_ATTRIBUTES
    {
        public IntPtr Sid;
        public uint Attributes;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct TOKEN_MANDATORY_LABEL
    {
        public SID_AND_ATTRIBUTES Label;
    }

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseHandle(IntPtr handle);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetTokenInformation(IntPtr token, int infoClass, IntPtr info, int length, out int returnLength);

    [DllImport("advapi32.dll")]
    private static extern IntPtr GetSidSubAuthorityCount(IntPtr sid);

    [DllImport("advapi32.dll")]
    private static extern IntPtr GetSidSubAuthority(IntPtr sid, uint index);

    public static uint GetIntegrityRid()
    {
        IntPtr token = IntPtr.Zero;
        IntPtr buffer = IntPtr.Zero;
        try
        {
            if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, out token))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "OpenProcessToken failed");
            if (token == IntPtr.Zero || token == new IntPtr(-1))
                throw new InvalidOperationException("Process token is null or invalid");

            int needed = 0;
            bool probe = GetTokenInformation(token, TokenIntegrityLevel, IntPtr.Zero, 0, out needed);
            int probeError = Marshal.GetLastWin32Error();
            if (probe || probeError != ERROR_INSUFFICIENT_BUFFER)
                throw new Win32Exception(probeError, "Could not determine token integrity size");

            // The label is followed by a mandatory-label SID: 8-byte header and one 32-bit RID.
            int minimum = IntPtr.Size + 4 + 12;
            if (needed < minimum || needed > 256)
                throw new InvalidOperationException("Unexpected token integrity size: " + needed);

            buffer = Marshal.AllocHGlobal(needed);
            int returned = 0;
            if (!GetTokenInformation(token, TokenIntegrityLevel, buffer, needed, out returned))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "GetTokenInformation failed");
            if (returned != needed || returned < minimum)
                throw new InvalidOperationException("Unexpected token integrity result size: " + returned);

            TOKEN_MANDATORY_LABEL label = (TOKEN_MANDATORY_LABEL)Marshal.PtrToStructure(buffer, typeof(TOKEN_MANDATORY_LABEL));
            IntPtr sid = label.Label.Sid;
            if (sid == IntPtr.Zero)
                throw new InvalidOperationException("Token integrity SID is null");

            long start = buffer.ToInt64();
            long end = start + returned;
            long sidStart = sid.ToInt64();
            if (sidStart < start + IntPtr.Size + 4 || sidStart + 12 > end)
                throw new InvalidOperationException("Token integrity SID is outside the returned buffer");

            // Mandatory integrity SIDs: revision 1, one subauthority, authority 16.
            if (Marshal.ReadByte(sid, 0) != 1)
                throw new InvalidOperationException("Unexpected token integrity SID revision");
            for (int i = 2; i < 7; i++)
            {
                if (Marshal.ReadByte(sid, i) != 0)
                    throw new InvalidOperationException("Unexpected token integrity SID authority");
            }
            if (Marshal.ReadByte(sid, 7) != 16)
                throw new InvalidOperationException("Unexpected token integrity SID authority");

            IntPtr countPtr = GetSidSubAuthorityCount(sid);
            if (countPtr == IntPtr.Zero)
                throw new InvalidOperationException("Could not read token integrity SID");
            byte count = Marshal.ReadByte(countPtr);
            if (count != 1 || sidStart + 8 + 4L * count > end)
                throw new InvalidOperationException("Unexpected token integrity SID size");

            IntPtr ridPtr = GetSidSubAuthority(sid, (uint)(count - 1));
            if (ridPtr == IntPtr.Zero)
                throw new InvalidOperationException("Could not read token integrity level");
            return unchecked((uint)Marshal.ReadInt32(ridPtr));
        }
        finally
        {
            if (buffer != IntPtr.Zero) Marshal.FreeHGlobal(buffer);
            if (token != IntPtr.Zero && token != new IntPtr(-1)) CloseHandle(token);
        }
    }
}
'@
}

function Get-XLimitedStepIntegrityRid {
    if ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT) {
        if (-not ('WinMacOSExtrasTokenIntegrity' -as [type])) {
            Add-Type -TypeDefinition (Get-XLimitedStepIntegritySource) -ErrorAction Stop
        }
        return [WinMacOSExtrasTokenIntegrity]::GetIntegrityRid()
    }
    # Only the non-Windows test harness can supply a test query.
    if ($null -ne $script:XLimitedStepIntegrityTestQuery) {
        return (& $script:XLimitedStepIntegrityTestQuery)
    }
    throw 'Token integrity level is not available on this platform.'
}

function Enable-XLimitedStep {
    # Called only by Uninstall-MacOSTheme.ps1 in its -UserFileCleanup path, after
    # that script has confirmed it is not elevated. The flag lives in this module's
    # scope only; no environment variable can set it.
    [CmdletBinding()]
    param()
    $script:XLimitedStepActive = $false
    $refused = $true
    $onWindows = ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
    try {
        $refused = [bool](Test-XAdmin)
        if (-not $refused -and $onWindows) {
            $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
            $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
            $refused = $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator) -or
                $identity.IsSystem -or ($identity.User.Value -eq 'S-1-5-18')
        }
    } catch {
        # On Windows an unknown elevation state is treated as elevated.
        # The Linux test harness has no Windows token.
        $refused = $onWindows
    }
    if (-not $refused) {
        $checkIntegrity = $onWindows
        if (-not $onWindows) {
            # Non-Windows harness: check integrity only when a test query is supplied.
            $testQuery = Get-Variable -Name XLimitedStepIntegrityTestQuery -Scope Script -ValueOnly -ErrorAction SilentlyContinue
            $checkIntegrity = ($null -ne $testQuery)
        }
        if ($checkIntegrity) {
            try {
                $integrityValues = @(Get-XLimitedStepIntegrityRid -ErrorAction Stop)
                if ($integrityValues.Count -ne 1 -or $null -eq $integrityValues[0]) {
                    throw 'Unexpected token integrity result.'
                }
                $integrityRid = $integrityValues[0]
                if (-not ($integrityRid -is [uint32] -or $integrityRid -is [int32])) {
                    throw 'Unexpected token integrity result type.'
                }
                if ([long]$integrityRid -lt 0) { throw 'Unexpected token integrity level.' }
                # SECURITY_MANDATORY_HIGH_RID; System is 0x4000.
                $refused = ([long]$integrityRid -ge 0x3000)
            } catch {
                $refused = $true
            }
        }
    }
    if ($refused) {
        $script:XLimitedStepActive = $false
        throw 'Refusing to enable the non-elevated user cleanup step: the current token is elevated or its elevation could not be determined.'
    }
    $script:XLimitedStepActive = $true
}

function Test-XDeferUserDelete {
    # Only Enable-XLimitedStep sets this module-scoped flag.
    if ($script:XLimitedStepActive) { return $false }
    return (Test-XElevatedProcess)
}


function Test-XPathUnderKitRoot {
    param([string]$Path)
    try {
        $full = [System.IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($Path))
        $root = [System.IO.Path]::GetFullPath($script:Root).TrimEnd([char]'\', [char]'/')
        return $full.StartsWith($root + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase) -or
            $full.StartsWith($root + '\', [System.StringComparison]::OrdinalIgnoreCase)
    } catch {
        return $false
    }
}

function Invoke-XLimitedUserStep {
    param([ValidateSet('All', 'CmdShortcuts')][string]$Scope = 'All')
    $taskName = 'Win11MacOS Limited User Step ' + [guid]::NewGuid().ToString('N')
    $registered = $false
    try {
        $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $self = Join-Path $script:Root 'scripts\Uninstall-MacOSTheme.ps1'
        Assert-WinMacOSNoReparsePoint -Path $self -ErrorAction Stop
        $arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$self`" -UserFileCleanup -UserCleanupScope $Scope"
        $action = New-ScheduledTaskAction -Execute $psExe -Argument $arguments -ErrorAction Stop
        $principal = New-ScheduledTaskPrincipal -UserId $sid -LogonType Interactive -RunLevel Limited -ErrorAction Stop
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -ErrorAction Stop
        Register-ScheduledTask -TaskName $taskName -TaskPath '\' -Action $action -Principal $principal -Settings $settings -ErrorAction Stop | Out-Null
        $registered = $true
        Start-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction Stop
        $deadline = (Get-Date).AddMinutes(5)
        $started = $false
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 1
            $task = Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue
            if ($null -eq $task) { break }
            $state = [string]$task.State
            if ($state -eq 'Running' -or $state -eq 'Queued') { $started = $true; continue }
            if (-not $started -and $state -eq 'Ready') {
                # Not started yet; give the scheduler a moment.
                $info = Get-ScheduledTaskInfo -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue
                if ($null -ne $info -and $info.LastRunTime -gt (Get-Date).AddYears(-1) -and $info.LastRunTime.Year -gt 2000) { $started = $true }
                continue
            }
            $info = Get-ScheduledTaskInfo -TaskName $taskName -TaskPath '\' -ErrorAction Stop
            return [int]$info.LastTaskResult
        }
        Write-XLog -Message 'The non-elevated user step did not finish in time.' -Level 'ERROR'
        return -1
    } catch {
        Write-XLog -Message "The non-elevated user step could not run: $_" -Level 'ERROR'
        return -1
    } finally {
        if ($registered) {
            Unregister-ScheduledTask -TaskName $taskName -TaskPath '\' -Confirm:$false -ErrorAction SilentlyContinue
        }
    }
}

function Restore-XFile {
    param($Entry)
    Assert-XAllowedRestore -Type 'files' -Entry $Entry
    $group = [string]$Entry.Group
    if ($group -in @('keyboard', 'keyboard-powertoys')) {
        throw "Refusing to restore a whole Keyboard Manager or PowerToys file; use Disable-XCmdShortcuts."
    }
    if ($group -eq 'hotcorners') {
        # Hot corners configuration is left as the user edited it.
        return
    }
    $current = [string]$Entry.Target
    Assert-WinMacOSNoReparsePoint -Path $current -ErrorAction Stop
    if ($Entry.Existed) {
        Assert-XBackupFile -Path ([string]$Entry.Backup)
        if (-not $Entry.Backup -or -not [System.IO.File]::Exists([string]$Entry.Backup)) {
            throw "Missing file snapshot for $current"
        }
        Ensure-XDir (Split-Path -Parent $current)
        if ([System.IO.File]::Exists($current)) {
            $fa = [System.IO.File]::GetAttributes($current)
            if (($fa -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
                [System.IO.File]::SetAttributes($current, ($fa -band (-bnot [System.IO.FileAttributes]::ReadOnly)))
            }
        }
        [System.IO.File]::Copy([string]$Entry.Backup, $current, $true)
    } elseif ([System.IO.File]::Exists($current)) {
        if (($(if ($script:XLimitedStepActive) { $false } else { try { [bool](Test-XAdmin) } catch { $false } })) -and -not (Test-XPathUnderKitRoot -Path $current)) {
            throw "Deferred deletion of user file to the non-elevated cleanup step: $current"
        }
        [System.IO.File]::SetAttributes($current, [System.IO.FileAttributes]::Normal)
        Remove-WinMacOSSafeItem -Path $current -Root (@(@(Get-WinMacOSUserDeleteRoots | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }) + @(Get-WinMacOSKitDeleteRoots)) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }) -FileOnly -ErrorAction Stop | Out-Null
    }
}

function Remove-XEmptyDirs {
    param([string]$Group = '')
    $state = Get-XBackup
    if (-not $state) { return }
    $retainKeyboard = [bool](Get-XFlag 'CmdEnabled' $false)
    $dirs = @($state.extras.dirs | Where-Object {
        $null -ne $_ -and (-not $Group -or $_.Group -eq $Group) -and
        (-not $retainKeyboard -or [string]$_.Group -notin @('keyboard', 'keyboard-powertoys'))
    } |
        Sort-Object -Property { ([string]$_.Target).Length } -Descending)
    $rejectedDirs = New-Object System.Collections.Generic.List[object]
    foreach ($d in $dirs) {
        try {
            Assert-XAllowedRestore -Type 'dirs' -Entry $d
            try {
                Assert-WinMacOSNoReparsePoint -Path ([string]$d.Target) -ErrorAction Stop
            } catch {
                $rejectedDirs.Add($d)
                $script:XDirectoryReparseFailures++
                Write-XLog -Message "Could not remove directory $($d.Target): $_" -Level 'ERROR'
                continue
            }
            if (($(if ($script:XLimitedStepActive) { $false } else { try { [bool](Test-XAdmin) } catch { $false } })) -and -not (Test-XPathUnderKitRoot -Path ([string]$d.Target)) -and
                [System.IO.Directory]::Exists([string]$d.Target)) {
                # Leave user-folder directories for the non-elevated cleanup step.
                $rejectedDirs.Add($d)
                continue
            }
            if ([System.IO.Directory]::Exists([string]$d.Target) -and
                @([System.IO.Directory]::GetFileSystemEntries([string]$d.Target)).Count -eq 0) {
                Remove-WinMacOSSafeItem -Path ([string]$d.Target) -Root (@(@(Get-WinMacOSUserDeleteRoots | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }) + @(Get-WinMacOSKitDeleteRoots)) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }) -ErrorAction Stop | Out-Null
            }
        } catch {
            Write-XLog -Message "Could not remove empty directory $($d.Target): $_" -Level 'WARN'
        }
    }
    $state = Get-XBackup
    $rejectedTargets = @($rejectedDirs | ForEach-Object { [string]$_.Target + '|' + [string]$_.Group })
    $state.extras.dirs = @($state.extras.dirs | Where-Object {
        if ($null -eq $_) { $false }
        else {
            ($rejectedTargets -contains ([string]$_.Target + '|' + [string]$_.Group)) -or
            ($Group -and $_.Group -ne $Group) -or
            ($retainKeyboard -and [string]$_.Group -in @('keyboard', 'keyboard-powertoys'))
        }
    })
    Save-BackupState -State $state
}

function Copy-XFile {
    param([string]$Source, [string]$Destination, [string]$Group)
    Save-XFile -Path $Destination -Group $Group
    Ensure-XDir (Split-Path -Parent $Destination)
    if ([System.IO.File]::Exists($Destination)) {
        $s1 = (Get-FileHash -LiteralPath $Source -Algorithm SHA256).Hash
        $s2 = (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash
        if ($s1 -eq $s2) { return }
    }
    $tmp = Join-Path (Split-Path -Parent $Destination) ('.' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [System.IO.File]::Copy($Source, $tmp, $false)
        Move-Item -LiteralPath $tmp -Destination $Destination -Force -ErrorAction Stop
    } finally {
        if ([System.IO.File]::Exists($tmp)) { [System.IO.File]::Delete($tmp) }
    }
    Write-XLog -Message "Staged config: $Destination"
}

function Get-XFlag {
    param([string]$Name, $Default = $null)
    $s = Get-XBackup
    if (-not $s) { return $Default }
    $p = $s.extras.flags.PSObject.Properties[$Name]
    if ($null -ne $p) { return $p.Value }
    return $Default
}

function Set-XFlag {
    param([string]$Name, $Value)
    $s = Get-XBackup -Create
    Set-XP -Object $s.extras.flags -Name $Name -Value $Value
    Save-BackupState -State $s
}

function Test-XAdmin {
    $id = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object System.Security.Principal.WindowsPrincipal($id)).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Stop-XProcess {
    param([string[]]$Names)
    foreach ($n in $Names) {
        foreach ($p in @(Get-Process -Name $n -ErrorAction SilentlyContinue)) {
            try {
                $null = $p.Handle
                $path = ''
                $started = $null
                try { $path = [string]$p.Path } catch {}
                try { $started = $p.StartTime } catch {}
                Stop-WinMacOSVerifiedProcess -ProcessId $p.Id -ExpectedPath $path -ExpectedStartTime $started -Process $p
            } catch {
                Write-XLog -Message ("Could not stop " + $n + ": " + $_) -Level 'WARN'
            }
        }
    }
}

function Join-XPath {
    param([string]$Base, [string]$Child)
    if (-not $Base) { return $null }
    return (Join-Path $Base $Child)
}

function Find-XExecutable {
    param([string[]]$Candidates, [string]$DisplayName, [string]$ExeName)
    foreach ($c in $Candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf -ErrorAction SilentlyContinue)) { return $c }
    }
    foreach ($u in @(
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    )) {
        foreach ($item in @(Get-ChildItem -LiteralPath $u -ErrorAction SilentlyContinue)) {
            try {
                $props = Get-ItemProperty -LiteralPath $item.PSPath -ErrorAction Stop
                $dn = Get-XP $props 'DisplayName'
                if (-not $dn -or [string]$dn -notlike "$DisplayName*") { continue }
                $dirs = @()
                $loc = Get-XP $props 'InstallLocation'
                if ($loc) { $dirs += [string]$loc }
                $icon = Get-XP $props 'DisplayIcon'
                if ($icon) {
                    $clean = ([string]$icon -replace ',\s*-?\d+$', '').Trim().Trim('"')
                    $parent = Split-Path -Parent $clean -ErrorAction SilentlyContinue
                    if ($parent) { $dirs += $parent }
                }
                foreach ($d in $dirs) {
                    foreach ($rel in @($ExeName, "ImageGlass\$ExeName", "bin\$ExeName")) {
                        $c = Join-Path $d $rel
                        if (Test-Path -LiteralPath $c -PathType Leaf -ErrorAction SilentlyContinue) { return $c }
                    }
                }
            } catch {}
        }
    }
    return $null
}

function Get-XAppx {
    param([string]$Name)
    try {
        return @(Get-AppxPackage -Name $Name -ErrorAction SilentlyContinue | Sort-Object Version -Descending) | Select-Object -First 1
    } catch { return $null }
}

function Get-XDittoExe {
    $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    return (Find-XExecutable -DisplayName 'Ditto' -ExeName 'Ditto.exe' -Candidates @(
        (Join-XPath $env:ProgramFiles 'Ditto\Ditto.exe'),
        (Join-XPath $pf86 'Ditto\Ditto.exe'),
        (Join-XPath $env:LOCALAPPDATA 'Programs\Ditto\Ditto.exe')
    ))
}

function Get-XLocalSendExe {
    $candidates = @()
    $pkg = Get-XAppx -Name '11157TienDoNam.LocalSend'
    if ($pkg -and $pkg.InstallLocation) { $candidates += (Join-Path $pkg.InstallLocation 'localsend_app.exe') }
    $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    $candidates += @(
        (Join-XPath $env:LOCALAPPDATA 'Programs\LocalSend\localsend_app.exe'),
        (Join-XPath $env:ProgramFiles 'LocalSend\localsend_app.exe'),
        (Join-XPath $pf86 'LocalSend\localsend_app.exe')
    )
    $found = Find-XExecutable -DisplayName 'LocalSend' -ExeName 'localsend_app.exe' -Candidates $candidates
    if ($found) { return $found }
    try {
        foreach ($p in @(Get-Process -Name 'localsend_app' -ErrorAction SilentlyContinue)) {
            if ($p.Path -and (Test-Path -LiteralPath $p.Path -PathType Leaf)) { return $p.Path }
        }
    } catch {}
    return $null
}

function Set-XAutostart {
    param([string]$Name, [string]$Command, [string]$Group)
    Set-XValue -Path 'HKCU\Software\Microsoft\Windows\CurrentVersion\Run' -Name $Name -Kind 'String' -Data $Command -Group $Group
}

function New-XStartShortcut {
    param([string]$Name, [string]$Script, [string]$Description)
    $dir = Join-Path ([Environment]::GetFolderPath('Programs')) 'Win11 macOS'
    $lnk = Join-Path $dir "$Name.lnk"
    Save-XFile -Path $lnk -Group 'shortcuts'
    Ensure-XDir $dir
    $wsh = New-Object -ComObject WScript.Shell
    $s = $wsh.CreateShortcut($lnk)
    $s.TargetPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $s.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $script:Root "scripts\$Script") + '"'
    $s.Description = $Description
    $s.Save()
}

function Start-XUserApp {
    param([string]$Target, [string]$Arguments = '')
    try {
        if ($Arguments) {
            Start-Process -FilePath $Target -ArgumentList $Arguments -ErrorAction Stop
        } else {
            Start-Process -FilePath $Target -ErrorAction Stop
        }
    } catch {
        Write-XLog -Message "Could not start $Target : $_" -Level 'WARN'
    }
}

# --- LocalSend firewall ---
function Set-XLocalSendFirewall {
    $exe = Get-XLocalSendExe
    if (-not $exe) {
        Write-XLog -Message 'LocalSend localsend_app.exe not found; skipping LocalSend firewall rules.' -Level 'WARN'
        return
    }
    if (-not (Test-XAdmin)) {
        Write-XLog -Message 'Access denied: administrator elevation is required to add LocalSend firewall rules. Run Apply-MacOSTheme.ps1 as administrator.' -Level 'WARN'
        return
    }
    try {
        # Capture one consistent view before changing either protocol.
        $allRules = @(Get-NetFirewallRule -PolicyStore PersistentStore -ErrorAction Stop)
        $appFilters = @(Get-NetFirewallApplicationFilter -PolicyStore PersistentStore -ErrorAction Stop)
        $appRuleNames = @{}
        foreach ($filter in $appFilters) {
            if ($null -ne $filter -and $filter.Program -and [string]$filter.Program -eq $exe) {
                $appRuleNames[[string]$filter.InstanceID] = $true
            }
        }
    } catch {
        Write-XLog -Message "Could not inspect existing LocalSend firewall rules; no firewall rules were changed: $_" -Level 'ERROR'
        return
    }

    foreach ($proto in @('TCP', 'UDP')) {
        $name = "Win11MacOS-LocalSend-$proto-53317"
        try {
            $state = Get-XBackup -Create
            $entry = Find-XEntry -State $state -List 'firewall' -Target $name
            $existing = @($allRules | Where-Object { $null -ne $_ -and [string]$_.Name -eq $name })
            if ($null -eq $entry) {
                $prior = @()
                # Record prior state, including any LocalSend rules that the app itself created.
                foreach ($rule in $allRules) {
                    if ($null -eq $rule) { continue }
                    $isSame = ([string]$rule.Name -eq $name)
                    $isApp = $appRuleNames.ContainsKey([string]$rule.Name)
                    if ($isSame -or $isApp) {
                        $prior += [PSCustomObject]@{
                            Name = [string]$rule.Name; DisplayName = [string]$rule.DisplayName
                            Enabled = [string]$rule.Enabled; Direction = [string]$rule.Direction
                            Action = [string]$rule.Action; Profile = [string]$rule.Profile
                        }
                    }
                }
                Add-XEntry -State $state -List 'firewall' -Entry ([PSCustomObject]@{
                    Target = $name; Owned = ($existing.Count -eq 0); Existed = ($existing.Count -gt 0)
                    Protocol = $proto; Program = $exe; Prior = @($prior)
                })
                $entry = Find-XEntry -State (Get-XBackup) -List 'firewall' -Target $name
            }
            if (-not $entry.Owned) {
                Write-XLog -Message "Skipping pre-existing firewall rule $name." -Level 'WARN'
                continue
            }
            if ($existing.Count -gt 0) {
                Set-NetFirewallRule -PolicyStore PersistentStore -Name $name -Direction Inbound -Action Allow -Enabled True -Protocol $proto -LocalPort 53317 -Program $exe -Profile Private -ErrorAction Stop
            } else {
                New-NetFirewallRule -PolicyStore PersistentStore -Name $name -DisplayName "Win11 macOS LocalSend ($proto 53317, Private)" -Group 'Win11MacOS' -Direction Inbound -Action Allow -Enabled True -Protocol $proto -LocalPort 53317 -Program $exe -Profile Private -ErrorAction Stop | Out-Null
            }
            Write-XLog -Message "LocalSend firewall rule active: $proto 53317, Private profile, $exe"
        } catch {
            Write-XLog -Message "Could not configure LocalSend $proto firewall rule: $_" -Level 'WARN'
        }
    }
}

# --- Natural scrolling ---
function Test-XAccessDenied {
    param($ErrorRecord)
    $e = $ErrorRecord.Exception
    while ($null -ne $e) {
        if ($e -is [System.UnauthorizedAccessException] -or $e -is [System.Security.SecurityException]) { return $true }
        if ($e.Message -match '(?i)access.*denied|requested registry access is not allowed|unauthorized') { return $true }
        $e = $e.InnerException
    }
    return $false
}

function Set-XNaturalScrolling {
    $changed = 0
    $denied = @()
    if (Test-XAdmin) {
    $root = Get-XHive $script:XHidKey
    try {
        $hid = $root.Hive.OpenSubKey($root.Sub, $false)
        if ($null -ne $hid) {
            try {
                foreach ($device in $hid.GetSubKeyNames()) {
                    $dk = $null
                    try {
                        $dk = $hid.OpenSubKey($device, $false)
                        if ($null -eq $dk) { continue }
                        foreach ($instance in $dk.GetSubKeyNames()) {
                            $path = "HKLM\SYSTEM\CurrentControlSet\Enum\HID\$device\$instance\Device Parameters"
                            try {
                                $v = Read-XValue -Path $path -Name 'FlipFlopWheel'
                                if (-not $v.Exists) { continue }
                                Set-XValue -Path $path -Name 'FlipFlopWheel' -Kind 'DWord' -Data 1 -Group 'scroll'
                                $changed++
                            } catch {
                                if (Test-XAccessDenied $_) {
                                    $denied += $path
                                    Write-XLog -Message "Access denied changing FlipFlopWheel at $path. Administrator rights or ownership of this device key may be required; the kit does not change registry ownership." -Level 'WARN'
                                } else {
                                    Write-XLog -Message ("Could not change FlipFlopWheel at " + $path + ": " + $_) -Level 'WARN'
                                }
                            }
                        }
                    } catch {
                        Write-XLog -Message ("Could not inspect HID device " + $device + ": " + $_) -Level 'WARN'
                    } finally {
                        if ($null -ne $dk) { $dk.Dispose() }
                    }
                }
            } finally { $hid.Dispose() }
        }
    } catch {
        Write-XLog -Message "Could not enumerate HID devices: $_" -Level 'WARN'
    } finally { $root.Hive.Dispose() }

    } else {
        Write-XLog -Message 'Skipping HID FlipFlopWheel changes: administrator elevation is required. Run Apply-MacOSTheme.ps1 as administrator.' -Level 'WARN'
    }

    # Precision touchpad scrolling direction (REG_DWORD):
    #   0x00000000 = "Down motion scrolls up"   (Windows default)
    #   0xFFFFFFFF = "Down motion scrolls down" (requested by this kit)
    # Microsoft's touchpad tuning guidelines describe 0 as the default and the
    # reversed direction as non-zero. Signed -1 represents DWORD 0xFFFFFFFF.
    try {
        Set-XValue -Path 'HKCU\Software\Microsoft\Windows\CurrentVersion\PrecisionTouchPad' -Name 'ScrollDirection' -Kind 'DWord' -Data (-1) -Group 'scroll' -RemoveEmptyKey
        Write-XLog -Message 'Precision touchpad ScrollDirection set to 0xFFFFFFFF (Down motion scrolls down).'
    } catch {
        Write-XLog -Message "Could not set precision touchpad ScrollDirection: $_" -Level 'WARN'
    }
    Write-XLog -Message "Natural scrolling: $changed mouse/HID device setting(s) set; $($denied.Count) denied. A sign-out or unplugging and reconnecting the device may be needed."
}

# --- Ditto ---
function Set-XDitto {
    $exe = Get-XDittoExe
    $src = Get-XSource 'ditto\ditto-settings.json'
    if (-not $exe) {
        Write-XLog -Message 'Ditto.exe not found; skipping Ditto configuration and auto-start.' -Level 'WARN'
        return
    }

    $reg = $script:XDittoKey
    $ps = 'HKCU:\Software\Ditto'
    $exclusionsApplied = $false
    $dittoWasRunning = (@(Get-Process -Name 'Ditto' -ErrorAction SilentlyContinue).Count -gt 0)
    try {
    $entries = @()
    if ($src) {
        $doc = Read-XJson $src
        $keyName = [string](Get-XP $doc 'registryKey' 'HKCU\Software\Ditto')
        if ((Convert-XRegPath $keyName) -ne 'HKCU\Software\Ditto') {
            throw "Unexpected Ditto registry key in frontend config: $keyName"
        }
        $configValues = Get-XP $doc 'values' @()
        foreach ($item in $configValues) {
            if ($null -eq $item) { continue }
            $name = [string](Get-XP $item 'name')
            $type = [string](Get-XP $item 'type')
            $data = Get-XP $item 'data'
            if (-not $name) { throw 'Ditto config contains a value without a name.' }
            switch -Regex ($type) {
                '^(REG_DWORD|DWord)$' {
                    $kind = 'DWord'
                    $l = [long]$data
                    if ($l -gt [int]::MaxValue) { $l = [BitConverter]::ToInt32([BitConverter]::GetBytes([uint32]$l), 0) }
                    $data = [int]$l
                }
                '^(REG_QWORD|QWord)$' { $kind = 'QWord'; $data = [long]$data }
                '^(REG_SZ|String)$' { $kind = 'String'; $data = [string]$data }
                '^(REG_EXPAND_SZ|ExpandString)$' { $kind = 'ExpandString'; $data = [string]$data }
                default { throw "Unsupported Ditto value type for $($name): $type" }
            }
            if ($script:XDittoValues -notcontains $name) {
                throw "Unsupported Ditto setting: $name"
            }
            $entries += [PSCustomObject]@{ Name = $name; Kind = $kind; Data = $data }
        }
    }

    if ($entries.Count -gt 0) {
        Stop-XProcess -Names @('Ditto')
        # Export a full backup as well; restoration itself is per value.
        if (-not (Get-XFlag 'DittoExportRecorded' $false)) {
            $exists = Test-Path -LiteralPath $ps
            if ($exists) {
                Protect-WinMacOSBackupDirectory
                Ensure-XDir $script:Bak
                $export = Join-Path $script:Bak 'ditto-original.reg'
                $old = $ErrorActionPreference
                try {
                    $ErrorActionPreference = 'Continue'
                    & reg.exe export $reg $export /y 2>&1 | Out-Null
                    $code = $LASTEXITCODE
                } finally { $ErrorActionPreference = $old }
                if ($code -ne 0 -or -not (Test-Path -LiteralPath $export)) {
                    throw "Could not export Ditto settings (exit=$code); Ditto settings were not changed."
                }
            }
            Set-XFlag 'DittoKeyExisted' ([bool]$exists)
            Set-XFlag 'DittoExportRecorded' $true
        }
        # Resolve the separator and merge exclusions before recording or writing anything.
        $separator = Get-XDittoSeparator
        $sepEntry = @($entries | Where-Object { $_.Name -eq 'CopyAppSeparator' })
        $kitSeparator = ';'
        if ($sepEntry.Count -gt 0 -and -not [string]::IsNullOrEmpty([string]$sepEntry[0].Data)) {
            $kitSeparator = [string]$sepEntry[0].Data
        }
        $userSeparator = Read-XValue -Path $reg -Name 'CopyAppSeparator'
        if (-not $userSeparator.Exists -and $sepEntry.Count -gt 0) {
            $separator = $kitSeparator
        }
        # Keep an existing user separator instead of changing how stored entries are parsed.
        $entries = @($entries | Where-Object {
            $_.Name -ne 'CopyAppSeparator' -or -not $userSeparator.Exists
        })

        $exclusionRecord = $null
        foreach ($e in $entries) {
            if ($e.Name -eq 'CopyAppExclude') {
                $existing = Read-XValue -Path $reg -Name 'CopyAppExclude'
                $existingText = ''
                if ($existing.Exists) { $existingText = [string]$existing.Data }
                $merge = Merge-XDittoExclusions -Existing $existingText -Kit ([string]$e.Data) -Separator $separator -KitSeparator $kitSeparator
                $previous = Get-XFlag 'DittoExclusions' $null
                $allAdded = @()
                if ($null -ne $previous) {
                    $allAdded = @($previous.Added | Where-Object { $null -ne $_ })
                }
                foreach ($a in @($merge.Added)) {
                    if ($null -ne $a -and $allAdded -notcontains $a) { $allAdded += [string]$a }
                }
                $e.Data = [string]$merge.Value
                $exclusionRecord = [PSCustomObject]@{
                    Added = @($allAdded)
                    Applied = [string]$merge.Value
                    Separator = $separator
                }
            }
        }

        foreach ($e in $entries) { Save-XValue -Path $reg -Name $e.Name -Group 'ditto' }
        if ($null -ne $exclusionRecord) { Set-XFlag 'DittoExclusions' $exclusionRecord }
        if (-not (Test-Path -LiteralPath $ps)) {
            New-Item -Path $ps -Force -ErrorAction Stop | Out-Null
        }
        foreach ($e in $entries) {
            $current = Read-XValue -Path $reg -Name $e.Name
            if ($current.Exists) {
                if ($current.Kind -eq $e.Kind) {
                    Set-ItemProperty -LiteralPath $ps -Name $e.Name -Value $e.Data -Force -ErrorAction Stop
                } else {
                    # -Force replaces an existing value whose registry type differs.
                    New-ItemProperty -LiteralPath $ps -Name $e.Name -Value $e.Data -PropertyType $e.Kind -Force -ErrorAction Stop | Out-Null
                }
            } else {
                New-ItemProperty -LiteralPath $ps -Name $e.Name -Value $e.Data -PropertyType $e.Kind -Force -ErrorAction Stop | Out-Null
            }
        }
        if ($null -ne $exclusionRecord) {
            $verified = Read-XValue -Path $reg -Name 'CopyAppExclude'
            if (-not $verified.Exists -or [string]$verified.Data -cne [string]$exclusionRecord.Applied) {
                throw 'Ditto exclusion list could not be verified after writing.'
            }
            $exclusionsApplied = $true
        }
        Write-XLog -Message "Applied $($entries.Count) Ditto settings to $reg."
        foreach ($ini in @((Join-Path (Split-Path -Parent $exe) 'Ditto.Settings'), (Join-Path $env:APPDATA 'Ditto\Ditto.Settings'), (Join-Path (Split-Path -Parent $exe) 'portable'))) {
            if (Test-Path -LiteralPath $ini) {
                Write-XLog -Message "Ditto portable settings indicator exists: $ini. This Ditto installation may use portable settings instead of the registry; the file was left unchanged." -Level 'WARN'
            }
        }
    }

    } catch {
        $exclusionsApplied = $false
        Write-XLog -Message "Ditto configuration failed: $_" -Level 'ERROR'
    }

    if (-not $exclusionsApplied) {
        Write-XLog -Message 'Ditto exclusions were not applied; skipping Ditto auto-start and launch.' -Level 'WARN'
        # If an earlier run enabled the kit's auto-start, revert that auto-start entry.
        try {
            $s = Get-XBackup
            if ($s) {
                $runEntry = Find-XEntry -State $s -List 'values' -Target "$($script:XRunKey)|Ditto"
                if ($null -ne $runEntry) { Restore-XValue -Entry $runEntry }
            }
        } catch {
            Write-XLog -Message "Could not revert Ditto auto-start: $_" -Level 'ERROR'
        }
        if ($dittoWasRunning) {
            try {
                if (@(Get-Process -Name 'Ditto' -ErrorAction SilentlyContinue).Count -eq 0) {
                    # Restore the user's previously running Ditto session without elevation.
                    Start-XUserApp -Target (Join-Path $env:SystemRoot 'explorer.exe') -Arguments ('"' + $exe + '"')
                    Write-XLog -Message 'Restarted Ditto, which was running before the failed configuration attempt.' -Level 'WARN'
                }
            } catch {
                Write-XLog -Message "Could not restart Ditto after configuration failure: $_" -Level 'ERROR'
            }
        }
        return
    }

    try {
        # Ditto itself reads the Run value named Ditto to determine whether it starts at login.
        Set-XAutostart -Name 'Ditto' -Command ('"' + $exe + '"') -Group 'ditto'
        if (@(Get-Process -Name 'Ditto' -ErrorAction SilentlyContinue).Count -eq 0) {
            if (Test-XAdmin) {
                # Explorer starts the app with the unelevated interactive user's token.
                Start-XUserApp -Target (Join-Path $env:SystemRoot 'explorer.exe') -Arguments ('"' + $exe + '"')
            } else {
                Start-XUserApp -Target $exe
            }
        }
    } catch {
        Write-XLog -Message "Ditto auto-start or launch failed: $_" -Level 'ERROR'
        if ($dittoWasRunning) {
            try {
                if (@(Get-Process -Name 'Ditto' -ErrorAction SilentlyContinue).Count -eq 0) {
                    Start-XUserApp -Target (Join-Path $env:SystemRoot 'explorer.exe') -Arguments ('"' + $exe + '"')
                    Write-XLog -Message 'Restarted Ditto, which was running before the failed configuration attempt.' -Level 'WARN'
                }
            } catch {
                Write-XLog -Message "Could not restart Ditto after configuration failure: $_" -Level 'ERROR'
            }
        }
    }
}

# --- Mica For Everyone 2.x ---
function Set-XMica {
    $pkg = @(Get-AppxPackage -Name '*MicaForEveryone*' -ErrorAction SilentlyContinue |
        Where-Object { [version]$_.Version -ge [version]'2.0' -and $_.PackageFamilyName } |
        Sort-Object Version -Descending) | Select-Object -First 1
    $src = Get-XSource 'micaforeveryone\default.json'
    if (-not $pkg) {
        Write-XLog -Message 'Mica For Everyone 2.x package not found; skipping its configuration and auto-start.' -Level 'WARN'
        return
    }
    $family = [string]$pkg.PackageFamilyName
    # MicaForEveryone.App/Services/PackagedSettingsService.cs:
    # Microsoft.Windows.Storage.ApplicationData.GetDefault().LocalPath + settings.json.
    # LocalPath of a packaged Windows App SDK app is ...\Packages\<family>\LocalState.
    $dest = Join-Path $env:LOCALAPPDATA "Packages\$family\LocalState\settings.json"

    if ($src) {
        $doc = Read-XJson $src
        if ($null -eq (Get-XP $doc 'rules')) {
            throw "Invalid Mica For Everyone 2.x configuration (missing rules): $src"
        }
        Stop-XProcess -Names @('MicaForEveryone.App')
        Copy-XFile -Source $src -Destination $dest -Group 'mica'
    }

    $appId = 'App'
    try {
        $manifest = Get-AppxPackageManifest -Package $pkg -ErrorAction Stop
        $apps = @($manifest.Package.Applications.Application)
        if ($apps.Count -gt 0 -and $apps[0].Id) { $appId = [string]$apps[0].Id }
    } catch {}
    $explorer = Join-Path $env:SystemRoot 'explorer.exe'
    $appArgs = "shell:AppsFolder\$family!$appId"

    # Avoid launching Mica twice if its own startup task was already enabled.
    $nativeStartup = Read-XValue -Path "HKCU\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData\$family\MicaForEveryone2" -Name 'State'
    if ($nativeStartup.Exists -and ([int]$nativeStartup.Data -in @(2, 4))) {
        Write-XLog -Message 'Mica For Everyone already starts through its built-in startup task.'
    } else {
        Set-XAutostart -Name 'Win11MacOS-MicaForEveryone' -Command ('"' + $explorer + '" ' + $appArgs) -Group 'mica'
    }
    if (@(Get-Process -Name 'MicaForEveryone.App' -ErrorAction SilentlyContinue).Count -eq 0) {
        Start-XUserApp -Target $explorer -Arguments $appArgs
    }
}

# --- ImageGlass ---
function Get-XImageGlass {
    $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    $pkg = Get-XAppx -Name 'DuongDieuPhap.ImageGlass'
    if ($pkg -and $pkg.InstallLocation) {
        foreach ($rel in @('ImageGlass\ImageGlass.exe', 'ImageGlass.exe')) {
            $p = Join-Path $pkg.InstallLocation $rel
            if (Test-Path -LiteralPath $p -PathType Leaf) {
                return [PSCustomObject]@{ Exe = $p; Package = $pkg; Packaged = $true }
            }
        }
    }
    $exe = Find-XExecutable -DisplayName 'ImageGlass' -ExeName 'ImageGlass.exe' -Candidates @(
        (Join-XPath $env:ProgramFiles 'ImageGlass\ImageGlass.exe'),
        (Join-XPath $env:ProgramFiles 'ImageGlass\ImageGlass\ImageGlass.exe'),
        (Join-XPath $pf86 'ImageGlass\ImageGlass.exe'),
        (Join-XPath $env:LOCALAPPDATA 'Programs\ImageGlass\ImageGlass.exe')
    )
    if ($exe) { return [PSCustomObject]@{ Exe = $exe; Package = $null; Packaged = $false } }
    return $null
}

function Copy-XImageGlassConfig {
    # ImageGlass 10 MSIX reads the package's LocalCache first.
    # Unpackaged ImageGlass 9 uses %LOCALAPPDATA%\ImageGlass.
    $ig = Get-XImageGlass
    if ($ig -and $ig.Packaged) {
        $family = [string](Get-XP $ig.Package 'PackageFamilyName' '')
        if ([string]::IsNullOrWhiteSpace($family)) {
            Write-XLog -Message 'ImageGlass package family name not found; skipping ImageGlass configuration.' -Level 'WARN'
            return
        }
        $destRoot = Join-Path $env:LOCALAPPDATA "Packages\$family\LocalCache\Local\ImageGlass"
    } else {
        $destRoot = Join-Path $env:LOCALAPPDATA 'ImageGlass'
    }
    $src = Get-XSource 'imageglass\igconfig.json'
    if ($src) {
        Copy-XFile -Source $src -Destination (Join-Path $destRoot 'igconfig.json') -Group 'imageglass'
    }
    $themes = Get-XSource 'imageglass\Themes' -Quiet
    if ($themes) {
        $base = (Get-Item -LiteralPath $themes -Force).FullName.TrimEnd('\', '/')
        foreach ($f in @(Get-ChildItem -LiteralPath $themes -Recurse -File -Force)) {
            $rel = $f.FullName.Substring($base.Length + 1)
            Copy-XFile -Source $f.FullName -Destination (Join-Path (Join-Path $destRoot 'Themes') $rel) -Group 'imageglass'
        }
    }
}

function Save-XImageExtension {
    param([string]$Extension)
    Save-XRegistryTree -Path "HKCU\Software\Classes\$Extension" -Group 'imageglass'
    $prog = 'ImageGlass.AssocFile.' + $Extension.TrimStart('.').ToUpperInvariant()
    Save-XRegistryTree -Path "HKCU\Software\Classes\$prog" -Group 'imageglass'
}

function Get-XImageGlassAlias {
    # App execution aliases are stored under the user's WindowsApps folder.
    $alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\ImageGlass.exe'
    try {
        $item = Get-Item -LiteralPath $alias -Force -ErrorAction Stop
        if ($item -and -not $item.PSIsContainer) {
            # The Microsoft.WindowsApps alias must belong to ImageGlass. If Windows
            # exposes its target, verify that target before launching it.
            foreach ($property in @('Target')) {
                $p = $item.PSObject.Properties[$property]
                if ($null -ne $p -and $null -ne $p.Value) {
                    foreach ($t in @($p.Value)) {
                        if ($t -and [string]$t -notmatch '(?i)ImageGlass') {
                            Write-XLog -Message "Ignoring execution alias that does not belong to ImageGlass: $alias" -Level 'WARN'
                            return $null
                        }
                    }
                }
            }
            return $alias
        }
    } catch {}
    return $null
}

function Get-XEffectiveProgId {
    param([string]$Extension)
    try {
        if (-not ('WinMacOSAssociation' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class WinMacOSAssociation {
    [DllImport("shlwapi.dll", CharSet = CharSet.Unicode)]
    public static extern uint AssocQueryString(uint flags, uint str, string assoc, string extra, StringBuilder output, ref uint count);
    [DllImport("shell32.dll")]
    public static extern void SHChangeNotify(uint eventId, uint flags, IntPtr item1, IntPtr item2);
}
'@ -ErrorAction Stop
        }
        [WinMacOSAssociation]::SHChangeNotify(0x08000000, 0, [IntPtr]::Zero, [IntPtr]::Zero)
        $sb = New-Object System.Text.StringBuilder 1024
        [uint32]$count = 1024
        # ASSOCSTR_PROGID = 20
        $hr = [WinMacOSAssociation]::AssocQueryString(0, 20, $Extension, $null, $sb, [ref]$count)
        if ($hr -eq 0) { return $sb.ToString() }
    } catch {
        Write-XLog -Message "Could not query effective association for $($Extension): $_" -Level 'WARN'
    }
    return $null
}

function Set-XImageGlass {
    $extensions = @($script:XImageExtensions)
    $ig = Get-XImageGlass
    Stop-XProcess -Names @('ImageGlass')
    Copy-XImageGlassConfig
    if (-not $ig) {
        Write-XLog -Message 'ImageGlass.exe not found; skipping image associations.' -Level 'WARN'
        return
    }

    $alias = $null
    if ($ig.Packaged) {
        $alias = Get-XImageGlassAlias
        if ([string]::IsNullOrWhiteSpace([string]$alias)) {
            Write-XLog -Message 'ImageGlass app execution alias not found; skipping ImageGlass file association registration.' -Level 'WARN'
            return
        }
    } elseif ([string]::IsNullOrWhiteSpace([string]$ig.Exe)) {
        Write-XLog -Message 'ImageGlass executable path is empty; skipping ImageGlass file association registration.' -Level 'WARN'
        return
    }

    # Snapshot every requested extension before changing any association.
    foreach ($ext in $extensions) { Save-XImageExtension -Extension $ext }
    Save-XRegistryTree -Path 'HKCU\Software\ImageGlass' -Group 'imageglass'
    Save-XRegistryTree -Path 'HKCU\Software\Classes\imageglass' -Group 'imageglass'
    Save-XValue -Path "HKCU\$($script:XRegisteredApps)" -Name 'ImageGlass' -Group 'imageglass' -RemoveEmptyKey

    # Register ImageGlass as an available viewer without changing the current association.
    # Default app choices made by the user in Windows Settings remain unchanged.
    $cap = "HKCU\$($script:XImageCapabilities)"
    $appKey = Read-XValue -Path $cap -Name 'ApplicationName'
    if (-not $appKey.Exists) {
        Write-XValue -Path $cap -Name 'ApplicationName' -Kind 'String' -Data 'ImageGlass'
    }
    if (-not (Read-XValue -Path $cap -Name 'ApplicationDescription').Exists) {
        Write-XValue -Path $cap -Name 'ApplicationDescription' -Kind 'String' -Data 'ImageGlass image viewer'
    }
    Write-XValue -Path "HKCU\$($script:XRegisteredApps)" -Name 'ImageGlass' -Kind 'String' -Data $script:XImageCapabilities

    $needsSettings = $false
    foreach ($ext in $extensions) {
        $prog = 'ImageGlass.AssocFile.' + $ext.TrimStart('.').ToUpperInvariant()
        $progPath = "HKCU\Software\Classes\$prog"
        $openTarget = [string]$ig.Exe
        if ($ig.Packaged -and $alias) { $openTarget = [string]$alias }
        if (-not $ig.Packaged -or $alias) {
            if (-not (Read-XValue -Path $progPath -Name '').Exists) {
                Write-XValue -Path $progPath -Name '' -Kind 'String' -Data ("ImageGlass " + $ext.TrimStart('.').ToUpperInvariant() + ' File')
            }
            if (-not (Read-XValue -Path "$progPath\DefaultIcon" -Name '').Exists) {
                Write-XValue -Path "$progPath\DefaultIcon" -Name '' -Kind 'String' -Data ('"' + $ig.Exe + '",0')
            }
            Write-XValue -Path "$progPath\shell\open\command" -Name '' -Kind 'String' -Data ('"' + $openTarget + '" "%1"')
        }
        Write-XValue -Path "$cap\FileAssociations" -Name $ext -Kind 'String' -Data $prog
        Write-XValue -Path "HKCU\Software\Classes\$ext\OpenWithProgids" -Name $prog -Kind 'String' -Data ''

        $effective = Get-XEffectiveProgId -Extension $ext
        $isImageGlass = ($effective -eq $prog -or $effective -eq 'ImageGlass')
        if (-not $isImageGlass -and $effective) {
            $effectiveCommand = Read-XValue -Path "HKCU\Software\Classes\$effective\shell\open\command" -Name ''
            if ($effectiveCommand.Exists -and [string]$effectiveCommand.Data -match '(?i)\\ImageGlass(?:\.exe|\b)') {
                $isImageGlass = $true
            }
        }
        if (-not $isImageGlass) {
            $needsSettings = $true
            Write-XLog -Message "Windows has not selected ImageGlass for $ext (effective ProgID: $effective)."
        }
    }

    if ($needsSettings) {
        if (-not (Get-XFlag 'ImageGlassSettingsOpened' $false)) {
            Set-XFlag 'ImageGlassSettingsOpened' $true
            try {
                Start-Process -FilePath 'ms-settings:defaultapps' -ErrorAction Stop
                Write-XLog -Message 'Opened Windows Default Apps. Windows requires the user to choose ImageGlass for protected file associations; select ImageGlass there to finish.'
            } catch {
                # Allow another attempt if Settings did not open.
                Set-XFlag 'ImageGlassSettingsOpened' $false
                Write-XLog -Message "Could not open Windows Default Apps: $_" -Level 'WARN'
            }
        }
    } else {
        Write-XLog -Message 'ImageGlass is the effective viewer for all requested image extensions.'
    }
}

# --- PowerToys Keyboard Manager (opt-in) ---
function Get-XKeyboardPath {
    return (Join-Path $env:LOCALAPPDATA 'Microsoft\PowerToys\Keyboard Manager\default.json')
}

function Get-XShortcutEntries {
    param($Document)
    if ($null -eq $Document) { return }
    $rs = Get-XP $Document 'remapShortcuts'
    if ($null -eq $rs) { return }
    $g = Get-XP $rs 'global'
    if ($null -eq $g) { return }
    foreach ($e in @($g)) {
        if ($null -ne $e) { Write-Output $e }
    }
}

function Test-XSameShortcut {
    param($A, $B)
    return (
        ([string](Get-XP $A 'originalKeys')) -eq ([string](Get-XP $B 'originalKeys')) -and
        ([string](Get-XP $A 'newRemapKeys')) -eq ([string](Get-XP $B 'newRemapKeys'))
    )
}

function New-XKeyboardDocument {
    return [PSCustomObject]@{
        remapKeys = [PSCustomObject]@{ inProcess = @() }
        remapShortcuts = [PSCustomObject]@{ global = @(); appSpecific = @() }
    }
}

function Stop-XPowerToys {
    $running = @(Get-Process -Name 'PowerToys', 'PowerToys.KeyboardManagerEngine', 'PowerToys.KeyboardManagerEditor', 'PowerToys.Settings' -ErrorAction SilentlyContinue)
    $exe = $null
    foreach ($p in $running) {
        if ($p.ProcessName -eq 'PowerToys') {
            try { if ($p.Path) { $exe = $p.Path } } catch {}
        }
    }
    if (-not $exe) {
        foreach ($c in @(
            (Join-XPath $env:ProgramFiles 'PowerToys\PowerToys.exe'),
            (Join-XPath $env:LOCALAPPDATA 'PowerToys\PowerToys.exe')
        )) {
            if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { $exe = $c; break }
        }
    }
    if ($running.Count -gt 0) {
        foreach ($p in @($running | Sort-Object { if ($_.ProcessName -eq 'PowerToys') { 0 } else { 1 } })) {
            try {
                if (-not $p.HasExited) {
                    $null = $p.Handle
                    $path = ''
                    $started = $null
                    try { $path = [string]$p.Path } catch {}
                    try { $started = $p.StartTime } catch {}
                    Stop-WinMacOSVerifiedProcess -ProcessId $p.Id -ExpectedPath $path -ExpectedStartTime $started -Process $p
                }
            } catch {
                if (-not $p.HasExited) {
                    throw "Could not stop PowerToys to reload Keyboard Manager: $_"
                }
            }
        }
    }
    return [PSCustomObject]@{ WasRunning = ($running.Count -gt 0); Exe = $exe }
}

function Start-XPowerToys {
    param($Info)
    if ($Info -and $Info.WasRunning) {
        if ($Info.Exe -and (Test-Path -LiteralPath $Info.Exe -PathType Leaf)) {
            Start-XUserApp -Target $Info.Exe
            Write-XLog -Message 'Restarted PowerToys to reload Keyboard Manager.'
        } else {
            Write-XLog -Message 'PowerToys was stopped but its executable was not found. Start PowerToys manually to reload Keyboard Manager.' -Level 'WARN'
        }
    }
}

function Enable-XCmdShortcuts {
    if ([bool](Get-XFlag 'CmdEnabled' $false)) {
        Write-XLog -Message 'Cmd-style shortcuts are already enabled; leaving Keyboard Manager and its original snapshot unchanged.'
        return
    }
    $src = Get-XSource 'powertoys\keyboardmanager\cmd-shortcuts.json'
    if (-not $src) { return }
    $doc = Read-XJson $src
    $incoming = @(Get-XShortcutEntries $doc)
    if ($incoming.Count -eq 0) {
        Write-XLog -Message 'Keyboard Manager config contains no global shortcuts; skipping.' -Level 'WARN'
        return
    }
    foreach ($e in $incoming) {
        if (-not (Get-XP $e 'originalKeys') -or -not (Get-XP $e 'newRemapKeys')) {
            throw "Invalid Keyboard Manager shortcut in $src"
        }
    }

    $path = Get-XKeyboardPath
    # Validate the existing file before taking a snapshot or stopping anything.
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        $check = Read-XJson $path
        if ($null -eq $check -or $check -isnot [System.Management.Automation.PSCustomObject]) {
            throw "Keyboard Manager file is not a JSON object: $path"
        }
    }

    $pt = Stop-XPowerToys
    try {
        $active = [bool](Get-XFlag 'CmdEnabled' $false)
        Save-XFile -Path $path -Group 'keyboard'

        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $current = Read-XJson $path
        } else {
            $current = New-XKeyboardDocument
        }
        $rs = Get-XP $current 'remapShortcuts'
        if ($null -eq $rs) {
            $rs = [PSCustomObject]@{ global = @(); appSpecific = @() }
            Set-XP -Object $current -Name 'remapShortcuts' -Value $rs
        }
        $merged = @(Get-XShortcutEntries $current)
        $added = @()
        if ($active) {
            $added = @(Get-XFlag 'CmdAdded' @()) | Where-Object { $null -ne $_ }
            $added = @($added)
        }
        foreach ($e in $incoming) {
            $original = [string](Get-XP $e 'originalKeys')
            $duplicate = @($merged | Where-Object { [string](Get-XP $_ 'originalKeys') -eq $original })
            if ($duplicate.Count -gt 0) {
                if (-not (Test-XSameShortcut $duplicate[0] $e)) {
                    Write-XLog -Message "Keeping existing Keyboard Manager remap for $original; skipped conflicting Cmd shortcut." -Level 'WARN'
                }
                continue
            }
            $merged += $e
            $added += $e
        }
        Set-XP -Object $rs -Name 'global' -Value @($merged)

        # Keyboard Manager must be enabled in PowerToys for the remaps to work.
        $ptSettings = Join-Path $env:LOCALAPPDATA 'Microsoft\PowerToys\settings.json'
        $ptFlagRecorded = Get-XFlag 'CmdPowerToys' $null
        $settings = $null
        if (Test-Path -LiteralPath $ptSettings -PathType Leaf) {
            $settings = Read-XJson $ptSettings
        }
        if ($null -eq $settings) {
            $settings = [PSCustomObject]@{ enabled = [PSCustomObject]@{} }
        }
        $enabled = Get-XP $settings 'enabled'
        if ($null -eq $enabled) {
            $enabled = [PSCustomObject]@{}
            Set-XP -Object $settings -Name 'enabled' -Value $enabled
        }
        if ($null -eq $ptFlagRecorded) {
            $prop = $enabled.PSObject.Properties['Keyboard Manager']
            $ptFlagRecorded = [PSCustomObject]@{
                FileExisted = [bool](Test-Path -LiteralPath $ptSettings -PathType Leaf)
                Existed = ($null -ne $prop)
                Value = $(if ($null -ne $prop) { $prop.Value } else { $null })
            }
        }

        # Record ownership before writing so an interrupted enable can still be disabled.
        Set-XFlag 'CmdAdded' @($added)
        Set-XFlag 'CmdPowerToys' $ptFlagRecorded
        Set-XFlag 'CmdEnabled' $true
        Save-XFile -Path $ptSettings -Group 'keyboard-powertoys'

        Write-XJson -Path $path -Data $current
        Set-XP -Object $enabled -Name 'Keyboard Manager' -Value $true
        Write-XJson -Path $ptSettings -Data $settings
        Write-XLog -Message "Cmd-style shortcuts enabled; $($added.Count) kit remapping(s) added to $path."
    } finally {
        Start-XPowerToys -Info $pt
    }
}

function Remove-XGroupFiles {
    param([string]$Group)
    $s = Get-XBackup
    if (-not $s) { return }
    $s.extras.files = @($s.extras.files | Where-Object { $null -ne $_ -and $_.Group -ne $Group })
    Save-BackupState -State $s
}

function Disable-XCmdShortcuts {
    if ($(if ($script:XLimitedStepActive) { $false } else { try { [bool](Test-XAdmin) } catch { $false } })) {
        # Keyboard Manager files live in the user's profile. Hand the whole disable
        # operation to the non-elevated step instead of deleting here.
        if (-not (Get-XBackup) -or -not [bool](Get-XFlag 'CmdEnabled' $false)) {
            Write-XLog -Message 'Cmd-style shortcuts are already disabled.'
            return
        }
        $code = Invoke-XLimitedUserStep -Scope 'CmdShortcuts'
        if ($code -ne 0 -or [bool](Get-XFlag 'CmdEnabled' $false)) {
            throw "Cmd-style shortcuts could not be disabled by the non-elevated user step (result $code). Nothing was deleted by the elevated process."
        }
        return
    }
    $s = Get-XBackup
    if (-not $s -or -not [bool](Get-XFlag 'CmdEnabled' $false)) {
        Write-XLog -Message 'Cmd-style shortcuts are already disabled.'
        return
    }
    $path = Get-XKeyboardPath
    $added = @(Get-XFlag 'CmdAdded' @()) | Where-Object { $null -ne $_ }
    $added = @($added)
    $snapshot = Find-XEntry -State $s -List 'files' -Target $path
    if ($null -eq $snapshot) { throw "Missing Keyboard Manager snapshot for $path" }
    if ([string]$snapshot.Group -ne 'keyboard') { throw "Invalid Keyboard Manager snapshot for $path" }
    Assert-XAllowedRestore -Type 'files' -Entry $snapshot
    Assert-WinMacOSNoReparsePoint -Path $path -ErrorAction Stop

    $pt = Stop-XPowerToys
    try {
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $current = Read-XJson $path
            if ($null -eq $current -or $current -isnot [System.Management.Automation.PSCustomObject]) {
                throw "Keyboard Manager file is not a JSON object: $path"
            }
            $rs = Get-XP $current 'remapShortcuts'
            $kept = @()
            foreach ($e in @(Get-XShortcutEntries $current)) {
                $remove = $false
                foreach ($a in $added) {
                    if (Test-XSameShortcut $e $a) { $remove = $true; break }
                }
                if (-not $remove) { $kept += $e }
            }
            if ($null -ne $rs) { Set-XP -Object $rs -Name 'global' -Value @($kept) }

            $delete = $false
            if (-not $snapshot.Existed) {
                # Delete a kit-created file only when no user remappings remain.
                $remaining = $false
                foreach ($top in $current.PSObject.Properties) {
                    $v = $top.Value
                    if ($top.Name -like 'remap*' -and $null -ne $v) {
                        foreach ($sub in $v.PSObject.Properties) {
                            if (@($sub.Value | Where-Object { $null -ne $_ }).Count -gt 0) { $remaining = $true }
                        }
                    } elseif ($top.Name -notlike 'remap*') {
                        # Preserve user-added settings in a kit-created file.
                        $remaining = $true
                    }
                }
                $delete = -not $remaining
            }
            if ($delete) {
                Remove-WinMacOSSafeItem -Path $path -Root @(Get-WinMacOSUserDeleteRoots | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }) -FileOnly -ErrorAction Stop | Out-Null
            } else {
                Write-XJson -Path $path -Data $current
            }
            Write-XLog -Message 'Removed the Cmd-style shortcuts and preserved other Keyboard Manager changes.'
        }

        $flag = Get-XFlag 'CmdPowerToys' $null
        $ptSettings = Join-Path $env:LOCALAPPDATA 'Microsoft\PowerToys\settings.json'
        if ($null -ne $flag) { Assert-WinMacOSNoReparsePoint -Path $ptSettings -ErrorAction Stop }
        if ($null -ne $flag -and (Test-Path -LiteralPath $ptSettings -PathType Leaf)) {
            $ptSnap = Find-XEntry -State (Get-XBackup) -List 'files' -Target $ptSettings
            $settings = Read-XJson $ptSettings
            $enabled = Get-XP $settings 'enabled'
            if ($null -ne $enabled) {
                if ($flag.Existed) {
                    Set-XP -Object $enabled -Name 'Keyboard Manager' -Value $flag.Value
                } elseif ($enabled.PSObject.Properties['Keyboard Manager']) {
                    $enabled.PSObject.Properties.Remove('Keyboard Manager')
                }
                $emptyCreated = (-not $flag.FileExisted -and
                    @($settings.PSObject.Properties).Count -eq 1 -and
                    @($enabled.PSObject.Properties).Count -eq 0)
                if ($emptyCreated) {
                    Remove-WinMacOSSafeItem -Path $ptSettings -Root @(Get-WinMacOSUserDeleteRoots | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }) -FileOnly -ErrorAction Stop | Out-Null
                } else {
                    Write-XJson -Path $ptSettings -Data $settings
                }
            }
        }

        Remove-XGroupFiles -Group 'keyboard'
        Remove-XGroupFiles -Group 'keyboard-powertoys'
        Remove-XEmptyDirs -Group 'keyboard'
        Remove-XEmptyDirs -Group 'keyboard-powertoys'
        $s = Get-XBackup
        foreach ($n in @('CmdEnabled', 'CmdAdded', 'CmdAppliedHash', 'CmdPowerToys')) {
            if ($s.extras.flags.PSObject.Properties[$n]) { $s.extras.flags.PSObject.Properties.Remove($n) }
        }
        Save-BackupState -State $s
        if ($null -ne $snapshot.Backup -and (Test-Path -LiteralPath $snapshot.Backup)) {
            try {
                Assert-XBackupFile -Path ([string]$snapshot.Backup)
                Remove-WinMacOSSafeItem -Path ([string]$snapshot.Backup) -Root @(Get-WinMacOSKitDeleteRoots) -FileOnly -ErrorAction Stop | Out-Null
            } catch {
                Write-XLog -Message "Could not remove old Keyboard Manager backup copy: $_" -Level 'WARN'
            }
        }
    } finally {
        Start-XPowerToys -Info $pt
    }
}

# --- Hot corners ---
$script:HotTask = 'Win11MacOS Hot Corners'

function Get-XHotPython {
    param([switch]$SystemOnly)
    $candidates = @()
    if (-not $SystemOnly) {
        $candidates += (Join-Path $script:Root 'agent-control\venv\Scripts\pythonw.exe')
    }
    $candidates += @(
        (Join-XPath $env:LOCALAPPDATA 'Programs\Python\Python312\pythonw.exe'),
        (Join-XPath $env:ProgramFiles 'Python312\pythonw.exe')
    )
    foreach ($hive in @('HKCU:\Software\Python\PythonCore\3.12\InstallPath', 'HKLM:\SOFTWARE\Python\PythonCore\3.12\InstallPath')) {
        try {
            if (Test-Path -LiteralPath $hive) {
                $item = Get-Item -LiteralPath $hive -ErrorAction Stop
                $base = [string]$item.GetValue('')
                if ($base) { $candidates += (Join-Path $base 'pythonw.exe') }
            }
        } catch {}
    }
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf -ErrorAction SilentlyContinue)) { return $c }
    }
    return $null
}

function Get-XHotTask {
    return (Get-ScheduledTask -TaskName $script:HotTask -TaskPath '\' -ErrorAction SilentlyContinue)
}

function Stop-XHotCorners {
    $task = Get-XHotTask
    if ($task) {
        Stop-ScheduledTask -TaskName $script:HotTask -TaskPath '\' -ErrorAction SilentlyContinue
    }
    $scriptPath = Join-Path $script:Root 'hotcorners\hotcorners.py'
    foreach ($p in @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -in @('pythonw.exe', 'python.exe') -and $_.CommandLine -and
        $_.CommandLine.IndexOf($scriptPath, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
    })) {
        $exe = [string]$p.ExecutablePath
        $created = $p.CreationDate
        Stop-WinMacOSVerifiedProcess -ProcessId $p.ProcessId -ExpectedPath $exe -ExpectedStartTime $created
    }
}


function Get-XHotUserConfigPath {
    $local = $env:LOCALAPPDATA
    if ([string]::IsNullOrWhiteSpace($local)) {
        throw 'LOCALAPPDATA is not set; cannot locate the per-user hot corners configuration.'
    }
    return (Join-Path (Join-Path (Join-Path $local 'WinMacOS-Agent') 'hotcorners') 'config.json')
}

function Test-XHotPathIsLink {
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        $attrs = [System.IO.File]::GetAttributes($Path)
    } catch {
        return $false
    }
    return (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
}

function Test-XHotUserPathChain {
    param([Parameter(Mandatory = $true)][string]$Path)
    $current = $Path
    while ($current) {
        if (Test-XHotPathIsLink -Path $current) {
            throw "Refusing hot corners user path because it or a parent folder is a link: $current"
        }
        $parent = Split-Path -Parent $current
        if (-not $parent -or $parent -eq $current) { break }
        $current = $parent
    }
}

function Sync-XHotUserConfig {
    $destination = Get-XHotUserConfigPath
    $source = Join-Path $script:Root 'hotcorners\config.json'
    $elevated = $true
    try { $elevated = [bool](Test-XAdmin) } catch { $elevated = $true }
    $limitedFlag = Get-Variable -Name XLimitedStepActive -Scope Script -ErrorAction SilentlyContinue
    if ($null -ne $limitedFlag -and [bool]$limitedFlag.Value) { $elevated = $false }
    if ([System.IO.File]::Exists($destination) -or (Test-XHotPathIsLink -Path $destination)) {
        if (Test-XHotPathIsLink -Path $destination) {
            throw "Refusing linked per-user hot corners configuration: $destination"
        }
        Test-XHotUserPathChain -Path (Split-Path -Parent $destination)
        return $destination
    }
    if ($elevated) {
        Write-XLog -Message "Hot corners config migration skipped because this process is elevated; the Limited hot corners helper migrates it: $destination" -Level 'WARN'
        return $destination
    }
    if (-not [System.IO.File]::Exists($source)) {
        return $destination
    }
    if (Test-XHotPathIsLink -Path $source) {
        throw "Refusing to migrate a linked hot corners configuration: $source"
    }
    $parent = Split-Path -Parent $destination
    Test-XHotUserPathChain -Path $parent
    if (-not [System.IO.Directory]::Exists($parent)) {
        [void][System.IO.Directory]::CreateDirectory($parent)
    }
    Test-XHotUserPathChain -Path $parent
    $bytes = [System.IO.File]::ReadAllBytes($source)
    $stream = [System.IO.File]::Open($destination, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        $stream.Write($bytes, 0, $bytes.Length)
    } finally {
        $stream.Dispose()
    }
    Write-XLog -Message "Migrated hot corners configuration from $source to $destination"
    return $destination
}

function Set-XHotConfig {
    param([bool]$Enabled)
    $path = Sync-XHotUserConfig
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        if (-not $Enabled) {
            Write-XLog -Message "Hot corners config not found; the helper remains disabled through its scheduled task: $path" -Level 'WARN'
            return
        }
        Write-XLog -Message "Hot corners user config is not present yet; leaving migration to the Limited helper: $path" -Level 'WARN'
        return
    }
    $cfg = Read-XJson $path
    if ([bool](Get-XP $cfg 'enabled' $false) -ne $Enabled -or $null -eq $cfg.PSObject.Properties['enabled']) {
        Set-XP -Object $cfg -Name 'enabled' -Value $Enabled
        Write-XJson -Path $path -Data $cfg
    }
}

function Write-XHotCornersEnableBlock {
    param([AllowEmptyString()][string]$Pythonw)
    $venv = [System.IO.Path]::GetFullPath((Join-Path (Join-Path $script:Root 'agent-control') 'venv'))
    $candidates = @([string]$Pythonw)
    $existingTask = Get-XHotTask
    if ($existingTask) {
        foreach ($action in @($existingTask.Actions)) {
            if ($null -ne $action -and $null -ne $action.PSObject.Properties['Execute']) {
                $candidates += ([string]$action.Execute).Trim('"')
            }
        }
    }
    $usesVenv = $false
    foreach ($candidate in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($candidate)) {
            try {
                $full = [System.IO.Path]::GetFullPath($candidate)
                if ($full.StartsWith($venv.TrimEnd([char[]]@('\', '/')) + [string][System.IO.Path]::DirectorySeparatorChar,
                                     [System.StringComparison]::OrdinalIgnoreCase)) {
                    $usesVenv = $true
                }
            } catch {
                $usesVenv = $true
            }
        }
    }
    # A missing or dangling venv must not silently redirect hot corners elsewhere.
    $agent = Join-Path $script:Root 'agent-control'
    foreach ($inspect in @($venv, (Join-Path $agent 'install-failed'))) {
        try {
            [void][System.IO.File]::GetAttributes($inspect)
            $usesVenv = $true
        } catch {
            $ex = $_.Exception
            while ($null -ne $ex.InnerException) { $ex = $ex.InnerException }
            if (-not ($ex -is [System.IO.FileNotFoundException] -or $ex -is [System.IO.DirectoryNotFoundException])) {
                $usesVenv = $true
            }
        }
    }
    if (-not $usesVenv) { return $false }
    $reason = Get-WinMacOSAgentEnableBlockReason -Root $script:Root
    if (-not $reason) { return $false }
    $message = "Hot corners were not enabled: $reason"
    Write-XLog -Message $message -Level 'WARN'
    Write-Host $message
    return $true
}

function Enable-XHotCorners {
    param([switch]$Initial, [switch]$SystemOnly)
    $dir = Join-Path $script:Root 'hotcorners'
    $path = Sync-XHotUserConfig
    $py = Join-Path $dir 'hotcorners.py'
    $shippedConfig = Join-Path $dir 'config.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf) -and (Test-Path -LiteralPath $shippedConfig -PathType Leaf) -and -not (Test-XHotPathIsLink -Path $shippedConfig)) {
        # Elevated callers do not migrate. Read the shipped config until the Limited helper copies it.
        $path = $shippedConfig
    }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or -not (Test-Path -LiteralPath $py -PathType Leaf)) {
        Write-XLog -Message "Hot corners files not found (skipping): $dir" -Level 'WARN'
        return
    }

    $existing = Get-XHotTask
    if (-not [bool](Get-XFlag 'HotCornersOwned' $false)) {
        if ($existing) {
            Write-XLog -Message "A pre-existing scheduled task named '$($script:HotTask)' is not owned by this kit; leaving it unchanged." -Level 'WARN'
            return
        }
    }

    $cfg = Read-XJson $path
    if ($Initial) {
        if ([bool](Get-XFlag 'HotCornersDisabled' $false)) {
            Write-XLog -Message 'Hot corners remain disabled as previously selected by the user.'
            return
        }
        if (-not [bool](Get-XP $cfg 'enabled' $false)) {
            Write-XLog -Message 'Hot corners are disabled in config.json; not registering the task.'
            return
        }
    }

    $pythonw = Get-XHotPython -SystemOnly:$SystemOnly
    if (-not $SystemOnly) {
        if (Write-XHotCornersEnableBlock -Pythonw ([string]$pythonw)) { return }
    }
    if (-not $pythonw) {
        Write-XLog -Message 'Python 3.12 pythonw.exe not found; skipping hot corners.' -Level 'WARN'
        return
    }

    $account = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    Set-XFlag 'HotCornersOwned' $true
    Set-XHotConfig -Enabled $true

    $actionArgs = '-B "' + $py + '"'
    $same = $false
    if ($existing) {
        $actions = @($existing.Actions)
        $runLevel = 'Limited'
        $principalInfo = Get-XP $existing 'Principal'
        if ($null -ne $principalInfo) {
            $recordedLevel = Get-XP $principalInfo 'RunLevel'
            if ($null -ne $recordedLevel) { $runLevel = [string]$recordedLevel }
        }
        if ($actions.Count -eq 1 -and $actions[0].Execute -eq $pythonw -and $actions[0].Arguments -eq $actionArgs -and
            $runLevel -eq 'Limited') {
            $same = $true
        }
    }

    if (-not $same) {
        Stop-XHotCorners
        $principal = New-ScheduledTaskPrincipal -UserId $account -LogonType Interactive -RunLevel Limited
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $account
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Days 0) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
        $action = New-ScheduledTaskAction -Execute $pythonw -Argument $actionArgs -WorkingDirectory $dir
        Register-ScheduledTask -TaskName $script:HotTask -TaskPath '\' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description 'Win11 macOS hot corners for the current interactive user' -Force -ErrorAction Stop | Out-Null
    } elseif ([string]$existing.State -eq 'Disabled') {
        Enable-ScheduledTask -TaskName $script:HotTask -TaskPath '\' -ErrorAction Stop | Out-Null
    }

    if (Test-XAdmin) {
        # Let the task's user enable and disable this limited task without elevation.
        try {
            $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            $service = New-Object -ComObject 'Schedule.Service'
            $service.Connect()
            $folder = $service.GetFolder('\')
            $registered = $folder.GetTask($script:HotTask)
            $sddl = "D:(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;$sid)"
            $registered.SetSecurityDescriptor($sddl, 0)
        } catch {
            Write-XLog -Message "Could not grant the current user control of the hot corners task; toggling may request elevation: $_" -Level 'WARN'
        }
    }

    Set-XFlag 'HotCornersDisabled' $false
    $task = Get-XHotTask
    if ($task -and [string]$task.State -ne 'Running') {
        Start-ScheduledTask -TaskName $script:HotTask -TaskPath '\' -ErrorAction Stop
    }
    Write-XLog -Message "Hot corners enabled for $account using $pythonw."
}

function Disable-XHotCorners {
    if (-not [bool](Get-XFlag 'HotCornersOwned' $false)) {
        if (Get-XHotTask) {
            Write-XLog -Message 'Hot corners task is not recorded as owned by the kit; leaving it unchanged.' -Level 'WARN'
        } else {
            Write-XLog -Message 'Hot corners task is not registered.'
        }
        return
    }
    Stop-XHotCorners
    if (Get-XHotTask) {
        Disable-ScheduledTask -TaskName $script:HotTask -TaskPath '\' -ErrorAction Stop | Out-Null
    }
    $hotConfig = Sync-XHotUserConfig
    if (Test-Path -LiteralPath $hotConfig -PathType Leaf) {
        Set-XHotConfig -Enabled $false
    } else {
        Write-XLog -Message "Hot corners config not found; skipping configuration update: $hotConfig" -Level 'WARN'
    }
    Set-XFlag 'HotCornersDisabled' $true
    Write-XLog -Message 'Hot corners disabled.'
}

function Remove-XHotCorners {
    if ([bool](Get-XFlag 'HotCornersOwned' $false)) {
        Stop-XHotCorners
        if (Get-XHotTask) {
            Unregister-ScheduledTask -TaskName $script:HotTask -TaskPath '\' -Confirm:$false -ErrorAction Stop
        }
        Write-XLog -Message 'Removed hot corners scheduled task.'
    }
}

# --- Apply and restore all additional features ---
function Invoke-XStep {
    param([string]$Name, [scriptblock]$Action)
    try {
        # Keep non-terminating errors inside each feature from silently continuing.
        & $Action
    } catch {
        $detail = [string]$_
        Write-XLog -Message "Additional feature '$Name' failed; continuing setup: $detail" -Level 'WARN'
    }
}

function Initialize-XDesktopExtras {
    $state = Get-XBackup -Create

    # Preserve the user's choice when the theme is reapplied.
    if ([bool](Get-XFlag 'CmdEnabled' $false)) {
        try {
            $path = Join-Path $env:LOCALAPPDATA 'Microsoft\PowerToys\settings.json'
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                $settings = Read-XJson $path
                $enabled = Get-XP $settings 'enabled'
                if ($null -eq $enabled) {
                    $enabled = [PSCustomObject]@{}
                    Set-XP -Object $settings -Name 'enabled' -Value $enabled
                }
                Set-XP -Object $enabled -Name 'Keyboard Manager' -Value $true
                Write-XJson -Path $path -Data $settings
            }
        } catch {
            Write-XLog -Message "Could not preserve enabled Keyboard Manager setting: $_" -Level 'WARN'
        }
    }
}

function Invoke-XDesktopExtras {
    Invoke-XStep 'LocalSend firewall' { Set-XLocalSendFirewall }
    Invoke-XStep 'Natural scrolling' { Set-XNaturalScrolling }
    Invoke-XStep 'Ditto' { Set-XDitto }
    Invoke-XStep 'Mica For Everyone' { Set-XMica }
    Invoke-XStep 'ImageGlass' { Set-XImageGlass }
    Invoke-XStep 'Hot corners' { Enable-XHotCorners -Initial }
    Invoke-XStep 'Start Menu shortcuts' {
        New-XStartShortcut -Name 'Toggle Cmd Shortcuts' -Script 'Toggle-CmdShortcuts.ps1' -Description 'Enable or disable optional Cmd-style keyboard shortcuts'
        New-XStartShortcut -Name 'Toggle Hot Corners' -Script 'Toggle-HotCorners.ps1' -Description 'Enable or disable hot corners'
    }
}

function Get-XOwnedProcesses {
    $s = Get-XBackup
    if (-not $s) { return }
    $groups = @()
    foreach ($list in @('files', 'registry', 'values')) {
        foreach ($e in @($s.extras.$list)) {
            if ($null -ne $e) { $groups += [string]$e.Group }
        }
    }
    return @($groups | Select-Object -Unique)
}

function Stop-XDesktopExtras {
    try { Remove-XHotCorners } catch {
        Write-XLog -Message "Could not remove hot corners task: $_" -Level 'ERROR'
    }
    $groups = @(Get-XOwnedProcesses)
    if ($groups -contains 'ditto') { Stop-XProcess -Names @('Ditto') }
    if ($groups -contains 'mica') { Stop-XProcess -Names @('MicaForEveryone.App') }
    if ($groups -contains 'imageglass') { Stop-XProcess -Names @('ImageGlass', 'igcmd') }
}

function Restore-XDesktopExtras {
    param([switch]$SkipCmdRetry, [switch]$UserScopeOnly)
    $s = Get-XBackup
    if (-not $s) { return 0 }

    Stop-XDesktopExtras
    $failed = 0
    $s = Get-XBackup

    $keepFirewall = @()
    foreach ($e in @($s.extras.firewall)) {
        if ($UserScopeOnly) {
            # Firewall rules need elevation; the elevated uninstall restores them.
            break
        }
        if ($null -eq $e) { continue }
        if (-not $e.Owned) { continue }
        try {
            if (@('Win11MacOS-LocalSend-TCP-53317', 'Win11MacOS-LocalSend-UDP-53317') -notcontains [string]$e.Target) {
                Write-XLog -Message "Rejected removal of unmanaged firewall rule '$($e.Target)'." -Level 'ERROR'
                throw "Firewall restore target is not allowed: $($e.Target)"
            }
            $rule = @(Get-NetFirewallRule -PolicyStore PersistentStore -Name $e.Target -ErrorAction SilentlyContinue)
            foreach ($ruleItem in $rule) {
                # Only remove the rule if it is still marked as a kit rule.
                if ([string]$ruleItem.Group -ne 'Win11MacOS') {
                    Write-XLog -Message "Firewall rule $($e.Target) is no longer a kit rule; leaving it unchanged." -Level 'WARN'
                    continue
                }
                Remove-NetFirewallRule -PolicyStore PersistentStore -Name $e.Target -ErrorAction Stop
            }
        } catch {
            $failed++
            $keepFirewall += $e
            Write-XLog -Message "Could not remove firewall rule $($e.Target): $_" -Level 'ERROR'
        }
    }
    if (-not $UserScopeOnly) {
        $s = Get-XBackup
        $s.extras.firewall = @($keepFirewall)
        Save-BackupState -State $s
    }

    $keepValues = @()
    $values = @($s.extras.values | Where-Object { $null -ne $_ })
    [array]::Reverse($values)
    foreach ($e in $values) {
        if ($UserScopeOnly -and [string]$e.Name -eq 'FlipFlopWheel' -and [string]$e.Group -eq 'scroll') {
            # Needs elevation; left for the elevated uninstall.
            $keepValues += $e
            continue
        }
        try {
            Restore-XValue -Entry $e
        } catch {
            $failed++
            $keepValues += $e
            Write-XLog -Message "Could not restore registry value $($e.Target): $_" -Level 'ERROR'
        }
    }
    $s = Get-XBackup
    $s.extras.values = @($keepValues)
    Save-BackupState -State $s

    if ([bool](Get-XFlag 'DittoExportRecorded' $false) -and -not [bool](Get-XFlag 'DittoKeyExisted' $true)) {
        $dittoFailed = @($keepValues | Where-Object { $_.Path -eq 'HKCU\Software\Ditto' }).Count
        if ($dittoFailed -eq 0) {
            try {
                $r = Get-XHive 'HKCU\Software\Ditto'
                try {
                    $key = $r.Hive.OpenSubKey($r.Sub, $false)
                    $empty = $false
                    if ($null -ne $key) {
                        try { $empty = ($key.ValueCount -eq 0 -and $key.SubKeyCount -eq 0) } finally { $key.Dispose() }
                    }
                    if ($empty) { $r.Hive.DeleteSubKey($r.Sub, $false) }
                } finally { $r.Hive.Dispose() }
            } catch {
                Write-XLog -Message "Could not remove empty Ditto registry key: $_" -Level 'WARN'
            }
        }
    }

    $keepRegistry = @()
    $registry = @((Get-XBackup).extras.registry | Where-Object { $null -ne $_ })
    [array]::Reverse($registry)
    foreach ($e in $registry) {
        # Earlier kit versions recorded snapshots of Windows default-app choices.
        # Discard only that obsolete metadata; never access the corresponding registry keys.
        $obsoleteTarget = [string](Get-XP $e 'Target' '')
        if ([string](Get-XP $e 'Group' '') -eq 'imageglass' -and
            $obsoleteTarget -match '^HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\FileExts\\\.(jpg|jpeg|png|gif|bmp|webp|tif|tiff|heic|avif)\\UserChoice(Latest)?$') {
            Write-XLog -Message "Discarding obsolete default-app snapshot for $obsoleteTarget; leaving the current Windows setting unchanged." -Level 'WARN'
            continue
        }
        try {
            Restore-XRegistryTree -Entry $e
        } catch {
            $failed++
            $keepRegistry += $e
            Write-XLog -Message "Could not restore registry key $($e.Target): $_" -Level 'ERROR'
        }
    }
    $s = Get-XBackup
    $s.extras.registry = @($keepRegistry)
    Save-BackupState -State $s

    $keyboardActive = [bool](Get-XFlag 'CmdEnabled' $false)
    if ($keyboardActive -and -not $SkipCmdRetry) {
        try {
            Disable-XCmdShortcuts
            if ([bool](Get-XFlag 'CmdEnabled' $false)) {
                throw 'Cmd-style shortcuts are still enabled.'
            }
            $keyboardActive = $false
        } catch {
            $failed++
            Write-XLog -Message "Could not disable Cmd-style shortcuts; retaining Keyboard Manager snapshots: $_" -Level 'ERROR'
        }
    }
    if ($keyboardActive -and $SkipCmdRetry) {
        $failed++
    }
    $s = Get-XBackup
    $keepFiles = @()
    $files = @($s.extras.files | Where-Object { $null -ne $_ })
    [array]::Reverse($files)
    foreach ($e in $files) {
        try {
            if ([string](Get-XP $e 'Group' '') -in @('keyboard', 'keyboard-powertoys')) {
                Assert-XAllowedRestore -Type 'files' -Entry $e
                if ($keyboardActive) {
                    # Already counted as a failure above. Never overwrite Keyboard Manager
                    # or main PowerToys settings from a whole-file snapshot.
                    $keepFiles += $e
                } else {
                    Write-XLog -Message "Ignoring obsolete whole-file snapshot for $($e.Target); Keyboard Manager is restored entry by entry." -Level 'WARN'
                }
                continue
            }
            Restore-XFile -Entry $e
        } catch {
            $failed++
            $keepFiles += $e
            Write-XLog -Message "Could not restore file $($e.Target): $_" -Level 'ERROR'
        }
    }
    $s = Get-XBackup
    $s.extras.files = @($keepFiles)
    Save-BackupState -State $s
    Remove-XEmptyDirs
    $failed += $script:XDirectoryReparseFailures
    $script:XDirectoryReparseFailures = 0

    if (Get-XHotTask) {
        if ([bool](Get-XFlag 'HotCornersOwned' $false)) {
            $failed++
        }
    }

    if ($failed -eq 0 -and $UserScopeOnly) {
        Write-XLog -Message 'Additional desktop features restored for the current user; system settings are restored by the elevated uninstall.'
    } elseif ($failed -eq 0) {
        $s = Get-XBackup
        $s.PSObject.Properties.Remove('extras')
        Save-BackupState -State $s
        if (Test-Path -LiteralPath $script:Bak) {
            try {
                Remove-WinMacOSSafeItem -Path $script:Bak -Root @(Get-WinMacOSKitDeleteRoots) -ErrorAction Stop | Out-Null
            } catch {
                Write-XLog -Message "Could not remove the extras backup folder $($script:Bak): $_" -Level 'WARN'
            }
        }
        Write-XLog -Message 'Additional desktop features restored.'
    } else {
        Write-XLog -Message "Additional features: $failed restore operation(s) failed. Snapshots were retained; run Uninstall-MacOSTheme.ps1 again as administrator." -Level 'ERROR'
    }

    Write-XLog -Message 'A sign-out or reconnecting the mouse may be needed for restored scrolling settings to take effect.'
    return $failed
}

Export-ModuleMember -Function @(
    'Initialize-XDesktopExtras',
    'Invoke-XDesktopExtras',
    'Stop-XDesktopExtras',
    'Restore-XDesktopExtras',
    'Enable-XLimitedStep',
    'Enable-XCmdShortcuts',
    'Disable-XCmdShortcuts',
    'Enable-XHotCorners',
    'Disable-XHotCorners',
    'Remove-XHotCorners',
    'Get-XFlag',
    'Get-XHotTask',
    'Write-XLog'
)
