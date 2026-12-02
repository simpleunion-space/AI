#Requires -Version 5.1
<#
.SYNOPSIS
Validates and installs the selected Windows packages from a software manifest.
#>

[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [string]$InputPath,
    [string]$DownloadRoot,
    [switch]$DryRun,
    [switch]$SkipSignatureCheck,
    [switch]$AllowUnverifiedChecksum,
    [string]$LogPath,
    [ValidateRange(1, 120)][int]$InstallerTimeoutMinutes = 30
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

function Test-InstallAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $principal = [Security.Principal.WindowsPrincipal]::new($identity)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } finally { $identity.Dispose() }
}

function Write-InstallLog {
    param([string]$Level, [string]$Message)

    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $Message
    Write-Host $line
    if ($script:InstallLogReady) {
        try {
            Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8 -Confirm:$false
        } catch { Write-Warning "Could not write log: $($_.Exception.Message)" }
    }
}

function Get-SoftwareInstallerCommand {
    param([object]$Package, [string]$Path)

    switch ($Package.installer_type) {
        'msi' { $arguments = '/i "{0}" /qn /norestart' -f $Path }
        'msp' { $arguments = '/p "{0}" /qn /norestart REINSTALL=ALL REINSTALLMODE=ecmus' -f $Path }
        default { return [pscustomobject]@{ File = $Path; Arguments = $Package.install_args } }
    }
    return [pscustomobject]@{ File = (Join-Path ([Environment]::SystemDirectory) 'msiexec.exe'); Arguments = $arguments }
}

function Confirm-SoftwareInstallerFile {
    param([object]$Package, [string]$Path)

    $null = Get-Item -LiteralPath $Path -ErrorAction Stop
    $digests = @(Get-SoftwareDigests $Package)
    if (-not $digests.Count -and -not $AllowUnverifiedChecksum) {
        throw "Package '$($Package.id)' has no checksum."
    }
    foreach ($digest in $digests) {
        $actual = (Get-FileHash -LiteralPath $Path -Algorithm $digest.Algorithm).Hash
        if ($actual -ne $digest.Hash) { throw "$($digest.Algorithm) mismatch for '$($Package.id)'." }
    }

    $hasVendorDigest = $digests.Count -gt 0 -and (Get-SoftwareField $Package 'hash_origin') -ceq 'vendor'
    if ($hasVendorDigest) {
        if (-not $SkipSignatureCheck) { Confirm-SoftwareSignature -Path $Path -AllowUnsigned }
        return
    }
    $policy = Get-SoftwarePublisherPolicy $Package
    Confirm-SoftwareSignature -Path $Path -ExpectedPublishers $policy.Publishers
}

function Start-SoftwareInstallerProcess {
    param([object]$Command)

    Initialize-SoftwareNative
    $timeout = [int][timespan]::FromMinutes($InstallerTimeoutMinutes).TotalMilliseconds
    try {
        return [SimpleUnion.Software.WindowsNative]::RunJob($Command.File, $Command.Arguments, (Get-SoftwareFullPath '.'), $timeout)
    } catch {
        $cause = $_.Exception.GetBaseException()
        $cause.Data['StopSoftwareInstall'] = $true
        throw $cause
    }
}

function Get-SoftwareInstallerOutcome {
    param([int]$ExitCode)

    switch ($ExitCode) {
        0 { return 'Installed' }
        3010 { return 'RebootRequired' }
        1641 { return 'RebootInitiated' }
        default { return 'Failed' }
    }
}

function Read-VcRedistRegistryValues {
    param([string]$Arch, [Microsoft.Win32.RegistryView]$View)

    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $View)
    try {
        $key = $base.OpenSubKey("SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\$Arch")
        if (-not $key) { return }
        try {
            $values = @{}
            foreach ($name in @('Installed', 'Version', 'Major', 'Minor', 'Bld', 'Rbld')) { $values[$name] = $key.GetValue($name) }
            return $values
        } finally { $key.Dispose() }
    } finally { $base.Dispose() }
}

function Get-InstalledVcRedistVersion {
    param([ValidateSet('x86', 'x64')][string]$Arch)

    $view = if ($Arch -ceq 'x86') { [Microsoft.Win32.RegistryView]::Registry32 } else { [Microsoft.Win32.RegistryView]::Registry64 }
    $values = Read-VcRedistRegistryValues $Arch $view
    if (-not $values -or $values['Installed'] -isnot [int] -or $values['Installed'] -ne 1) { return }

    $version = $null
    if ($null -ne $values['Version']) {
        if ($values['Version'] -isnot [string] -or $values['Version'] -notmatch '^v?(14\.\d+\.\d+\.\d+)\z') { return }
        $version = $Matches[1] -as [version]
        if (-not $version) { return }
    }
    $parts = @($values['Major'], $values['Minor'], $values['Bld'], $values['Rbld'])
    if (@($parts | Where-Object { $null -ne $_ }).Count) {
        if ($parts[0] -ne 14 -or @($parts | Where-Object { $_ -isnot [int] -or $_ -lt 0 }).Count) { return }
        $numericVersion = [version]::new($parts[0], $parts[1], $parts[2], $parts[3])
        if ($version -and $version -ne $numericVersion) { return }
        $version = $numericVersion
    }
    return $version
}

