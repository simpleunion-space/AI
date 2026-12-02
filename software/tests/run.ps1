#Requires -Version 5.1
param([ValidateSet('x86', 'x64')][string]$ExpectedNativeArch)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if (Get-Variable PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue) {
    $PSNativeCommandUseErrorActionPreference = $false
}
$moduleRoot = Split-Path -Parent $PSScriptRoot
$repoRoot = Split-Path -Parent $moduleRoot
$testRoot = Join-Path $repoRoot ('.tmp/software-tests/' + [guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($testRoot)

. (Join-Path $moduleRoot 'install.ps1')
. (Join-Path $moduleRoot 'resolve.ps1')
$script:InstallLogReady = $false
$script:ResolveLogReady = $false
$script:NativeArch = 'x64'
$script:RequiredResolverErrors = [Collections.Generic.List[string]]::new()
$DownloadRoot = Join-Path $testRoot 'cache'
$encoding = [Text.UTF8Encoding]::new($false)
$shellExe = (Get-Process -Id $PID).Path

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -cne $Expected) { throw "$Message (expected '$Expected', got '$Actual')." }
}

function Assert-Throws {
    param([scriptblock]$Action, [string]$Message)
    try { $null = & $Action } catch { return }
    throw $Message
}

function Write-FixtureText {
    param([string]$Path, [string]$Value)
    [IO.File]::WriteAllText($Path, $Value, $encoding)
}

function Get-FixtureBytes {
    param([string]$Path)
    return [Convert]::ToBase64String([IO.File]::ReadAllBytes($Path))
}

