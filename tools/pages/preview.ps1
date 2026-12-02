$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
$output = Join-Path $root '.tmp/pages'
$gems = Join-Path $output 'gems'
$preview = Join-Path $output 'preview'
$archive = Join-Path $output ('preview-' + [Guid]::NewGuid().ToString('N') + '.tar')
$image = 'ruby:3.3-bookworm'

$endpoint = $env:DOCKER_HOST
if ($env:DOCKER_CONTEXT -or -not $endpoint) {
    $contextEndpoints = @(& docker context inspect --format '{{.Endpoints.docker.Host}}')
    if ($LASTEXITCODE -ne 0 -or $contextEndpoints.Count -ne 1 -or [string]::IsNullOrWhiteSpace($contextEndpoints[0])) {
        throw 'Could not resolve the Docker context for Pages preview.'
    }
    $endpoint = $contextEndpoints[0].Trim()
}
if ($endpoint -notmatch '\A(?:unix:///|npipe:////\./pipe/)[^\r\n]+\z') {
    throw 'Pages preview requires a local Docker Engine via a Unix socket or Windows named pipe.'
}

New-Item -ItemType Directory -Force -Path $gems, $preview | Out-Null
$paths = @(git -C $root -c core.quotepath=false ls-files -- docs tools/pages/Gemfile tools/pages/Gemfile.lock tools/pages/check.sh)
if ($LASTEXITCODE -ne 0 -or $paths.Count -eq 0) { throw 'Could not list the tracked Pages inputs.' }
foreach ($path in $paths) {
    $item = Get-Item -LiteralPath (Join-Path $root $path) -Force
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Expected a regular tracked Pages input: $path"
    }
    for ($parent = $item.Directory; $parent.FullName -ne $root; $parent = $parent.Parent) {
        if ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "Pages input is under a linked directory: $path"
        }
    }
}

try {
    & tar -cf $archive -C $root -- @paths
    if ($LASTEXITCODE -ne 0) { throw 'Could not archive the Pages inputs.' }

    $dockerArgs = @(
        'run', '--rm', '-p', '127.0.0.1:8000:8000'
        '--mount', "type=bind,source=$archive,target=/preview-input.tar,readonly"
        '--mount', "type=bind,source=$gems,target=/workspace/.tmp/pages/gems"
        '--mount', "type=bind,source=$preview,target=/workspace/.tmp/pages/preview"
    )
    foreach ($proxy in 'HTTP_PROXY', 'HTTPS_PROXY', 'FTP_PROXY', 'ALL_PROXY', 'NO_PROXY') {
        $dockerArgs += @('--env', "$proxy=", '--env', ($proxy.ToLowerInvariant() + '='))
    }
    $dockerArgs += @(
        '-w', '/workspace', $image
        'bash', '-ec', 'tar -xf /preview-input.tar && exec bash tools/pages/check.sh --serve'
    )
    & docker --host $endpoint @dockerArgs
    if ($LASTEXITCODE -ne 0) { throw "Pages preview exited with code $LASTEXITCODE." }
} finally {
    if (Test-Path -LiteralPath $archive) { Remove-Item -LiteralPath $archive }
}
