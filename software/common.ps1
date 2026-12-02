$script:SoftwarePackageFields = @('id', 'company', 'name', 'version', 'arch', 'installer_type', 'url', 'file_name', 'install_args', 'expected_sha256', 'expected_sha512', 'hash_origin', 'source', 'install', 'warning')
$script:SoftwareRequiredFields = @('id', 'company', 'name', 'version', 'arch', 'installer_type', 'url', 'file_name', 'install_args', 'expected_sha256', 'source', 'install', 'warning')
$script:SoftwareMetadataFields = @('schema_version', 'generated_at', 'os_arch', 'include_both_app_architectures', 'application_architecture_policy', 'include_legacy')
$script:SoftwareNativeSource = Join-Path $PSScriptRoot 'WindowsNative.cs'

function Get-SoftwareFullPath {
    param([string]$Path)

    $provider = $null
    $drive = $null
    $resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path, [ref]$provider, [ref]$drive)
    if ($provider.Name -ne 'FileSystem') { throw 'A file system path is required.' }
    $resolved = [IO.Path]::GetFullPath($resolved)
    if ($resolved.Substring([IO.Path]::GetPathRoot($resolved).Length).Contains(':')) {
        throw 'A file system path without an alternate data stream is required.'
    }
    return $resolved
}

function Confirm-SoftwareLogPath {
    param([string]$LogPath, [string]$ManifestPath)

    Confirm-SoftwareSafePath $LogPath
    Confirm-SoftwareSafePath $ManifestPath
    if ([string]::Equals($LogPath.TrimEnd('.', ' '), $ManifestPath.TrimEnd('.', ' '), [StringComparison]::OrdinalIgnoreCase)) {
        throw 'LogPath must not refer to the software manifest.'
    }
    if ([IO.File]::Exists($LogPath) -and [IO.File]::Exists($ManifestPath)) {
        Initialize-SoftwareNative
        $sharing = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
        $log = [IO.File]::Open($LogPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, $sharing)
        try {
            $manifest = [IO.File]::Open($ManifestPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, $sharing)
            try {
                if ([SimpleUnion.Software.WindowsNative]::IsSameFile($log.SafeFileHandle, $manifest.SafeFileHandle)) {
                    throw 'LogPath must not refer to the software manifest.'
                }
            } finally { $manifest.Dispose() }
        } finally { $log.Dispose() }
    }
}

function Initialize-SoftwareNative {
    if (-not ('SimpleUnion.Software.WindowsNative' -as [type])) {
        Add-Type -LiteralPath $script:SoftwareNativeSource
    }
}

function Get-SoftwareArchitectureName {
    param([uint16]$Machine)

    switch ($Machine) {
        0x8664 { return 'x64' }
        0x014c { return 'x86' }
        default { throw ('Unsupported native Windows architecture: 0x{0:x4}. Use Windows x86 or x64.' -f $Machine) }
    }
}

function Get-SoftwareArchitecture {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        throw 'This script is intended for Windows only.'
    }
    Initialize-SoftwareNative
    return Get-SoftwareArchitectureName ([SimpleUnion.Software.WindowsNative]::NativeMachine())
}

function ConvertTo-SoftwareYamlValue {
    param([object]$Value)

    if ($Value -is [bool]) { return ([string]$Value).ToLowerInvariant() }
    return ConvertTo-Json -InputObject ([string]$Value) -Compress
}

function ConvertFrom-SoftwareYamlValue {
    param([string]$Value)

    if ($Value -ceq 'true') { return $true }
    if ($Value -ceq 'false') { return $false }
    if ($Value -cnotmatch '^"(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*"$') {
        throw 'Expected a double-quoted string or an unquoted boolean.'
    }

    $inner = $Value.Substring(1, $Value.Length - 2)
    return [regex]::Replace($inner, '\\(?:u[0-9a-fA-F]{4}|.)', {
        param($escape)
        $escaped = $escape.Value.Substring(1)
        switch -CaseSensitive ($escaped) {
            'b' { return [string][char]8 }
            'f' { return [string][char]12 }
            'n' { return [string][char]10 }
            'r' { return [string][char]13 }
            't' { return [string][char]9 }
            default {
                if ($escaped.Length -eq 1) { return $escaped }
                return [string][char][Convert]::ToInt32($escaped.Substring(1), 16)
            }
        }
    })
}