# Real round-trip of quoted text with Unicode, backslashes, quotes and newlines.
$scalar = 'C:\fixture\folder' + [char]34 + [char]10 + [char]0x41c
Assert-Equal (ConvertFrom-SoftwareYamlValue (ConvertTo-SoftwareYamlValue $scalar)) $scalar 'YAML escaped text round trip'
$data = 'fixture installer bytes'
$hashFile = Join-Path $testRoot 'sample.bin'
Write-FixtureText $hashFile $data
$sha = (Get-FileHash -LiteralPath $hashFile -Algorithm SHA256).Hash
$pkg = New-ResolvedPackage -Name 'Fixture' -Version '1.0' -Arch x64 -Url 'https://example.invalid/fixture.exe' -InstallerType exe -FileName fixture.exe -ExpectedSha256 $sha -HashOrigin vendor -Source Test -Warning $scalar
$fixtureManifest = Join-Path $testRoot 'valid.yaml'
Write-SoftwareManifest -Packages @($pkg) -Path $fixtureManifest
$manifestText = [IO.File]::ReadAllText($fixtureManifest)
Assert-Equal (@(Read-SoftwareManifest $fixtureManifest)[0].warning) $scalar 'UTF-8 manifest round trip'
Assert-Equal (Get-SoftwareInstallerCommand ([pscustomobject]@{ installer_type = 'msp' }) 'C:\fixture path\patch.msp').Arguments `
    '/p "C:\fixture path\patch.msp" /qn /norestart REINSTALL=ALL REINSTALLMODE=ecmus' 'Silent MSP applies the patch to the installed product'

foreach ($invalid in @(
    $manifestText.Replace('install: true', 'install: "false"'),
    $manifestText.Replace('install: true', ('install: true' + [char]10 + '    install: false')),
    $manifestText.Replace('install: true', ('install: true' + [char]10 + '    bogus: "value"')),
    $manifestText.Replace($sha, ('z' * 64)),
    $manifestText.Replace($sha, ($sha + '\n')),
    $manifestText.Replace($pkg.id, ($pkg.id + '\n')),
    $manifestText.Replace('installer_type: "exe"', 'installer_type: "msix"'),
    $manifestText.Replace('https://example.invalid', 'http://example.invalid')
)) {
    $badInput = Join-Path $testRoot 'invalid.yaml'
    Write-FixtureText $badInput $invalid
    Assert-Throws { Read-SoftwareManifest $badInput } 'Invalid manifest was accepted.'
}
$pkg.id = 'fixture-1-0-x64'
Assert-Throws { Confirm-SoftwareManifest @($pkg, $pkg) } 'Duplicate package IDs were accepted.'
[IO.File]::WriteAllText($badInput, $manifestText, [Text.Encoding]::Unicode)
Assert-Throws { Read-SoftwareManifest $badInput } 'Non-UTF-8 manifest was accepted.'
Assert-Throws { ConvertTo-SoftwarePathComponent 'NUL.exe' } 'Reserved Windows file name was accepted.'
Assert-Throws { ConvertTo-SoftwarePathComponent '..' } 'Parent path component was accepted.'
$current = [uri]'https://example.invalid/nested/start'
Assert-Equal (Get-SoftwareRedirectUri $current '../download').AbsoluteUri 'https://example.invalid/download' 'Relative HTTPS redirect'
Assert-Equal (Get-SoftwareRedirectUri $current 'https://cdn.example.invalid/fixture').Host 'cdn.example.invalid' 'HTTPS CDN redirect'
Assert-Equal (Get-SoftwareRedirectUri $current 'https://cdn.example.invalid/fixture' @('example.invalid', 'cdn.example.invalid')).Host 'cdn.example.invalid' 'Approved HTTPS CDN redirect'
Assert-Throws { Get-SoftwareRedirectUri $current 'https://other.example.invalid/fixture' @('example.invalid') } 'Unapproved HTTPS redirect was accepted.'
Assert-Throws { Get-SoftwareRedirectUri $current 'https://example.invalid:8443/fixture' @('example.invalid') } 'Unapproved HTTPS port was accepted.'
Assert-Throws { Get-SoftwareRedirectUri $current 'http://example.invalid/fixture' } 'HTTPS downgrade was accepted.'
Assert-Throws { Get-SoftwareRedirectUri $current 'https://fixture@cdn.example.invalid/fixture' } 'Redirect credentials were accepted.'
Assert-Throws { Confirm-SoftwareResponseUri $current 'https://other.example.invalid/nested/start' } 'Unexpected final response address was accepted.'
Confirm-SoftwareResponseUri $current $current

$savedWow = $env:PROCESSOR_ARCHITEW6432
try {
    $env:PROCESSOR_ARCHITEW6432 = 'ARM64'
    $hostArch = if ([Environment]::Is64BitOperatingSystem) { 'x64' } else { 'x86' }
    Assert-Equal (Get-SoftwareArchitecture) $hostArch 'Native Windows architecture ignores the process environment'
    if ($ExpectedNativeArch) { Assert-Equal $hostArch $ExpectedNativeArch 'Tests require the requested native Windows architecture' }
} finally {
    $env:PROCESSOR_ARCHITEW6432 = $savedWow
}
Assert-Equal (Get-SoftwareArchitectureName 0x8664) 'x64' 'Native machine fixture for x64'
Assert-Equal (Get-SoftwareArchitectureName 0x014c) 'x86' 'Native machine fixture for x86'
Assert-Throws { Get-SoftwareArchitectureName 0xaa64 } 'Native machine fixture for ARM64 did not fail fast.'
$checkedManifest = Read-SoftwareManifest (Join-Path $moduleRoot 'software.yaml') -IncludeMetadata
Assert-Throws { Confirm-SoftwareManifestArchitecture $checkedManifest.Metadata 'x86' } 'Native x64 snapshot was accepted on x86.'
Confirm-SoftwareManifestArchitecture $checkedManifest.Metadata 'x64'
Confirm-SoftwareManifestArchitecture ([ordered]@{}) 'x86'
Confirm-SoftwareManifestArchitecture ([ordered]@{
    os_arch = 'x64'; include_both_app_architectures = $true; application_architecture_policy = 'both-app-architectures'
}) 'x86'
$script:NativeArch = 'x86'
Assert-Equal (Test-ResolverArchitecture x64 Runtime) $false 'Runtime architecture filtering'
$script:NativeArch = 'x64'
Assert-Equal (Test-ResolverArchitecture x86 Application) $false 'Native-only application filtering'

& {
    function Invoke-SoftwareRequest { return [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'fixtures/pdf24.html')) }
    $rows = @(Resolve-Pdf24Packages)
    Assert-Equal $rows[0].install $false 'PDF24 row without digest is disabled'
    Assert-Equal $rows[0].expected_sha256 '' 'PDF24 row must not inherit another digest'
    Assert-Equal $rows[1].expected_sha256 ('a' * 64) 'PDF24 correct x64 digest'
    Assert-Equal $rows[1].version '11.81.0' 'PDF24 stays on major 11'
}

& {
    function Invoke-SoftwareRequest {
        param([string]$Uri, [string[]]$AllowedHosts)
        Assert-Equal ($AllowedHosts -contains 'openvpn.net') $true 'OpenVPN metadata HTTPS hosts'
        return [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'fixtures/openvpn.html'))
    }
    $rows = @(Resolve-OpenVpnConnectPackages)
    Assert-Equal $rows.Count 2 'OpenVPN publishes one row per architecture'
    Assert-Equal $rows[0].install $false 'Native-only policy excludes x86 OpenVPN'
    Assert-Equal $rows[1].version '3.9.0.5008' 'OpenVPN carries the version associated with the checksum'
    Assert-Equal $rows[1].url 'https://packages.openvpn.net/connect/v3/openvpn-connect-3.9.0.5008_signed.msi' 'OpenVPN uses a version-specific vendor URL'
    Assert-Equal $rows[1].expected_sha256 ('b' * 64) 'OpenVPN matches the digest to the correct architecture and version'
    Assert-Equal $rows[1].hash_origin 'vendor' 'OpenVPN prefers the published SHA256'
    $script:NativeArch = 'x86'
    try {
        $rows = @(Resolve-OpenVpnConnectPackages)
        Assert-Equal $rows[0].install $false 'Native x86 OS cannot install OpenVPN Connect'
        Assert-Equal $rows[0].warning 'OpenVPN Connect requires 64-bit Windows.' 'OpenVPN distinguishes the OS from the MSI architecture'
    } finally { $script:NativeArch = 'x64' }
}

& {
    $state = @{ Pages = [Collections.Generic.List[string]]::new(); InvalidDates = $false; Next = 'https://api.github.com/repositories/123/releases?per_page=100&page=2' }
    function Invoke-SoftwareRequest {
        param([string]$Uri, [string[]]$AllowedHosts)
        Assert-Equal $AllowedHosts 'learn.microsoft.com' 'Microsoft PowerShell lifecycle origin'
        $lifecycle = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'fixtures/powershell-lifecycle.html'))
        if ($state.InvalidDates) { return $lifecycle.Replace('11/15/2099 6:59:59 AM', 'invalid') }
        return $lifecycle
    }
    function Invoke-Json {
        param([string]$Uri, [string[]]$AllowedHosts, [switch]$IncludeHeaders, [long]$MaxBytes)
        Assert-Equal $AllowedHosts 'api.github.com' 'PowerShell metadata HTTPS hosts'
        Assert-Equal ([bool]$IncludeHeaders) $true 'Release discovery asks for Link metadata'
        Assert-Equal $MaxBytes 16MB 'Per-page response limit'
        $state.Pages.Add($Uri)
        if ($Uri -match '&page=1\z') {
            return [pscustomobject]@{ ByteCount = 100; Link = @('<' + $state.Next + '>; rel="next"'); Items = @(
                [pscustomobject]@{ tag_name = 'v8.0.0'; draft = $false; prerelease = $false; assets = @() },
                [pscustomobject]@{ tag_name = 'v7.8.0'; draft = $false; prerelease = $false; assets = @() },
                [pscustomobject]@{ tag_name = 'v7.7.0'; draft = $false; prerelease = $false; assets = @() }
            ) }
        }
        Assert-Equal $Uri $state.Next 'Release discovery follows the advertised next page'
        $file = 'PowerShell-7.6.10-win-x64.msi'
        return [pscustomobject]@{ ByteCount = 100; Link = @(); Items = @(
            [pscustomobject]@{ tag_name = 'v7.6.9'; draft = $false; prerelease = $false; assets = @() },
            [pscustomobject]@{ tag_name = 'v7.6.11'; draft = $true; prerelease = $false },
            [pscustomobject]@{ tag_name = 'v7.6.10'; draft = $false; prerelease = $false; assets = @(
                [pscustomobject]@{ name = 'PowerShell-7.6.10-win-x86.msi'; browser_download_url = 'https://github.com/other/project/releases/download/v7.6.10/PowerShell-7.6.10-win-x86.msi'; digest = 'sha256:' + ('a' * 64) },
                [pscustomobject]@{ name = $file; browser_download_url = "https://github.com/PowerShell/PowerShell/releases/download/v7.6.10/$file"; digest = 'sha256:' + ('b' * 64) }
            ) }
        ) }
    }
    $rows = @(Resolve-PowerShellPackages)
    Assert-Equal $rows[0].install $false 'A different GitHub repository cannot supply an official MSI'
    Assert-Equal $rows[1].install $true 'A malformed asset does not discard the other architecture'
    Assert-Equal $rows[1].version '7.6.10' 'Highest stable 7.6 LTS release selected numerically'
    Assert-Equal $rows[1].expected_sha256 ('b' * 64) 'PowerShell preserves the matching official file digest'
    Assert-Equal $state.Pages.Count 2 'PowerShell discovery stops at the last advertised page'
    Assert-Equal @($script:RetiredPowerShellChannels -eq '7.4').Count 1 'End-of-support known independently of GitHub release ordering'
    Assert-Equal @($script:RetiredPowerShellChannels -eq '7.8').Count 0 'A future LTS is not retired'
    Assert-Throws { Get-PublishedGitHubReleases 'https://api.github.com/repos/PowerShell/PowerShell/releases' -MaxPages 1 } 'Release pagination did not enforce its page limit'
    $state.Next = 'https://example.invalid/repos/PowerShell/PowerShell/releases?page=2'
    Assert-Throws { Get-PublishedGitHubReleases 'https://api.github.com/repos/PowerShell/PowerShell/releases' } 'Pagination accepted a next page outside GitHub API'
    $state.InvalidDates = $true
    Assert-Throws { Get-PowerShellLtsChannels } 'Microsoft Learn LTS with malformed dates was accepted'
}

& {
    $IncludeBothAppArchitectures = $true
    function Invoke-Json {
        param([string]$Uri)
        Assert-Equal ($Uri -match '&page=1\z') $true 'No extra page without Link next'
        return [pscustomobject]@{ ByteCount = 100; Link = @(); Items = @(
            [pscustomobject]@{ tag_name = '27.00'; draft = $false; prerelease = $false; assets = @() },
            [pscustomobject]@{ tag_name = '26.10'; draft = $false; prerelease = $false; assets = @(
                [pscustomobject]@{ name = '7z2610.exe'; browser_download_url = 'https://github.com/ip7z/7zip/releases/download/26.10/7z2610.exe'; digest = 'sha256:' + ('a' * 64) },
                [pscustomobject]@{ name = '7z2610-x64.exe'; digest = 'sha256:' + ('a' * 64) }
            ) }
        ) }
    }
    $rows = @(Resolve-SevenZipPackages)
    Assert-Equal $rows[0].install $true 'Malformed x64 7-Zip asset cannot discard x86'
    Assert-Equal $rows[1].install $false 'Malformed x64 7-Zip asset is diagnosed locally'
    Assert-Equal $rows[0].version '26.10' '7-Zip accepts stable major 26 releases only'
}

& {
    $name = 'Microsoft Visual C++ Redistributable'
    $state = @{ Version = [version]'14.52.37029.0'; ChangePinnedBytes = $false }
    function Invoke-SoftwareRequest {
        param([string]$Uri, [string]$Destination)
        $bytes = if ($Uri -match '/vs/' -and $state.ChangePinnedBytes) { 'Fixture mismatch' } else { "$($state.Version) fixture bytes" }
        Write-FixtureText $Destination $bytes
    }
    function Confirm-SoftwareSignature {}
    function Get-VcRedistArtifactVersion { return $state.Version }
    $initial = Resolve-VcRedistCurrentPackage $name x64 Microsoft
    Assert-Equal $initial.version '14.52.37029.0' 'VC redistributable records the verified four-part version'
    Assert-Equal $initial.url 'https://aka.ms/vs/18/release/14.52.37029/VC_redist.x64.exe' 'VC redistributable uses a Microsoft version-specific URL'
    $previous = Get-SoftwareCachePath $DownloadRoot $initial
    $oldBytes = Get-FixtureBytes $previous
    $state.Version = [version]'14.53.12345.0'
    $new = Resolve-VcRedistCurrentPackage $name x64 Microsoft
    Assert-Equal $new.install $true 'A newer release in VC major 14 is enabled'
    Assert-Equal $new.version '14.53.12345.0' 'VC can update within its allowed major'
    Assert-Equal (Get-FixtureBytes $previous) $oldBytes 'The previous verified cache survives an in-major update'
    $state.ChangePinnedBytes = $true
    Assert-Equal (Resolve-VcRedistCurrentPackage $name x64 Microsoft).install $false 'A version-specific URL returning different bytes is rejected'
    $state.ChangePinnedBytes = $false
    $state.Version = [version]'15.0.1.0'
    Assert-Equal (Resolve-VcRedistCurrentPackage $name x64 Microsoft).install $false 'A VC major 15 artifact is rejected'
}

& {
    $state = @{ Patch = 2 }
    function Invoke-SoftwareRequest {
        param([string]$Uri, [string[]]$AllowedHosts)
        Assert-Equal $AllowedHosts 'download.wireguard.com' 'WireGuard listing is restricted to the official host'
        return @"
<a href='wireguard-amd64-1.1.1.msi'>1.1.1</a>
<a href='wireguard-amd64-1.1.$($state.Patch).msi'>1.1.$($state.Patch)</a>
<a href='wireguard-amd64-2.0.0.msi'>2.0.0</a>
<a href='https://example.invalid/windows-client/wireguard-amd64-1.9.9.msi'>1.9.9</a>
<a href='wireguard-x86-1.1.1.msi'>x86</a>
"@
    }
    function Get-SignedDownloadHash { return 'a' * 64 }
    Assert-Equal (Get-SoftwarePublisherPolicy ([pscustomobject]@{ name = 'WireGuard' })).Publishers[0] 'WireGuard LLC' 'Approved WireGuard Authenticode identity'
    $rows = @(Resolve-WireGuardPackages)
    Assert-Equal $rows[1].version '1.1.2' 'WireGuard updates to the latest published MSI within major 1'
    Assert-Equal $rows[1].url 'https://download.wireguard.com/windows-client/wireguard-amd64-1.1.2.msi' 'WireGuard pins the release named by the official link'
    Assert-Equal $rows[1].hash_origin 'download' 'WireGuard requires artifact verification'
}

& {
    $state = @{ WrongTag = $false; WrongVersion = $false }
    function Invoke-Json {
        param([string]$Uri)
        if ($Uri -like '*/8/*architecture=x32*image_type=jdk*') {
            $release = 'jdk8u472-b08'
            $file = 'OpenJDK8U-jdk_x86-32_windows_hotspot_8u472b08.msi'
            $metadata = @{ major=8; minor=0; security=472; build=8; openjdk_version='1.8.0_472-b08'; semver='8.0.472+8' }
            $repoMajor = 8; $arch = 'x32'
        } elseif ($Uri -like '*/17/*architecture=x64*image_type=jdk*') {
            $release = 'jdk-17.0.21.1+2'
            $file = 'OpenJDK17U-jdk_x64_windows_hotspot_17.0.21.1_2.msi'
            $metadata = @{ major=17; minor=0; security=21; patch=1; build=2; openjdk_version='17.0.21.1+2'; semver='17.0.21+100000002' }
            if ($state.WrongVersion) { $metadata.semver = '17.0.99+12' }
            $repoMajor = 17; $arch = 'x64'
        } else { return }
        $tag = if ($state.WrongTag) { 'different-tag' } else { $release.Replace('+', '%2B') }
        return [pscustomobject]@{
            release_name = $release; version = [pscustomobject]$metadata
            binary = [pscustomobject]@{ os='windows'; image_type='jdk'; architecture=$arch; installer=[pscustomobject]@{
                name = $file; checksum = 'a' * 64
                link = "https://github.com/adoptium/temurin${repoMajor}-binaries/releases/download/$tag/$file"
            } }
        }
    }
    $rows = @(Resolve-TemurinPackages | Where-Object install)
    Assert-Equal $rows.Count 2 'Temurin handles Java 8 and modern patch version encodings'
    $state.WrongVersion = $true
    Assert-Equal @(Resolve-TemurinPackages | Where-Object install).Count 1 'Temurin rejects a mismatched full version'
    $state.WrongVersion = $false
    $state.WrongTag = $true
    Assert-Equal @(Resolve-TemurinPackages | Where-Object install).Count 0 'Temurin rejects a different release tag in the artifact URL'
}

& {
    function Resolve-VcRedistPackages {
        foreach ($arch in @('x86', 'x64')) {
            $digest = if ($arch -eq 'x86') { 'a' * 64 } else { 'invalid digest' }
            New-ResolvedPackage -Name 'Optional fixture' -Version '1.0' -Arch $arch -Url "https://example.invalid/fixture-$arch.exe" `
                -InstallerType exe -FileName "fixture-$arch.exe" -ExpectedSha256 $digest -HashOrigin vendor -Source Test
        }
    }
    function Resolve-DotNetPackages {}
    function Invoke-SoftwareRequest { throw 'Offline fixture for other resolvers.' }
    $rows = @(Resolve-AllPackages | Where-Object name -eq 'Optional fixture')
    Assert-Equal $rows.Count 2 'Resolver keeps independently valid and malformed rows'
    Assert-Equal $rows[0].install $true 'A malformed hash cannot discard a valid optional row'
    Assert-Equal $rows[1].install $false 'Invalid optional digest disables only its row'
    Confirm-SoftwareManifest $rows
}

