#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$WixBin,
    [Parameter(Mandatory)][switch]$DisposableVm,
    [ValidateSet('x86', 'x64')][string]$ExpectedNativeArch,
    [string]$OutputDirectory,
    [string]$WorkRoot
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
if (-not $DisposableVm) { throw 'Run this test only inside a disposable Windows VM.' }
$moduleRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $moduleRoot 'install.ps1')
if (-not (Test-InstallAdministrator)) { throw 'Administrator rights are required inside the test VM.' }
$nativeArch = Get-SoftwareArchitecture
if ($ExpectedNativeArch -and $nativeArch -cne $ExpectedNativeArch) {
    throw "Expected a native Windows $ExpectedNativeArch test VM, found $nativeArch."
}

$tools = Get-SoftwareFullPath $WixBin
$compiler = Join-Path $env:SystemRoot 'Microsoft.NET/Framework/v4.0.30319/csc.exe'
foreach ($file in @('candle.exe', 'light.exe', 'torch.exe', 'pyro.exe')) {
    $item = Get-Item -LiteralPath (Join-Path $tools $file)
    if ($item.VersionInfo.FileVersion -notmatch '^3\.14\.1(?:\.\d+)?\z') { throw "$file must come from WiX Toolset 3.14.1." }
}
if (-not $WorkRoot) { $WorkRoot = Join-Path (Split-Path -Parent $moduleRoot) '.tmp/software-msi-msp' }
$work = Join-Path (Get-SoftwareFullPath $WorkRoot) ([guid]::NewGuid().ToString('N'))
if (-not $OutputDirectory) { $OutputDirectory = $work }
$outputPath = Get-SoftwareFullPath $OutputDirectory
$null = [IO.Directory]::CreateDirectory($work)
$null = [IO.Directory]::CreateDirectory($outputPath)
$resultPath = Join-Path $outputPath 'result.txt'
$buildLog = Join-Path $outputPath 'build.log'

function Invoke-FixtureTool {
    param([string]$Tool, [string[]]$Arguments)

    $ErrorActionPreference = 'Continue'
    if (Get-Variable PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue) { $PSNativeCommandUseErrorActionPreference = $false }
    & $Tool @Arguments 2>&1 | Out-File -LiteralPath $buildLog -Append
    if ($LASTEXITCODE -ne 0) { throw "$Tool returned $LASTEXITCODE. See $buildLog." }
}

$directory = 'AiSoftwareFixture-' + [IO.Path]::GetFileName($work)
$product = @'
<Wix xmlns="http://schemas.microsoft.com/wix/2006/wi">
  <Product Id="PRODUCT_ID" UpgradeCode="UPGRADE_ID"
           Name="Synthetic software test" Language="1033" Version="$(var.Version)" Manufacturer="Synthetic fixture">
    <Package InstallerVersion="200" Compressed="yes" InstallScope="perMachine" />
    <Media Id="1" Cabinet="fixture.cab" EmbedCab="yes" />
    <Directory Id="TARGETDIR" Name="SourceDir">
      <Directory Id="ProgramFilesFolder">
        <Directory Id="INSTALLDIR" Name="FIXTURE_DIRECTORY">
          <Component Id="FixtureComponent" Guid="COMPONENT_ID">
            <File Id="FixtureExe" Name="payload.exe" Source="$(var.FilePath)" KeyPath="yes" />
          </Component>
        </Directory>
      </Directory>
    </Directory>
    <Feature Id="Main" Level="1"><ComponentRef Id="FixtureComponent" /></Feature>
  </Product>
</Wix>
'@
$patch = @'
<Wix xmlns="http://schemas.microsoft.com/wix/2006/wi">
  <Patch AllowRemoval="yes" Manufacturer="Synthetic fixture" DisplayName="Fixture update"
         Description="Update for the synthetic package" Classification="Update">
    <Media Id="5000" Cabinet="fixture.cab"><PatchBaseline Id="Original" /></Media>
    <PatchFamily Id="FixtureFamily" Version="1.0.1.0" Supersede="yes">
      <ComponentRef Id="FixtureComponent" />
    </PatchFamily>
  </Patch>
