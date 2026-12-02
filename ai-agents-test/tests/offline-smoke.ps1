param([switch]$RealCli)

$ErrorActionPreference = 'Stop'
$moduleRoot = Split-Path -Parent $PSScriptRoot
$repoRoot = Split-Path -Parent $moduleRoot
$smokeId = [guid]::NewGuid().ToString('N')
$directory = Join-Path $repoRoot ".tmp/ai-agents-test/smoke-$smokeId"
$image = "ai-agents-smoke:$smokeId"
$network = "ai-agents-smoke-$smokeId"
$gateway = "$network-gateway"
New-Item -ItemType Directory -Force -Path $directory | Out-Null
$dockerEndpoint = & node (Join-Path $PSScriptRoot 'docker-endpoint.mjs')
if ($LASTEXITCODE -ne 0 -or -not $dockerEndpoint) { throw 'Для smoke нужен локальный Docker endpoint.' }

function Invoke-SmokeDocker {
    & docker --host $dockerEndpoint @args
    if ($LASTEXITCODE -ne 0) { throw "Docker smoke setup failed ($($args[0]))." }
}

function Test-BenchmarkLauncher {
    $launcher = Join-Path $directory 'launcher'
    New-Item -ItemType Directory -Path $launcher | Out-Null
    Copy-Item -LiteralPath (Join-Path $moduleRoot 'run.ps1') -Destination $launcher
    Set-Content -LiteralPath (Join-Path $launcher 'set-api-keys.ps1') -Encoding utf8 -Value @'
$env:SMOKE_LAUNCHER_KEEP = 'during'
$env:SMOKE_LAUNCHER_NEW = 'temporary'
Set-Location -LiteralPath $PSScriptRoot
'@
    function node {
        if ($args[0] -eq '-p') {
            $global:LASTEXITCODE = 0
            '22'
            return
        }
        if ($env:SMOKE_LAUNCHER_KEEP -ne 'during' -or $env:SMOKE_LAUNCHER_NEW -ne 'temporary') {
            throw 'Launcher did not load test environment.'
        }
        if ($args[1] -ne '--config' -or $args[2] -ne (Join-Path $repoRoot 'fixture-config.json') -or
            $args[3] -ne '--task' -or $args[4] -ne (Join-Path $repoRoot 'fixture-task.md') -or
            $args[5] -ne '--results' -or $args[6] -ne (Join-Path $repoRoot 'fixture-results') -or
            $args[7] -ne '--allow-partial') {
            throw 'Launcher did not forward benchmark arguments relative to the original location.'
        }
        'verified child environment'
        $global:LASTEXITCODE = 9
    }
    $previousLocation = (Get-Location).Path
    $previousValue = $env:SMOKE_LAUNCHER_KEEP
    $previousNew = $env:SMOKE_LAUNCHER_NEW
    try {
        $env:SMOKE_LAUNCHER_KEEP = 'before'
        Remove-Item -LiteralPath Env:SMOKE_LAUNCHER_NEW -ErrorAction SilentlyContinue
        Set-Location -LiteralPath $repoRoot
        $launcherOutput = & (Join-Path $launcher 'run.ps1') -Config fixture-config.json -Task fixture-task.md -Results fixture-results -AllowPartial
        $launcherExit = $LASTEXITCODE
        $childVerified = $launcherOutput -contains 'verified child environment'
        $valueRestored = $env:SMOKE_LAUNCHER_KEEP -eq 'before'
        $extraRemoved = -not (Test-Path -LiteralPath Env:SMOKE_LAUNCHER_NEW)
        $locationRestored = (Get-Location).Path -eq $repoRoot
        if ($launcherExit -ne 1 -or -not ($childVerified -and $valueRestored -and $extraRemoved -and $locationRestored)) {
            throw "Launcher fixture failed: exit $launcherExit, child $childVerified, value $valueRestored, removal $extraRemoved, location $locationRestored."
        }
    } finally {
        $env:SMOKE_LAUNCHER_KEEP = $previousValue
        $env:SMOKE_LAUNCHER_NEW = $previousNew
        Set-Location -LiteralPath $previousLocation
    }
}

try {
    Test-BenchmarkLauncher
    Invoke-SmokeDocker build -f (Join-Path $PSScriptRoot 'Dockerfile') -t $image $moduleRoot
    Invoke-SmokeDocker network create --internal $network | Out-Null
    Invoke-SmokeDocker run -d --name $gateway --network $network --network-alias gateway --entrypoint node $image /app/tests/mock-server.mjs | Out-Null
    $ready = $false
    for ($attempt = 0; $attempt -lt 12; $attempt++) {
        & docker --host $dockerEndpoint exec $gateway node -e "fetch('http://127.0.0.1:8080/ready').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"
        if ($LASTEXITCODE -eq 0) { $ready = $true; break }
        Start-Sleep -Milliseconds 250
    }
    if (-not $ready) { throw 'Mock gateway did not become ready.' }
    & node (Join-Path $PSScriptRoot 'smoke-driver.mjs') $directory $image $network ([string]$RealCli.IsPresent) $dockerEndpoint
    if ($LASTEXITCODE -ne 0) { throw "Offline smoke failed. Results: $directory" }
    $remainingWorkers = @(Invoke-SmokeDocker ps -aq --filter "network=$network" --filter "label=dev.simpleunion.ai-benchmark=worker")
    if ($remainingWorkers.Count) { throw 'Some smoke worker containers were not removed.' }
} finally {
    & docker --host $dockerEndpoint rm --force $gateway 2>$null | Out-Null
    & docker --host $dockerEndpoint network rm $network 2>$null | Out-Null
    & docker --host $dockerEndpoint image rm $image 2>$null | Out-Null
}