& {
    $state = @{ Requests = [Collections.Generic.List[string]]::new() }
    function Invoke-Json {
        param([string]$Uri, [string[]]$AllowedHosts)
        $state.Requests.Add($Uri)
        if ($Uri -like '*blob.core.windows.net*') { throw 'Fixture official mirror is offline.' }
        Assert-Equal ($AllowedHosts -contains 'builds.dotnet.microsoft.com') $true 'Both requests preserve the .NET host policy'
        return 'Fixture vendor metadata'
    }
    $hosts = @('builds.dotnet.microsoft.com', 'dotnetcli.blob.core.windows.net')
    Assert-Equal (Invoke-DotNetJson 'https://builds.dotnet.microsoft.com/dotnet/release-metadata/releases-index.json' $hosts) 'Fixture vendor metadata' 'Official primary serves unavailable mirror metadata'
    Assert-Equal $state.Requests.Count 2 'Both official .NET origins are tried at most once by mirror fallback'
    Assert-Throws { Invoke-DotNetJson 'https://example.invalid/dotnet/release-metadata/releases-index.json' $hosts } 'Third-party .NET metadata was requested.'
    Assert-Equal $state.Requests.Count 2 'Unapproved .NET metadata is rejected before transport'
}

& {
    function Invoke-SoftwareRequest { throw 'Adobe patches must not be used to guess an installer URL.' }
    $rows = @(Resolve-AdobeReaderPackages)
    Assert-Equal $rows.Count 2 'Adobe reports the full installer decision for both architectures'
    Assert-Equal @($rows | Where-Object install).Count 0 'Adobe patch notes cannot enable a guessed installer'
}