</Wix>
'@
$product = $product.Replace('PRODUCT_ID', [guid]::NewGuid().ToString('B')).Replace('UPGRADE_ID', [guid]::NewGuid().ToString('B')).
    Replace('COMPONENT_ID', [guid]::NewGuid().ToString('B')).Replace('FIXTURE_DIRECTORY', $directory)

Push-Location $work
try {
    Set-Content -LiteralPath $resultPath -Value "Running on native Windows $nativeArch"
    $product | Set-Content -LiteralPath product.wxs -Encoding Ascii
    $patch | Set-Content -LiteralPath patch.wxs -Encoding Ascii
    foreach ($version in '1.0.0', '1.0.1') {
        New-Item -ItemType Directory -Path $version | Out-Null
        @"
using System.Reflection;
[assembly: AssemblyVersion("$version.0")]
[assembly: AssemblyFileVersion("$version.0")]
class Payload { static void Main() {} }
"@ | Set-Content -LiteralPath "$version/payload.cs" -Encoding Ascii
        Invoke-FixtureTool $compiler @('/nologo', "/out:$version\payload.exe", "$version\payload.cs")
        Invoke-FixtureTool (Join-Path $tools 'candle.exe') @('-nologo', "-dVersion=$version", "-dFilePath=$work\$version\payload.exe", '-out', "$version\product.wixobj", 'product.wxs')
        Invoke-FixtureTool (Join-Path $tools 'light.exe') @('-nologo', '-sval', '-out', "$version\product.msi", "$version\product.wixobj")
    }
    Invoke-FixtureTool (Join-Path $tools 'torch.exe') @('-nologo', '-p', '-xi', '1.0.0\product.wixpdb', '1.0.1\product.wixpdb', '-out', 'update.wixmst')
    Invoke-FixtureTool (Join-Path $tools 'candle.exe') @('-nologo', 'patch.wxs')
    Invoke-FixtureTool (Join-Path $tools 'light.exe') @('-nologo', '-out', 'patch.wixmsp', 'patch.wixobj')
    Invoke-FixtureTool (Join-Path $tools 'pyro.exe') @('-nologo', 'patch.wixmsp', '-out', 'fixture.msp', '-t', 'Original', 'update.wixmst')

    $InstallerTimeoutMinutes = 6
    $programFiles = if ($nativeArch -eq 'x64') { [Environment]::GetEnvironmentVariable('ProgramFiles(x86)') } else { $env:ProgramFiles }
    $payload = Join-Path $programFiles "$directory\payload.exe"
    foreach ($step in @(
        @{ Type = 'msi'; Name = '1.0.0\product.msi'; FileVersion = '1.0.0.0' },
        @{ Type = 'msp'; Name = 'fixture.msp'; FileVersion = '1.0.1.0' }
    )) {
        $command = Get-SoftwareInstallerCommand ([pscustomobject]@{ installer_type = $step.Type }) (Join-Path $work $step.Name)
        $log = Join-Path $outputPath "$($step.Type).log"
        $command.Arguments += ' /L*v "{0}"' -f $log
        $code = Start-SoftwareInstallerProcess $command
        if ($code -ne 0) { throw "Synthetic $($step.Type) returned $code. See $log." }
        $version = (Get-Item -LiteralPath $payload).VersionInfo.FileVersion
        if ($version -cne $step.FileVersion) { throw "Synthetic $($step.Type) left the payload at $version, expected $($step.FileVersion)." }
    }
    "PASS: native Windows $nativeArch, synthetic MSI/MSP updated 1.0.0.0 to 1.0.1.0" |
        Tee-Object -FilePath $resultPath
} catch {
    "FAIL: $_" | Set-Content -LiteralPath $resultPath
    throw
} finally {
    Pop-Location
}