function Get-SoftwareHttpsUri {
    param([string]$Address)

    $uri = $null
    if (-not [uri]::TryCreate($Address, [UriKind]::Absolute, [ref]$uri) -or
        $uri.Scheme -cne 'https' -or -not $uri.Host -or $uri.UserInfo) {
        throw 'An absolute HTTPS URL without embedded credentials is required.'
    }
    return $uri
}

function Get-SoftwareRedirectUri {
    param([uri]$Current, [uri]$Location, [string[]]$AllowedHosts)

    $target = Get-SoftwareHttpsUri ([uri]::new($Current, $Location)).AbsoluteUri
    Confirm-SoftwareOrigin $target $AllowedHosts
    return $target
}

function Confirm-SoftwareOrigin {
    param([uri]$Address, [string[]]$AllowedHosts)

    if ($AllowedHosts -and (-not $Address.IsDefaultPort -or $Address.IdnHost -notin $AllowedHosts)) {
        throw "HTTPS origin '$($Address.Authority)' is outside the approved hosts."
    }
}

function Confirm-SoftwareResponseUri {
    param([uri]$Expected, [uri]$Actual)

    $finalAddress = Get-SoftwareHttpsUri $Actual.AbsoluteUri
    if (-not $Expected.Equals($finalAddress)) { throw 'The response URI did not match the final HTTPS request.' }
}

function Get-SoftwareField {
    param([object]$Package, [string]$Name)

    $property = $Package.PSObject.Properties[$Name]
    if ($property) { return $property.Value }
    return ''
}

function Get-SoftwareDigests {
    param([object]$Package)

    foreach ($algorithm in @('sha512', 'sha256')) {
        $hash = Get-SoftwareField $Package "expected_$algorithm"
        if ($hash) {
            [pscustomobject]@{ Algorithm = $algorithm.ToUpperInvariant(); Hash = $hash }
        }
    }
}

function Confirm-SoftwareManifest {
    param([object[]]$Packages, [switch]$AllowMissingHash)

    if (-not $Packages.Count) { throw 'Manifest contains no packages.' }
    $ids = @{}
    foreach ($package in $Packages) {
        foreach ($field in $script:SoftwareRequiredFields) {
            if (-not $package.PSObject.Properties[$field]) { throw "Missing package field: $field." }
        }
        foreach ($field in $package.PSObject.Properties) {
            if ($field.Name -cnotin $script:SoftwarePackageFields) { throw "Unknown package field: $($field.Name)." }
            if ($field.Name -ceq 'install') {
                if ($field.Value -isnot [bool]) { throw "Package '$($package.id)': install must be an unquoted boolean." }
            } elseif ($field.Value -isnot [string]) {
                throw "Package field '$($field.Name)' must be a quoted string."
            }
        }
        if ($package.id -cnotmatch '^[a-z0-9]+(?:-[a-z0-9]+)*\z' -or $ids.ContainsKey($package.id)) {
            throw "Invalid or duplicate package id '$($package.id)'."
        }
        $ids[$package.id] = $true
        if (-not $package.name.Trim()) { throw "Package '$($package.id)' has an empty name." }
        if ($package.arch -cnotin @('', 'x86', 'x64') -or $package.installer_type -cnotin @('', 'exe', 'msi', 'msp')) {
            throw "Package '$($package.id)' has an unsupported architecture or installer type."
        }
        foreach ($algorithm in @('sha256', 'sha512')) {
            $hash = Get-SoftwareField $package "expected_$algorithm"
            $length = if ($algorithm -eq 'sha256') { 64 } else { 128 }
            if ($hash -and $hash -notmatch "^[A-Fa-f0-9]{$length}\z") {
                throw "Package '$($package.id)' has an invalid $algorithm digest."
            }
        }
        $origin = Get-SoftwareField $package 'hash_origin'
        if ($origin -cnotin @('', 'vendor', 'catalog', 'download')) {
            throw "Package '$($package.id)' has an invalid hash_origin."
        }
        if ($package.url) { $null = Get-SoftwareHttpsUri $package.url }
        if (-not $package.install) {
            if (-not $package.warning.Trim()) { throw "Disabled package '$($package.id)' requires a warning." }
            continue
        }
        if (-not ($package.arch -and $package.installer_type -and $package.url -and $package.file_name -and $package.version.Trim())) {
            throw "Enabled package '$($package.id)' is missing installation details."
        }
        if ([IO.Path]::GetExtension($package.file_name) -ne ".$($package.installer_type)") {
            throw "Package '$($package.id)' has a file name that does not match the installer type."
        }
        if ($package.installer_type -in @('msi', 'msp') -and $package.install_args) {
            throw "Package '$($package.id)' must use the standard MSI or MSP arguments."
        }
        if (-not (Get-SoftwareDigests $package) -and -not $AllowMissingHash) {
            throw "Enabled package '$($package.id)' has no checksum."
        }
    }
}