& {
    $state = @{ Channel = 'NetworkFailure' }
    function Invoke-Json {
        param([string]$Uri)
        if ($Uri -like '*releases-index.json') {
            $entries = @(
                [pscustomobject]@{ 'channel-version' = '10.0'; product = '.NET'; 'support-phase' = $(if ($state.Channel -eq 'MalformedIndex') { '' } else { 'active' }); 'releases.json' = 'https://builds.dotnet.microsoft.com/10.0/releases.json'; 'supported-os.json' = 'https://builds.dotnet.microsoft.com/10.0/supported-os.json'; 'latest-release' = '10.0.1'; 'latest-sdk' = '10.0.101' }
                if ($state.Channel -ne 'Missing11') {
                    [pscustomobject]@{ 'channel-version' = '11.0'; product = '.NET'; 'support-phase' = $(if ($state.Channel -eq 'Retired11') { 'eol' } else { 'active' }); 'releases.json' = 'https://builds.dotnet.microsoft.com/11.0/releases.json'; 'supported-os.json' = 'https://builds.dotnet.microsoft.com/11.0/supported-os.json'; 'latest-release' = '11.0.1'; 'latest-sdk' = '11.0.101' }
                }
                [pscustomobject]@{ 'channel-version' = '12.0'; product = '.NET'; 'support-phase' = 'active' }
            )
            return [pscustomobject]@{'releases-index' = $entries}
        }
        $isFirstChannel = $Uri -like '*/10.0/*'
        if ($Uri -like '*/supported-os.json') {
            if ($isFirstChannel -and $state.Channel -eq 'MissingPolicy') { return [pscustomobject]@{ families = @() } }
            $architectures = @(switch ($state.Channel) {
                { $isFirstChannel -and $_ -in @('Unsupported', 'MalformedFiles') } { 'Arm64'; break }
                { $isFirstChannel -and $_ -eq 'Conflict' } { 'x86'; 'Arm64'; break }
                default { 'x86'; 'x64'; 'Arm64' }
            })
            return [pscustomobject]@{
                'channel-version' = if ($isFirstChannel) { '10.0' } else { '11.0' }
                families = @([pscustomobject]@{ distributions = @([pscustomobject]@{ id = 'windows'; architectures = @($architectures) }) })
            }
        }
        if ($isFirstChannel -and $state.Channel -eq 'NetworkFailure') { throw 'Fixture metadata unavailable.' }
        if ($isFirstChannel -and $state.Channel -eq 'Empty') { return [pscustomobject]@{ releases = @() } }
        $prefix = if ($isFirstChannel) { '10.0.' } else { '11.0.' }
        $components = @(foreach ($component in @(@('dotnet-sdk', '101'), @('windowsdesktop-runtime', '1'))) {
            $stem, $patch = $component
            $version = $prefix + $patch
            $files = @(if (-not ($isFirstChannel -and $state.Channel -in @('Incomplete', 'Unsupported'))) {
                $urlFile = if ($isFirstChannel -and $state.Channel -eq 'WrongFile') { "different-package-$version-win-x64.exe" } else { "$stem-$version-win-x64.exe" }
                [pscustomobject]@{ name = "$stem-win-x64.exe"; url = "https://builds.dotnet.microsoft.com/$urlFile"; rid = 'win-x64'; hash = 'a' * 128 }
                [pscustomobject]@{ name = "$stem-win-x86.exe"; url = "https://builds.dotnet.microsoft.com/$stem-$version-win-x86.exe"; rid = 'win-x86' }
            })
            if ($isFirstChannel -and $state.Channel -eq 'MalformedFiles') { $files = 'not-an-asset-list' }
            [pscustomobject]@{ version = $version; files = $files }
        })
        return [pscustomobject]@{ releases = @([pscustomobject]@{'release-version' = ($prefix + '1'); sdks = @($components[0]); windowsdesktop = $components[1]}) }
    }

    $snapshot = Join-Path $testRoot 'continuity.yaml'
    $state.Channel = 'Complete'
    $completeRows = @(Resolve-DotNetPackages)
    function Get-StockSoftwareBaseline { $completeRows }
    Assert-Equal @($completeRows | Where-Object name -like '.NET* 12.0').Count 0 'A new .NET major is not selected automatically'
    Write-SoftwareManifest -Packages (@($pkg) + $completeRows) -Path $snapshot
    $priorBytes = Get-FixtureBytes $snapshot
    $state.Channel = 'Missing11'
    Assert-Throws { Resolve-DotNetPackages } 'A valid-looking index without a required channel passed validation.'
    $incomplete = @($completeRows | Where-Object name -NotLike '.NET* 11.0')
    Assert-Throws { Publish-ResolvedSoftwareManifest -Packages (@($pkg) + $incomplete) -Path $snapshot } 'The continuity guard allowed a vanished active .NET channel.'
    Assert-Equal (Get-FixtureBytes $snapshot) $priorBytes 'A vanished required channel preserves the previous snapshot'
    Assert-Throws { Publish-ResolvedSoftwareManifest -Packages $completeRows -Path $snapshot } 'A vanished optional package replaced the snapshot.'
    Assert-Equal (Get-FixtureBytes $snapshot) $priorBytes 'A vanished optional package preserves the previous snapshot'
    $state.Channel = 'Retired11'
    $retired = @(Resolve-DotNetPackages)
    Publish-ResolvedSoftwareManifest -Packages (@($pkg) + $retired) -Path $snapshot
    Assert-Equal @((Read-SoftwareManifest $snapshot) | Where-Object { $_.name -like '.NET* 11.0' -and $_.install }).Count 0 'Explicit EOL may retire an active channel'

    foreach ($case in @('NetworkFailure', 'Empty', 'Incomplete', 'MissingPolicy', 'WrongFile', 'Conflict', 'MalformedFiles', 'Unsupported')) {
        $state.Channel = $case
        $rows = @(Resolve-DotNetPackages)
        $expectedErrors = switch ($case) { 'Unsupported' { 0 }; { $_ -in @('Incomplete', 'WrongFile', 'Conflict', 'MalformedFiles') } { 2 }; default { 1 } }
        Assert-Equal $script:RequiredResolverErrors.Count $expectedErrors ".NET required metadata: $case"
        Assert-Equal @($rows | Where-Object { $_.expected_sha512 -eq ('a' * 128) }).Count 2 '.NET preserves vendor SHA512 for the healthy channel'
        if ($expectedErrors) {
            Assert-Throws { Publish-ResolvedSoftwareManifest -Packages @($pkg) -Path $fixtureManifest } 'Required metadata rejection was bypassed.'
            Assert-Equal ([IO.File]::ReadAllText($fixtureManifest)) $manifestText 'Required metadata failure preserves existing manifest'
            if ($case -eq 'Conflict') {
                Assert-Equal @($script:RequiredResolverErrors | Where-Object { $_ -match 'disagree' }).Count 2 'Contradictory architecture data is reported separately'
                Assert-Throws { Publish-ResolvedSoftwareManifest -Packages (@($pkg) + $rows) -Path (Join-Path $testRoot 'conflict.yaml') -AllowPartial } 'Partial mode allowed contradictory architecture metadata'
            }
        } else {
            Assert-Equal @($rows | Where-Object { $_.warning -match 'declares' }).Count 4 'Explicitly unsupported Windows architecture is recorded'
        }
        $script:RequiredResolverErrors.Clear()
    }

    $state.Channel = 'MalformedIndex'
    function Invoke-SoftwareRequest { throw 'Offline fixture for other resolvers.' }
    function Get-SignedDownloadHash { throw 'Offline fixture for other resolvers.' }
    $invalidIndexRows = @(Resolve-AllPackages)
    Assert-Equal $script:RequiredResolverErrors.Count 1 'A malformed channel cannot be dropped from the release index'
    Assert-Throws { Publish-ResolvedSoftwareManifest -Packages $invalidIndexRows -Path $fixtureManifest } 'A partial .NET release index replaced the manifest.'
    Assert-Equal ([IO.File]::ReadAllText($fixtureManifest)) $manifestText 'Malformed index preserves the previous manifest'
    $script:RequiredResolverErrors.Clear()
    $state.Channel = 'Unsupported'
    $script:NativeArch = 'x86'
    $null = Resolve-DotNetPackages
    Assert-Equal $script:RequiredResolverErrors.Count 2 'Missing x86 digest is mandatory when running on native x86'
    $script:RequiredResolverErrors.Clear()
    $script:NativeArch = 'x64'
}
$pkg.warning = 'Modified fixture.'
& {
    function Get-StockSoftwareBaseline { $pkg }
    Publish-ResolvedSoftwareManifest -Packages @($pkg) -Path $fixtureManifest
}
Assert-Equal (@(Read-SoftwareManifest $fixtureManifest)[0].warning) $pkg.warning 'Atomic replacement of an existing manifest'

& {
    $baseline = @(Get-StockSoftwareBaseline)
    if ($baseline.Count -lt 2) { throw 'Expected a populated stock catalog' }
    $net = @($baseline | Where-Object name -Like '.NET*')
    $fresh = Join-Path $testRoot 'fresh.yaml'
    Assert-Throws { Publish-ResolvedSoftwareManifest -Packages $net -Path $fresh } 'An incomplete stock catalog was published without consent'
    Assert-Equal ([IO.File]::Exists($fresh)) $false 'Rejected first publication does not create a manifest'

    $messages = @(Publish-ResolvedSoftwareManifest -Packages $net -Path $fresh -AllowPartial 6>&1)
    $omittedIds = @($baseline | Where-Object name -NotLike '.NET*' | ForEach-Object id | Sort-Object)
    $reported = @($messages -match 'Partial catalog:' | ForEach-Object { "$_" -replace '^.*Partial catalog: (\S+) .*$','$1' } | Sort-Object)
    Assert-Equal ($reported -join ',') ($omittedIds -join ',') 'All omitted stock package IDs are listed'
    Assert-Equal @(Read-SoftwareManifest $fresh).Count $net.Count 'Explicit partial mode publishes only the new candidate'
    $priorBytes = Get-FixtureBytes $fresh
    Assert-Throws { Publish-ResolvedSoftwareManifest -Packages $net -Path $fresh } 'An existing partial catalog bypassed the stock baseline'
    Assert-Equal (Get-FixtureBytes $fresh) $priorBytes 'A rejected repeat publication preserves the partial catalog'
    $messages = @(Publish-ResolvedSoftwareManifest -Packages $net -Path $fresh -AllowPartial 6>&1)
    $reported = @($messages -match 'Partial catalog:' | ForEach-Object { "$_" -replace '^.*Partial catalog: (\S+) .*$','$1' } | Sort-Object)
    Assert-Equal ($reported -join ',') ($omittedIds -join ',') 'An approved repeat publication still lists stock omissions'
    $priorBytes = Get-FixtureBytes $fresh
    Assert-Throws { Publish-ResolvedSoftwareManifest -Packages ($net | Select-Object -First 1) -Path $fresh -AllowPartial } 'Partial mode removed a package from an existing manifest'
    Assert-Equal (Get-FixtureBytes $fresh) $priorBytes 'A vanished active package preserves the partial catalog'

    $shipped = $script:StockSoftwareManifest
    try {
        $script:StockSoftwareManifest = $fresh
        Assert-Throws { Publish-ResolvedSoftwareManifest -Packages $net -Path $fresh } 'A partial default output erased the stock profile'
        Assert-Equal (Get-FixtureBytes $fresh) $priorBytes 'The rejected default refresh preserves bytes'
        $messages = @(Publish-ResolvedSoftwareManifest -Packages $net -Path $fresh -AllowPartial 6>&1)
        Assert-Equal @($messages -match 'Partial catalog:').Count $omittedIds.Count 'Omissions still appear when default output is partial'
    } finally { $script:StockSoftwareManifest = $shipped }

    $withoutNative = @($net | Where-Object { $_.arch -ne $script:NativeArch })
    $missingNative = Join-Path $testRoot 'fresh-missing-native.yaml'
    Assert-Throws { Publish-ResolvedSoftwareManifest -Packages $withoutNative -Path $missingNative -AllowPartial } 'Partial mode omitted core native .NET packages'
    Assert-Equal ([IO.File]::Exists($missingNative)) $false 'Required slots prevent a first partial write'

    $previousArch = $script:NativeArch
    try {
        $script:NativeArch = 'x86'
        $nativeBaseline = @(Get-StockSoftwareBaseline)
        Assert-Equal @($nativeBaseline | Where-Object arch -eq 'x64').Count 0 'Native x86 baseline excludes x64 packages'
        Assert-Equal @($nativeBaseline | Where-Object name -eq 'OpenVPN Connect').Count 0 'Native x86 baseline excludes OpenVPN Connect'
        Assert-Equal @($nativeBaseline | Where-Object name -eq 'WireGuard').Count 1 'Architecture-filtered WireGuard becomes part of the stock x86 baseline'
        $IncludeLegacy = $true
        if (-not (@(Get-StockSoftwareBaseline) | Where-Object hash_origin -eq 'catalog')) { throw 'Legacy baseline omitted available VC++ slots' }
    } finally { $script:NativeArch = $previousArch }
}

