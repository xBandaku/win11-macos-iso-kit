# Unit and mocked full-builder tests for image version parsing.
# -RunBuilder is an internal child-process mode used by the end-to-end mock.
param(
    [string]$Builder = (Join-Path $PSScriptRoot '../../scripts/Build-Win11MacOSIso.ps1'),
    [string]$TempDir,
    [switch]$RunBuilder
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Real-shaped DISM objects. The list form has only the basic properties.
function New-MockBasicImage {
    param([uint32]$Index, [string]$Name)
    return [pscustomobject]@{
        ImageIndex = [uint32]$Index
        ImageName = [string]$Name
        ImageDescription = [string]$Name
        ImageSize = [uint64]5368709120
    }
}

function New-MockDetailImage {
    param([uint32]$Index, [string]$Name, [AllowNull()]$Version = '10.0.26100.1', [string]$Case = '')
    $o = [pscustomobject]@{
        ImagePath = 'C:\sources\install.wim'
        ImageIndex = [uint32]$Index
        ImageName = [string]$Name
        ImageDescription = [string]$Name
        ImageSize = [uint64]5368709120
        WIMBoot = [bool]$false
        Architecture = [int]9
        Hal = 'acpiapic'
        Version = $Version
        SPBuild = [int]1
        SPLevel = [int]0
        EditionId = 'Professional'
        InstallationType = 'Client'
        ProductType = 'WinNT'
        ProductSuite = ''
        SystemRoot = 'WINDOWS'
        DirectoryCount = [int]10
        FileCount = [int]100
        CreatedTime = [datetime]'2026-01-01T00:00:00'
        ModifiedTime = [datetime]'2026-01-02T00:00:00'
        Languages = [string[]]@('en-US')
        DefaultLanguageIndex = [int]0
    }
    switch ($Case) {
        'multi' { $o.Languages = [string[]]@('en-US', 'de-DE', 'fr-FR'); $o.DefaultLanguageIndex = [int]1 }
        'multi-other' { $o.Languages = [string[]]@('en-US', 'de-DE', 'fr-FR'); $o.DefaultLanguageIndex = [int]2 }
        'range' { $o.DefaultLanguageIndex = [int]3 }
        'empty' { $o.Languages = [string[]]@() }
        'missing' { $o.PSObject.Properties.Remove('DefaultLanguageIndex') }
    }
    return $o
}

if ($RunBuilder) {
    function global:Get-WindowsImage {
        param([string]$ImagePath, [uint32]$Index, [switch]$Mounted, $ErrorAction)
        if ($Mounted) { return @() }
        Add-Content -LiteralPath (Join-Path $env:VFIX_TMP 'calls.txt') -Value "Get-WindowsImage $ImagePath $Index"
        $trimmed = ((Split-Path -Leaf $ImagePath) -like '.trim-*')
        if ($env:VFIX_MATRIX) {
            $homeDetail = New-MockDetailImage -Index 1 -Name 'Windows 11 Home'
            $homeDetail.EditionId = 'Core'
            $proDetail = New-MockDetailImage -Index 2 -Name 'Windows 11 Pro'
            $wanted = @($env:VFIX_MATRIX -split ',' | Where-Object { $_ })
            if ($wanted -contains 'CI-SYNTHETIC') { $wanted = @('EditionId', 'ImageDescription') }
            foreach ($img in @($homeDetail, $proDetail)) {
                foreach ($field in $wanted) {
                    if ($field -eq 'Languages') { $img.Languages = $null; $img.DefaultLanguageIndex = [int]0 }
                    elseif ($field -eq 'EditionId' -or $field -eq 'ImageDescription' -or $field -eq 'InstallationType' -or $field -eq 'ProductType' -or $field -eq 'Version') { $img.$field = '' }
                    else { $img.$field = $null }
                }
            }
            $images = @($homeDetail, $proDetail)
            if ($trimmed) {
                $exportedIndex = [int](Get-Content -LiteralPath (Join-Path $env:VFIX_TMP 'exports.txt') -TotalCount 1)
                $exportedImage = @($images | Where-Object { $_.ImageIndex -eq $exportedIndex })[0]
                $exportedImage.ImageIndex = [uint32]1
                $images = @($exportedImage)
            }
            if (-not $PSBoundParameters.ContainsKey('Index')) {
                foreach ($d in $images) { New-MockBasicImage -Index $d.ImageIndex -Name $d.ImageName }
                return
            }
            return @($images | Where-Object { $_.ImageIndex -eq $Index })[0]
        }
        if ($env:VFIX_SPARSE) {
            $scenario = $env:VFIX_SPARSE
            $homeDetail = New-MockDetailImage -Index 1 -Name 'Windows 11 Home'
            $homeDetail.EditionId = 'Core'
            $homeDetail.Languages = $null
            $homeDetail.DefaultLanguageIndex = [int]0
            $proDetail = New-MockDetailImage -Index 2 -Name 'Windows 11 Pro' -Case multi
            if ($scenario -eq 'empty') { $homeDetail.Languages = [string[]]@() }
            if ($scenario -eq 'all-optional') {
                foreach ($f in @('ImageDescription', 'SPLevel', 'Languages', 'DefaultLanguageIndex', 'InstallationType', 'ProductType', 'DirectoryCount', 'FileCount', 'ImageSize')) {
                    $homeDetail.PSObject.Properties.Remove($f)
                }
            }
            if ($scenario -eq 'single-default') {
                $proDetail.Languages = [string[]]@('en-US')
                $proDetail.PSObject.Properties.Remove('DefaultLanguageIndex')
            }
            if ($scenario -eq 'range') { $proDetail.DefaultLanguageIndex = [int]5 }
            if ($scenario -eq 'noninteger') { $proDetail.DefaultLanguageIndex = 'abc' }
            if ($scenario -eq 'negative') { $proDetail.DefaultLanguageIndex = [int](-1) }
            if ($scenario -eq 'multiple-missing') { $proDetail.PSObject.Properties.Remove('DefaultLanguageIndex') }
            $images = @($homeDetail, $proDetail)
            if ($trimmed) {
                $exportedIndex = [int](Get-Content -LiteralPath (Join-Path $env:VFIX_TMP 'exports.txt') -TotalCount 1)
                $exportedImage = @($images | Where-Object { $_.ImageIndex -eq $exportedIndex })[0]
                $exportedImage.ImageIndex = [uint32]1
                if ($scenario -eq 'trim-add-language') { $exportedImage.Languages = [string[]]@('en-US') }
                if ($scenario -eq 'trim-remove-language') { $exportedImage.Languages = $null }
                if ($scenario -eq 'trim-remove-count') { $exportedImage.FileCount = $null }
                $images = @($exportedImage)
            }
            $side = if ($trimmed) { 'trimmed' } else { 'source' }
            if (-not $PSBoundParameters.ContainsKey('Index')) {
                Add-Content -LiteralPath (Join-Path $env:VFIX_TMP 'calls.txt') -Value "list: $side"
                foreach ($d in $images) {
                    $basic = New-MockBasicImage -Index $d.ImageIndex -Name $d.ImageName
                    # The list form is less detailed; expose accidental use of its fields.
                    $basic.ImageDescription = 'basic-list description'
                    $basic
                }
                return
            }
            Add-Content -LiteralPath (Join-Path $env:VFIX_TMP 'calls.txt') -Value ("detail " + $side + ": $Index")
            $d = @($images | Where-Object { $_.ImageIndex -eq $Index })[0]
            if ($scenario -like 'missing-*' -and -not $trimmed -and $Index -eq 2) {
                $d.PSObject.Properties.Remove($scenario.Substring(8))
            }
            return $d
        }
        if (-not $PSBoundParameters.ContainsKey('Index')) {
            if ($trimmed) { return (New-MockBasicImage -Index 1 -Name 'Windows 11 Pro') }
            return @(
                (New-MockBasicImage -Index 1 -Name 'Windows 11 Home')
                (New-MockBasicImage -Index 6 -Name 'Windows 11 Pro')
            )
        }
        $name = if ($Index -eq 6 -or $trimmed) { 'Windows 11 Pro' } else { 'Windows 11 Home' }
        $v = $env:VFIX_VERSION
        if ($env:VFIX_NULL -eq '1') { $v = $null }
        $case = [string]$env:VFIX_LANG_CASE
        if ($trimmed) {
            $v = $env:VFIX_TRIM_VERSION
            if ($env:VFIX_TRIM_LANG_MISMATCH -eq '1') { $case = 'multi-other' }
        }
        return (New-MockDetailImage -Index $Index -Name $name -Version $v -Case $case)
    }
    function global:Export-WindowsImage {
        param([string]$SourceImagePath, [int]$SourceIndex, [string]$DestinationImagePath, [string]$CompressionType, $ErrorAction)
        Copy-Item -LiteralPath $SourceImagePath -Destination $DestinationImagePath
        Add-Content -LiteralPath (Join-Path $env:VFIX_TMP 'exports.txt') -Value $SourceIndex
    }
    $global:VfixMountDirs = New-Object System.Collections.Generic.List[string]
    function global:Mount-WindowsImage {
        param([string]$ImagePath, [int]$Index, [string]$Path, [switch]$ReadOnly, $ErrorAction)
        $global:VfixMountDirs.Add($Path)
        Add-Content -LiteralPath (Join-Path $env:VFIX_TMP 'mock-mounts.txt') -Value $Path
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
    if ($env:VFIX_EDITION) { $builderArgs['Edition'] = $env:VFIX_EDITION }
    $builderExit = 1
    $leaked = @()
    try {
        & $Builder @builderArgs
        $builderExit = $LASTEXITCODE
        # The mocked dismount intentionally leaves content.txt behind so this checks
        # that the builder itself removes the directory after a clean dismount.
        $leaked = @($global:VfixMountDirs | Where-Object { Test-Path -LiteralPath $_ })
    }
    finally {
        foreach ($mockMount in $global:VfixMountDirs) {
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
    }
    if ($leaked.Count -gt 0) {
        Write-Output "Builder left temporary mount directories: $($leaked -join ', ')"
        exit 1
    }
    exit $builderExit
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

function New-TestImageDoc {
    param([object[]]$Details)
    $script:providerDetails = $Details
    function Find-Wimlib { return $null }
    function Get-WindowsImage {
        param([string]$ImagePath, [uint32]$Index, $ErrorAction)
        if (-not $PSBoundParameters.ContainsKey('Index')) {
            foreach ($d in $script:providerDetails) {
                New-MockBasicImage -Index $d.ImageIndex -Name $d.ImageName
            }
            return
        }
        return @($script:providerDetails | Where-Object { $_.ImageIndex -eq $Index })[0]
    }
    return (Get-WimXmlDocument -Path 'mock.wim')
}

Test-Case 'detailed DISM properties map to normalized WIM XML' {
    $d = New-MockDetailImage -Index 6 -Name 'Windows 11 Pro' -Case multi
    $doc = New-TestImageDoc -Details @($d)
    $img = $doc.DocumentElement.SelectSingleNode('IMAGE')
    $expected = [ordered]@{
        'NAME' = 'Windows 11 Pro'; 'DESCRIPTION' = 'Windows 11 Pro'
        'DIRCOUNT' = '10'; 'FILECOUNT' = '100'; 'TOTALBYTES' = '5368709120'
        'WINDOWS/EDITIONID' = 'Professional'; 'WINDOWS/INSTALLATIONTYPE' = 'Client'
        'WINDOWS/PRODUCTTYPE' = 'WinNT'; 'WINDOWS/ARCH' = '9'
        'WINDOWS/VERSION/MAJOR' = '10'; 'WINDOWS/VERSION/BUILD' = '26100'
        'WINDOWS/VERSION/SPLEVEL' = '0'; 'WINDOWS/LANGUAGES/DEFAULT' = 'de-DE'
    }
    if ($img.GetAttribute('INDEX') -cne '6') { throw 'wrong image index' }
    foreach ($key in $expected.Keys) {
        $n = $img.SelectSingleNode($key)
        if ($null -eq $n -or $n.InnerText -cne $expected[$key]) { throw "wrong XML value for $key" }
    }
    $languages = @($img.SelectNodes('WINDOWS/LANGUAGES/LANGUAGE') | ForEach-Object { $_.InnerText })
    if (($languages -join ',') -cne 'en-US,de-DE,fr-FR') { throw 'wrong language list' }
}

Test-Case 'architecture names and numeric codes normalize consistently' {
    $pairs = @{ 'x86' = '0'; 'amd64' = '9'; 'x64' = '9'; 'x86_64' = '9'; 'ARM64' = '12'; '09' = '9' }
    foreach ($key in $pairs.Keys) {
        if ((ConvertTo-ImageArchitecture -Value $key) -cne $pairs[$key]) { throw "wrong architecture for $key" }
    }
    if ((ConvertTo-ImageArchitecture -Value ([int]0)) -cne '0') { throw 'x86 numeric code lost' }
    $a = @{ 'WINDOWS/ARCH' = 'amd64'; 'TOTALBYTES' = '05368709120' }
    $x = ConvertFrom-WimXmlText '<WIM><IMAGE INDEX="1"/></WIM>'
    Add-NormalizedWimNumbers -Fields $a -Image $x.DocumentElement.SelectSingleNode('IMAGE')
    if ($a['WINDOWS/ARCH'] -cne '9' -or $a['TOTALBYTES'] -cne '5368709120') { throw 'trim fields were not normalized' }
}

foreach ($caseInfo in @(
    @('range', 'Languages=[en-US], DefaultLanguageIndex=3'),
    @('multi-missing', 'Languages=[en-US, de-DE, fr-FR], DefaultLanguageIndex=<missing>')
)) {
    $languageCase = $caseInfo[0]
    $expectedError = $caseInfo[1]
    Test-Case "language metadata case '$languageCase' throws a clear error" {
        $d = New-MockDetailImage -Index 6 -Name 'Windows 11 Pro' -Case $languageCase
        if ($languageCase -eq 'multi-missing') {
            $d = New-MockDetailImage -Index 6 -Name 'Windows 11 Pro' -Case multi
            $d.PSObject.Properties.Remove('DefaultLanguageIndex')
        }
        $message = ''
        try { $null = New-TestImageDoc -Details @($d) } catch { $message = $_.Exception.Message }
        $expected = "Install image index 6 ('Windows 11 Pro') reported invalid language metadata: $expectedError."
        if ($message -cne $expected) { throw "expected '$expected', got '$message'" }
    }
}

Test-Case 'invalid and negative language indexes and missing properties fail clearly' {
    foreach ($badIndex in @(-1, '0', $false, 0.5)) {
        $d = New-MockDetailImage -Index 6 -Name 'Windows 11 Pro'
        $d.DefaultLanguageIndex = $badIndex
        $message = ''
        try { $null = Get-ImageDefaultLanguage -InputObject $d -Context " index 6 ('Windows 11 Pro')" }
        catch { $message = $_.Exception.Message }
        if ($message -notlike '*reported invalid language metadata*') { throw "index '$badIndex' was accepted or gave '$message'" }
    }
    # Real Windows DISM returns single-language metadata as a plain [string], not [string[]].
    $plain = New-MockDetailImage -Index 1 -Name 'Windows 11 Enterprise Evaluation'
    $plain.Languages = 'en-US'
    $plain.DefaultLanguageIndex = [int]0
    $gotPlain = Get-ImageDefaultLanguage -InputObject $plain -Context " index 1 ('Windows 11 Enterprise Evaluation')"
    if ($gotPlain -ne 'en-US') { throw "plain string Languages returned '$gotPlain'" }
    $plainMissing = New-MockDetailImage -Index 1 -Name 'Windows 11 Enterprise Evaluation'
    $plainMissing.Languages = 'en-US'
    $plainMissing.PSObject.Properties.Remove('DefaultLanguageIndex')
    $gotPlainMissing = Get-ImageDefaultLanguage -InputObject $plainMissing -Context " index 1"
    if ($gotPlainMissing -ne 'en-US') { throw "plain string Languages without DefaultLanguageIndex returned '$gotPlainMissing'" }
    foreach ($badPlain in @('', '   ')) {
        $dBad = New-MockDetailImage -Index 1 -Name 'Windows 11 Enterprise Evaluation'
        $dBad.Languages = $badPlain
        $dBad.DefaultLanguageIndex = [int]0
        $msg = ''
        try { $null = Get-ImageDefaultLanguage -InputObject $dBad -Context ' index 1' }
        catch { $msg = $_.Exception.Message }
        if ($msg -notlike '*reported invalid language metadata*') { throw "blank string Languages '$badPlain' was accepted" }
    }
    $plainRange = New-MockDetailImage -Index 1 -Name 'Windows 11 Enterprise Evaluation'
    $plainRange.Languages = 'en-US'
    $plainRange.DefaultLanguageIndex = [int]1
    $msgRange = ''
    try { $null = Get-ImageDefaultLanguage -InputObject $plainRange -Context ' index 1' }
    catch { $msgRange = $_.Exception.Message }
    if ($msgRange -notlike '*reported invalid language metadata*') { throw "plain string Languages with index 1 was accepted" }
    $basic = New-MockBasicImage -Index 6 -Name 'Windows 11 Pro'
    if ($null -ne (Get-ImageProp $basic 'DefaultLanguageIndex')) { throw 'optional missing property was not null' }
    $message = ''
    try { $null = Get-ImageProp $basic 'Architecture' -Required } catch { $message = $_.Exception.Message }
    if ($message -notlike "Missing required image property 'Architecture'*") { throw "unexpected missing-property error: $message" }
}

function Get-DismPropertyGuardErrors {
    param([Parameter(Mandatory = $true)][string]$Text)
    $basicAllow = @('ImageIndex', 'ImageName', 'ImageDescription', 'ImageSize')
    $detailAllow = $basicAllow + @(
        'ImagePath', 'WIMBoot', 'Architecture', 'Hal', 'Version', 'SPBuild', 'SPLevel',
        'EditionId', 'InstallationType', 'ProductType', 'ProductSuite', 'SystemRoot',
        'DirectoryCount', 'FileCount', 'CreatedTime', 'ModifiedTime', 'Languages', 'DefaultLanguageIndex'
    )
    $tokens2 = $null; $errors2 = $null
    $parsed = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens2, [ref]$errors2)
    $problems = New-Object System.Collections.ArrayList
    $functions = @($parsed.FindAll({
        param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-WimXmlDocument'
    }, $true))
    if ($functions.Count -ne 1) { return @('Get-WimXmlDocument not found') }
    $body = $functions[0]

    $accessors = @($body.FindAll({
        param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -in @('Get-ImageProp', 'Get-RequiredImageIdentity', 'Get-OptionalImageProp')
    }, $true))
    if ($accessors.Count -eq 0) { [void]$problems.Add('no safe image property reads found') }
    foreach ($cmd in $accessors) {
        $elems = @($cmd.CommandElements)
        if ($elems.Count -lt 3) { [void]$problems.Add("unrecognized property accessor: $($cmd.Extent.Text)"); continue }
        $object = $elems[1].Extent.Text
        $property = $elems[2].Extent.Text.Trim([char[]]@([char]39, [char]34))
        if ($object -eq '$im') {
            if ($basicAllow -notcontains $property) { [void]$problems.Add("undocumented list-form property: $property") }
        }
        elseif ($object -eq '$detail') {
            if ($detailAllow -notcontains $property) { [void]$problems.Add("undocumented detailed property: $property") }
            $required = @('ImageIndex', 'ImageName')
            $optional = @('EditionId', 'Architecture', 'Version', 'ImageDescription', 'SPLevel', 'Languages', 'DefaultLanguageIndex', 'InstallationType', 'ProductType', 'DirectoryCount', 'FileCount', 'ImageSize')
            if ($cmd.GetCommandName() -eq 'Get-RequiredImageIdentity' -and $required -notcontains $property) {
                [void]$problems.Add("optional property read as required identity: $property")
            }
            if ($cmd.GetCommandName() -eq 'Get-OptionalImageProp' -and $optional -notcontains $property) {
                [void]$problems.Add("property read as optional against metadata policy: $property")
            }
        }
        else { [void]$problems.Add("unrecognized DISM object: $($cmd.Extent.Text)"); }
    }

    $members = @($parsed.FindAll({
        param($n) $n -is [System.Management.Automation.Language.MemberExpressionAst]
    }, $true))
    foreach ($m in $members) {
        $object = $m.Expression.Extent.Text
        if ($object -eq '$detail' -or ($object -eq '$im' -and $m.Extent.StartOffset -ge $body.Extent.StartOffset -and $m.Extent.EndOffset -le $body.Extent.EndOffset)) {
            [void]$problems.Add("direct DISM property read: $($m.Extent.Text)")
        }
    }
    return @($problems)
}

Test-Case 'static guard allows only documented DISM properties through safe accessors' {
    $text = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $Builder).Path)
    $errors = @(Get-DismPropertyGuardErrors -Text $text)
    if ($errors.Count -gt 0) { throw ($errors -join '; ') }
    $needle = "Get-RequiredImageIdentity " + '$detail' + " 'ImageName'"
    $badText = $text.Replace($needle, ("Get-RequiredImageIdentity " + '$detail' + " 'DefaultLanguage'"))
    if (@(Get-DismPropertyGuardErrors -Text $badText).Count -eq 0) { throw 'guard did not detect an undocumented property' }
    $badText = $text.Replace($needle, ('(' + '$detail.DefaultLanguage' + ')'))
    if (@(Get-DismPropertyGuardErrors -Text $badText).Count -eq 0) { throw 'guard did not detect a direct property read' }
    $optionalNeedle = "Get-OptionalImageProp " + '$detail' + " 'DirectoryCount'"
    $badText = $text.Replace($optionalNeedle, ("Get-OptionalImageProp " + '$detail' + " 'DefaultLanguage'"))
    if (@(Get-DismPropertyGuardErrors -Text $badText).Count -eq 0) { throw 'guard did not detect an undocumented optional property' }
}

function Invoke-WithMetadataWarnings {
    param([scriptblock]$Body)
    $script:ImageMetadataWarnings = @{}
    $script:metadataWarnings = New-Object System.Collections.ArrayList
    function Write-Warning {
        param([string]$Message)
        [void]$script:metadataWarnings.Add($Message)
    }
    function Write-Log { param([string]$Message) }
    & $Body
}

function New-SparsePair {
    param([string]$Missing = 'null')
    $homeImage = New-MockDetailImage -Index 1 -Name 'Windows 11 Home'
    $homeImage.EditionId = 'Core'
    if ($Missing -eq 'empty') { $homeImage.Languages = [string[]]@() }
    else { $homeImage.Languages = $null }
    $homeImage.DefaultLanguageIndex = [int]0
    $second = New-MockDetailImage -Index 2 -Name 'Windows 11 Pro'
    return @($homeImage, $second)
}

foreach ($missingKind in @('null', 'empty')) {
    $kind = $missingKind
    Test-Case "Languages $kind omits LANGUAGES and warns; other images keep languages" {
        Invoke-WithMetadataWarnings {
            $images = @(New-SparsePair -Missing $kind)
            $doc = New-TestImageDoc -Details $images
            $homeNode = $doc.DocumentElement.SelectSingleNode("IMAGE[@INDEX='1']")
            $proNode = $doc.DocumentElement.SelectSingleNode("IMAGE[@INDEX='2']")
            if ($null -eq $homeNode -or $null -ne $homeNode.SelectSingleNode('WINDOWS/LANGUAGES')) { throw 'Home LANGUAGES element was not omitted' }
            if ($proNode.SelectSingleNode('WINDOWS/LANGUAGES/DEFAULT').InnerText -cne 'en-US') { throw 'second image lost its language' }
            $null = New-TestImageDoc -Details $images
            $w = @($script:metadataWarnings)
            if ($w.Count -ne 1 -or $w[0] -notlike "*index 1 ('Windows 11 Home')*no language metadata*") {
                throw ('unexpected warnings: ' + ($w -join ' | '))
            }
        }
    }
}

foreach ($corrupt in @(
    @('out of range', 5),
    @('non-integer', 'abc'),
    @('negative', -1)
)) {
    $corruptName = $corrupt[0]
    $corruptValue = $corrupt[1]
    Test-Case "multiple languages with $corruptName default index fail" {
        $d = New-MockDetailImage -Index 2 -Name 'Windows 11 Pro' -Case multi
        $d.DefaultLanguageIndex = $corruptValue
        $message = ''
        try { $null = New-TestImageDoc -Details @($d) } catch { $message = $_.Exception.Message }
        if ($message -notlike "Install image index 2 ('Windows 11 Pro') reported invalid language metadata:*") { throw "unexpected result: $message" }
    }
}

Test-Case 'missing default language index falls back only for a single language' {
    Invoke-WithMetadataWarnings {
        $d = New-MockDetailImage -Index 2 -Name 'Windows 11 Pro' -Case missing
        $doc = New-TestImageDoc -Details @($d)
        if ($doc.DocumentElement.SelectSingleNode('IMAGE/WINDOWS/LANGUAGES/DEFAULT').InnerText -cne 'en-US') { throw 'single-language fallback failed' }
        if (@($script:metadataWarnings).Count -ne 1 -or $script:metadataWarnings[0] -notlike '*DefaultLanguageIndex is missing*') { throw 'fallback warning missing' }
        $d = New-MockDetailImage -Index 2 -Name 'Windows 11 Pro' -Case multi
        $d.PSObject.Properties.Remove('DefaultLanguageIndex')
        $message = ''
        try { $null = New-TestImageDoc -Details @($d) } catch { $message = $_.Exception.Message }
        if ($message -notlike '*reported invalid language metadata*') { throw "multiple languages without a default index did not fail: $message" }
    }
}

foreach ($identityField in @('ImageName')) {
    $field = $identityField
    Test-Case "missing identity field $field fails with a clear error" {
        foreach ($remove in @($true, $false)) {
            $d = New-MockDetailImage -Index 2 -Name 'Windows 11 Pro'
            function Find-Wimlib { return $null }
            $script:identityImage = $d
            function Get-WindowsImage {
                param([string]$ImagePath, [uint32]$Index, $ErrorAction)
                if (-not $PSBoundParameters.ContainsKey('Index')) { return (New-MockBasicImage -Index 2 -Name 'Windows 11 Pro') }
                return $script:identityImage
            }
            if ($remove) { $d.PSObject.Properties.Remove($field) } else { $d.$field = $null }
            $message = ''
            try { $null = Get-WimXmlDocument -Path 'mock.wim' } catch { $message = $_.Exception.Message }
            if ($field -eq 'Version') {
                if ($message -notlike "Install image index 2 ('Windows 11 Pro') reported an unparseable Version '<null>'*") { throw "unexpected result: $message" }
            }
            else {
                if ($message -notlike "Missing required image property '$field' for image index 2*") { throw "unexpected result: $message" }
            }
        }
    }
}

Test-Case 'missing optional fields warn once each and are omitted' {
    Invoke-WithMetadataWarnings {
        $d = New-MockDetailImage -Index 2 -Name 'Windows 11 Pro'
        $map = [ordered]@{
            ImageDescription = 'DESCRIPTION'; SPLevel = 'WINDOWS/VERSION/SPLEVEL'
            InstallationType = 'WINDOWS/INSTALLATIONTYPE'; ProductType = 'WINDOWS/PRODUCTTYPE'
            DirectoryCount = 'DIRCOUNT'; FileCount = 'FILECOUNT'; ImageSize = 'TOTALBYTES'
        }
        foreach ($f in $map.Keys) { $d.PSObject.Properties.Remove($f) }
        $doc = New-TestImageDoc -Details @($d)
        $null = New-TestImageDoc -Details @($d)
        foreach ($x in $map.Values) {
            if ($null -ne $doc.DocumentElement.SelectSingleNode("IMAGE/$x")) { throw "missing field $x was written" }
        }
        if (@($script:metadataWarnings).Count -ne $map.Count) { throw ('unexpected warnings: ' + (@($script:metadataWarnings) -join ' | ')) }
    }
}

function Invoke-SparseTrim {
    param([object]$SourceDetail, [object]$TargetDetail)
    $script:trimSource = $SourceDetail
    $script:trimTarget = $TargetDetail
    function Find-Wimlib { return $null }
    function Write-Warning { param([string]$Message) }
    function Write-Log { param([string]$Message) }
    function Get-WindowsImage {
        param([string]$ImagePath, [uint32]$Index, [switch]$Mounted, $ErrorAction)
        if ($Mounted) { return @() }
        $d = if ((Split-Path -Leaf $ImagePath) -like '.trim-*') { $script:trimTarget } else { $script:trimSource }
        if (-not $PSBoundParameters.ContainsKey('Index')) { return (New-MockBasicImage -Index $d.ImageIndex -Name $d.ImageName) }
        return $d
    }
    function Mount-WindowsImage {
        param([string]$ImagePath, [int]$Index, [string]$Path, [switch]$ReadOnly, $ErrorAction)
        $vcm = Get-Variable -Scope Script -Name VersionCreatedMounts -ErrorAction SilentlyContinue; if ($vcm -and $vcm.Value -and $Path) { $vcm.Value.Add($Path) }
    }
    function Dismount-WindowsImage { param([string]$Path, $ErrorAction) }
    return @(Test-TrimmedImage -Source 'mock.wim' -Index 1 -Trimmed '.trim-mock.wim')
}

Test-Case 'trim comparison treats missing languages equally and rejects one-sided languages' {
    $src = @(New-SparsePair)[0]
    $dst = New-MockDetailImage -Index 1 -Name 'Windows 11 Home'
    $dst.EditionId = 'Core'
    $dst.Languages = [string[]]@()
    $problems = @(Invoke-SparseTrim -SourceDetail $src -TargetDetail $dst)
    if ($problems.Count -ne 0) { throw ('both sides missing did not match: ' + ($problems -join ' | ')) }

    $dst.Languages = [string[]]@('en-US')
    $problems = @(Invoke-SparseTrim -SourceDetail $src -TargetDetail $dst)
    if (($problems -join ' | ') -notlike '*WINDOWS/LANGUAGES*differs*') { throw 'one-sided exported languages were not rejected' }
    $problems = @(Invoke-SparseTrim -SourceDetail $dst -TargetDetail $src)
    if (($problems -join ' | ') -notlike '*WINDOWS/LANGUAGES*differs*') { throw 'one-sided source languages were not rejected' }

    $dst.Languages = $null
    $src.FileCount = $null
    $problems = @(Invoke-SparseTrim -SourceDetail $src -TargetDetail $dst)
    if (($problems -join ' | ') -notlike '*FILECOUNT differs*') { throw 'one-sided file count was not rejected' }
    $dst.FileCount = $null
    $problems = @(Invoke-SparseTrim -SourceDetail $src -TargetDetail $dst)
    if ($problems.Count -ne 0) { throw ('both sides missing file count did not match: ' + ($problems -join ' | ')) }
}

# Run the complete builder in a child process with Windows DISM cmdlets mocked.
# The fake PATH hides wimlib so the builder takes the same branch as on Windows.
$ownTemp = $false
if (-not $TempDir) {
    $TempDir = Join-Path ([System.IO.Path]::GetTempPath()) ('vfix-' + [guid]::NewGuid().ToString('N'))
    $ownTemp = $true
}
$root = Join-Path $TempDir 'version-mock'
$script:VersionMountLog = Join-Path $root 'mock-mounts.txt'
$script:VersionCreatedMounts = New-Object System.Collections.Generic.List[string]
$savedEnv = @{}
foreach ($key in @('PATH', 'VFIX_TMP', 'VFIX_VERSION', 'VFIX_TRIM_VERSION', 'VFIX_NULL', 'VFIX_TRIM', 'VFIX_LANG_CASE', 'VFIX_TRIM_LANG_MISMATCH', 'VFIX_SPARSE', 'VFIX_EDITION', 'VFIX_MATRIX')) {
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
    foreach ($n in @('output.iso', 'captured', 'calls.txt', 'exports.txt')) {
        $p = Join-Path $root $n
        if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force }
    }
    $env:VFIX_VERSION = $Version
    $env:VFIX_TRIM_VERSION = $TrimVersion
    $env:VFIX_NULL = if ($NullVersion) { '1' } else { '0' }
    $env:VFIX_TRIM = if ($Trim) { '1' } else { '0' }
    $pwshExe = (Get-Process -Id $PID).Path
    try {
        $log = & $pwshExe -NoLogo -NoProfile -NonInteractive -File $PSCommandPath -Builder $Builder -RunBuilder 2>&1 | Out-String
        $code = $LASTEXITCODE
    }
    finally {
        if (Test-Path -LiteralPath $script:VersionMountLog) {
            foreach ($createdMount in @(Get-Content -LiteralPath $script:VersionMountLog)) {
                if ($createdMount) { $script:VersionCreatedMounts.Add([string]$createdMount) }
            }
            Remove-Item -LiteralPath $script:VersionMountLog -Force
        }
    }
    return @{ Code = $code; Log = $log }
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
    Test-Case 'mocked Windows build accepts a missing Version and warns' {
        $r = Invoke-MockBuild -NullVersion
        Assert-Captured $r
        if ($r.Log -notlike "*optional metadata 'Version' is missing*") {
            throw ('missing version did not warn:' + [Environment]::NewLine + $r.Log)
        }
    }
    Test-Case 'realistic multi-language DISM objects pass mocked -Edition + -DriversPath + -TrimEditions' {
        $env:VFIX_LANG_CASE = 'multi'
        $r = Invoke-MockBuild -Version '10.0.26100.1' -TrimVersion '10.0.26100.1' -Trim
        $env:VFIX_LANG_CASE = ''
        Assert-Captured $r
        if ($r.Log -notmatch 'Trim verification passed') { throw ('trim verification did not pass:' + [Environment]::NewLine + $r.Log) }
        if ($r.Log -notmatch 'Trim: exporting only index 6') { throw 'Export-WindowsImage was not used' }
        if (-not (Test-Path -LiteralPath (Join-Path $root 'exports.txt'))) { throw 'mocked Export-WindowsImage was not called' }
    }
    Test-Case 'mocked Windows trim rejects a changed default language' {
        $env:VFIX_LANG_CASE = 'multi'
        $env:VFIX_TRIM_LANG_MISMATCH = '1'
        $r = Invoke-MockBuild -Version '10.0.26100.1' -TrimVersion '10.0.26100.1' -Trim
        $env:VFIX_LANG_CASE = ''
        $env:VFIX_TRIM_LANG_MISMATCH = ''
        if ($r.Code -eq 0 -or (Test-Path -LiteralPath (Join-Path $root 'captured')) -or $r.Log -notmatch 'WINDOWS/LANGUAGES/DEFAULT differs') {
            throw ('changed default language was not rejected:' + [Environment]::NewLine + $r.Log)
        }
    }
    function Invoke-SparseBuild {
        param([string]$Edition = 'Windows 11 Home', [string]$Scenario = 'null')
        $exports = Join-Path $root 'exports.txt'
        if (Test-Path -LiteralPath $exports) { Remove-Item -LiteralPath $exports -Force }
        $env:VFIX_SPARSE = $Scenario
        $env:VFIX_EDITION = $Edition
        try { return (Invoke-MockBuild -Trim) }
        finally { $env:VFIX_SPARSE = ''; $env:VFIX_EDITION = '' }
    }

    function Assert-SparseCaptured {
        param($Result, [string]$Edition, [int]$Index)
        $captured = Join-Path $root 'captured'
        if (-not (Test-Path -LiteralPath $captured)) { throw ('builder did not reach oscdimg.exe:' + [Environment]::NewLine + $Result.Log) }
        if (-not (Test-Path -LiteralPath (Join-Path $captured '$WinPEDriver$/net/net.inf'))) { throw 'driver was not copied' }
        [xml]$xml = Get-Content -LiteralPath (Join-Path $captured 'autounattend.xml') -Raw
        $values = @($xml.SelectNodes("//*[local-name()='ImageInstall']//*[local-name()='MetaData']/*[local-name()='Value']") | ForEach-Object { $_.InnerText })
        if ($values -notcontains $Edition) { throw ('unattend does not select ' + $Edition + ': ' + ($values -join ', ')) }
        if ($Result.Log -notmatch 'Trim verification passed') { throw ('trim verification did not pass:' + [Environment]::NewLine + $Result.Log) }
        $exported = @(Get-Content -LiteralPath (Join-Path $root 'exports.txt'))
        if ($exported.Count -ne 1 -or $exported[0] -ne [string]$Index) { throw ('wrong exported index: ' + ($exported -join ', ')) }
        $calls = Get-Content -LiteralPath (Join-Path $root 'calls.txt') -Raw
        foreach ($prefix in @('list:', 'detail source:', 'detail trimmed:')) {
            if (-not $calls.Contains($prefix)) { throw "missing provider call: $prefix" }
        }
    }

    function Assert-SparseWarning {
        param($Result, [string]$Text)
        $lines = @($Result.Log -split '\r?\n')
        $warnings = @($lines | Where-Object { $_ -match '^WARNING: \[Build-Win11MacOSIso\]' -and $_.Contains($Text) })
        $logs = @($lines | Where-Object { $_ -match '^\[Build-Win11MacOSIso\] WARNING:' -and $_.Contains($Text) })
        if ($warnings.Count -ne 1 -or $logs.Count -ne 1) {
            throw ("expected one warning and one log containing '$Text'; got $($warnings.Count) and $($logs.Count):" + [Environment]::NewLine + $Result.Log)
        }
    }

    foreach ($sparseKind in @('null', 'empty')) {
        foreach ($sparseEdition in @('Windows 11 Home', 'Windows 11 Pro')) {
            $sk = $sparseKind
            $se = $sparseEdition
            Test-Case "mocked trim with Languages $sk selects $se and reaches oscdimg" {
                $r = Invoke-SparseBuild -Edition $se -Scenario $sk
                $idx = if ($se -eq 'Windows 11 Home') { 1 } else { 2 }
                Assert-SparseCaptured -Result $r -Edition $se -Index $idx
                Assert-SparseWarning -Result $r -Text "index 1 ('Windows 11 Home'): no language metadata; omitting LANGUAGES."
            }
        }
    }

    Test-Case 'mocked full build with missing optional metadata warns and continues' {
        $r = Invoke-SparseBuild -Edition 'Windows 11 Home' -Scenario 'all-optional'
        Assert-SparseCaptured -Result $r -Edition 'Windows 11 Home' -Index 1
        foreach ($f in @('ImageDescription', 'SPLevel', 'InstallationType', 'ProductType', 'DirectoryCount', 'FileCount', 'ImageSize')) {
            Assert-SparseWarning -Result $r -Text "index 1 ('Windows 11 Home'): optional metadata '$f' is missing; omitting it."
        }
        Assert-SparseWarning -Result $r -Text "index 1 ('Windows 11 Home'): no language metadata; omitting LANGUAGES."
    }

    Test-Case 'mocked full build accepts a single language without a default index' {
        $r = Invoke-SparseBuild -Edition 'Windows 11 Pro' -Scenario 'single-default'
        Assert-SparseCaptured -Result $r -Edition 'Windows 11 Pro' -Index 2
        Assert-SparseWarning -Result $r -Text "index 2 ('Windows 11 Pro'): DefaultLanguageIndex is missing;"
    }

    foreach ($badCase in @(
        @('range', 'DefaultLanguageIndex=5'),
        @('noninteger', 'DefaultLanguageIndex=abc'),
        @('negative', 'DefaultLanguageIndex=-1'),
        @('multiple-missing', 'DefaultLanguageIndex=<missing>'),
        @('missing-ImageName', "Missing required image property 'ImageName' for image index 2"),
        @('trim-add-language', 'WINDOWS/LANGUAGES/LANGUAGE differs'),
        @('trim-remove-language', 'WINDOWS/LANGUAGES/LANGUAGE differs'),
        @('trim-remove-count', 'FILECOUNT differs')
    )) {
        $bc = $badCase[0]
        $be = $badCase[1]
        Test-Case "mocked full build rejects sparse metadata scenario $bc" {
            $selectedEdition = 'Windows 11 Pro'
            if ($bc -eq 'trim-add-language' -or $bc -eq 'trim-remove-count') { $selectedEdition = 'Windows 11 Home' }
            $r = Invoke-SparseBuild -Edition $selectedEdition -Scenario $bc
            # PowerShell wraps Write-Error output across lines prefixed by '|'.
            $flatLog = (($r.Log -replace '(?m)^\s*\|\s*', '') -replace '\s+', ' ')
            if ($r.Code -eq 0 -or (Test-Path -LiteralPath (Join-Path $root 'captured')) -or -not $flatLog.Contains($be)) {
                throw ("expected failure containing '$be':" + [Environment]::NewLine + $r.Log)
            }
        }
    }

function Get-OptionalMatrixFields {
    return @(
        'EditionId', 'Languages', 'ImageDescription', 'InstallationType', 'ProductType',
        'SPLevel', 'DirectoryCount', 'FileCount', 'ImageSize', 'Architecture', 'Version'
    )
}

function Set-MockFieldEmpty {
    param([object]$Image, [string]$Field)
    if ($Field -eq 'Languages') {
        $Image.Languages = $null
        $Image.DefaultLanguageIndex = [int]0
        return
    }
    if ($Field -eq 'EditionId' -or $Field -eq 'ImageDescription' -or $Field -eq 'InstallationType' -or $Field -eq 'ProductType' -or $Field -eq 'Version') {
        $Image.$Field = ''
        return
    }
    $Image.$Field = $null
}

$matrixFields = @(Get-OptionalMatrixFields)
$matrixCases = New-Object System.Collections.ArrayList
foreach ($f in $matrixFields) { [void]$matrixCases.Add(@($f)) }
for ($i = 0; $i -lt $matrixFields.Count; $i++) {
    for ($j = $i + 1; $j -lt $matrixFields.Count; $j++) {
        [void]$matrixCases.Add(@($matrixFields[$i], $matrixFields[$j]))
    }
}
[void]$matrixCases.Add(@($matrixFields))
[void]$matrixCases.Add(@('CI-SYNTHETIC'))

foreach ($combo in $matrixCases) {
    $fields = @($combo)
    $label = if ($fields.Count -eq $matrixFields.Count -and $fields -notcontains 'CI-SYNTHETIC') { 'all-empty' } elseif ($fields -contains 'CI-SYNTHETIC') { 'ci-synthetic-home' } else { $fields -join '+' }
    $script:matrixCaseLabel = $label
    $script:matrixActive = $fields
    Test-Case "optional-field matrix $label succeeds through trim" {
        $env:VFIX_MATRIX = ($script:matrixActive -join ',')
        $env:VFIX_EDITION = 'Windows 11 Pro'
        $env:VFIX_SPARSE = ''
        try {
            $r = Invoke-MockBuild -Trim
        }
        finally {
            $env:VFIX_MATRIX = ''
            $env:VFIX_EDITION = ''
        }
        if (-not (Test-Path -LiteralPath (Join-Path $root 'captured'))) {
            throw ('matrix build did not reach oscdimg:' + [Environment]::NewLine + $r.Log)
        }
        if ($r.Log -notmatch 'Trim verification passed') {
            throw ('matrix trim verification did not pass:' + [Environment]::NewLine + $r.Log)
        }
        $emptied = @($script:matrixActive)
        if ($emptied -contains 'CI-SYNTHETIC') { $emptied = @('EditionId', 'ImageDescription') }
        $versionEmpty = $emptied -contains 'Version'
        foreach ($f in $emptied) {
            if ($f -eq 'SPLevel' -and $versionEmpty) { continue }
            $needle = if ($f -eq 'Languages') { 'no language metadata' } else { "optional metadata '$f' is missing" }
            if ($r.Log -notlike "*$needle*") {
                throw ("missing warning for $f in $script:matrixCaseLabel:" + [Environment]::NewLine + $r.Log)
            }
        }
    }
}

Test-Case 'missing ImageName fails with a clear error' {
    $d = New-MockDetailImage -Index 2 -Name 'Windows 11 Pro'
    $d.ImageName = ''
    function Find-Wimlib { return $null }
    $script:identityImage = $d
    function Get-WindowsImage {
        param([string]$ImagePath, [uint32]$Index, $ErrorAction)
        if (-not $PSBoundParameters.ContainsKey('Index')) { return (New-MockBasicImage -Index 2 -Name 'Windows 11 Pro') }
        return $script:identityImage
    }
    $message = ''
    try { $null = Get-WimXmlDocument -Path 'mock.wim' } catch { $message = $_.Exception.Message }
    if ($message -notlike "Missing required image property 'ImageName'*") { throw "unexpected result: $message" }
}

Test-Case 'missing ImageIndex fails with a clear error' {
    function Find-Wimlib { return $null }
    function Get-WindowsImage {
        param([string]$ImagePath, [uint32]$Index, $ErrorAction)
        $basic = New-MockBasicImage -Index 1 -Name 'Windows 11 Home'
        $basic.PSObject.Properties.Remove('ImageIndex')
        return $basic
    }
    $message = ''
    try { $null = Get-WimXmlDocument -Path 'mock.wim' } catch { $message = $_.Exception.Message }
    if ($message -notlike "*ImageIndex*") { throw "unexpected result: $message" }
}

Test-Case 'unidentifiable edition fails clearly' {
    function Find-Wimlib { return $null }
    function Get-WindowsImage {
        param([string]$ImagePath, [uint32]$Index, $ErrorAction)
        if (-not $PSBoundParameters.ContainsKey('Index')) {
            return @(
                (New-MockBasicImage -Index 1 -Name 'Windows 11 Home'),
                (New-MockBasicImage -Index 2 -Name 'Windows 11 Pro')
            )
        }
        $name = if ($Index -eq 2) { 'Windows 11 Pro' } else { 'Windows 11 Home' }
        return (New-MockDetailImage -Index $Index -Name $name)
    }
    $message = ''
    try { $null = Resolve-EditionSelection -Path 'mock.wim' -Wanted 'Windows 11 Enterprise' } catch { $message = $_.Exception.Message }
    if ($message -notlike "*-Edition 'Windows 11 Enterprise' was not found*") { throw "unexpected result: $message" }
}

Test-Case 'real WIM metadata fixture matches wimlib XML and DISM-shaped mapping' {
    $fixturePath = Join-Path $PSScriptRoot '../fixtures/real-wim-metadata-26300.json'
    $fixture = Get-Content -LiteralPath $fixturePath -Raw | ConvertFrom-Json
    if (@($fixture.images).Count -ne 11) { throw "expected 11 images, got $(@($fixture.images).Count)" }
    $real = '/tmp/isom/install.wim'
    if (Test-Path -LiteralPath $real) {
        $xmlPath = Join-Path ([System.IO.Path]::GetTempPath()) ('real-wim-' + [guid]::NewGuid().ToString('N') + '.xml')
        try {
            & /usr/bin/wimlib-imagex info $real --extract-xml $xmlPath | Out-Null
            $bytes = [System.IO.File]::ReadAllBytes($xmlPath)
            $text = [System.Text.Encoding]::Unicode.GetString($bytes)
        }
        finally {
            if (Test-Path -LiteralPath $xmlPath) { Remove-Item -LiteralPath $xmlPath -Force }
        }
        $doc = ConvertFrom-WimXmlText -Text $text
        foreach ($img in @($fixture.images)) {
            $node = $doc.DocumentElement.SelectSingleNode("IMAGE[@INDEX='$($img.index)']")
            if ($null -eq $node) { throw "wimlib XML missing index $($img.index)" }
            if ($node.SelectSingleNode('NAME').InnerText -cne $img.name) { throw "name mismatch index $($img.index)" }
            if ($node.SelectSingleNode('DESCRIPTION').InnerText -cne $img.description) { throw "description mismatch index $($img.index)" }
            if ($node.SelectSingleNode('WINDOWS/EDITIONID').InnerText -cne $img.editionId) { throw "edition mismatch index $($img.index)" }
            $langs = @($node.SelectNodes('WINDOWS/LANGUAGES/LANGUAGE') | ForEach-Object { $_.InnerText })
            if (($langs -join ',') -cne (@($img.languages) -join ',')) { throw "language mismatch index $($img.index)" }
        }
    }
    $details = @(foreach ($img in @($fixture.images)) {
        $d = New-MockDetailImage -Index ([uint32]$img.index) -Name ([string]$img.name) -Version ([string]$img.version)
        $d.ImageDescription = [string]$img.description
        $d.EditionId = [string]$img.editionId
        $d.Architecture = [int]$img.architecture
        $d.InstallationType = [string]$img.installationType
        $d.ProductType = [string]$img.productType
        $d.Languages = [string[]]@($img.languages)
        $d.DefaultLanguageIndex = [int]0
        $d.DirectoryCount = [int]$img.directoryCount
        $d.FileCount = [int]$img.fileCount
        $d.ImageSize = [uint64]$img.totalBytes
        $d.SPLevel = [int]$img.spLevel
        $d
    })
    $mapped = New-TestImageDoc -Details $details
    foreach ($img in @($fixture.images)) {
        $node = $mapped.DocumentElement.SelectSingleNode("IMAGE[@INDEX='$($img.index)']")
        if ($node.SelectSingleNode('WINDOWS/EDITIONID').InnerText -cne $img.editionId) { throw "mapped edition mismatch index $($img.index)" }
        if ($node.SelectSingleNode('NAME').InnerText -cne $img.name) { throw "mapped name mismatch index $($img.index)" }
        if ($node.SelectSingleNode('WINDOWS/LANGUAGES/DEFAULT').InnerText -cne $img.defaultLanguage) { throw "mapped language mismatch index $($img.index)" }
    }
}

Test-Case 'CI diagnostic dump records DISM property names and types' {
    $savedCi = $env:CI
    $env:CI = 'true'
    $logDir = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'logs'
    # PSScriptRoot is tests/ps, so kit root is two levels up.
    try {
        function Find-Wimlib { return $null }
        function Get-WindowsImage {
            param([string]$ImagePath, [uint32]$Index, $ErrorAction)
            if (-not $PSBoundParameters.ContainsKey('Index')) {
                return (New-MockBasicImage -Index 1 -Name 'Windows 11 Home')
            }
            $d = New-MockDetailImage -Index 1 -Name 'Windows 11 Home'
            $d.EditionId = ''
            $d.ImageDescription = ''
            return $d
        }
        $script:KitRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '../..')).Path
        Write-WimMetadataDump -Path 'mock-install.wim'
        $dump = Join-Path $logDir 'wim-dump-source.json'
        if (-not (Test-Path -LiteralPath $dump)) { throw "dump not written: $dump" }
        $json = Get-Content -LiteralPath $dump -Raw | ConvertFrom-Json
        if ($json.provider -ne 'dism') { throw "provider $($json.provider)" }
        $detailNames = @($json.images[0].detail | ForEach-Object { $_.name })
        if ($detailNames -notcontains 'EditionId' -or $detailNames -notcontains 'ImageName') { throw ('detail properties: ' + ($detailNames -join ',')) }
        $listNames = @($json.images[0].list | ForEach-Object { $_.name })
        if ($listNames -notcontains 'ImageIndex') { throw 'list properties missing ImageIndex' }
        if ((Get-Item -LiteralPath $dump).Length -gt 200000) { throw 'dump is unexpectedly large' }
    }
    finally {
        $env:CI = $savedCi
        if (Test-Path -LiteralPath $logDir) { Remove-Item -LiteralPath $logDir -Recurse -Force }
    }
}
}
finally {
    try {
        if (Test-Path -LiteralPath $script:VersionMountLog) {
            foreach ($createdMount in @(Get-Content -LiteralPath $script:VersionMountLog)) {
                if ($createdMount) { $script:VersionCreatedMounts.Add([string]$createdMount) }
            }
        }
        $remainingMounts = @($script:VersionCreatedMounts | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -Unique)
        if ($remainingMounts.Count -eq 0) {
            Write-Output ("[v12] PASS: no win11macos-mnt-* directories created by image-version tests remain ({0} checked)" -f $script:VersionCreatedMounts.Count)
        }
        else {
            $script:failures++
            Write-Output ("[v12] FAIL: win11macos-mnt-* directories remain: " + ($remainingMounts -join ', '))
        }
    }
    finally {
        foreach ($createdMount in $script:VersionCreatedMounts) {
            if ($createdMount -and (Test-Path -LiteralPath $createdMount)) {
                $mountAttrs = [System.IO.File]::GetAttributes($createdMount)
                if (($mountAttrs -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                    Remove-Item -LiteralPath $createdMount -Recurse -Force -ErrorAction Stop
                }
                else {
                    [System.IO.Directory]::Delete($createdMount, $false)
                }
            }
        }
        foreach ($key in $savedEnv.Keys) { [Environment]::SetEnvironmentVariable($key, $savedEnv[$key]) }
        if ($ownTemp -and (Test-Path -LiteralPath $TempDir)) { Remove-Item -LiteralPath $TempDir -Recurse -Force }
    }
}
if ($script:failures -gt 0) { exit 1 }
exit 0