function Get-SoftwareUtf8Lines {
    param([string]$Path)

    $encoding = [Text.UTF8Encoding]::new($false, $true)
    $reader = [IO.StreamReader]::new($Path, $encoding, $false)
    try {
        $line = $reader.ReadLine()
        if ($null -ne $line) { $line.TrimStart([char]0xfeff) }
        while (-not $reader.EndOfStream) { $reader.ReadLine() }
    } finally { $reader.Dispose() }
}

function Read-SoftwareManifest {
    param([string]$Path, [switch]$AllowMissingHash, [switch]$IncludeMetadata)

    $metadata = [ordered]@{}
    $packages = [Collections.Generic.List[object]]::new()
    $section = ''
    $current = $null
    $lineNumber = 0
    foreach ($line in (Get-SoftwareUtf8Lines $Path)) {
        $lineNumber++
        if ($line -match '^\s*(?:#.*)?$') { continue }
        try {
            if ($line -cmatch '^metadata:\s*$' -and -not $section) { $section = 'metadata'; continue }
            if ($line -cmatch '^packages:\s*$' -and $section -ceq 'metadata') { $section = 'packages'; continue }
            if ($section -ceq 'metadata' -and $line -cmatch '^ {2}([a-z0-9_]+):\s*(.*?)\s*$') {
                $key = $Matches[1]
                if ($key -cnotin $script:SoftwareMetadataFields -or $metadata.Contains($key)) { throw "Unknown or duplicate metadata field '$key'." }
                $value = ConvertFrom-SoftwareYamlValue $Matches[2]
                if ($key -in @('include_both_app_architectures', 'include_legacy')) {
                    if ($value -isnot [bool]) { throw "'$key' must be an unquoted boolean." }
                } elseif ($value -isnot [string]) {
                    throw "'$key' must be a quoted string."
                }
                $metadata[$key] = $value
                continue
            }
            if ($section -ceq 'packages' -and $line -cmatch '^ {2}- id:\s*(.*?)\s*$') {
                if ($null -ne $current) { $packages.Add([pscustomobject]$current) }
                $current = [ordered]@{ id = (ConvertFrom-SoftwareYamlValue $Matches[1]) }
                continue
            }
            if ($null -ne $current -and $line -cmatch '^ {4}([a-z0-9_]+):\s*(.*?)\s*$') {
                $key = $Matches[1]
                if ($key -cnotin $script:SoftwarePackageFields -or $current.Contains($key)) { throw "Unknown or duplicate package field '$key'." }
                $current[$key] = ConvertFrom-SoftwareYamlValue $Matches[2]
                continue
            }
            throw 'Unexpected line in manifest.'
        } catch {
            throw "$($Path):$($lineNumber): $($_.Exception.Message)"
        }
    }
    if ($null -ne $current) { $packages.Add([pscustomobject]$current) }
    if ($section -cne 'packages' -or ($metadata.Contains('schema_version') -and $metadata['schema_version'] -cne '2')) {
        throw 'Manifest has a missing packages section or an unsupported schema version.'
    }
    if ($metadata.Contains('os_arch') -and $metadata['os_arch'] -cnotin @('x86', 'x64')) {
        throw 'Manifest has an unsupported os_arch value.'
    }
    $rows = $packages.ToArray()
    Confirm-SoftwareManifest -Packages $rows -AllowMissingHash:$AllowMissingHash
    if ($IncludeMetadata) { return [pscustomobject]@{ Metadata = $metadata; Packages = $rows } }
    return $rows
}