& {
    $snapshot = Join-Path $testRoot 'serialized.yaml'
    $original = $pkg.PSObject.Copy()
    function Get-StockSoftwareBaseline { $original }
    $olderCandidate = $pkg.PSObject.Copy()
    $olderCandidate.version = '1.1'
    $newerCandidate = $pkg.PSObject.Copy()
    $newerCandidate.version = '1.2'
    Write-SoftwareManifest -Packages @($original) -Path $snapshot
    $state = @{ SharedReads = 0; SharedReplacements = 0 }
    $originalRead = (Get-Command Read-SoftwareManifest).ScriptBlock
    $originalMove = (Get-Command Move-SoftwareFileAtomic).ScriptBlock
    function Assert-ManifestLocked {
        try {
            $stream = [IO.File]::Open("$snapshot.lock", [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None)
        } catch [IO.IOException] {
            return
        }
        $stream.Dispose()
        throw 'The manifest lock is missing during publication.'
    }
    function Read-SoftwareManifest {
        param([string]$Path)
        if ($Path -ceq $snapshot) { Assert-ManifestLocked; $state.SharedReads++ }
        & $originalRead $Path
    }
    function Move-SoftwareFileAtomic {
        param([string]$Source, [string]$Destination)
        Assert-ManifestLocked
        $state.SharedReplacements++
        & $originalMove $Source $Destination
    }
    $aliasPath = Join-Path $testRoot '.\serialized.yaml'
    Publish-ResolvedSoftwareManifest -Packages @($newerCandidate) -Path $aliasPath
    Assert-Throws { Publish-ResolvedSoftwareManifest -Packages @($olderCandidate) -Path $snapshot } 'An older candidate finishing last replaced the latest version'
    Assert-Equal $state.SharedReads 2 'Both publications read the manifest under the same normalized lock'
    Assert-Equal $state.SharedReplacements 1 'Only the newer update replaced the file under the lock'
    Assert-Equal ((& $originalRead $snapshot).version) '1.2' 'The latest manifest was preserved'
}

& {
    $snapshot = Join-Path $testRoot 'reissue.yaml'
    $original = $pkg.PSObject.Copy()
    function Get-StockSoftwareBaseline { $original }
    $replacementFile = Join-Path $testRoot 'reissue.exe'
    Write-FixtureText $replacementFile 'A different build of the same version.'
    $reissue = $original.PSObject.Copy()
    $reissue.expected_sha256 = (Get-FileHash -LiteralPath $replacementFile -Algorithm SHA256).Hash
    $reissue.expected_sha512 = (Get-FileHash -LiteralPath $replacementFile -Algorithm SHA512).Hash
    $confirmation = "$($reissue.id)=sha512:$($reissue.expected_sha512),sha256:$($reissue.expected_sha256)"

    Assert-Throws { Publish-ResolvedSoftwareManifest -Packages @($reissue) -Path $snapshot -AllowPartial } 'First publication allowed a reissue of the shipped release'
    Assert-Equal ([IO.File]::Exists($snapshot)) $false 'Unconfirmed reissue did not create an output file'
    Publish-ResolvedSoftwareManifest -Packages @($original) -Path $snapshot
    $priorBytes = Get-FixtureBytes $snapshot
    Assert-Throws { Publish-ResolvedSoftwareManifest -Packages @($reissue) -Path $snapshot -AcceptReleaseReissue "$($original.id)=sha256:$sha" } 'Approval of another hash was accepted'
    Assert-Throws { Publish-ResolvedSoftwareManifest -Packages @($reissue) -Path $snapshot -AcceptReleaseReissue "$($reissue.id)=sha256:$($reissue.expected_sha256)" } 'The approval omitted one of the verification hashes'
    $duplicate = New-ResolvedPackage -Name $pkg.name -Version '1.1' -Arch $pkg.arch -Url $pkg.url -InstallerType exe -FileName fixture.exe -ExpectedSha256 $sha -HashOrigin vendor -Source Test
    Assert-Throws { Publish-ResolvedSoftwareManifest -Packages @($reissue, $duplicate) -Path $snapshot -AcceptReleaseReissue $confirmation } 'Multiple active releases of one slot were accepted'
    Assert-Equal (Get-FixtureBytes $snapshot) $priorBytes 'Invalid candidates preserved the current manifest bytes'

    Publish-ResolvedSoftwareManifest -Packages @($reissue) -Path $snapshot -AcceptReleaseReissue $confirmation
    Assert-Equal (Read-SoftwareManifest $snapshot).expected_sha256 $reissue.expected_sha256 'Approval publishes the exact replacement hash'
    Publish-ResolvedSoftwareManifest -Packages @($reissue) -Path $snapshot
    $acceptedBytes = Get-FixtureBytes $snapshot
    Assert-Throws { Publish-ResolvedSoftwareManifest -Packages @($original) -Path $snapshot } 'A stale candidate finishing last reverted the accepted hash'
    Assert-Equal (Get-FixtureBytes $snapshot) $acceptedBytes 'The accepted release survived an unchanged refresh and a stale candidate'
}

& {
    $state = @{ InstallCalls = 0; Values = @{ Installed = 1; Version = 'v14.52.37029.00'; Major = 14; Minor = 52; Bld = 37029; Rbld = 0 } }
    function Read-VcRedistRegistryValues {
        param([string]$Arch, [Microsoft.Win32.RegistryView]$View)
        $expected = if ($Arch -ceq 'x86') { 'Registry32' } else { 'Registry64' }
        Assert-Equal $View.ToString() $expected 'Registry view follows package architecture, independently of the shell process'
        return $state.Values
    }
    Assert-Equal (Get-InstalledVcRedistVersion x86) ([version]'14.52.37029.0') 'Installed x86 VC++ version from Registry32'
    Assert-Equal (Get-InstalledVcRedistVersion x64) ([version]'14.52.37029.0') 'Installed x64 VC++ version from Registry64'
    $row = New-ResolvedPackage -Name 'Microsoft Visual C++ Redistributable' -Version '14.52.37029.0' -Arch x86 -Url 'https://aka.ms/vs/18/release/14.52.37029/VC_redist.x86.exe' -InstallerType exe -FileName fixture.exe -ExpectedSha256 $sha -HashOrigin vendor -Source Test
    function Invoke-VerifiedSoftwarePackage { $state.InstallCalls++; return 0 }
    $cacheMap = @{ $row.id = $fixtureManifest }
    Assert-Equal (Invoke-SoftwareInstall -Packages @($row) -CachePaths $cacheMap -Confirm:$false) 0 'Already installed VC++ succeeds'
    Assert-Equal $state.InstallCalls 0 'An equal VC++ v14 is skipped before downloading'
    $state.Values.Version = 'v14.53.0.0'
    $state.Values.Minor = 53
    $state.Values.Bld = 0
    Assert-Equal (Invoke-SoftwareInstall -Packages @($row) -CachePaths $cacheMap -Confirm:$false) 0 'A newer VC++ v14 already satisfies the catalog'
    Assert-Equal $state.InstallCalls 0 'A newer VC++ v14 is skipped'
    $state.Values.Minor = 52
    Assert-Equal (Get-InstalledVcRedistVersion x86) $null 'Contradictory registry fields do not verify a VC++ version'
    $state.Values = $null
    Assert-Equal (Invoke-SoftwareInstall -Packages @($row) -CachePaths $cacheMap -Confirm:$false) 0 'A missing registry record allows normal installation'
    Assert-Equal $state.InstallCalls 1 'Unverified detection does not skip the installer'
}

& {
    $state = @{ Requests = 0; Installers = 0; Fail = $true; Signature = 'Valid' }
    function Invoke-SoftwareRequest {
        param([string]$Uri, [string]$Destination, [int]$TimeoutSec)
        $state.Requests++
        Write-FixtureText $Destination $(if ($state.Fail) { 'partial download' } else { $data })
        if ($state.Fail) { throw 'Fixture download interrupted.' }
    }
    function Get-AuthenticodeSignature { param([string]$LiteralPath, $ErrorAction) [pscustomobject]@{ Status = $state.Signature } }
    function Start-SoftwareInstallerProcess { $state.Installers++; return 0 }

    $packagePath = Get-SoftwareCachePath $DownloadRoot $pkg
    Assert-Throws { Invoke-VerifiedSoftwarePackage $pkg $packagePath } 'Partial download appeared successful.'
    Assert-Equal ([IO.File]::Exists($packagePath)) $false 'Partial download never became cache entry'
    Assert-Equal $state.Installers 0 'Installer never started for partial download'
    Assert-Equal @(Get-ChildItem -LiteralPath (Join-Path $DownloadRoot '.incoming') -Force -Filter '*.partial.*').Count 0 'Partial files are cleaned'
    $state.Fail = $false
    Assert-Equal (Invoke-VerifiedSoftwarePackage $pkg $packagePath) 0 'Fresh cache install with mock process'
    Assert-Equal (Invoke-VerifiedSoftwarePackage $pkg $packagePath) 0 'Verified cache reuse with mock process'
    Assert-Equal $state.Requests 2 'Cache reuse does not download'
    Write-FixtureText $packagePath 'corrupted bytes'
    Assert-Equal (Invoke-VerifiedSoftwarePackage $pkg $packagePath) 0 'Corrupted cache recovered'
    Assert-Equal $state.Requests 3 'Corrupted cache triggered one fresh download'
    Assert-Equal ([IO.File]::ReadAllText($packagePath)) $data 'Cache recovery stored correct bytes'
    $legacy = Get-SoftwareLegacyCachePath $DownloadRoot $pkg
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($legacy))
    Write-FixtureText $legacy $data
    [IO.File]::Delete($packagePath)
    Assert-Equal (Invoke-VerifiedSoftwarePackage $pkg $packagePath) 0 'Previous cache is migrated after revalidation'
    Assert-Equal $state.Requests 3 'Validated legacy cache migration does not download'
    Assert-Equal (Get-FixtureBytes $legacy) (Get-FixtureBytes $packagePath) 'Previous cache is preserved by migration'
    $pkg.expected_sha512 = (Get-FileHash -LiteralPath $packagePath -Algorithm SHA512).Hash
    $pkg.expected_sha256 = 'a' * 64
    Assert-Throws { Confirm-SoftwareInstallerFile $pkg $packagePath } 'The second supplied digest was ignored.'
    $pkg.expected_sha256 = $sha
    $pkg.expected_sha512 = ''
    $state.Signature = 'NotTrusted'
    Assert-Throws { Invoke-VerifiedSoftwarePackage $pkg $packagePath } 'Untrusted signature appeared successful.'
    Assert-Equal $state.Installers 4 'Installer did not start for untrusted signature'
    $state.Signature = 'NotSigned'
    Confirm-SoftwareInstallerFile $pkg $packagePath
    $pkg.hash_origin = 'download'
    Assert-Throws { Confirm-SoftwareInstallerFile $pkg $packagePath } 'Unsigned local checksum was accepted.'
    $pkg.hash_origin = 'vendor'

    $legacyOptional = New-ResolvedPackage -Name 'Fixture' -Version '1.0' -Arch x64 -Url 'https://example.invalid/fixture.exe' -InstallerType exe -FileName fixture2.exe -ExpectedSha256 $sha -HashOrigin vendor
    $legacyOptional.company = ''
    Confirm-SoftwareManifest @($legacyOptional)
    $state.Signature = 'Valid'
    $previousRequestCount = $state.Requests
    Assert-Equal (Invoke-VerifiedSoftwarePackage $legacyOptional (Get-SoftwareCachePath $DownloadRoot $legacyOptional)) 0 'Unusable legacy cache layout cannot prevent fresh download'
    Assert-Equal $state.Requests ($previousRequestCount + 1) 'Missing legacy path fields fall back to one download'

    $sha512 = (Get-FileHash -LiteralPath $hashFile -Algorithm SHA512).Hash
    $sha512Package = New-ResolvedPackage -Name 'Fixture' -Version '1.0' -Arch x64 -Url 'https://example.invalid/fixture.exe' -InstallerType exe -FileName fixture512.exe -ExpectedSha512 $sha512 -HashOrigin vendor -Source Test
    $shortCache = Join-Path (Join-Path $repoRoot '.tmp') ('sw-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $oldDigestPath = Get-SoftwareCachePath $shortCache $sha512Package -PreviousLayout
    $compactDigestPath = Get-SoftwareCachePath $shortCache $sha512Package
    Assert-Equal ($oldDigestPath.Length - $compactDigestPath.Length) 64 'SHA512 cache key is compact'
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($oldDigestPath))
    Write-FixtureText $oldDigestPath $data
    $previousRequestCount = $state.Requests
    Assert-Equal (& { $DownloadRoot = $shortCache; Invoke-VerifiedSoftwarePackage $sha512Package $compactDigestPath }) 0 'Prior SHA512 paths migrate after revalidation'
    Assert-Equal $state.Requests $previousRequestCount 'Migration of the prior digest layout reuses cached bytes'
    Assert-Equal (Get-FixtureBytes $oldDigestPath) (Get-FixtureBytes $compactDigestPath) 'Old SHA512 artifact is retained'
    if ($PSVersionTable.PSEdition -eq 'Desktop') {
        $longCache = Join-Path $testRoot ('nested-' + ('x' * 130))
        Assert-Throws { Open-SoftwarePathLock (Get-SoftwareCachePath $longCache $sha512Package) } 'Long WinPS cache path was accepted.'
        Assert-Equal ([IO.Directory]::Exists($longCache)) $false 'Length preflight does not create cache directories'
    }

    $probePath = Join-Path $testRoot 'cache-lock-probe.ps1'
    $probe = @'
param([string]$Path)
try {
    $file = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None)
    $file.Dispose()
    exit 0
} catch [IO.IOException] {
    exit 42
}
'@
    Write-FixtureText $probePath $probe
    $heldLock = Open-SoftwarePathLock $packagePath
    try {
        & $shellExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $probePath "$packagePath.lock"
        Assert-Equal $LASTEXITCODE 42 'Another process cannot acquire a held cache lock'
    } finally { $heldLock.Dispose() }
    & $shellExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $probePath "$packagePath.lock"
    Assert-Equal $LASTEXITCODE 0 'Another process can acquire a released cache lock'
}