function Import-SoftwareLegacyCache {
    param([object]$Package, [string]$Destination)

    foreach ($layout in @('Digest', 'Version')) {
        try {
            if ($layout -eq 'Digest') {
                $previousPath = Get-SoftwareCachePath $DownloadRoot $Package -PreviousLayout
                if ($previousPath -eq (Get-SoftwareCachePath $DownloadRoot $Package)) { continue }
            } else {
                $previousPath = Get-SoftwareLegacyCachePath $DownloadRoot $Package
            }
            Confirm-SoftwareSafePath $previousPath
            if (-not [IO.File]::Exists($previousPath)) { continue }
            [IO.File]::Copy($previousPath, $Destination, $true)
            Confirm-SoftwareInstallerFile $Package $Destination
            return $true
        } catch {
            Write-InstallLog WARN "Previous cache is unavailable for '$($Package.id)': $($_.Exception.GetBaseException().Message)"
        }
    }
    return $false
}

function Invoke-VerifiedSoftwarePackage {
    param([object]$Package, [string]$Path)

    $digests = @(Get-SoftwareDigests $Package)
    $hasPinnedDigest = $digests.Count -gt 0
    $hosts = @(Get-SoftwarePackageDownloadHosts $Package)
    $lock = $null
    $temporary = ''
    $failure = $false
    try {
        $verifiedCache = $false
        if ($hasPinnedDigest) {
            $lock = Open-SoftwarePathLock $Path
            Confirm-SoftwareSafePath $Path
            if ([IO.File]::Exists($Path)) {
                try {
                    Confirm-SoftwareInstallerFile $Package $Path
                    $verifiedCache = $true
                } catch {
                    Write-InstallLog WARN "Cache verification failed for '$($Package.id)'. A verified replacement will be sought."
                }
            }
        }
        if (-not $verifiedCache) {
            $temporary = New-SoftwareTemporaryDownloadPath $DownloadRoot $Package.file_name
            if (-not ($hasPinnedDigest -and (Import-SoftwareLegacyCache $Package $temporary))) {
                if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
                $null = Invoke-SoftwareRequest -Uri $Package.url -Destination $temporary -TimeoutSec 600 -AllowedHosts $hosts
                Confirm-SoftwareInstallerFile $Package $temporary
            }
            if ($hasPinnedDigest) {
                Move-SoftwareFileAtomic $temporary $Path
                $temporary = ''
            } else {
                $Path = $temporary
            }
        }

        # Exclude writers and renames while the installer consumes the verified file.
        Confirm-SoftwareSafePath $Path
        $readLock = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
            Confirm-SoftwareInstallerFile $Package $Path
            return Start-SoftwareInstallerProcess (Get-SoftwareInstallerCommand $Package $Path)
        } finally { $readLock.Dispose() }
    } catch {
        $failure = $true
        throw
    } finally {
        try {
            if ($temporary -and [IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
        } catch {
            if (-not $failure) { throw }
            Write-InstallLog WARN "Could not remove temporary installer '$temporary': $($_.Exception.GetBaseException().Message)"
        } finally {
            if ($lock) { $lock.Dispose() }
        }
    }
}

function Invoke-SoftwareInstall {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    param([object[]]$Packages, [hashtable]$CachePaths, [switch]$Preview, [string]$NativeArch)

    $failed = $false
    $reboot = $false
    foreach ($package in $Packages) {
        if (-not $CachePaths.ContainsKey($package.id)) {
            $reason = if (-not $package.install) { $package.warning } else { Get-SoftwareHostExclusionReason $package.name $package.arch $NativeArch }
            Write-InstallLog SKIPPED "$($package.id): $reason"
            continue
        }

        if ($package.name -ceq 'Microsoft Visual C++ Redistributable' -and $package.version -match '^14\.\d+\.\d+\.\d+\z') {
            $installed = $null
            try { $installed = Get-InstalledVcRedistVersion $package.arch } catch {
                Write-InstallLog WARN "$($package.id): could not read the installed VC++ version. $($_.Exception.Message)"
            }
            $required = $package.version -as [version]
            if ($installed -and $required -and $installed -ge $required) {
                Write-InstallLog SKIPPED "$($package.id): VC++ $($package.arch) $installed is already installed."
                continue
            }
        }
        $path = $CachePaths[$package.id]
        if ($Preview) {
            $command = Get-SoftwareInstallerCommand $package $path
            Write-InstallLog PREVIEW ('{0}: "{1}" {2}' -f $package.id, $command.File, $command.Arguments)
            continue
        }
        if (-not $PSCmdlet.ShouldProcess($package.id, 'Download, verify and install')) {
            Write-InstallLog SKIPPED "$($package.id): installation declined."
            continue
        }

        try {
            $installerCode = Invoke-VerifiedSoftwarePackage $package $path
            $outcome = Get-SoftwareInstallerOutcome $installerCode
            if ($outcome -eq 'Failed') { $failed = $true }
            if ($outcome -in @('RebootRequired', 'RebootInitiated')) { $reboot = $true }
            Write-InstallLog ($outcome.ToUpperInvariant()) "$($package.id): installer exit code $installerCode."
            if ($outcome -eq 'RebootInitiated') { break }
        } catch {
            $failed = $true
            Write-InstallLog ERROR "$($package.id): $($_.Exception.Message)"
            $cause = $_.Exception.GetBaseException()
            if ($cause.Data['SoftwareInstallerCleanupError']) {
                Write-InstallLog ERROR "$($package.id): cleanup: $($cause.Data['SoftwareInstallerCleanupError'])"
            }
            if ($cause -is [TimeoutException] -or $cause.Data['StopSoftwareInstall']) { break }
        }
    }

    if ($failed) { return 1 }
    if ($reboot) { return 3010 }
    return 0
}

if ($MyInvocation.InvocationName -eq '.') { return }

$script:InstallLogReady = $false
$preview = [bool]($DryRun -or $WhatIfPreference)
try {
    $nativeArch = Get-SoftwareArchitecture
    if (-not $InputPath) { $InputPath = Join-Path $PSScriptRoot 'software.yaml' }
    if (-not $DownloadRoot) { $DownloadRoot = Join-Path $PSScriptRoot '.download' }
    if (-not $LogPath) { $LogPath = Join-Path $PSScriptRoot ('.logs/install-{0:yyyyMMdd-HHmmss}-{1}.log' -f (Get-Date), $PID) }
    $InputPath = Get-SoftwareFullPath $InputPath
    $DownloadRoot = Get-SoftwareFullPath $DownloadRoot
    $LogPath = Get-SoftwareFullPath $LogPath
    Confirm-SoftwareLogPath -LogPath $LogPath -ManifestPath $InputPath
    $manifest = Read-SoftwareManifest -Path $InputPath -AllowMissingHash:$AllowUnverifiedChecksum -IncludeMetadata
    Confirm-SoftwareManifestArchitecture -Metadata $manifest.Metadata -NativeArch $nativeArch
    $packages = $manifest.Packages
    $cachePaths = @{}
    $idsByPath = @{}
    foreach ($package in $packages) {
        if (-not $package.install -or (Get-SoftwareHostExclusionReason $package.name $package.arch $nativeArch)) { continue }
        $null = Get-SoftwarePackageDownloadHosts $package
        $path = Get-SoftwareCachePath $DownloadRoot $package
        if (Get-SoftwareDigests $package) { Confirm-SoftwareCachePathLength "$path.lock" }
        if ($idsByPath.ContainsKey($path)) { throw "Cache path collision between '$($idsByPath[$path])' and '$($package.id)'." }
        $idsByPath[$path] = $package.id
        $cachePaths[$package.id] = $path
    }

    if (-not $preview) {
        if (-not (Test-InstallAdministrator)) { throw 'Run this script from an elevated PowerShell session.' }
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($LogPath))
        $script:InstallLogReady = $true
        if ($AllowUnverifiedChecksum) { Write-InstallLog WARN 'Digest override enabled. Files without a digest require the expected publisher and are downloaded for this run only.' }
        if ($SkipSignatureCheck) { Write-InstallLog WARN 'Signature override enabled for verified vendor digests only.' }
    }

    $confirmation = @{}
    if ($PSBoundParameters.ContainsKey('Confirm')) { $confirmation['Confirm'] = $PSBoundParameters['Confirm'] }
    exit (Invoke-SoftwareInstall -Packages $packages -CachePaths $cachePaths -Preview:$preview -NativeArch $nativeArch @confirmation)
} catch {
    Write-InstallLog ERROR $_.Exception.Message
    exit 1
}