function Confirm-SoftwareManifestArchitecture {
    param([System.Collections.IDictionary]$Metadata, [string]$NativeArch)

    if (-not $Metadata.Contains('os_arch') -or $Metadata['os_arch'] -eq $NativeArch) { return }
    if ($Metadata['os_arch'] -eq 'x64' -and $NativeArch -eq 'x86' -and
        $Metadata['include_both_app_architectures'] -eq $true -and
        $Metadata['application_architecture_policy'] -eq 'both-app-architectures') { return }

    throw "Manifest architecture '$($Metadata['os_arch'])' is incompatible with Windows $NativeArch. Run resolve.ps1 on this machine with -OutputPath ..\.tmp\software.local.yaml, and use that file with -InputPath."
}

function ConvertTo-SoftwarePathComponent {
    param([string]$Name)

    $invalid = '[' + [regex]::Escape((-join [IO.Path]::GetInvalidFileNameChars())) + ']'
    $safeName = [regex]::Replace($Name, $invalid, '-').Trim().TrimEnd('.', ' ')
    if (-not $safeName -or $safeName -match '^(?:CON|PRN|AUX|NUL|COM[1-9\u00B9\u00B2\u00B3]|LPT[1-9\u00B9\u00B2\u00B3])(?:\.|$)') {
        throw "Unsafe cache path component '$Name'."
    }
    return $safeName
}

function Get-SoftwareLegacyCachePath {
    param([string]$Root, [object]$Package)

    $company = Get-SoftwareField $Package 'company'
    if (-not $company.Trim()) { $company = Get-SoftwareField $Package 'source' }
    $result = [IO.Path]::GetFullPath($Root)
    foreach ($component in @($company, $Package.name, $Package.version, $Package.file_name)) {
        $result = Join-Path $result (ConvertTo-SoftwarePathComponent $component)
    }
    return $result
}

function Get-SoftwareCachePath {
    param([string]$Root, [object]$Package, [switch]$PreviousLayout)

    $name = ConvertTo-SoftwarePathComponent $Package.file_name
    $digest = Get-SoftwareDigests $Package | Select-Object -First 1
    $result = [IO.Path]::GetFullPath($Root)
    if ($digest) {
        $key = $digest.Hash.ToLowerInvariant()
        if ($digest.Algorithm -eq 'SHA512' -and -not $PreviousLayout) {
            # Use a compact cache key. The SHA-512 artifact digest is still verified in full.
            $hasher = [Security.Cryptography.SHA256]::Create()
            try {
                $bytes = $hasher.ComputeHash([Text.Encoding]::ASCII.GetBytes($key))
                $key = [BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant()
            } finally { $hasher.Dispose() }
        }
        foreach ($component in @('by-digest', $digest.Algorithm.ToLowerInvariant(), $key, $name)) {
            $result = Join-Path $result $component
        }
        return $result
    }
    return Join-Path (Join-Path $result 'unverified') "$($Package.id)-$name"
}

function Confirm-SoftwareCachePathLength {
    param([string]$Path, [string]$Option = 'DownloadRoot')

    if ($PSVersionTable.PSEdition -eq 'Desktop' -and
        ($Path.Length -ge 260 -or [IO.Path]::GetDirectoryName($Path).Length -ge 248)) {
        throw "The Windows PowerShell path is too long. Use a shorter -$Option."
    }
}

function New-SoftwareTemporaryDownloadPath {
    param([string]$Root, [string]$FileName)

    $folder = Join-Path $Root '.incoming'
    $path = Join-Path $folder ('.{0}.partial.{1}' -f [guid]::NewGuid().ToString('N'), (ConvertTo-SoftwarePathComponent $FileName))
    Confirm-SoftwareCachePathLength $path
    Confirm-SoftwareSafePath $path
    $null = [IO.Directory]::CreateDirectory($folder)
    return $path
}

function Confirm-SoftwareSafePath {
    param([string]$Path)

    $itemPath = [IO.Path]::GetFullPath($Path)
    while ($itemPath) {
        $item = Get-Item -LiteralPath $itemPath -Force -ErrorAction SilentlyContinue
        if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "A cache or output path contains a reparse point: $itemPath."
        }
        $itemPath = [IO.Path]::GetDirectoryName($itemPath)
    }
}