& {
    $state = @{ Data = 'previous rolling release'; Publisher = 'Other trusted publisher'; Organization = 'Other trusted publisher'; Requests = 0; Installers = 0 }
    function Invoke-SoftwareRequest {
        param([string]$Uri, [string]$Destination, [int]$TimeoutSec, [string[]]$AllowedHosts)
        Assert-Equal ('aka.ms' -in $AllowedHosts) $true 'Rolling artifact download enforces allowed HTTPS hosts'
        $state.Requests++
        Write-FixtureText $Destination $state.Data
    }
    function Get-AuthenticodeSignature {
        param([string]$LiteralPath, $ErrorAction)
        $subject = [pscustomobject]@{ Organization = $state.Organization }
        $subject | Add-Member -MemberType ScriptMethod -Name Decode -Value { return ('O=' + $this.Organization + "`r`n") }
        $certificate = [pscustomobject]@{ Publisher = $state.Publisher; SubjectName = $subject }
        $certificate | Add-Member -MemberType ScriptMethod -Name GetNameInfo -Value { return $this.Publisher }
        return [pscustomobject]@{ Status = 'Valid'; SignerCertificate = $certificate }
    }
    function Start-SoftwareInstallerProcess { $state.Installers++; return 0 }

    $download = @{
        Name = 'Microsoft Visual C++ Redistributable'; Version = 'Fixture latest'; Arch = 'x64'
        Urls = 'https://aka.ms/vc14/vc_redist.x64.exe'; InstallerType = 'exe'; FileName = 'rolling.exe'; Source = 'Test'
    }
    $wrongPublisher = New-ResolvedDownload @download
    Assert-Equal $wrongPublisher.install $false 'Unrelated valid signature could not enable rolling release'
    Assert-Equal ($wrongPublisher.warning -match 'Unexpected Authenticode publisher') $true 'Unrelated publisher diagnosed'
    $state.Publisher = 'Microsoft Corporation'
    $sameName = New-ResolvedDownload @download
    Assert-Equal $sameName.install $false 'A matching signer name with an unrelated certificate organization is rejected'
    $state.Organization = $state.Publisher
    $old = New-ResolvedDownload @download
    Assert-Equal $old.install $true 'Expected publisher enables rolling release'
    $rollingManifest = Join-Path $testRoot 'rolling.yaml'
    Write-SoftwareManifest -Packages @($old) -Path $rollingManifest
    $oldPath = Get-SoftwareCachePath $DownloadRoot $old
    $oldManifestBytes = Get-FixtureBytes $rollingManifest
    $oldCacheBytes = Get-FixtureBytes $oldPath
    $state.Data = 'next rolling release'
    $new = New-ResolvedDownload @download
    $newPath = Get-SoftwareCachePath $DownloadRoot $new
    Assert-Equal $new.install $true 'Another release can be verified before an unrelated required failure'
    if ($oldPath -eq $newPath) { throw 'Distinct rolling releases share a cache path.' }
    $script:RequiredResolverErrors.Add('Fixture required .NET failure after successful artifact download.')
    Assert-Throws { Publish-ResolvedSoftwareManifest -Packages @($new) -Path $rollingManifest } 'Required metadata failure should reject the candidate.'
    $script:RequiredResolverErrors.Clear()
    Assert-Equal (Get-FixtureBytes $rollingManifest) $oldManifestBytes 'Manifest is byte-identical after a failed rolling refresh'
    Assert-Equal (Get-FixtureBytes $oldPath) $oldCacheBytes 'Existing cached artifact is byte-identical after a failed rolling refresh'
    Assert-Equal (Invoke-VerifiedSoftwarePackage $old $oldPath) 0 'Previous release remains available offline'
    Assert-Equal $state.Requests 4 'Previous hashed release did not download again'
    $state.Publisher = 'Other trusted publisher'
    Assert-Throws { Confirm-SoftwareInstallerFile $old $oldPath } 'The installer accepted locally hashed bytes from an unrelated trusted signer.'
    Assert-Equal $state.Installers 1 'The unapproved publisher did not start an installer'

    $state.Publisher = 'Microsoft Corporation'
    $AllowUnverifiedChecksum = $true
    $new.expected_sha256 = ''
    $unverified = Get-SoftwareCachePath $DownloadRoot $new
    Assert-Equal (Invoke-VerifiedSoftwarePackage $new $unverified) 0 'Explicit no-checksum path requires the approved publisher'
    Assert-Equal ([IO.File]::Exists($unverified)) $false 'No-checksum mode does not persist an installer'
    Assert-Equal @(Get-ChildItem -LiteralPath (Join-Path $DownloadRoot '.incoming') -Force -Filter '*.partial.*').Count 0 'No-checksum temporary artifact is cleaned'
}

