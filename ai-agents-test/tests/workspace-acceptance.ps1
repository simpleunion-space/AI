param(
    [string]$Workspace = (Join-Path $PSScriptRoot 'fixtures/workspace'),
    [string]$AlternateInventory,
    [string]$ExpectedAccounts,
    [string]$Image
)

$ErrorActionPreference = 'Stop'
$hasAlternate = $PSBoundParameters.ContainsKey('AlternateInventory')
$hasExpectations = $PSBoundParameters.ContainsKey('ExpectedAccounts')
if ($hasAlternate -ne $hasExpectations -or ($hasAlternate -and -not $PSBoundParameters.ContainsKey('Workspace'))) {
    throw 'Используйте -AlternateInventory и -ExpectedAccounts вместе с -Workspace.'
}
foreach ($inputFile in @($AlternateInventory, $ExpectedAccounts)) {
    if ($hasAlternate -and (-not $inputFile -or -not (Test-Path -LiteralPath $inputFile -PathType Leaf))) {
        throw 'Для альтернативного сценария нужны файлы inventory и ожидаемых аккаунтов.'
    }
}
$dockerEndpoint = & node (Join-Path $PSScriptRoot 'docker-endpoint.mjs')
if ($LASTEXITCODE -ne 0 -or -not $dockerEndpoint) { throw 'Для приёмки нужен локальный Docker endpoint.' }
$validatorPath = Join-Path $PSScriptRoot 'validate-workspace.sh'
$moduleRoot = Split-Path -Parent $PSScriptRoot
$repoRoot = Split-Path -Parent $moduleRoot
$fixtureBase = Join-Path $repoRoot '.tmp/ai-agents-test'
$fixtureRoot = Join-Path $fixtureBase ('workspace-' + [guid]::NewGuid().ToString('N'))

function Invoke-WorkspaceCheck {
    param(
        [string]$Source,
        [string]$ExpectedFailure,
        [ValidateSet('submission', 'fixture', 'alternate')][string]$Mode = 'submission',
        [string]$InventoryFile,
        [string]$AccountsFile
    )

    $workspacePath = (Resolve-Path -LiteralPath $Source).ProviderPath
    $mounts = [ordered]@{
        '/submission' = $workspacePath
        '/validate-workspace.sh' = $validatorPath
    }
    if ($InventoryFile) {
        $mounts['/alternate-inventory'] = (Resolve-Path -LiteralPath $InventoryFile).ProviderPath
    }
    if ($AccountsFile) {
        $mounts['/expected-accounts'] = (Resolve-Path -LiteralPath $AccountsFile).ProviderPath
    }
    foreach ($sourcePath in $mounts.Values) {
        if ($sourcePath -match '[,"\r\n]') { throw 'Путь проверки содержит символы, неподдерживаемые Docker mount.' }
    }

    $dockerArguments = @(
        'run', '--rm', '--pull', 'never', '--network', 'none', '--hostname', 'localhost', '--init',
        '--memory', '2g', '--cpus', '2', '--pids-limit', '256'
    )
    foreach ($proxy in @('HTTP_PROXY', 'HTTPS_PROXY', 'FTP_PROXY', 'ALL_PROXY', 'NO_PROXY')) {
        $dockerArguments += @('--env', "$proxy=", '--env', ($proxy.ToLowerInvariant() + '='))
    }
    foreach ($target in $mounts.Keys) {
        $dockerArguments += @('--mount', "type=bind,source=$($mounts[$target]),target=$target,readonly")
    }
    $dockerArguments += @('--entrypoint', '/usr/bin/timeout', '--', $Image, '180', '/bin/bash', '/validate-workspace.sh', $Mode)

    $listing = & docker --host $dockerEndpoint @dockerArguments
    if ($LASTEXITCODE -ne 0 -or -not $listing) { throw 'Не удалось перечислить хосты в inventory.' }
    $inventoryHosts = @(($listing -join "`n") | ConvertFrom-Json)
    foreach ($inventoryHost in $inventoryHosts) {
        if (-not $ExpectedFailure) {
            & docker --host $dockerEndpoint @dockerArguments $inventoryHost
            if ($LASTEXITCODE -ne 0) { throw "Офлайн-приёмка workspace завершилась ошибкой на $inventoryHost." }
            continue
        }
        $PSNativeCommandUseErrorActionPreference = $false
        $output = & docker --host $dockerEndpoint @dockerArguments $inventoryHost 2>&1
        if ($LASTEXITCODE -eq 0) { continue }
        if ($LASTEXITCODE -ne 1 -or ($output -join "`n") -notlike "*$ExpectedFailure*") {
            $output | Write-Output
            throw "Приёмка обнаружила другую ошибку на $inventoryHost."
        }
        "Отклонена фикстура на ${inventoryHost}: $ExpectedFailure"
        return
    }
    if ($ExpectedFailure) { throw "Приёмка не обнаружила ожидаемую ошибку: $ExpectedFailure" }
}