function Open-SoftwarePathLock {
    param([string]$Path, [string]$Option = 'DownloadRoot')

    $lockPath = "$Path.lock"
    Confirm-SoftwareCachePathLength $lockPath $Option
    Confirm-SoftwareSafePath $lockPath
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    for ($attempt = 0; $attempt -lt 100; $attempt++) {
        try {
            return [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write, [IO.FileShare]::None)
        } catch [IO.IOException] {
            if ($attempt -eq 99) { throw }
            Start-Sleep -Milliseconds 100
        }
    }
}

function Move-SoftwareFileAtomic {
    param([string]$Source, [string]$Destination)

    Confirm-SoftwareSafePath $Destination
    if ($PSVersionTable.PSEdition -eq 'Core') {
        [IO.File]::Move($Source, $Destination, $true)
    } elseif ([IO.File]::Exists($Destination)) {
        [IO.File]::Replace($Source, $Destination, [System.Management.Automation.Language.NullString]::Value)
    } else {
        [IO.File]::Move($Source, $Destination)
    }
}

function Get-SoftwareVendorHosts {
    param([string]$Name)

    switch -Regex -CaseSensitive ($Name) {
        '^Microsoft Visual C\+\+ Redistributable$' { return @('aka.ms', 'download.microsoft.com', 'download.visualstudio.microsoft.com') }
        '^\.NET (?:SDK|Desktop Runtime) [0-9]+\.0$' { return @('builds.dotnet.microsoft.com', 'download.visualstudio.microsoft.com', 'dotnetcli.blob.core.windows.net') }
        '^(?:PowerShell|7-Zip|Eclipse Temurin (?:JDK|JRE) \d+)$' { return @('github.com', 'release-assets.githubusercontent.com', 'objects.githubusercontent.com') }
        '^PDF24 Creator$' { return @('download.pdf24.org') }
        '^Adobe Acrobat Reader$' { return @('ardownload2.adobe.com', 'ardownload3.adobe.com') }
        '^OpenVPN Connect$' { return @('openvpn.net', 'www.openvpn.net', 'swupdate.openvpn.net', 'packages.openvpn.net') }
        '^WireGuard$' { return 'download.wireguard.com' }
    }
}

function Get-SoftwareHostExclusionReason {
    param([string]$Name, [string]$Arch, [string]$NativeArch)

    if ($NativeArch -eq 'x86') {
        if ($Name -ceq 'OpenVPN Connect') { return 'OpenVPN Connect requires 64-bit Windows.' }
        if ($Arch -eq 'x64') { return 'Incompatible with x86 Windows.' }
    }
}

function Get-SoftwarePackageDownloadHosts {
    param([object]$Package)

    $hasDigest = [bool](Get-SoftwareDigests $Package)
    $hosts = if ($hasDigest -and (Get-SoftwareField $Package 'hash_origin') -ceq 'vendor') {
        Get-SoftwareVendorHosts $Package.name
    } else {
        (Get-SoftwarePublisherPolicy $Package).Hosts
    }
    Confirm-SoftwareOrigin (Get-SoftwareHttpsUri $Package.url) @($hosts)
    return $hosts
}

function Get-SoftwarePublisherPolicy {
    param([object]$Package)

    $publishers = switch -Regex -CaseSensitive ($Package.name) {
        '^(?:Microsoft Visual C\+\+ Redistributable|\.NET (?:SDK|Desktop Runtime) [0-9]+\.0|PowerShell)$' { 'Microsoft Corporation' }
        '^Adobe Acrobat Reader$' { 'Adobe Inc.'; 'Adobe Systems Incorporated' }
        '^OpenVPN Connect$' { 'OpenVPN, Inc.' }
        '^WireGuard$' { 'WireGuard LLC' }
        default { throw "No approved publisher and download hosts for '$($Package.name)'." }
    }
    return @{ Publishers = @($publishers); Hosts = @(Get-SoftwareVendorHosts $Package.name) }
}