& {
    function Invoke-SoftwareRequest { throw 'Fixture transport is completely offline.' }
    function Get-SignedDownloadHash { throw 'Fixture transport is completely offline.' }
    $before = [IO.File]::ReadAllText($fixtureManifest)
    $offlinePackages = @(Resolve-AllPackages)
    if (-not $script:RequiredResolverErrors.Count) { throw 'The total outage lacked a required-source failure.' }
    Assert-Equal @($offlinePackages | Where-Object install).Count 0 'Complete outage enabled an unverified package'
    Assert-Throws { Publish-ResolvedSoftwareManifest -Packages $offlinePackages -Path $fixtureManifest } 'The offline resolver replaced an existing manifest.'
    Assert-Equal ([IO.File]::ReadAllText($fixtureManifest)) $before 'Old manifest preserved in a complete outage'
    $script:RequiredResolverErrors.Clear()
}

& {
    $state = @{ Code = 0 }
    function Invoke-VerifiedSoftwarePackage { return $state.Code }
    $cacheMap = @{ $pkg.id = (Get-SoftwareCachePath $DownloadRoot $pkg) }
    foreach ($case in @(@(0,0), @(1603,1), @(3010,3010), @(1641,3010))) {
        $state.Code = $case[0]
        Assert-Equal (Invoke-SoftwareInstall -Packages @($pkg) -CachePaths $cacheMap -Confirm:$false) $case[1] "Exit classification for $($case[0])"
    }
}

& {
    $state = @{ Calls = 0 }
    function Invoke-VerifiedSoftwarePackage { $state.Calls++; throw [TimeoutException]::new('Fixture installer did not exit.') }
    $cacheMap = @{ $pkg.id = (Get-SoftwareCachePath $DownloadRoot $pkg) }
    Assert-Equal (Invoke-SoftwareInstall -Packages @($pkg, $pkg) -CachePaths $cacheMap -Confirm:$false) 1 'Installer timeout fails the run'
    Assert-Equal $state.Calls 1 'Installer timeout stops the remaining queue'
}

& {
    $AllowUnverifiedChecksum = $true
    $state = @{ Calls = 0; Stream = $null; Path = '' }
    $rolling = New-ResolvedPackage -Name 'Microsoft Visual C++ Redistributable' -Version Fixture -Arch x64 -Url 'https://aka.ms/fixture.exe' -InstallerType exe -FileName fixture.exe -Source Test
    $rolling.install = $true
    function Invoke-SoftwareRequest {
        param([string]$Uri, [string]$Destination)
        $state.Path = $Destination
        Write-FixtureText $Destination 'Temporary signature fixture.'
    }
    function Confirm-SoftwareInstallerFile {}
    function Start-SoftwareInstallerProcess {
        $state.Calls++
        $state.Stream = [IO.File]::OpenRead($state.Path)
        throw [TimeoutException]::new('Fixture installer did not exit while another process held its temporary file.')
    }
    $cacheMap = @{ $rolling.id = (Get-SoftwareCachePath $DownloadRoot $rolling) }
    try {
        Assert-Equal (Invoke-SoftwareInstall -Packages @($rolling, $rolling) -CachePaths $cacheMap -Confirm:$false) 1 'A cleanup failure does not hide a timeout'
        Assert-Equal $state.Calls 1 'The queue stops even when another handle prevents temporary cleanup'
    } finally {
        if ($state.Stream) { $state.Stream.Dispose() }
        if ($state.Path -and [IO.File]::Exists($state.Path)) { [IO.File]::Delete($state.Path) }
    }
}

$jobLauncher = Join-Path $testRoot 'job-launcher.ps1'
$jobWorker = Join-Path $testRoot 'job-worker.ps1'
Write-FixtureText $jobWorker @'
param([string]$Started, [string]$Finished, [int]$Delay, [int]$ExitCode)
[IO.File]::WriteAllText($Started, [string]$PID)
Start-Sleep -Milliseconds $Delay
[IO.File]::WriteAllText($Finished, 'completed')
exit $ExitCode
'@
Write-FixtureText $jobLauncher @'
param([string]$Shell, [string]$Worker, [string]$Started, [string]$Finished, [int]$Delay, [int]$ChildExitCode)
$startInfo = [Diagnostics.ProcessStartInfo]::new($Shell)
$startInfo.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Started "{1}" -Finished "{2}" -Delay {3} -ExitCode {4}' -f $Worker, $Started, $Finished, $Delay, $ChildExitCode
$startInfo.UseShellExecute = $false
$startInfo.CreateNoWindow = $true
$child = [Diagnostics.Process]::Start($startInfo)
$child.Dispose()
exit 0
'@

$workerStarted = Join-Path $testRoot 'worker-started'
$workerFinished = Join-Path $testRoot 'worker-finished'
$jobArgs = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Shell "{1}" -Worker "{2}" -Started "{3}" -Finished "{4}" -Delay {{0}} -ChildExitCode {{1}}' -f $jobLauncher, $shellExe, $jobWorker, $workerStarted, $workerFinished
$InstallerTimeoutMinutes = 2
$command = [pscustomobject]@{ File = $shellExe; Arguments = $jobArgs -f 750, 1641 }
Assert-Equal (Start-SoftwareInstallerProcess $command) 0 'Installer outcome uses the launcher exit code, including when a helper returns 1641'
Assert-Equal ([IO.File]::ReadAllText($workerFinished)) 'completed' 'The installer waits after the launcher exits until the child finishes'
[IO.File]::Delete($workerStarted)
[IO.File]::Delete($workerFinished)
$timeoutArgs = $jobArgs -f 60000, 0
$timedOut = $false
$jobTime = [Diagnostics.Stopwatch]::StartNew()
try { $null = [SimpleUnion.Software.WindowsNative]::RunJob($shellExe, $timeoutArgs, $testRoot, 15000) }
catch [TimeoutException] { $timedOut = $true }
Assert-Equal $timedOut $true 'The installer job timed out'
if ($jobTime.ElapsedMilliseconds -gt 23000) { throw 'The installer job exceeded its run and cleanup budgets.' }
if (-not [IO.File]::Exists($workerStarted)) { throw 'The installer fixture did not start its child before the deadline.' }
$workerId = [int][IO.File]::ReadAllText($workerStarted)
$worker = Get-Process -Id $workerId -ErrorAction SilentlyContinue
if ($worker -and -not $worker.HasExited) { throw 'Timed out installer returned before its child exited.' }
Assert-Equal ([IO.File]::Exists($workerFinished)) $false 'Timed out child did not continue its work'

