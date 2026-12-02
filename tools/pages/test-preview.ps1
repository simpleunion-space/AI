$ErrorActionPreference = 'Stop'
$previewScript = Join-Path $PSScriptRoot 'preview.ps1'
$previousHost = $env:DOCKER_HOST
$previousContext = $env:DOCKER_CONTEXT
$fixture = @{ Endpoint = 'ssh://preview-regression.invalid'; RunCount = 0 }

$mockDocker = {
    if ($args[0] -eq 'context' -and $args[1] -eq 'inspect') {
        $global:LASTEXITCODE = 0
        return $fixture.Endpoint
    }
    if ($args[0] -ne '--host' -or $args[1] -cne $fixture.Endpoint -or $args[2] -ne 'run') {
        throw 'Preview did not use the inspected Docker endpoint.'
    }
    foreach ($proxy in 'HTTP_PROXY', 'HTTPS_PROXY', 'FTP_PROXY', 'ALL_PROXY', 'NO_PROXY') {
        if ($args -cnotcontains "$proxy=" -or $args -cnotcontains ($proxy.ToLowerInvariant() + '=')) {
            throw "Preview did not clear $proxy."
        }
    }
    $fixture.RunCount++
    $global:LASTEXITCODE = 0
}.GetNewClosure()
Set-Item -Path Function:docker -Value $mockDocker

try {
    $env:DOCKER_CONTEXT = 'preview-regression-context'
    $env:DOCKER_HOST = 'unix:///var/run/docker.sock'
    $rejected = $false
    try { & $previewScript } catch {
        if ($_.Exception.Message -notlike '*requires a local Docker Engine*') { throw }
        $rejected = $true
    }
    if (-not $rejected -or $fixture.RunCount -ne 0) {
        throw 'Preview must reject a remote context before running a container.'
    }

    $fixture.Endpoint = 'npipe:////./pipe/preview-regression'
    & $previewScript
    if ($fixture.RunCount -ne 1) { throw 'Preview did not run with the pinned local endpoint.' }
    'Pages preview Docker endpoint checks passed.'
} finally {
    $env:DOCKER_HOST = $previousHost
    $env:DOCKER_CONTEXT = $previousContext
}
