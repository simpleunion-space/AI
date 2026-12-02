#Requires -Version 5.1
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$node = (Get-Command node.exe -CommandType Application -TotalCount 1).Source
$moduleRoot = Split-Path -Parent $PSScriptRoot
$repoRoot = Split-Path -Parent $moduleRoot
$fixtureRoot = Join-Path $repoRoot ('.tmp/software-https/' + [guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($fixtureRoot)

. (Join-Path $moduleRoot 'resolve.ps1')
$script:NativeArch = Get-SoftwareArchitecture
$script:ResolveLogReady = $false
$script:RequiredResolverErrors = [Collections.Generic.List[string]]::new()
$DownloadRoot = Join-Path $fixtureRoot 'cache'

Add-Type -AssemblyName System.Net.Http
Initialize-SoftwareNative
Add-Type -TypeDefinition @'
using System;
using System.Net.Security;
using System.Security.Cryptography.X509Certificates;

public static class SoftwareHttpsFixtureTrust
{
    public static string Thumbprint;
    public static int Port;

    public static bool Accept(object request, X509Certificate2 certificate, X509Chain chain, SslPolicyErrors errors)
    {
        var uri = (Uri)request.GetType().GetProperty("RequestUri").GetValue(request, null);
        return uri.IsLoopback && uri.Port == Port && certificate != null && certificate.Thumbprint == Thumbprint;
    }
}
'@

function New-SoftwareHttpHandler {
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.UseProxy = $false
    $callbackType = $handler.GetType().GetProperty('ServerCertificateCustomValidationCallback').PropertyType
    $handler.ServerCertificateCustomValidationCallback = [Delegate]::CreateDelegate($callbackType, [SoftwareHttpsFixtureTrust].GetMethod('Accept'))
    return $handler
}

function Assert-FixtureError {
    param([scriptblock]$Action, [scriptblock]$Expected, [string]$Message)

    try { $null = & $Action } catch {
        if (& $Expected $_.Exception.GetBaseException()) { return }
        throw
    }
    throw $Message
}

function Wait-FixtureFile {
    param([string]$Path, [string]$Failure, [int]$TimeoutSec = 5)

    $timer = [Diagnostics.Stopwatch]::StartNew()
    while (-not [IO.File]::Exists($Path) -and $timer.Elapsed.TotalSeconds -lt $TimeoutSec) {
        if ($server.HasExited) { break }
        Start-Sleep -Milliseconds 30
    }
    if (-not [IO.File]::Exists($Path)) {
        $serverError = [IO.File]::ReadAllText($stderr)
        throw "$Failure $serverError"
    }
}

$pfx = Join-Path $fixtureRoot 'fixture.pfx'
$stderr = Join-Path $fixtureRoot 'server-error.log'
$portFile = Join-Path $fixtureRoot 'port.txt'
$server = $null
$rsa = [Security.Cryptography.RSACng]::new(2048)
$certificate = $null
try {
    $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new(
        'CN=software-https-fixture', $rsa, [Security.Cryptography.HashAlgorithmName]::SHA256,
        [Security.Cryptography.RSASignaturePadding]::Pkcs1)
    $certificate = $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddMinutes(-1), [DateTimeOffset]::UtcNow.AddHours(1))
    [IO.File]::WriteAllBytes($pfx, $certificate.Export([Security.Cryptography.X509Certificates.X509ContentType]::Pfx))
    [SoftwareHttpsFixtureTrust]::Thumbprint = $certificate.Thumbprint

    $serverScript = Join-Path $PSScriptRoot 'fixtures/https-server.cjs'
    $server = Start-Process -FilePath $node -ArgumentList ('"{0}" "{1}"' -f $serverScript, $fixtureRoot) `
        -WindowStyle Hidden -RedirectStandardError $stderr -PassThru
    Wait-FixtureFile $portFile 'The local HTTPS fixture did not start.'
    $port = [int][IO.File]::ReadAllText($portFile)
    [SoftwareHttpsFixtureTrust]::Port = $port
    $uri = "https://127.0.0.1:$port"
    if ((Invoke-SoftwareHttpRequest -Uri "$uri/ok" -TimeoutSec 5) -cne 'ok') { throw 'Fixture did not return the full response.' }
    $headerResponse = Invoke-SoftwareHttpRequest -Uri "$uri/ok" -Method HEAD -TimeoutSec 5
    if ($headerResponse.AbsoluteUri -cne "$uri/ok") { throw 'A regular HEAD response was rejected.' }

    $cancelled = { param($Cause) $Cause -is [OperationCanceledException] }
    foreach ($route in @('slow-headers', 'slow-body', 'shared-deadline')) {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        Assert-FixtureError { Invoke-SoftwareHttpRequest -Uri "$uri/$route" -TimeoutSec 1 } $cancelled "The deadline for $route was ignored."
        $timer.Stop()
        if ($timer.ElapsedMilliseconds -gt 3000) { throw "The $route deadline returned after $($timer.ElapsedMilliseconds) ms." }
        Wait-FixtureFile (Join-Path $fixtureRoot "closed-$route") "The $route connection stayed open after cancellation."
        Write-Host "$route cancelled in $($timer.ElapsedMilliseconds) ms. Connection closed."
    }

    $partial = { param($Cause) $Cause.Message -like '*partial HTTP response*' }
    foreach ($route in @('partial-status', 'partial-header', 'partial-redirect')) {
        foreach ($method in @('GET', 'HEAD')) {
            Assert-FixtureError { Invoke-SoftwareHttpRequest -Uri "$uri/$route" -Method $method -TimeoutSec 5 } $partial "An unsolicited range was accepted for $method $route."
        }
    }

    $manifest = Join-Path $fixtureRoot 'software.yaml'
    $oldFile = Join-Path $fixtureRoot 'fixture.exe'
    [IO.File]::WriteAllText($oldFile, 'Previously verified fixture package.')
    $digest = (Get-FileHash -LiteralPath $oldFile -Algorithm SHA256).Hash
    $package = New-ResolvedPackage -Name 'HTTPS fixture' -Version '1.0' -Arch $script:NativeArch -Url "$uri/ok" `
        -InstallerType exe -FileName fixture.exe -ExpectedSha256 $digest -HashOrigin vendor -Source Test
    Write-SoftwareManifest -Packages @($package) -Path $manifest
    $cacheFile = Get-SoftwareCachePath $DownloadRoot $package
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($cacheFile))
    [IO.File]::Copy($oldFile, $cacheFile)
    $manifestBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes($manifest))
    $cacheBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes($cacheFile))

    function Get-StockSoftwareBaseline { $package }
    function Get-SoftwarePublisherPolicy { return @{ Hosts = @(); Publishers = @('Fixture') } }
    function Invoke-SoftwareRequest {
        param([string]$Uri, [string]$Destination)
        Invoke-SoftwareHttpRequest -Uri $Uri -Destination $Destination -TimeoutSec 1
    }

    foreach ($route in @('slow-body', 'partial-header')) {
        $candidate = New-ResolvedDownload -Name $package.name -Version '1.1' -Arch $script:NativeArch `
            -Urls "$uri/$route" -InstallerType exe -FileName fixture.exe -Source Test
        if ($candidate.install) { throw "A failed transfer enabled $route." }
        Assert-FixtureError { Publish-ResolvedSoftwareManifest -Packages @($candidate) -Path $manifest -AllowPartial } `
            { param($Cause) $Cause.Message -like '*Existing manifest preserved*' } "A failed transfer published $route."
        if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($manifest)) -cne $manifestBytes -or
            [Convert]::ToBase64String([IO.File]::ReadAllBytes($cacheFile)) -cne $cacheBytes) {
            throw "Failed $route changed the current manifest or its cached package."
        }
        if (Get-ChildItem -LiteralPath (Join-Path $DownloadRoot '.incoming') -Force) {
            throw "Failed $route left a partial download."
        }
    }
    Write-Host "Software HTTPS tests passed on PowerShell $($PSVersionTable.PSVersion)."
} finally {
    if ($server) {
        if (-not $server.HasExited) { $server.Kill() }
        $server.Dispose()
    }
    if ($certificate) { $certificate.Dispose() }
    $rsa.Dispose()
    [IO.File]::Delete($pfx)
}