& {
    $state = @{ Attempts = 0 }
    function Invoke-SoftwareHttpRequest {
        param([string[]]$AllowedHosts)
        $state.Attempts++
        Assert-Equal $AllowedHosts 'example.invalid' 'Allowed origin policy is passed into the HTTP transport'
        $problem = [InvalidOperationException]::new('Fixture HTTP 503.')
        $problem.Data['HttpStatus'] = 503
        throw $problem
    }
    Assert-Throws { Invoke-SoftwareRequest -Uri 'https://unrelated.invalid/download' -AllowedHosts 'example.invalid' } 'An unapproved metadata origin was requested.'
    Assert-Equal $state.Attempts 0 'An unapproved origin is blocked before HTTP'
    Assert-Throws { Invoke-SoftwareRequest -Uri 'https://example.invalid/download' -AllowedHosts 'example.invalid' } 'HTTP 503 appeared successful.'
    Assert-Equal $state.Attempts 2 'Transient response retries are bounded'
}

& {
    $stream = [IO.MemoryStream]::new([byte[]]@(1, 2, 3, 4, 5))
    $result = [IO.MemoryStream]::new()
    try {
        Assert-Throws { Copy-SoftwareResponseBody $stream $result 4 ([Threading.CancellationToken]::None) } 'Response overflow without Content-Length was accepted'
        Assert-Equal $result.Length 0 'Oversized chunk is stopped before writing'
        $stream.Position = 0
        Copy-SoftwareResponseBody $stream $result 5 ([Threading.CancellationToken]::None)
        Assert-Equal $result.Length 5 'A response exactly at its limit is accepted'
    } finally { $stream.Dispose(); $result.Dispose() }

    Add-Type -AssemblyName System.Net.Http
    $response = [Net.Http.HttpResponseMessage]::new()
    try {
        $response.Headers.RetryAfter = [Net.Http.Headers.RetryConditionHeaderValue]::new([TimeSpan]::FromSeconds(3))
        Assert-Equal (Get-SoftwareRetryAfter $response.Headers) 3 'Retry-After delta is used'
        $response.Headers.RetryAfter = $null
        $null = $response.Headers.TryAddWithoutValidation('X-RateLimit-Remaining', '0')
        $null = $response.Headers.TryAddWithoutValidation('X-RateLimit-Reset', [string][DateTimeOffset]::UtcNow.AddSeconds(5).ToUnixTimeSeconds())
        $delay = Get-SoftwareRetryAfter $response.Headers
        if ($delay -le 0 -or $delay -gt 5) { throw 'GitHub rate-limit reset was not respected.' }
    } finally { $response.Dispose() }

    $state = @{ Attempts = 0; Delay = 2; Slept = 0 }
    function Invoke-SoftwareHttpRequest {
        $state.Attempts++
        if ($state.Attempts -gt 1) { return 'ok' }
        $problem = [InvalidOperationException]::new('Fixture HTTP 403 rate limit.')
        $problem.Data['HttpStatus'] = 403
        $problem.Data['RetryAfterSeconds'] = $state.Delay
        $problem.Data['RateLimited'] = $true
        throw $problem
    }
    function Start-Sleep { param([int]$Milliseconds) $state.Slept = $Milliseconds }
    Assert-Equal (Invoke-SoftwareRequest 'https://example.invalid/info') 'ok' 'A retry is allowed when the server delay fits the retry budget'
    Assert-Equal $state.Slept 2000 'Server Retry-After controls the wait'
    $state.Attempts = 0
    $state.Delay = 60
    Assert-Throws { Invoke-SoftwareRequest 'https://example.invalid/info' } 'Rate limit outside the retry budget appeared successful'
    Assert-Equal $state.Attempts 1 'The transport refuses to retry before a long Retry-After'
}

$installer = Join-Path $moduleRoot 'install.ps1'
$resolver = Join-Path $moduleRoot 'resolve.ps1'
$previewCache = Join-Path $testRoot 'preview-cache'
$previewLog = Join-Path $testRoot 'preview-log.txt'
$cliManifest = Join-Path $testRoot 'native-preview.yaml'
$badOriginManifest = Join-Path $testRoot 'invalid-origin.yaml'
& {
    $script:NativeArch = $hostArch
    try {
        $nativeFixture = New-ResolvedPackage -Name 'Fixture' -Version '1.0' -Arch $hostArch -Url 'https://example.invalid/fixture.exe' -InstallerType exe -FileName fixture.exe -ExpectedSha256 $sha -HashOrigin vendor -Source Test
        Write-SoftwareManifest -Packages @($nativeFixture) -Path $cliManifest
        $badOriginFixture = New-ResolvedPackage -Name '7-Zip' -Version '26.06' -Arch $hostArch -Url 'https://example.invalid/fixture.exe' -InstallerType exe -FileName fixture.exe -ExpectedSha256 $sha -HashOrigin vendor -Source Test
        Write-SoftwareManifest -Packages @($badOriginFixture) -Path $badOriginManifest
        Assert-Throws { Invoke-VerifiedSoftwarePackage $badOriginFixture (Get-SoftwareCachePath $DownloadRoot $badOriginFixture) } 'Install accepted an unapproved artifact origin.'
    } finally { $script:NativeArch = 'x64' }
}
foreach ($previewFlag in @('-DryRun', '-WhatIf')) {
    $output = & $shellExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $installer -InputPath $cliManifest -DownloadRoot $previewCache -LogPath $previewLog $previewFlag
    Assert-Equal $LASTEXITCODE 0 "$previewFlag process exit"
    if (-not ($output -match '\[PREVIEW\]')) { throw "$previewFlag did not produce package preview." }
    Assert-Equal ([IO.Directory]::Exists($previewCache)) $false "$previewFlag created cache"
    Assert-Equal ([IO.File]::Exists($previewLog)) $false "$previewFlag created log"
    $output = & $shellExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $installer -InputPath $badOriginManifest -DownloadRoot $previewCache -LogPath $previewLog $previewFlag
    Assert-Equal $LASTEXITCODE 1 "$previewFlag rejects an unapproved artifact origin"
    if (-not ($output -match 'outside the approved hosts')) { throw "$previewFlag did not diagnose the unapproved artifact origin." }
}
$oldBytes = Get-FixtureBytes $fixtureManifest
$relativeAlias = Join-Path ([IO.Path]::GetDirectoryName($fixtureManifest)) ('.\' + [IO.Path]::GetFileName($fixtureManifest))
$aliases = @($relativeAlias, $fixtureManifest.ToUpperInvariant())
$hardLink = Join-Path $testRoot 'hardlink.yaml'
try {
    $null = New-Item -ItemType HardLink -Path $hardLink -Target $fixtureManifest
    $aliases += $hardLink
} catch [ComponentModel.Win32Exception] {
    if ($_.Exception.NativeErrorCode -notin @(1, 5, 50)) { throw }
    Write-Host 'Hard link creation is unavailable on this test filesystem. Testing handle identity directly.'
    Initialize-SoftwareNative
    $first = [IO.File]::OpenRead($fixtureManifest)
    $second = [IO.File]::OpenRead($relativeAlias)
    $other = [IO.File]::OpenRead($hashFile)
    try {
        Assert-Equal ([SimpleUnion.Software.WindowsNative]::IsSameFile($first.SafeFileHandle, $second.SafeFileHandle)) $true 'Two handles identify the same manifest'
        Assert-Equal ([SimpleUnion.Software.WindowsNative]::IsSameFile($first.SafeFileHandle, $other.SafeFileHandle)) $false 'Unrelated files have different file identity'
    } finally { $first.Dispose(); $second.Dispose(); $other.Dispose() }
}
foreach ($aliasPath in $aliases) {
    $output = & $shellExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $resolver -OutputPath $fixtureManifest -LogPath $aliasPath
    Assert-Equal $LASTEXITCODE 1 'Resolver rejects the manifest as its log destination'
    if (-not ($output -match 'LogPath must not refer')) { throw 'Resolver missed the manifest/log alias diagnostic.' }
    $output = & $shellExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $installer -InputPath $fixtureManifest -LogPath $aliasPath -DryRun
    Assert-Equal $LASTEXITCODE 1 'Installer rejects the manifest as its log destination'
    if (-not ($output -match 'LogPath must not refer')) { throw 'Installer missed the manifest/log alias diagnostic.' }
    Assert-Equal (Get-FixtureBytes $fixtureManifest) $oldBytes 'The manifest stays byte-identical after both rejected log aliases'
}
$output = & $shellExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $installer -InputPath (Join-Path $testRoot 'missing.yaml') -DryRun
Assert-Equal $LASTEXITCODE 1 'Missing manifest process exit'
if (-not ($output -match '\[ERROR\].*missing\.yaml')) { throw 'Expected error for the missing manifest.' }
if (-not @(Read-SoftwareManifest (Join-Path $moduleRoot 'software.yaml')).Count) { throw 'Checked-in catalog is invalid.' }
Write-Host "Software tests passed on PowerShell $($PSVersionTable.PSVersion)."
