#Requires -Version 5.1
<#
.SYNOPSIS
Resolves and validates a Windows installer catalog, then publishes it atomically.
#>

[CmdletBinding()]
param(
    [string]$OutputPath,
    [string]$DownloadRoot,
    [switch]$IncludeBothAppArchitectures,
    [switch]$IncludeLegacy,
    [switch]$AllowPartial,
    [string[]]$AcceptReleaseReissue,
    [string]$LogPath
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
$script:RetiredDotNetChannels = @()
$script:UnsupportedDotNetPackages = @{}
$script:RetiredPowerShellChannels = @()
$script:StockSoftwareManifest = Join-Path $PSScriptRoot 'software.yaml'
$script:SoftwareApplications = @('7-Zip', 'PDF24 Creator', 'PowerShell', 'Adobe Acrobat Reader', 'OpenVPN Connect', 'OpenConnect GUI', 'WireGuard')
$script:RequiredDotNetChannels = @('10.0', '11.0')
$script:TemurinMajors = @(8, 11, 17, 21, 25)

function Write-ResolveLog {
    param([string]$Level, [string]$Message)

    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $Message
    Write-Host $line
    if ($script:ResolveLogReady) {
        try {
            Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
        } catch { Write-Warning "Could not write log: $($_.Exception.Message)" }
    }
}

function Invoke-Json {
    param([string]$Uri, [string[]]$AllowedHosts = @(), [switch]$ExpectArray, [switch]$IncludeHeaders, [long]$MaxBytes = 0)

    if ($IncludeHeaders) {
        $response = Invoke-SoftwareRequest -Uri $Uri -AllowedHosts $AllowedHosts -IncludeHeaders -MaxBytes $MaxBytes
        $body = $response.Body
    } else {
        $body = Invoke-SoftwareRequest -Uri $Uri -AllowedHosts $AllowedHosts
    }
    if ($ExpectArray -and $body -notmatch '^\s*\[') { throw 'Expected an array in the release metadata response.' }
    $decoded = ConvertFrom-Json -InputObject $body
    if ($IncludeHeaders) {
        $items = @($decoded)
        if ($body -match '^\s*\[\s*\]\s*\z') { $items = @() }
        return [pscustomobject]@{ Items = $items; Link = $response.Link; ByteCount = $response.ByteCount }
    }
    if ($decoded -is [array]) {
        foreach ($value in $decoded) { $value }
    } elseif ($null -ne $decoded) {
        return $decoded
    }
}

function Test-ResolverArchitecture {
    param([string]$Arch, [string]$Category)

    if ($Arch -eq 'x64' -and $script:NativeArch -eq 'x86') { return $false }
    return $Category -ne 'Application' -or $IncludeBothAppArchitectures -or $Arch -eq $script:NativeArch
}

function New-ResolvedPackage {
    param(
        [string]$Name, [string]$Version, [string]$Arch, [string]$Url,
        [ValidateSet('Runtime', 'Application')][string]$Category = 'Runtime',
        [string]$InstallerType, [string]$InstallArgs, [string]$FileName,
        [string]$ExpectedSha256, [string]$ExpectedSha512, [string]$HashOrigin,
        [string]$Source, [string]$Company, [string]$Warning, [switch]$Disabled
    )

    $enabled = -not $Disabled
    $hostExclusion = Get-SoftwareHostExclusionReason $Name $Arch $script:NativeArch
    if ($enabled -and $hostExclusion) {
        $enabled = $false
        $Warning = "$Warning $hostExclusion".Trim()
    } elseif ($enabled -and -not (Test-ResolverArchitecture -Arch $Arch -Category $Category)) {
        $enabled = $false
        $Warning = "$Warning Excluded by the Windows $script:NativeArch architecture policy.".Trim()
    }
    if ($enabled -and -not ($ExpectedSha256 -or $ExpectedSha512)) {
        $enabled = $false
        $Warning = "$Warning No verified checksum is available.".Trim()
    }

    return [pscustomobject][ordered]@{
        id = New-SoftwareId -Name $Name -Version $Version -Arch $Arch
        company = Resolve-CompanyName -Name $Name -Source $Source -Company $Company
        name = $Name
        version = $Version
        arch = $Arch
        installer_type = $InstallerType
        url = $Url
        file_name = $FileName
        install_args = $InstallArgs
        expected_sha256 = $ExpectedSha256
        expected_sha512 = $ExpectedSha512
        hash_origin = $HashOrigin
        source = $Source
        install = $enabled
        warning = $Warning
    }
}

function Save-VerifiedSoftwareDownload {
    param([string]$Path, [string]$FileName, [string]$Hash)

    $destination = Get-SoftwareCachePath $DownloadRoot ([pscustomobject]@{
        file_name = $FileName
        expected_sha256 = $Hash
    })
    $lock = Open-SoftwarePathLock $destination
    try {
        Confirm-SoftwareSafePath $destination
        if (-not [IO.File]::Exists($destination) -or
            (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash -ne $Hash) {
            Move-SoftwareFileAtomic $Path $destination
        }
    } finally { $lock.Dispose() }
}

function Get-SignedDownloadHash {
    param([object]$Package)

    $policy = Get-SoftwarePublisherPolicy $Package
    Confirm-SoftwareOrigin (Get-SoftwareHttpsUri $Package.url) $policy.Hosts
    $temporary = New-SoftwareTemporaryDownloadPath $DownloadRoot $Package.file_name
    try {
        $null = Invoke-SoftwareRequest -Uri $Package.url -Destination $temporary -TimeoutSec 180 -AllowedHosts $policy.Hosts
        Confirm-SoftwareSignature $temporary -ExpectedPublishers $policy.Publishers
        if ($Package.name -ceq 'WireGuard') { Confirm-WireGuardMsi $temporary $Package }
        $hash = (Get-FileHash -LiteralPath $temporary -Algorithm SHA256).Hash.ToLowerInvariant()
        Save-VerifiedSoftwareDownload $temporary $Package.file_name $hash
        return $hash
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function New-ResolvedDownload {
    param(
        [string]$Name, [string]$Version, [string]$Arch, [string[]]$Urls,
        [ValidateSet('Runtime', 'Application')][string]$Category = 'Runtime',
        [string]$InstallerType, [string]$InstallArgs, [string]$FileName, [string]$Source
    )

    $package = New-ResolvedPackage -Name $Name -Version $Version -Arch $Arch -Url $Urls[0] -Category $Category -InstallerType $InstallerType -InstallArgs $InstallArgs -FileName $FileName -Source $Source -Disabled
    if (-not (Test-ResolverArchitecture -Arch $Arch -Category $Category)) {
        $package.warning = "Excluded by the Windows $script:NativeArch architecture policy."
        return $package
    }

    $problems = [Collections.Generic.List[string]]::new()
    foreach ($url in $Urls) {
        $package.url = $url
        try {
            $package.expected_sha256 = Get-SignedDownloadHash $package
            $package.hash_origin = 'download'
            $package.install = $true
            $package.warning = 'SHA256 computed after validating the expected Authenticode publisher.'
            return $package
        } catch {
            $problems.Add($_.Exception.GetBaseException().Message)
        }
    }
    $package.warning = 'Could not verify an installer: ' + ($problems -join ' ')
    return $package
}

function Get-PropertyValue {
    param(
        [object]$InputObject,
        [string]$Name
    )

    if ($null -eq $InputObject) {
        return $null
    }

    $property = $InputObject.PSObject.Properties[$Name]
    if ($property) {
        return $property.Value
    }

    return $null
}

function New-SoftwareId {
    param(
        [string]$Name,
        [string]$Version,
        [string]$Arch
    )

    $raw = "$Name-$Version-$Arch".ToLowerInvariant()
    return (($raw -replace '[^a-z0-9]+', '-').Trim('-'))
}

function Resolve-CompanyName {
    param(
        [string]$Name,
        [string]$Source,
        [string]$Company = ''
    )

    if (-not [string]::IsNullOrWhiteSpace($Company)) {
        return $Company
    }

    switch -Regex ($Name) {
        '^(Microsoft Visual C\+\+ Redistributable|\.NET SDK|\.NET Desktop Runtime|PowerShell)' { return 'Microsoft' }
        '^Eclipse Temurin' { return 'Eclipse Adoptium' }
        '^7-Zip$' { return '7-Zip' }
        '^PDF24 Creator$' { return 'PDF24' }
        '^Adobe Acrobat Reader$' { return 'Adobe' }
        '^OpenVPN Connect$' { return 'OpenVPN' }
        '^OpenConnect GUI$' { return 'OpenConnect' }
        '^WireGuard$' { return 'WireGuard' }
    }

    switch -Regex ($Source) {
        '^Microsoft$|^\.NET releases-index$|^https://api\.github\.com/repos/PowerShell/PowerShell' { return 'Microsoft' }
        '^Adoptium API$' { return 'Eclipse Adoptium' }
        '^7-Zip' { return '7-Zip' }
        '^PDF24' { return 'PDF24' }
        '^Adobe|adobe\.com' { return 'Adobe' }
        '^OpenVPN' { return 'OpenVPN' }
        '^OpenConnect|openconnect' { return 'OpenConnect' }
        '^WireGuard' { return 'WireGuard' }
    }

    if (-not [string]::IsNullOrWhiteSpace($Source)) {
        return $Source
    }

    return $Name
}


function Get-VcRedistArtifactVersion {
    param([string]$Path, [string]$Arch)

    $info = [Diagnostics.FileVersionInfo]::GetVersionInfo($Path)
    if ($info.ProductVersion -notmatch '^14\.\d+\.\d+\.\d+\z' -or
        $info.ProductVersion -cne $info.FileVersion -or $info.OriginalFilename -ne "VC_redist.$Arch.exe" -or
        $info.ProductName -notmatch "^Microsoft Visual C\+\+ .+Redistributable \($Arch\)") {
        throw "Signed file is not a Visual C++ 14 $Arch redistributable with a full version."
    }
    return [version]$info.ProductVersion
}

function Get-VcRedistVersionedUri {
    param([version]$Version, [string]$Arch)

    if ($Version.Major -ne 14 -or $Version.Revision -lt 0) { throw 'Expected a four-part VC++ major 14 version.' }
    $vs = switch ($Version.Minor) {
        { $_ -ge 50 } { 18; break }
        { $_ -ge 30 -and $_ -le 44 } { 17; break }
        { $_ -ge 20 -and $_ -le 29 } { 16; break }
        { $_ -ge 10 -and $_ -le 19 } { 15; break }
        default { throw 'This VC++ release has no documented Microsoft version-specific URL pattern.' }
    }
    return "https://aka.ms/vs/$vs/release/$($Version.ToString(3))/VC_redist.$Arch.exe"
}

function Resolve-VcRedistCurrentPackage {
    param([string]$Name, [string]$Arch, [string]$Source)

    if (-not (Test-ResolverArchitecture $Arch 'Runtime')) {
        return New-ResolvedPackage -Name $Name -Arch $Arch -Source $Source -Disabled -Warning "Excluded by the Windows $script:NativeArch architecture policy."
    }
    $version = ''
    $fileName = "vc14_latest_$Arch.exe" # Preserve cache names for already verified releases.
    $discovery = 'https://aka.ms/vc14/vc_redist.' + $Arch + '.exe'
    $probe = New-SoftwareTemporaryDownloadPath $DownloadRoot $fileName
    try {
        $policy = Get-SoftwarePublisherPolicy ([pscustomobject]@{ name = $Name })
        $null = Invoke-SoftwareRequest -Uri $discovery -Destination $probe -TimeoutSec 180 -AllowedHosts $policy.Hosts
        Confirm-SoftwareSignature $probe -ExpectedPublishers $policy.Publishers
        $version = Get-VcRedistArtifactVersion $probe $Arch
        $url = Get-VcRedistVersionedUri $version $Arch
        $hash = (Get-FileHash -LiteralPath $probe -Algorithm SHA256).Hash.ToLowerInvariant()
        $pinned = New-SoftwareTemporaryDownloadPath $DownloadRoot $fileName
        try {
            $null = Invoke-SoftwareRequest -Uri $url -Destination $pinned -TimeoutSec 180 -AllowedHosts $policy.Hosts
            if ((Get-FileHash -LiteralPath $pinned -Algorithm SHA256).Hash -cne $hash.ToUpperInvariant()) {
                throw 'Microsoft version-specific URL did not return the same verified installer.'
            }
            Save-VerifiedSoftwareDownload $pinned $fileName $hash
        } finally {
            if ([IO.File]::Exists($pinned)) { [IO.File]::Delete($pinned) }
        }
        return New-ResolvedPackage -Name $Name -Version $version.ToString() -Arch $Arch -Url $url -InstallerType exe -InstallArgs '/install /quiet /norestart' `
            -FileName $fileName -ExpectedSha256 $hash -HashOrigin download -Source $Source -Warning 'Version and SHA256 verified against the signed Microsoft installer and its version-specific URL.'
    } catch {
        return New-ResolvedPackage -Name $Name -Version "$version" -Arch $Arch -Source $Source -Disabled -Warning $_.Exception.GetBaseException().Message
    } finally {
        if ([IO.File]::Exists($probe)) { [IO.File]::Delete($probe) }
    }
}

function Get-LegacyVcRedistPackages {
    $legacy = @(
        @('2008 SP1 MFC Security Update', '5/D/8/5D8C65CB-C849-4025-8E95-C3966CAFD8AE', 'vc2008_sp1_mfc', '8742bcbf24ef328a72d2a27b693cc7071e38d3bb4b9b44dec42aa3d2c8d61d92', 'c5e273a4a16ab4d5471e91c7477719a2f45ddadb76c7f98a38fa5074a6838654'),
        @('2010 SP1 MFC Security Update', '1/6/5/165255E7-1014-4D0A-B094-B6A430A6BFFC', 'vc2010_sp1_mfc', '99dce3c841cc6028560830f7866c9ce2928c98cf3256892ef8e6cf755147b0d8', 'f3b7a76d84d23f91957aa18456a14b4e90609e4ce8194c5653384ed38dada6f3'),
        @('2012 Update 4', '1/6/B/16B06F60-3B20-4FF2-B699-5E9B7962F9AE/VSU_4', 'vc2012_update4', 'b924ad8062eaf4e70437c8be50fa612162795ff0839479546ce907ffa8d6e386', '681be3e5ba9fd3da02c09d7e565adfa078640ed66a0d58583efad2c1e3cc4064'),
        @('2013 12.0.40664.0', '', 'vc2013_12.0.40664', '53b605d1100ab0a88b867447bbf9274b5938125024ba01f5105a9e178a3dcdbd', 'a4bba7701e355ae29c403431f871a537897c363e215cafe706615e270984f17c')
    )
    foreach ($definition in $legacy) {
        foreach ($arch in @('x86', 'x64')) {
            if ($definition[1]) {
                $url = "https://download.microsoft.com/download/$($definition[1])/vcredist_$arch.exe"
            } else {
                $url = 'https://aka.ms/highdpimfc2013{0}enu' -f $arch
            }
            $hash = if ($arch -eq 'x86') { $definition[3] } else { $definition[4] }
            New-ResolvedPackage -Name 'Microsoft Visual C++ Redistributable' -Version $definition[0] -Arch $arch -Url $url -InstallerType exe -InstallArgs '/q /norestart' -FileName "$($definition[2])_$arch.exe" -ExpectedSha256 $hash -HashOrigin catalog -Source Microsoft -Disabled:(-not $IncludeLegacy) -Warning 'Unsupported legacy redistributable. To enable the legacy set, resolve with -IncludeLegacy.'
        }
    }
}

function Resolve-VcRedistPackages {
    Get-LegacyVcRedistPackages
    foreach ($arch in @('x86', 'x64')) {
        Resolve-VcRedistCurrentPackage 'Microsoft Visual C++ Redistributable' $arch 'Microsoft'
    }
}

function Invoke-DotNetJson {
    param([string]$Uri, [string[]]$AllowedHosts)

    $address = Get-SoftwareHttpsUri $Uri
    Confirm-SoftwareOrigin $address $AllowedHosts
    if ($address.IdnHost -eq 'builds.dotnet.microsoft.com') {
        $mirror = 'https://dotnetcli.blob.core.windows.net' + $address.PathAndQuery
        try { return Invoke-Json $mirror -AllowedHosts $AllowedHosts } catch {
            Write-ResolveLog WARN 'The official .NET mirror is unavailable. Trying builds.dotnet.microsoft.com.'
        }
    }
    return Invoke-Json $address.AbsoluteUri -AllowedHosts $AllowedHosts
}

function Get-DotNetWindowsArchitectures {
    param([string]$Uri, [string]$Version, [string[]]$AllowedHosts)

    $policy = Invoke-DotNetJson $Uri -AllowedHosts $AllowedHosts
    $windows = @((Get-PropertyValue $policy 'families') | ForEach-Object {
        Get-PropertyValue $_ 'distributions'
    } | Where-Object { (Get-PropertyValue $_ 'id') -ceq 'windows' })
    if ((Get-PropertyValue $policy 'channel-version') -cne $Version -or $windows.Count -ne 1) {
        throw 'Microsoft Windows architecture metadata is missing or belongs to a different .NET channel.'
    }
    $architectures = $windows[0].PSObject.Properties['architectures']
    if (-not $architectures -or $architectures.Value -isnot [array] -or -not $architectures.Value.Count -or
        @($architectures.Value | Where-Object { $_ -isnot [string] -or $_ -notin @('x86', 'x64', 'arm64') }).Count) {
        throw 'Microsoft Windows architecture metadata is invalid.'
    }
    return $architectures.Value
}

function Resolve-DotNetPackages {
    $source = '.NET releases-index'
    $requiredChannels = $script:RequiredDotNetChannels
    $legacyChannels = @('5.0', '6.0', '7.0', '8.0', '9.0')
    $script:RetiredDotNetChannels = @()
    $script:UnsupportedDotNetPackages = @{}
    $metadataHosts = @('builds.dotnet.microsoft.com', 'dotnetcli.blob.core.windows.net')
    $index = Invoke-DotNetJson 'https://builds.dotnet.microsoft.com/dotnet/release-metadata/releases-index.json' -AllowedHosts $metadataHosts
    $rawChannels = $index.PSObject.Properties['releases-index']
    if (-not $rawChannels -or $rawChannels.Value -isnot [array] -or -not $rawChannels.Value.Count) {
        throw 'The .NET release index has no channel list.'
    }
    $seen = @{}
    $channels = @(foreach ($channel in $rawChannels.Value) {
        $version = Get-PropertyValue $channel 'channel-version'
        $product = Get-PropertyValue $channel 'product'
        $phase = Get-PropertyValue $channel 'support-phase'
        if ($version -isnot [string] -or $version -cnotmatch '^\d+\.\d+\z' -or
            $product -isnot [string] -or -not $product.Trim() -or
            $phase -isnot [string] -or $phase -cnotin @('preview', 'go-live', 'active', 'maintenance', 'eol') -or
            $seen.ContainsKey($version)) {
            throw "Invalid or repeated .NET channel record '$version' in the release index."
        }
        $seen[$version] = $true
        if ($product -ceq '.NET' -and ($version -cin $requiredChannels -or $version -cin $legacyChannels)) { $channel }
    })
    foreach ($required in $requiredChannels) {
        if ($required -notin @($channels | ForEach-Object 'channel-version')) { throw "Required .NET channel $required is missing from the release index." }
    }
    $supported = @($channels | Where-Object { $_.'support-phase' -in @('active', 'maintenance') })
    $legacy = @($channels | Where-Object { $_.'support-phase' -eq 'eol' })
    $script:RetiredDotNetChannels = @($legacy | ForEach-Object 'channel-version')
    if (-not $supported.Count) { throw 'No supported .NET channels were found in the release index.' }

    foreach ($channel in ($supported + $legacy)) {
        $version = $channel.'channel-version'
        $isLegacy = $channel.'support-phase' -eq 'eol'
        if ($isLegacy -and -not $IncludeLegacy) {
            New-ResolvedPackage -Name ".NET $version" -Version $version -Source $source -Disabled -Warning 'Unsupported channel. To enable the legacy set, resolve with -IncludeLegacy.'
            continue
        }

        $architectures = @('x86', 'x64')
        $names = @(".NET SDK $version", ".NET Desktop Runtime $version")
        $latestRelease = Get-PropertyValue $channel 'latest-release'
        $latestSdk = Get-PropertyValue $channel 'latest-sdk'
        try {
            if (-not $isLegacy) {
                $architectures = @(Get-DotNetWindowsArchitectures (Get-PropertyValue $channel 'supported-os.json') $version $metadataHosts)
            }
            $applicable = @($architectures | Where-Object { $_ -in @('x86', 'x64') -and (Test-ResolverArchitecture $_ 'Runtime') })
            if ($applicable.Count -or -not $isLegacy) {
                $releases = Invoke-DotNetJson $channel.'releases.json' -AllowedHosts $metadataHosts
                $versionPattern = '^' + [regex]::Escape($version) + '\.[0-9]+$'
                if ($latestRelease -cnotmatch $versionPattern -or $latestSdk -cnotmatch $versionPattern) {
                    throw 'The latest release or SDK version does not match the channel.'
                }
                $release = (Get-PropertyValue $releases 'releases') | Where-Object { (Get-PropertyValue $_ 'release-version') -eq $latestRelease } | Select-Object -First 1
                $allSdks = @((Get-PropertyValue $releases 'releases') | ForEach-Object { Get-PropertyValue $_ 'sdks' })
                $sdk = $allSdks | Where-Object { (Get-PropertyValue $_ 'version') -eq $latestSdk } | Select-Object -First 1
                if (-not $release -or -not $sdk) { throw 'The latest release or SDK is missing from channel metadata.' }
            } else {
                $release = $null
                $sdk = $null
            }
        } catch {
            $reason = ".NET $version metadata failed: $($_.Exception.GetBaseException().Message)"
            if (-not $isLegacy) { $script:RequiredResolverErrors.Add($reason) }
            New-ResolvedPackage -Name ".NET $version" -Version $version -Source $source -Disabled -Warning $reason
            continue
        }

        foreach ($component in @(
            @{ Name = $names[0]; Data = $sdk; Stem = 'dotnet-sdk'; Version = $latestSdk },
            @{ Name = $names[1]; Data = (Get-PropertyValue $release 'windowsdesktop'); Stem = 'windowsdesktop-runtime'; Version = $latestRelease }
        )) {
            $filesProperty = if ($component.Data) { $component.Data.PSObject.Properties['files'] }
            if (-not $filesProperty -or $filesProperty.Value -isnot [array] -or
                (Get-PropertyValue $component.Data 'version') -cne $component.Version) {
                $reason = "$($component.Name): Microsoft release metadata has a missing or invalid installer list or version."
                if (-not $isLegacy) { $script:RequiredResolverErrors.Add($reason) }
                foreach ($arch in @('x86', 'x64')) {
                    New-ResolvedPackage -Name $component.Name -Version $version -Arch $arch -Source $source -Disabled -Warning $reason
                }
                continue
            }
            foreach ($arch in @('x86', 'x64')) {
                if (-not (Test-ResolverArchitecture $arch 'Runtime')) {
                    New-ResolvedPackage -Name $component.Name -Version $version -Arch $arch -Source $source -Disabled -Warning "Excluded by the Windows $script:NativeArch architecture policy."
                    continue
                }
                $files = @($filesProperty.Value | Where-Object {
                    (Get-PropertyValue $_ 'rid') -ceq "win-$arch" -and
                        (Get-PropertyValue $_ 'name') -ceq "$($component.Stem)-win-$arch.exe"
                })
                if ($arch -notin $architectures) {
                    if ($files.Count) {
                        $reason = "$($component.Name) Windows ${arch}: Microsoft support and release metadata disagree on this architecture."
                        $script:RequiredResolverErrors.Add($reason)
                    } else {
                        $reason = 'Microsoft declares this Windows architecture unsupported for this channel, and the release has no Windows installer for it.'
                        $script:UnsupportedDotNetPackages["$($component.Name)|$arch"] = $true
                    }
                    New-ResolvedPackage -Name $component.Name -Version $version -Arch $arch -Source $source -Disabled -Warning $reason
                    continue
                }
                try {
                    if ($files.Count -ne 1) { throw 'Expected one installer in channel metadata.' }
                    $hash = Get-PropertyValue $files[0] 'hash'
                    $url = Get-PropertyValue $files[0] 'url'
                    $fileVersion = Get-PropertyValue $component.Data 'version'
                    if ($hash -notmatch '^[a-fA-F0-9]{128}\z') { throw 'Published SHA512 digest is missing or invalid.' }
                    $fileUri = Get-SoftwareHttpsUri $url
                    Confirm-SoftwareOrigin $fileUri @(Get-SoftwareVendorHosts $component.Name)
                    $fileName = [IO.Path]::GetFileName($fileUri.AbsolutePath)
                    if ($fileName -cne "$($component.Stem)-$fileVersion-win-$arch.exe") { throw 'The installer URL does not match the product, version and Windows architecture.' }
                } catch {
                    $reason = "$($component.Name) Windows ${arch}: $($_.Exception.GetBaseException().Message)"
                    if (-not $isLegacy -and $arch -eq $script:NativeArch) { $script:RequiredResolverErrors.Add($reason) }
                    New-ResolvedPackage -Name $component.Name -Version $version -Arch $arch -Source $source -Disabled -Warning $reason
                    continue
                }
                $warning = if ($isLegacy) { 'Unsupported legacy .NET channel.' } else { '' }
                New-ResolvedPackage -Name $component.Name -Version $fileVersion -Arch $arch -Url $url -InstallerType exe -InstallArgs '/install /quiet /norestart' -FileName $fileName -ExpectedSha512 $hash -HashOrigin vendor -Source $source -Warning $warning
            }
        }
    }
}

function Get-TemurinArtifactIdentity {
    param([object]$Asset, [int]$Major)

    $metadata = Get-PropertyValue $Asset 'version'
    $numbers = @{}
    foreach ($field in @('major', 'minor', 'security', 'patch', 'build')) {
        $value = Get-PropertyValue $metadata $field
        if ($field -eq 'patch' -and $null -eq $value) { $value = 0 }
        if ("$value" -notmatch '^\d{1,6}\z') { throw "Invalid Adoptium version field '$field'." }
        $numbers[$field] = [int]$value
    }
    if ($numbers.major -ne $Major) { throw 'Adoptium version does not match the requested Java major.' }
    $base = '{0}.{1}.{2}' -f $numbers.major, $numbers.minor, $numbers.security
    if ($Major -eq 8) {
        if ($numbers.minor -ne 0 -or $numbers.patch -ne 0) { throw 'Invalid Java 8 release version.' }
        $stamp = '8u{0}b{1:D2}' -f $numbers.security, $numbers.build
        $tag = 'jdk8u{0}-b{1:D2}' -f $numbers.security, $numbers.build
        $openjdk = '1.8.0_{0}-b{1:D2}' -f $numbers.security, $numbers.build
    } else {
        $releaseNumber = if ($numbers.patch) { "$base.$($numbers.patch)" } else { $base }
        $stamp = "${releaseNumber}_$($numbers.build)"
        $openjdk = "${releaseNumber}+$($numbers.build)"
        $tag = "jdk-$openjdk"
    }
    $encodedBuild = ([long]$numbers.patch * 100000000) + $numbers.build
    $semver = "${base}+$encodedBuild"
    $optional = Get-PropertyValue $metadata 'optional'
    if ($optional -ceq 'LTS') { $openjdk += '-LTS'; $semver += '.0.LTS' }
    if ((Get-PropertyValue $Asset 'release_name') -cne $tag -or (Get-PropertyValue $metadata 'openjdk_version') -cne $openjdk -or
        (Get-PropertyValue $metadata 'semver') -cne $semver) {
        throw 'Adoptium version fields and release tag do not identify the same release.'
    }
    return [pscustomobject]@{ Stamp = $stamp; Tag = $tag; Version = $semver }
}

function Resolve-TemurinPackages {
    $source = 'Adoptium API'
    foreach ($major in $script:TemurinMajors) {
        foreach ($imageType in @('jdk', 'jre')) {
            foreach ($arch in @('x86', 'x64')) {
                $name = "Eclipse Temurin $($imageType.ToUpperInvariant()) $major"
                $apiArchs = if ($arch -eq 'x86') { @('x32', 'x86') } else { @('x64') }
                $asset = $null
                $reason = 'No Windows installer is available.'
                foreach ($apiArch in $apiArchs) {
                    $uri = "https://api.adoptium.net/v3/assets/latest/$major/hotspot?architecture=$apiArch&heap_size=normal&image_type=$imageType&jvm_impl=hotspot&os=windows&vendor=eclipse"
                    try {
                        $asset = Invoke-Json $uri -AllowedHosts 'api.adoptium.net' | Where-Object {
                            $binary = Get-PropertyValue $_ 'binary'
                            $installer = Get-PropertyValue $binary 'installer'
                            (Get-PropertyValue $binary 'os') -ceq 'windows' -and
                                (Get-PropertyValue $binary 'image_type') -ceq $imageType -and
                                (Get-PropertyValue $binary 'architecture') -in $apiArchs -and
                                (Get-PropertyValue $installer 'link') -and
                                (Get-PropertyValue $installer 'checksum') -match '^[a-fA-F0-9]{64}\z'
                        } | Select-Object -First 1
                        if ($asset) { break }
                    } catch { $reason = $_.Exception.GetBaseException().Message }
                }
                if (-not $asset) {
                    New-ResolvedPackage -Name $name -Version "$major" -Arch $arch -Source $source -Disabled -Warning $reason
                    continue
                }

                try {
                    $installer = $asset.binary.installer
                    $file = [string](Get-PropertyValue $installer 'name')
                    $type = [IO.Path]::GetExtension($file).TrimStart('.').ToLowerInvariant()
                    $fileArch = if ($arch -eq 'x86') { 'x86-32' } else { 'x64' }
                    $identity = Get-TemurinArtifactIdentity $asset $major
                    if ($type -notin @('exe', 'msi') -or $file -cne "OpenJDK${major}U-${imageType}_${fileArch}_windows_hotspot_$($identity.Stamp).$type") {
                        throw 'Installer name does not match the requested Java release, architecture or image type.'
                    }
                    $url = Get-SoftwareHttpsUri $installer.link
                    Confirm-SoftwareOrigin $url 'github.com'
                    if ([uri]::UnescapeDataString($url.AbsolutePath) -cne "/adoptium/temurin${major}-binaries/releases/download/$($identity.Tag)/$file") {
                        throw 'Installer link does not match the Adoptium release asset.'
                    }
                    $args = if ($type -eq 'exe') { '/quiet /norestart' } else { '' }
                    New-ResolvedPackage -Name $name -Version $identity.Version -Arch $arch -Url $url.AbsoluteUri -InstallerType $type -InstallArgs $args -FileName $file -ExpectedSha256 $installer.checksum -HashOrigin vendor -Source $source
                } catch {
                    New-ResolvedPackage -Name $name -Version "$major" -Arch $arch -Source $source -Disabled -Warning $_.Exception.GetBaseException().Message
                }
            }
        }
    }
}

function Get-GitHubReleaseAssetUri {
    param([object]$Asset, [string]$Repository, [string]$Tag, [string]$Name)

    $url = Get-SoftwareHttpsUri (Get-PropertyValue $Asset 'browser_download_url')
    Confirm-SoftwareOrigin $url 'github.com'
    $expectedPath = "/$Repository/releases/download/$Tag/$Name"
    if ($url.AbsolutePath -cne $expectedPath) { throw 'Asset URL does not match its repository, tag and file name.' }
    return $url.AbsoluteUri
}

function Resolve-SevenZipPackages {
    $source = '7-Zip GitHub release'
    $release = Get-PublishedGitHubReleases 'https://api.github.com/repos/ip7z/7zip/releases' | Where-Object { $_.tag_name -cmatch '^v?26\.\d+\z' } |
        Sort-Object { [version]$_.tag_name.TrimStart('v') } -Descending | Select-Object -First 1
    if (-not $release) { throw 'No stable 7-Zip major 26 release was found.' }
    $version = ([string]$release.tag_name).TrimStart('v')
    if ($version -notmatch '^\d+\.\d+$') { throw 'Could not determine latest 7-Zip version.' }
    $compact = $version -replace '\.', ''
    foreach ($arch in @('x86', 'x64')) {
        $suffix = if ($arch -eq 'x64') { '-x64' } else { '' }
        $name = "7z$compact$suffix.exe"
        try {
            $assets = @($release.assets | Where-Object name -CEQ $name)
            if ($assets.Count -ne 1) { throw 'Expected one Windows EXE in the release.' }
            $url = Get-GitHubReleaseAssetUri $assets[0] 'ip7z/7zip' $release.tag_name $name
            $digest = Get-PropertyValue $assets[0] 'digest'
            if ($digest -notmatch '^sha256:([a-fA-F0-9]{64})\z') { throw 'No published SHA256 is available for this release asset.' }
            New-ResolvedPackage -Name '7-Zip' -Version $version -Arch $arch -Url $url -Category Application -InstallerType exe -InstallArgs '/S' -FileName "7zip-$version-$arch.exe" -ExpectedSha256 $Matches[1] -HashOrigin vendor -Source $source
        } catch {
            New-ResolvedPackage -Name '7-Zip' -Version $version -Arch $arch -Source $source -Disabled -Warning $_.Exception.GetBaseException().Message
        }
    }
}

function Resolve-Pdf24Packages {
    $source = 'PDF24 versions page'
    $html = Invoke-SoftwareRequest -Uri 'https://creator.pdf24.org/listVersions.php' -AllowedHosts 'creator.pdf24.org'
    $rows = foreach ($match in [regex]::Matches($html, '(?is)<tr\b[^>]*>(.*?)</tr\s*>')) {
        $row = $match.Groups[1].Value
        $file = [regex]::Match($row, 'pdf24-creator-(?<version>\d+\.\d+(?:\.\d+)?)-(?<arch>x86|x64)\.msi', 'IgnoreCase')
        if (-not $file.Success -or $file.Groups['version'].Value -notmatch '^11\.') { continue }
        $hashes = @([regex]::Matches($row, '(?i)(?<![0-9a-f])[0-9a-f]{64}(?![0-9a-f])') | ForEach-Object { $_.Value.ToLowerInvariant() } | Select-Object -Unique)
        $hash = if ($hashes.Count -eq 1) { $hashes[0] } else { '' }
        [pscustomobject]@{ Version = $file.Groups['version'].Value; Arch = $file.Groups['arch'].Value; File = $file.Value; Hash = $hash }
    }
    $latest = $rows | Where-Object Arch -eq 'x64' | Sort-Object { [version]$_.Version } -Descending | Select-Object -First 1
    if (-not $latest) { throw 'Could not determine the latest PDF24 MSI version.' }

    foreach ($arch in @('x86', 'x64')) {
        $matching = @($rows | Where-Object { $_.Version -eq $latest.Version -and $_.Arch -eq $arch })
        if ($matching.Count -ne 1 -or -not $matching[0].Hash) {
            New-ResolvedPackage -Name 'PDF24 Creator' -Version $latest.Version -Arch $arch -Source $source -Disabled -Warning 'No unambiguous checksum was found in the matching MSI row.'
            continue
        }
        $row = $matching[0]
        New-ResolvedPackage -Name 'PDF24 Creator' -Version $row.Version -Arch $arch -Url "https://download.pdf24.org/$($row.File)" -Category Application -InstallerType msi -FileName $row.File -ExpectedSha256 $row.Hash -HashOrigin vendor -Source $source
    }
}

function Get-PowerShellLtsChannels {
    param([DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)

    $source = 'https://learn.microsoft.com/en-us/lifecycle/products/powershell'
    $doc = Invoke-SoftwareRequest -Uri $source -AllowedHosts 'learn.microsoft.com'
    $rows = [regex]::Matches($doc, '(?is)<tr\b[^>]*>(.*?)</tr\s*>')
    $seen = @{}
    foreach ($row in $rows) {
        $cells = [regex]::Matches($row.Groups[1].Value, '(?is)<td\b[^>]*>(.*?)</td\s*>')
        if (-not $cells.Count) { continue }
        $label = [Net.WebUtility]::HtmlDecode(($cells[0].Groups[1].Value -replace '<[^>]*>', '')).Trim()
        if ($label -notmatch '^PowerShell\s+(7\.\d+)\s+\(LTS\)\z') { continue }
        $channel = $Matches[1]
        if ($seen.ContainsKey($channel)) { throw "Microsoft Learn lists PowerShell $channel LTS more than once." }
        if ($cells.Count -ne 3) { throw "Microsoft Learn returned incomplete dates for PowerShell $channel LTS." }
        $dates = @(foreach ($cell in @($cells[1], $cells[2])) {
            $time = [regex]::Matches($cell.Groups[1].Value, '(?i)<local-time\b[^>]*\bdatetime\s*=\s*"([^"]+)"')
            $parsed = [DateTimeOffset]::MinValue
            if ($time.Count -ne 1 -or -not [DateTimeOffset]::TryParse(
                [Net.WebUtility]::HtmlDecode($time[0].Groups[1].Value), [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)) {
                throw "Microsoft Learn returned an invalid date for PowerShell $channel LTS."
            }
            $parsed
        })
        if ($dates[0] -gt $dates[1]) { throw "Microsoft Learn returned reversed dates for PowerShell $channel LTS." }
        $seen[$channel] = $true
        [pscustomobject]@{ Channel = $channel; Supported = $dates[0] -le $Now -and $dates[1] -ge $Now; Retired = $dates[1] -lt $Now }
    }
    if (-not $seen.Count) { throw 'Microsoft Learn returned no PowerShell major 7 LTS releases.' }
}

function Get-PublishedGitHubReleases {
    param([string]$Source, [ValidateRange(1, 32)][int]$MaxPages = 32)

    $seen = @{}
    $seenPages = @{}
    $uri = '{0}?per_page=100&page=1' -f $Source
    $size = 0L
    for ($page = 1; $uri; $page++) {
        if ($page -gt $MaxPages -or $seenPages.ContainsKey($uri)) { throw 'GitHub release pagination exceeded the page limit or repeated an address.' }
        $seenPages[$uri] = $true
        $response = Invoke-Json $uri -AllowedHosts 'api.github.com' -ExpectArray -IncludeHeaders -MaxBytes 16MB
        $size += $response.ByteCount
        if ($size -gt 128MB) { throw 'GitHub release pagination exceeded the 128 MiB response limit.' }
        $releases = $response.Items
        foreach ($release in $releases) {
            $tag = Get-PropertyValue $release 'tag_name'
            $draft = Get-PropertyValue $release 'draft'
            $prerelease = Get-PropertyValue $release 'prerelease'
            if ($tag -isnot [string] -or -not $tag.Trim() -or $seen.ContainsKey($tag) -or
                $draft -isnot [bool] -or $prerelease -isnot [bool]) {
                throw 'Invalid or repeated record while paging through GitHub releases.'
            }
            $seen[$tag] = $true
            if (-not $draft -and -not $prerelease) {
                $assets = $release.PSObject.Properties['assets']
                if (-not $assets -or $assets.Value -isnot [array]) { throw "GitHub release $tag has incomplete asset metadata." }
                $release
            }
        }
        $uri = $null
        foreach ($link in $response.Link) {
            if (-not $link) { continue }
            foreach ($value in ($link -split ',\s*(?=<)')) {
                if ($value -notmatch '^\s*<([^>]+)>\s*;\s*rel="([a-z]+)"\s*\z') { throw 'GitHub returned an invalid release pagination header.' }
                if ($Matches[2] -ne 'next') { continue }
                if ($uri -or -not $releases.Count) { throw 'GitHub returned contradictory next-page information for releases.' }
                $next = Get-SoftwareHttpsUri $Matches[1]
                Confirm-SoftwareOrigin $next 'api.github.com'
                if ($next.Fragment -or ($next.AbsolutePath -cne ([uri]$Source).AbsolutePath -and
                    $next.AbsolutePath -cnotmatch '^/repositories/\d+/releases\z')) { throw 'GitHub release pagination leaves the releases endpoint.' }
                $uri = $next.AbsoluteUri
            }
        }
    }
}

function Resolve-PowerShellPackages {
    $source = 'https://api.github.com/repos/PowerShell/PowerShell/releases'
    $script:RetiredPowerShellChannels = @()
    $channels = @(Get-PowerShellLtsChannels)
    $script:RetiredPowerShellChannels = @($channels | Where-Object Retired | ForEach-Object Channel)
    $activeChannels = @($channels | Where-Object Supported | ForEach-Object Channel)
    if (-not $activeChannels.Count) { throw 'Microsoft lists no supported PowerShell major 7 LTS channel.' }
    $releases = @(Get-PublishedGitHubReleases $source | Where-Object {
        $_.tag_name -cmatch '^v(7\.\d+)\.\d+\z' -and $Matches[1] -in $activeChannels
    } | Sort-Object { [version]$_.tag_name.Substring(1) } -Descending)
    if (-not $releases.Count) { throw 'No stable release in a supported PowerShell major 7 LTS channel was found.' }

    $releaseHashes = @{}
    foreach ($arch in @('x86', 'x64')) {
        $release = $releases | Where-Object {
            $_.assets | Where-Object name -CEQ ('PowerShell-{0}-win-{1}.msi' -f $_.tag_name.Substring(1), $arch)
        } | Select-Object -First 1
        if (-not $release) {
            New-ResolvedPackage -Name 'PowerShell' -Arch $arch -Source $source -Disabled -Warning 'No Windows MSI in a supported PowerShell major 7 LTS release was published.'
            continue
        }
        $version = $release.tag_name.Substring(1)
        $fileName = "PowerShell-$version-win-$arch.msi"
        try {
            $assets = @($release.assets | Where-Object name -CEQ $fileName)
            if ($assets.Count -ne 1) { throw "Expected one Windows $arch MSI in the PowerShell $version LTS release." }
            $url = Get-GitHubReleaseAssetUri $assets[0] 'PowerShell/PowerShell' $release.tag_name $fileName
            $digest = Get-PropertyValue $assets[0] 'digest'
            if ($digest -match '^sha256:([a-fA-F0-9]{64})\z') {
                New-ResolvedPackage -Name 'PowerShell' -Version $version -Arch $arch -Url $url -Category Application -InstallerType msi -FileName $fileName -ExpectedSha256 $Matches[1] -HashOrigin vendor -Source $source
                continue
            }
            if (-not $releaseHashes.ContainsKey($version)) {
                $releaseHashes[$version] = ''
                $hashAssets = @($release.assets | Where-Object name -CEQ 'hashes.sha256')
                if ($hashAssets.Count -eq 1) {
                    try {
                        $hashUrl = Get-GitHubReleaseAssetUri $hashAssets[0] 'PowerShell/PowerShell' $release.tag_name 'hashes.sha256'
                        $bytes = Invoke-SoftwareRequest -Uri $hashUrl -Binary -AllowedHosts @(Get-SoftwareVendorHosts 'PowerShell')
                        $encoding = if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xff -and $bytes[1] -eq 0xfe) { [Text.Encoding]::Unicode } else { [Text.Encoding]::UTF8 }
                        $releaseHashes[$version] = $encoding.GetString($bytes).TrimStart([char]0xfeff)
                    } catch { Write-ResolveLog WARN 'PowerShell checksum asset could not be read. Fallback requires the expected Authenticode publisher.' }
                }
            }
            $matchesForFile = [regex]::Matches($releaseHashes[$version], '(?m)^([a-fA-F0-9]{64})[ \t]+\*?' + [regex]::Escape($fileName) + '[ \t]*\r?$')
            if ($matchesForFile.Count -eq 1) {
                New-ResolvedPackage -Name 'PowerShell' -Version $version -Arch $arch -Url $url -Category Application -InstallerType msi -FileName $fileName -ExpectedSha256 $matchesForFile[0].Groups[1].Value -HashOrigin vendor -Source $source
            } else {
                New-ResolvedDownload -Name 'PowerShell' -Version $version -Arch $arch -Urls $url -Category Application -InstallerType msi -FileName $fileName -Source $source
            }
        } catch {
            New-ResolvedPackage -Name 'PowerShell' -Version $version -Arch $arch -Source $source -Disabled -Warning $_.Exception.GetBaseException().Message
        }
    }
}

function Resolve-AdobeReaderPackages {
    foreach ($arch in @('x86', 'x64')) {
        New-ResolvedPackage -Name 'Adobe Acrobat Reader' -Arch $arch -Source 'Adobe release notes' -Disabled `
            -Warning 'A full installer is not verified. Adobe Continuous Track notes list patches for an existing installation.'
    }
}

function Resolve-OpenVpnConnectPackages {
    $source = 'https://openvpn.net/connect-docs/windows-release-notes/'
    $html = Invoke-SoftwareRequest -Uri $source -AllowedHosts @('openvpn.net', 'www.openvpn.net')
    $rows = @(foreach ($match in [regex]::Matches($html, '(?is)<tr\b[^>]*>(.*?)</tr\s*>')) {
        $text = [Net.WebUtility]::HtmlDecode(($match.Groups[1].Value -replace '<[^>]*>', ' ')).Trim()
        if ($text -cmatch '^(x64|x32|x86)\s*:\s*(openvpn-connect-(3\.\d+\.\d+\.\d+)_signed(_x86)?\.msi)\s+([a-fA-F0-9]{64})\z') {
            $arch = if ($Matches[1] -eq 'x64') { 'x64' } else { 'x86' }
            if (($arch -eq 'x86') -ne [bool]$Matches[4]) { continue }
            [pscustomobject]@{ Arch = $arch; File = $Matches[2]; Version = [version]$Matches[3]; Hash = $Matches[5] }
        }
    })
    $latest = $rows | Sort-Object Version -Descending | Select-Object -First 1
    if (-not $latest) { throw 'No versioned OpenVPN Connect Windows MSI with a published SHA256 was found.' }
    foreach ($arch in @('x86', 'x64')) {
        $matching = @($rows | Where-Object { $_.Version -eq $latest.Version -and $_.Arch -eq $arch })
        if ($matching.Count -ne 1) {
            New-ResolvedPackage -Name 'OpenVPN Connect' -Version $latest.Version.ToString() -Arch $arch -Source $source -Disabled -Warning 'No unambiguous SHA256 for the current version and architecture was found.'
            continue
        }
        $row = $matching[0]
        New-ResolvedPackage -Name 'OpenVPN Connect' -Version $row.Version.ToString() -Arch $arch -Url "https://packages.openvpn.net/connect/v3/$($row.File)" `
            -Category Application -InstallerType msi -FileName $row.File -ExpectedSha256 $row.Hash -HashOrigin vendor -Source $source
    }
}

function Resolve-OpenConnectGuiPackages {
    $source = 'OpenConnect GUI download page'
    $html = Invoke-SoftwareRequest -Uri 'https://gui.openconnect-vpn.net/download/' -AllowedHosts 'gui.openconnect-vpn.net'
    $versionMatch = [regex]::Match($html, 'Version\s+(\d+(?:\.\d+)+)', 'IgnoreCase')
    if (-not $versionMatch.Success) { throw 'Could not determine the OpenConnect GUI version.' }
    $version = $versionMatch.Groups[1].Value
    $fileName = "openconnect-gui-$version-win64.exe"
    New-ResolvedDownload -Name 'OpenConnect GUI' -Version $version -Arch x64 -Urls "https://www.infradead.org/openconnect-gui/download/$fileName" -Category Application -InstallerType exe -InstallArgs '/S' -FileName $fileName -Source $source
    New-ResolvedPackage -Name 'OpenConnect GUI' -Version $version -Arch x86 -Source $source -Disabled -Warning 'No Windows x86 installer is published.'
}

function Confirm-WireGuardMsi {
    param([string]$Path, [object]$Package)

    $installer = $database = $view = $summary = $null
    $properties = @{}
    $invoke = [Reflection.BindingFlags]::InvokeMethod
    $get = [Reflection.BindingFlags]::GetProperty
    try {
        $installer = New-Object -ComObject WindowsInstaller.Installer
        $database = $installer.GetType().InvokeMember('OpenDatabase', $invoke, $null, $installer, @($Path, 0))
        $view = $database.GetType().InvokeMember('OpenView', $invoke, $null, $database, @('SELECT `Property`, `Value` FROM `Property`'))
        $null = $view.GetType().InvokeMember('Execute', $invoke, $null, $view, $null)
        while (($record = $view.GetType().InvokeMember('Fetch', $invoke, $null, $view, $null))) {
            try {
                $key = $record.GetType().InvokeMember('StringData', $get, $null, $record, @(1))
                $properties[$key] = $record.GetType().InvokeMember('StringData', $get, $null, $record, @(2))
            } finally { $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($record) }
        }
        $summary = $database.GetType().InvokeMember('SummaryInformation', $get, $null, $database, @(0))
        $template = $summary.GetType().InvokeMember('Property', $get, $null, $summary, @(7)) -split ';', 2
        $platform = if ($Package.arch -eq 'x86') { 'Intel' } else { 'x64' }
        $expectedVersion = [version]$Package.version
        if ($expectedVersion.Build -lt 0) { $expectedVersion = [version]($expectedVersion.ToString() + '.0') }
        if ($properties['ProductName'] -cne 'WireGuard' -or $properties['Manufacturer'] -cne 'WireGuard LLC' -or
            $properties['ProductVersion'] -notmatch '^1\.\d+\.\d+\z' -or
            [version]$properties['ProductVersion'] -ne $expectedVersion -or $template[0] -ne $platform) {
            throw 'The WireGuard MSI identity, version or platform does not match the release asset.'
        }
    } finally {
        foreach ($object in @($summary, $view, $database, $installer)) {
            if ($null -ne $object) { $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($object) }
        }
    }
}

function Resolve-WireGuardPackages {
    $source = 'https://download.wireguard.com/windows-client/'
    $html = Invoke-SoftwareRequest -Uri $source -AllowedHosts 'download.wireguard.com'
    $assets = @(foreach ($match in [regex]::Matches($html, '(?i)\bhref\s*=\s*["'']([^"'']+)["'']')) {
        $uri = [uri]::new([uri]$source, [Net.WebUtility]::HtmlDecode($match.Groups[1].Value))
        if ($uri.AbsoluteUri -cmatch '^https://download\.wireguard\.com/windows-client/(wireguard-(x86|amd64)-(1\.\d+(?:\.\d+)?)\.msi)\z') {
            [pscustomobject]@{ Uri = $uri.AbsoluteUri; File = $Matches[1]; Platform = $Matches[2]; Version = [version]$Matches[3] }
        }
    })
    if (-not $assets.Count) { throw 'No versioned WireGuard MSI in major 1 was found on the official download page.' }
    foreach ($arch in @('x86', 'x64')) {
        $platform = if ($arch -eq 'x86') { 'x86' } else { 'amd64' }
        $asset = $assets | Where-Object Platform -CEQ $platform | Sort-Object Version -Descending | Select-Object -First 1
        if (-not $asset) {
            New-ResolvedPackage -Name 'WireGuard' -Arch $arch -Source $source -Disabled -Warning 'No WireGuard major 1 MSI for this architecture was published.'
            continue
        }
        New-ResolvedDownload -Name 'WireGuard' -Version $asset.Version.ToString() -Arch $arch -Urls $asset.Uri `
            -Category Application -InstallerType msi -FileName $asset.File -Source $source
    }
}

function Resolve-AllPackages {
    $resolvers = [ordered]@{
        'Resolve-VcRedistPackages' = 'Microsoft Visual C++ Redistributable'
        'Resolve-DotNetPackages' = '.NET'
        'Resolve-TemurinPackages' = 'Eclipse Temurin'
        'Resolve-SevenZipPackages' = '7-Zip'
        'Resolve-Pdf24Packages' = 'PDF24 Creator'
        'Resolve-PowerShellPackages' = 'PowerShell'
        'Resolve-AdobeReaderPackages' = 'Adobe Acrobat Reader'
        'Resolve-OpenVpnConnectPackages' = 'OpenVPN Connect'
        'Resolve-OpenConnectGuiPackages' = 'OpenConnect GUI'
        'Resolve-WireGuardPackages' = 'WireGuard'
    }
    foreach ($resolver in $resolvers.Keys) {
        try {
            Write-ResolveLog INFO "Resolving $($resolvers[$resolver])."
            & $resolver | ForEach-Object {
                $row = $_
                try {
                    Confirm-SoftwareManifest @($row)
                    if ($row.install) { $null = Get-SoftwareCachePath $DownloadRoot $row }
                    $row
                } catch {
                    if ($resolver -eq 'Resolve-DotNetPackages') { throw }
                    New-ResolvedPackage -Name $row.name -Version $row.version -Arch $row.arch -Source $row.source -Disabled `
                        -Warning "Invalid installer metadata: $($_.Exception.GetBaseException().Message)"
                }
            }
        } catch {
            $message = $_.Exception.GetBaseException().Message
            Write-ResolveLog WARN "$($resolvers[$resolver]): $message"
            if ($resolver -eq 'Resolve-DotNetPackages') { $script:RequiredResolverErrors.Add($message) }
            New-ResolvedPackage -Name $resolvers[$resolver] -Version '' -Source $resolver -Disabled -Warning $message
        }
    }
}

function Write-SoftwareManifest {
    param([object[]]$Packages, [string]$Path)

    Confirm-SoftwareManifest $Packages
    $paths = @{}
    foreach ($package in $Packages | Where-Object install) {
        $cachePath = Get-SoftwareCachePath $DownloadRoot $package
        if ($paths.ContainsKey($cachePath)) { throw "Cache path collision between '$($paths[$cachePath])' and '$($package.id)'." }
        $paths[$cachePath] = $package.id
    }
    if (-not $paths.Count) { throw 'No verified installable packages were resolved.' }

    $metadata = [ordered]@{
        schema_version = '2'
        generated_at = ([DateTimeOffset]::UtcNow.ToString('o'))
        os_arch = $script:NativeArch
        include_both_app_architectures = [bool]$IncludeBothAppArchitectures
        application_architecture_policy = if ($IncludeBothAppArchitectures) { 'both-app-architectures' } else { 'native-app-architecture-only' }
        include_legacy = [bool]$IncludeLegacy
    }
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add('# Generated by resolve.ps1.')
    $lines.Add('metadata:')
    foreach ($name in $metadata.Keys) {
        $lines.Add(('  {0}: {1}' -f $name, (ConvertTo-SoftwareYamlValue $metadata[$name])))
    }
    $lines.Add('packages:')
    foreach ($package in $Packages) {
        $lines.Add(('  - id: {0}' -f (ConvertTo-SoftwareYamlValue $package.id)))
        foreach ($field in $script:SoftwarePackageFields | Where-Object { $_ -ne 'id' }) {
            $lines.Add(('    {0}: {1}' -f $field, (ConvertTo-SoftwareYamlValue (Get-SoftwareField $package $field))))
        }
    }

    Confirm-SoftwareSafePath $Path
    $parent = [IO.Path]::GetDirectoryName($Path)
    $null = [IO.Directory]::CreateDirectory($parent)
    $candidate = Join-Path $parent ('.{0}.{1}.partial' -f [IO.Path]::GetFileName($Path), [guid]::NewGuid().ToString('N'))
    try {
        $text = [string]::Join([string][char]10, $lines.ToArray()) + [char]10
        [IO.File]::WriteAllText($candidate, $text, [Text.UTF8Encoding]::new($false))
        $null = Read-SoftwareManifest $candidate
        Move-SoftwareFileAtomic $candidate $Path
    } finally {
        if ([IO.File]::Exists($candidate)) { [IO.File]::Delete($candidate) }
    }
}

function Publish-ResolvedSoftwareManifest {
    param([object[]]$Packages, [string]$Path, [switch]$AllowPartial, [string[]]$AcceptReleaseReissue)

    if ($script:RequiredResolverErrors.Count) {
        throw ('Required .NET metadata was not resolved. Existing manifest preserved. ' + ($script:RequiredResolverErrors -join ' '))
    }
    $Path = (Get-SoftwareFullPath $Path).TrimEnd('.', ' ')
    $lock = Open-SoftwarePathLock $Path -Option 'OutputPath'
    try {
        Confirm-SoftwareSafePath $Path
        $existing = [IO.File]::Exists($Path)
        $previous = @(if ($existing) { Read-SoftwareManifest $Path })
        $stock = @(Get-StockSoftwareBaseline)
        $problems = @(Get-ResolvedSoftwareContinuityProblems -Stock $stock -Previous $previous -Candidate $Packages -AcceptReleaseReissue $AcceptReleaseReissue)
        $rejected = @($problems | Where-Object { -not $AllowPartial -or -not $_.OptionalOmission })
        if ($rejected.Count) {
            $prefix = if ($existing) { 'Existing manifest preserved.' } else { 'The new manifest does not satisfy the stock catalog.' }
            throw ($prefix + ' ' + (($rejected.Message | Select-Object -Unique) -join ' '))
        }
        foreach ($problem in $problems) { Write-ResolveLog WARN ("Partial catalog: " + $problem.Message) }
        Write-SoftwareManifest -Packages $Packages -Path $Path
    } finally { $lock.Dispose() }
}

function Get-StockSoftwareProfile {
    # Keep expected slots independent of software.yaml, which is also the default output.
    $runtimeNames = @('Microsoft Visual C++ Redistributable')
    foreach ($channel in $script:RequiredDotNetChannels) {
        $runtimeNames += @(".NET SDK $channel", ".NET Desktop Runtime $channel")
    }
    $verifiedApplications = @('7-Zip', 'PDF24 Creator', 'PowerShell', 'OpenVPN Connect', 'WireGuard')
    foreach ($arch in @('x86', 'x64')) {
        $names = $runtimeNames + $verifiedApplications + @(foreach ($major in $script:TemurinMajors) {
            if ($arch -eq 'x64' -or $major -le 17) { "Eclipse Temurin JDK $major"; "Eclipse Temurin JRE $major" }
        })
        foreach ($name in $names) {
            $version = if ($name -ceq 'Microsoft Visual C++ Redistributable') { 'v14 latest' } else { '' }
            [pscustomobject]@{ id = (New-SoftwareId $name $version $arch); name = $name; version = $version; arch = $arch; install = $true }
        }
    }
    if ($IncludeLegacy) { Get-LegacyVcRedistPackages }
}

function Get-StockSoftwareBaseline {
    $stock = @(if ([IO.File]::Exists($script:StockSoftwareManifest)) { Read-SoftwareManifest $script:StockSoftwareManifest })
    $slots = @{}
    foreach ($row in (@(Get-StockSoftwareProfile) + $stock)) {
        $category = if ($row.name -in $script:SoftwareApplications) { 'Application' } else { 'Runtime' }
        if (-not (Test-ResolverArchitecture $row.arch $category) -or
            (Get-SoftwareHostExclusionReason $row.name $row.arch $script:NativeArch)) { continue }
        if ($row.install -or ($row.url -and $row.warning -match '^Excluded by the Windows (?:x86|x64) architecture policy\.$') -or
            ($IncludeLegacy -and (Get-SoftwareField $row 'hash_origin') -ceq 'catalog')) {
            $row.install = $true
            $slots[(Get-SoftwareReleaseSlot $row)] = $row
        }
    }
    $slots.Values | Sort-Object -Property id
}

function Get-SoftwareReleaseSlot {
    param([object]$Package)

    if ($Package.name -ceq 'Microsoft Visual C++ Redistributable' -and
        $Package.version -notmatch '^(?:v14 latest|14\.\d+\.\d+\.\d+)\z') {
        return "$($Package.name)|$($Package.arch)|$($Package.version)"
    }
    return "$($Package.name)|$($Package.arch)"
}

function Test-ConfirmedSoftwareRetirement {
    param([object]$Package, [hashtable]$CandidateSlots)

    if (Get-SoftwareHostExclusionReason $Package.name $Package.arch $script:NativeArch) { return $true }
    if ($Package.name -in $script:SoftwareApplications -and
        -not (Test-ResolverArchitecture $Package.arch 'Application')) { return $true }
    if ($Package.name -cmatch '^\.NET (?:SDK|Desktop Runtime) (\d+\.0)\z') {
        $channel = $Matches[1]
        return (-not $IncludeLegacy -and $channel -in $script:RetiredDotNetChannels) -or
            $script:UnsupportedDotNetPackages.ContainsKey((Get-SoftwareReleaseSlot $Package))
    }
    if ($Package.name -ceq 'PowerShell' -and $Package.version -match '^(7\.\d+)\.\d+\z') {
        return $Matches[1] -in $script:RetiredPowerShellChannels
    }
    if ($Package.name -ceq 'Microsoft Visual C++ Redistributable' -and -not $IncludeLegacy -and
        (Get-SoftwareField $Package 'hash_origin') -ceq 'catalog') {
        $slot = Get-SoftwareReleaseSlot $Package
        return $CandidateSlots.ContainsKey($slot)
    }
    return $false
}

function Get-ResolvedSoftwareContinuityProblems {
    param([object[]]$Stock, [object[]]$Previous, [object[]]$Candidate, [string[]]$AcceptReleaseReissue)

    $slots = @{}
    $enabled = @{}
    foreach ($row in $Candidate) {
        $slot = Get-SoftwareReleaseSlot $row
        $slots[$slot] = $true
        if ($row.install) {
            if ($enabled.ContainsKey($slot)) {
                throw "Duplicate active release slot '$slot' in the candidate ($($enabled[$slot].id) and $($row.id))."
            }
            $enabled[$slot] = $row
        }
    }

    $previousVersions = @{}
    $references = @(foreach ($row in $Previous | Where-Object install) {
        $slot = Get-SoftwareReleaseSlot $row
        $version = Get-ComparableSoftwareVersion $row.version
        $identity = if ($version) { [string]$version } else { $row.version }
        if (-not $previousVersions.ContainsKey($slot)) { $previousVersions[$slot] = @{} }
        $previousVersions[$slot][$identity] = $true
        [pscustomobject]@{ Package = $row; Version = $version; Stock = $false }
    })
    $references += @(foreach ($row in $Stock | Where-Object install) {
        [pscustomobject]@{ Package = $row; Version = (Get-ComparableSoftwareVersion $row.version); Stock = $true }
    })
    foreach ($reference in $references) {
        $row = $reference.Package
        $slot = Get-SoftwareReleaseSlot $row
        $hasPrevious = $previousVersions.ContainsKey($slot)
        if (-not $enabled.ContainsKey($slot)) {
            if (-not (Test-ConfirmedSoftwareRetirement $row $slots)) {
                $required = $row.arch -ceq $script:NativeArch -and $row.name -cmatch '^\.NET (?:SDK|Desktop Runtime) (\d+\.0)\z' -and
                    $Matches[1] -in $script:RequiredDotNetChannels
                [pscustomobject]@{
                    OptionalOmission = $reference.Stock -and -not $required
                    Message = "$($row.id) is missing or disabled without a confirmed reason."
                }
            }
            continue
        }
        $next = $enabled[$slot]
        $before = $reference.Version
        $after = Get-ComparableSoftwareVersion $next.version
        if ($before -and $after -and $after -lt $before) {
            [pscustomobject]@{ OptionalOmission = $false; Message = "$($row.id) would be downgraded from $before to $after." }
            continue
        }
        if ($row.version -cne $next.version -and -not ($before -and $after -and $before -eq $after)) { continue }
        $identity = if ($after) { [string]$after } else { $next.version }
        if ($reference.Stock -and $hasPrevious -and $previousVersions[$slot].ContainsKey($identity)) { continue }

        $changed = @(Get-SoftwareDigests $row | Where-Object { $_.Hash -ine (Get-SoftwareField $next "expected_$($_.Algorithm.ToLowerInvariant())") })
        if (-not $changed.Count) { continue }
        $digests = @(Get-SoftwareDigests $next | ForEach-Object { "$($_.Algorithm.ToLowerInvariant()):$($_.Hash.ToLowerInvariant())" })
        $confirmation = "$($next.id)=$($digests -join ',')"
        if ($confirmation -notin $AcceptReleaseReissue) {
            [pscustomobject]@{
                OptionalOmission = $false
                Message = "$($next.id) has different checksums for the same release. After verifying the reissue, use -AcceptReleaseReissue '$confirmation'."
            }
        }
    }
}

function Get-ComparableSoftwareVersion {
    param([string]$Version)

    # Adoptium encodes its patch and build in the numeric SemVer build field.
    return ($Version -replace '^(\d+\.\d+\.\d+)\+(\d+)(?:\.0\.LTS)?\z', '$1.$2') -as [version]
}

if ($MyInvocation.InvocationName -eq '.') { return }

$script:ResolveLogReady = $false
$script:RequiredResolverErrors = [Collections.Generic.List[string]]::new()
try {
    $script:NativeArch = Get-SoftwareArchitecture
    if (-not $OutputPath) { $OutputPath = Join-Path $PSScriptRoot 'software.yaml' }
    if (-not $DownloadRoot) { $DownloadRoot = Join-Path $PSScriptRoot '.download' }
    if (-not $LogPath) { $LogPath = Join-Path $PSScriptRoot ('.logs/resolve-{0:yyyyMMdd-HHmmss}-{1}.log' -f (Get-Date), $PID) }
    $OutputPath = Get-SoftwareFullPath $OutputPath
    $DownloadRoot = Get-SoftwareFullPath $DownloadRoot
    $LogPath = Get-SoftwareFullPath $LogPath
    Confirm-SoftwareLogPath -LogPath $LogPath -ManifestPath $OutputPath
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($LogPath))
    $script:ResolveLogReady = $true

    $packages = @(Resolve-AllPackages)
    foreach ($package in $packages | Where-Object { -not $_.install }) {
        Write-ResolveLog SKIPPED "$($package.id): $($package.warning)"
    }
    Publish-ResolvedSoftwareManifest -Packages $packages -Path $OutputPath -AllowPartial:$AllowPartial -AcceptReleaseReissue $AcceptReleaseReissue
    $enabledCount = @($packages | Where-Object install).Count
    Write-ResolveLog OK "Wrote $enabledCount enabled packages and $($packages.Count - $enabledCount) skipped entries to $OutputPath."
    exit 0
} catch {
    Write-ResolveLog ERROR $_.Exception.Message
    exit 1
}
