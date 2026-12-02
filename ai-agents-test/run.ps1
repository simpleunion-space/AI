[CmdletBinding()]
param(
    [string]$Config,
    [string]$Task,
    [string]$Results,
    [switch]$AllowPartial
)

$ErrorActionPreference = 'Stop'
$moduleRoot = Split-Path -Parent $PSCommandPath
$benchmarkExitCode = 1

if (-not (Get-Command node -ErrorAction SilentlyContinue)) {
    Write-Error 'Для запуска нужен Node.js 22 или новее.'
    exit 1
}
$benchmarkNodeMajor = & node -p "Number(process.versions.node.split('.')[0])"
if ($LASTEXITCODE -ne 0 -or [int]$benchmarkNodeMajor -lt 22) {
    Write-Error 'Для запуска нужен Node.js 22 или новее.'
    exit 1
}

$originalBenchmarkEnvironment = [Environment]::GetEnvironmentVariables('Process')
$benchmarkArguments = @()
if ($Config) { $benchmarkArguments += @('--config', $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Config)) }
if ($Task) { $benchmarkArguments += @('--task', $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Task)) }
if ($Results) { $benchmarkArguments += @('--results', $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Results)) }
if ($AllowPartial) { $benchmarkArguments += '--allow-partial' }
Push-Location
try {
    $benchmarkKeyScript = Join-Path $moduleRoot 'set-api-keys.ps1'
    if (Test-Path -LiteralPath $benchmarkKeyScript -PathType Leaf) {
        . $benchmarkKeyScript
    }
    & node (Join-Path $moduleRoot 'scripts/run-benchmark.mjs') @benchmarkArguments
    if ($LASTEXITCODE -eq 0) { $benchmarkExitCode = 0 }
} catch {
    Write-Warning 'Не удалось запустить бенчмарк. Проверьте Node.js и локальный файл настроек.'
} finally {
    $currentBenchmarkEnvironment = [Environment]::GetEnvironmentVariables('Process')
    foreach ($benchmarkName in $currentBenchmarkEnvironment.Keys) {
        if (-not $originalBenchmarkEnvironment.Contains($benchmarkName)) {
            Remove-Item -LiteralPath ("Env:" + $benchmarkName)
        }
    }
    foreach ($benchmarkName in $originalBenchmarkEnvironment.Keys) {
        if ($currentBenchmarkEnvironment[$benchmarkName] -cne $originalBenchmarkEnvironment[$benchmarkName]) {
            [Environment]::SetEnvironmentVariable($benchmarkName, $originalBenchmarkEnvironment[$benchmarkName], 'Process')
        }
    }
    Pop-Location
}
exit $benchmarkExitCode