function Confirm-SoftwareSignature {
    param([string]$Path, [string[]]$ExpectedPublishers, [switch]$AllowUnsigned)

    $signature = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
    if ($AllowUnsigned -and $signature.Status -eq 'NotSigned') { return }
    if ($signature.Status -ne 'Valid') { throw "Authenticode status: $($signature.Status)." }
    if ($ExpectedPublishers) {
        $certificate = $signature.SignerCertificate
        if (-not $certificate) { throw 'Authenticode did not identify a signer.' }
        $publisher = $certificate.GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
        $subject = $certificate.SubjectName.Decode([Security.Cryptography.X509Certificates.X500DistinguishedNameFlags]::UseNewLines)
        $organizations = @([regex]::Matches($subject, '(?m)^O=(.*)\r?$') | ForEach-Object { $_.Groups[1].Value.Trim().Trim('"') })
        if ($publisher -cnotin $ExpectedPublishers -or $organizations.Count -ne 1 -or $organizations[0] -cne $publisher) {
            throw "Unexpected Authenticode publisher '$publisher'."
        }
    }
}

function Copy-SoftwareResponseBody {
    param([IO.Stream]$Source, [IO.Stream]$Destination, [long]$MaxBytes, [Threading.CancellationToken]$Token)

    Initialize-SoftwareNative
    $buffer = [byte[]]::new(81920)
    while (($count = [SimpleUnion.Software.WindowsNative]::AwaitHttpTask($Source.ReadAsync($buffer, 0, $buffer.Length, $Token), $Token)) -gt 0) {
        if ($Destination.Length + $count -gt $MaxBytes) { throw "HTTP response exceeds the $MaxBytes-byte limit." }
        $Destination.Write($buffer, 0, $count)
    }
}

function New-SoftwareHttpHandler {
    return [Net.Http.HttpClientHandler]::new()
}

function Invoke-SoftwareHttpRequest {
    param(
        [string]$Uri, [string]$Method = 'GET', [string]$Destination = '',
        [int]$TimeoutSec = 60, [switch]$Binary, [string[]]$AllowedHosts = @(),
        [switch]$IncludeHeaders, [long]$MaxBytes = 0
    )

    if ($MaxBytes -le 0) { $MaxBytes = if ($Destination) { 2GB } else { 32MB } }
    Add-Type -AssemblyName System.Net.Http
    Initialize-SoftwareNative
    $address = Get-SoftwareHttpsUri $Uri
    Confirm-SoftwareOrigin $address $AllowedHosts
    $handler = New-SoftwareHttpHandler
    $handler.AllowAutoRedirect = $false
    $handler.UseCookies = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [Threading.Timeout]::InfiniteTimeSpan
    $null = $client.DefaultRequestHeaders.TryAddWithoutValidation('User-Agent', 'SimpleUnion-software')
    $timeout = [Threading.CancellationTokenSource]::new([timespan]::FromSeconds($TimeoutSec))
    try {
        for ($redirect = 0; $redirect -le 8; $redirect++) {
            $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::new($Method), $address)
            $response = $null
            try {
                $response = [SimpleUnion.Software.WindowsNative]::AwaitHttpTask(
                    $client.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $timeout.Token), $timeout.Token)
                $status = [int]$response.StatusCode
                if ($status -eq 206 -or ($response.Content -and $response.Content.Headers.Contains('Content-Range'))) {
                    throw 'The server returned a partial HTTP response for a full download.'
                }
                if ($status -in @(301, 302, 303, 307, 308) -and $response.Headers.Location) {
                    $address = Get-SoftwareRedirectUri $address $response.Headers.Location $AllowedHosts
                    continue
                }
                if (-not $response.IsSuccessStatusCode) {
                    $retryAfter = Get-SoftwareRetryAfter $response.Headers
                    $rateLimited = $status -eq 429 -or ($status -eq 403 -and $null -ne $retryAfter)
                    if ($rateLimited -and $null -eq $retryAfter) { $retryAfter = 60 }
                    $retryNotice = if ($null -ne $retryAfter) { " Server requests a delay of $([Math]::Ceiling($retryAfter)) s." } else { '' }
                    $problem = [InvalidOperationException]::new("HTTP $status from $($address.GetLeftPart([UriPartial]::Path)).$retryNotice")
                    $problem.Data['HttpStatus'] = $status
                    $problem.Data['RetryAfterSeconds'] = $retryAfter
                    $problem.Data['RateLimited'] = $rateLimited
                    throw $problem
                }
                Confirm-SoftwareResponseUri $address $response.RequestMessage.RequestUri
                if ($Method -eq 'HEAD') { return $address }
                if ($response.Content.Headers.ContentLength -gt $MaxBytes) { throw "HTTP response exceeds the $MaxBytes-byte limit." }
                $stream = [SimpleUnion.Software.WindowsNative]::AwaitHttpTask($response.Content.ReadAsStreamAsync(), $timeout.Token)
                try {
                    if ($Destination) {
                        $output = [IO.File]::Open($Destination, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
                    } else {
                        $output = [IO.MemoryStream]::new()
                    }
                    try {
                        Copy-SoftwareResponseBody $stream $output $MaxBytes $timeout.Token
                        if (-not $output.Length) { throw 'The downloaded response is empty.' }
                        if ($Destination) { return $address }
                        $bytes = $output.ToArray()
                        if ($Binary) { return ,$bytes }
                        $body = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xfeff)
                        if ($IncludeHeaders) {
                            $link = $null
                            $null = $response.Headers.TryGetValues('Link', [ref]$link)
                            return [pscustomobject]@{ Body = $body; Link = @($link); ByteCount = $bytes.Length }
                        }
                        return $body
                    } finally { $output.Dispose() }
                } finally { $stream.Dispose() }
            } finally {
                if ($response) { $response.Dispose() }
                $request.Dispose()
            }
        }
        throw 'Download exceeded the HTTPS redirect limit.'
    } finally {
        $timeout.Dispose()
        $client.Dispose()
    }
}