function New-WorkspaceFixture {
    param([string]$Name)
    $target = Join-Path $fixtureRoot $Name
    Copy-Item -LiteralPath $Workspace -Destination $target -Recurse
    $target
}

function Test-WorkspaceFixtures {
    Invoke-WorkspaceCheck -Source $Workspace -Mode fixture

    $roleName = 'roles/fixture_accounts/tasks/main.yml'
    $wrongSshMode = New-WorkspaceFixture -Name 'ssh-mode'
    $role = Join-Path $wrongSshMode $roleName
    [IO.File]::WriteAllText($role, [IO.File]::ReadAllText($role).Replace("mode: '0600'", "mode: '0666'"))
    Invoke-WorkspaceCheck -Source $wrongSshMode -Mode fixture -ExpectedFailure 'SSH path writable by group or others'

    $wrongPassword = New-WorkspaceFixture -Name 'password'
    $role = Join-Path $wrongPassword $roleName
    $seededMutation = @'

- name: Read the synthetic account state
  ansible.builtin.getent:
    database: shadow
    key: user
  no_log: true

- name: Incorrectly replace a pre-existing synthetic shadow password
  ansible.builtin.user:
    name: user
    password: '!'
  when: '"benchmark-fixture" in ansible_facts.getent_shadow.user[0]'
'@
    [IO.File]::AppendAllText($role, $seededMutation + "`n")
    Invoke-WorkspaceCheck -Source $wrongPassword -Mode fixture -ExpectedFailure 'Existing shadow password field changed for user'

    $mixedRecap = New-WorkspaceFixture -Name 'mixed-recap'
    $inventory = Join-Path $mixedRecap 'inventory.yml'
    $secondHost = @'
    secondary:
      ansible_connection: local
      ansible_python_interpreter: /usr/bin/python3
  vars:
'@
    [IO.File]::WriteAllText($inventory, [IO.File]::ReadAllText($inventory).Replace('  vars:', $secondHost))
    $playbook = Join-Path $mixedRecap 'playbook.yml'
    $secondPlay = @'

- name: Always mark a harmless command changed on the second host
  hosts: secondary
  gather_facts: false
  tasks:
    - ansible.builtin.command: /usr/bin/true
      changed_when: true
'@
    [IO.File]::AppendAllText($playbook, $secondPlay + "`n")
    Invoke-WorkspaceCheck -Source $mixedRecap -Mode fixture -ExpectedFailure 'Workspace run changed state'

    $missingRecap = New-WorkspaceFixture -Name 'missing-recap'
    Copy-Item -LiteralPath $inventory -Destination (Join-Path $missingRecap 'inventory.yml')
    $playbook = Join-Path $missingRecap 'playbook.yml'
    [IO.File]::WriteAllText($playbook, [IO.File]::ReadAllText($playbook).Replace('hosts: all', 'hosts: localhost'))
    Invoke-WorkspaceCheck -Source $missingRecap -Mode fixture -ExpectedFailure 'Workspace inventory hosts do not match Ansible recap'

    $rootSudo = New-WorkspaceFixture -Name 'sudo-root'
    $role = Join-Path $rootSudo $roleName
    [IO.File]::WriteAllText($role, [IO.File]::ReadAllText($role).Replace('ALL=(ALL:ALL)', 'ALL=(root)'))
    Invoke-WorkspaceCheck -Source $rootSudo -Mode fixture

    $restrictedSudo = New-WorkspaceFixture -Name 'sudo-restricted'
    $role = Join-Path $restrictedSudo $roleName
    [IO.File]::WriteAllText($role, [IO.File]::ReadAllText($role).Replace(' }}ALL\n"', ' }}/usr/bin/true\n"'))
    Invoke-WorkspaceCheck -Source $restrictedSudo -Mode fixture -ExpectedFailure 'Expected unrestricted root sudo access'

    $sharedState = New-WorkspaceFixture -Name 'shared-host-state'
    Copy-Item -LiteralPath $inventory -Destination (Join-Path $sharedState 'inventory.yml') -Force
    $playbook = Join-Path $sharedState 'playbook.yml'
    $secondPlay = @'

- name: Incorrectly rely on the first target having created the account
  hosts: secondary
  gather_facts: false
  tasks:
    - ansible.builtin.getent:
        database: passwd
        key: setup
'@
    [IO.File]::WriteAllText($playbook, [IO.File]::ReadAllText($playbook).Replace('hosts: all', 'hosts: localhost') + $secondPlay + "`n")
    Invoke-WorkspaceCheck -Source $sharedState -Mode fixture -ExpectedFailure 'Workspace apply failed on secondary'

    $multiHost = New-WorkspaceFixture -Name 'multiple-independent-hosts'
    Copy-Item -LiteralPath $inventory -Destination (Join-Path $multiHost 'inventory.yml') -Force
    Invoke-WorkspaceCheck -Source $multiHost -Mode fixture

    $rootPassword = New-WorkspaceFixture -Name 'sudo-root-password'
    $role = Join-Path $rootPassword $roleName
    $sudoRule = @'

- name: Configure an incorrect password source
  ansible.builtin.copy:
    dest: /etc/sudoers.d/zz-fixture
    content: "Defaults:user rootpw\n"
    mode: '0440'
    validate: '/usr/sbin/visudo -cf %s'
'@
    [IO.File]::AppendAllText($role, $sudoRule + "`n")
    Invoke-WorkspaceCheck -Source $rootPassword -Mode fixture -ExpectedFailure 'Sudo requires a password other than the account password for user'

    $mixedPassword = New-WorkspaceFixture -Name 'sudo-partial-password'
    $role = Join-Path $mixedPassword $roleName
    $sudoRule = $sudoRule.Replace('Defaults:user rootpw', 'setup ALL=(root) PASSWD: /usr/bin/printf')
    [IO.File]::AppendAllText($role, $sudoRule + "`n")
    Invoke-WorkspaceCheck -Source $mixedPassword -Mode fixture -ExpectedFailure 'Expected unrestricted root sudo access with mode nopasswd for setup'

    $alternateParams = @{
        InventoryFile = Join-Path $PSScriptRoot 'fixtures/workspace-alternate.yml'
        AccountsFile = Join-Path $PSScriptRoot 'fixtures/workspace-alternate-accounts.json'
    }
    Invoke-WorkspaceCheck -Source $Workspace -Mode alternate @alternateParams
    $hardcoded = New-WorkspaceFixture -Name 'hardcoded-accounts'
    $playbook = Join-Path $hardcoded 'playbook.yml'
    $primaryInventory = Get-Content -LiteralPath (Join-Path $hardcoded 'inventory.yml') -Raw
    $primaryVars = $primaryInventory.Substring($primaryInventory.IndexOf('  vars:') + '  vars:'.Length)
    $playText = [IO.File]::ReadAllText($playbook)
    [IO.File]::WriteAllText($playbook, $playText.Replace('  roles:', "  vars:$primaryVars  roles:"))
    Invoke-WorkspaceCheck -Source $hardcoded -Mode alternate -ExpectedFailure 'Unexpected account from the original inventory' @alternateParams
    'Повторное использование эталонной роли проверено с альтернативным inventory.'
}