function Get-SoftwareRetryAfter {
    param([Net.Http.Headers.HttpResponseHeaders]$Headers)

    $header = $Headers.RetryAfter
    $now = [DateTimeOffset]::UtcNow
    if ($null -ne $header) {
        if ($null -ne $header.Delta) { return [Math]::Max(0, $header.Delta.TotalSeconds) }
        if ($null -ne $header.Date) { return [Math]::Max(0, ($header.Date - $now).TotalSeconds) }
    }
    $remaining = $null
    $reset = $null
    $resetSeconds = 0L
    if ($Headers.TryGetValues('X-RateLimit-Remaining', [ref]$remaining) -and @($remaining)[0] -eq '0' -and
        $Headers.TryGetValues('X-RateLimit-Reset', [ref]$reset) -and [long]::TryParse(@($reset)[0], [ref]$resetSeconds)) {
        return [Math]::Max(0, $resetSeconds - $now.ToUnixTimeSeconds())
    }
}

function Invoke-SoftwareRequest {
    param(
        [string]$Uri, [string]$Method = 'GET', [string]$Destination = '',
        [int]$TimeoutSec = 60, [switch]$Binary, [ValidateRange(1, 3)][int]$Attempts = 2,
        [string[]]$AllowedHosts = @(), [switch]$IncludeHeaders, [long]$MaxBytes = 0
    )

    Confirm-SoftwareOrigin (Get-SoftwareHttpsUri $Uri) $AllowedHosts
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        try {
            $result = Invoke-SoftwareHttpRequest -Uri $Uri -Method $Method -Destination $Destination -TimeoutSec $TimeoutSec -Binary:$Binary `
                -AllowedHosts $AllowedHosts -IncludeHeaders:$IncludeHeaders -MaxBytes $MaxBytes
            if ($Binary) { return ,$result }
            return $result
        } catch {
            $cause = $_.Exception.GetBaseException()
            $status = $cause.Data['HttpStatus']
            $transient = $status -in @(408, 429, 500, 502, 503, 504) -or $cause.Data['RateLimited'] -or
                $cause -is [IO.IOException] -or $cause -is [OperationCanceledException] -or
                $cause -is [Net.Sockets.SocketException] -or $cause -is [Net.Http.HttpRequestException]
            if (-not $transient -or $attempt -eq $Attempts) { throw }
            $delayMs = [Math]::Max(300 * $attempt, [Math]::Ceiling(1000 * $cause.Data['RetryAfterSeconds']))
            if ($delayMs -gt 10000) { throw }
            Start-Sleep -Milliseconds ([int]$delayMs)
        }
    }
}