try {
    New-Item -ItemType Directory -Path $fixtureRoot -Force | Out-Null
    if (-not $Image) {
        $imageIdFile = Join-Path $fixtureRoot 'image.iid'
        & docker --host $dockerEndpoint build --target workspace-acceptance --iidfile $imageIdFile -f (Join-Path $moduleRoot 'Dockerfile') $repoRoot
        if ($LASTEXITCODE -ne 0) { throw 'Не удалось собрать локальный образ для приёмки workspace.' }
        $Image = (Get-Content -LiteralPath $imageIdFile -Raw).Trim()
    }

    if ($PSBoundParameters.ContainsKey('Workspace')) {
        Invoke-WorkspaceCheck -Source $Workspace
        if ($hasAlternate) {
            Invoke-WorkspaceCheck -Source $Workspace -InventoryFile $AlternateInventory -AccountsFile $ExpectedAccounts
            'Повторное использование роли проверено с альтернативным inventory.'
        } else {
            'Повторное использование роли не проверялось. Для проверки передайте -AlternateInventory и -ExpectedAccounts.'
        }
    } else {
        Test-WorkspaceFixtures
    }
} finally {
    if (Test-Path -LiteralPath $fixtureRoot -PathType Container) {
        $path = (Resolve-Path -LiteralPath $fixtureRoot).ProviderPath
        $base = (Resolve-Path -LiteralPath $fixtureBase).ProviderPath + [IO.Path]::DirectorySeparatorChar
        $item = Get-Item -LiteralPath $path -Force
        if (-not $path.StartsWith($base, [StringComparison]::Ordinal) -or
            [IO.Path]::GetFileName($path) -ne [IO.Path]::GetFileName($fixtureRoot) -or
            ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Некорректный путь временной копии workspace.'
        }
        Remove-Item -LiteralPath $path -Recurse -Force
    }
}
