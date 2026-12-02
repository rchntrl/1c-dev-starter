# Обновляет конфигурацию инфобазы из хранилища 1С (если задан repository) и выгружает её в файлы.
#
#   .\.build\conf-dump.ps1 [-Conf <имя_версия>] [-Commit] [-Activate] [-Bind] [-NoRepository] [-Full]
#
# Куда выгружается:
#   - задан -Conf или ключ conf — в worktree ветки conf/<имя_версия>: ..\<репо>-conf\<имя_версия>\conf
#     (worktree и ветка создаются, если их нет: ветка — от последней conf/<conf_name>_* или от main);
#   - иначе — в conf\ репозитория (режим «Конфигурация в main»).
# -Commit      закоммитить выгрузку. В worktree: если версия в Configuration.xml изменилась, а задан
#              conf_name, выгрузка переносится в новую ветку conf/<conf_name>_<версия> (от текущей).
#              В conf\ репозитория — только в ветке main и если conf/ нет в .githooks\protected-paths
#              (в режиме «Расширения и обработки» с выгрузкой в conf\ она не коммитится).
# -Activate    записать итоговую ветку в ключ conf параметров.
# -Bind        перед обновлением подключить конфигурацию инфобазы к хранилищу (заменив её).
# -NoRepository не обновлять из хранилища, только выгрузить.
# -Full        полная выгрузка вместо инкрементальной.

param(
    [string]$Conf,
    [switch]$Commit,
    [switch]$Activate,
    [switch]$Bind,
    [switch]$NoRepository,
    [switch]$Full,
    [string]$Platform
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'conf-common.ps1')

$parametersFile = Join-Path $PSScriptRoot 'parameters.yml'
$parameters = Read-BuildParameters -Path $parametersFile
if ([string]::IsNullOrWhiteSpace($Conf)) {
    $Conf = $parameters['conf']
}
$confName = $parameters['conf_name']
$repository = $parameters['repository']
$useRepository = (-not $NoRepository) -and (-not [string]::IsNullOrWhiteSpace($repository))
if ([string]::IsNullOrWhiteSpace($Platform)) {
    # Версия клиента должна совпадать с версией сервера хранилища.
    $Platform = if ($useRepository -and $parameters['repository_platform']) { $parameters['repository_platform'] }
        elseif ($parameters['platform']) { $parameters['platform'] }
        else { '8.3.24.1691' }
}

$root = $script:RepoRoot
Initialize-GitForDumps
$designer = Get-DesignerPath $Platform
$logs = Join-Path $PSScriptRoot 'logs'
New-Item -ItemType Directory -Path $logs -Force | Out-Null
$authenticationArguments = Get-DesignerAuthenticationArguments -Parameters $parameters
$localInfobase = Join-Path $PSScriptRoot 'ib'
$infobaseArguments = Get-DesignerInfobaseArguments -Parameters $parameters -DefaultPath $localInfobase

# Инфобаза
if ([string]::IsNullOrWhiteSpace($parameters['infobase']) -and
    -not (Test-Path -LiteralPath (Join-Path $localInfobase '1Cv8.1CD') -PathType Leaf)) {
    if (-not $useRepository) {
        Write-Host "[ERROR] No infobase: set 'infobase' in $parametersFile or 'repository' to fill $localInfobase from it."
        exit 1
    }
    Write-Host "Creating empty infobase: $localInfobase"
    New-Item -ItemType Directory -Path $localInfobase -Force | Out-Null
    & $designer CREATEINFOBASE "File=$localInfobase" /DisableStartupDialogs /DisableStartupMessages /Out (Join-Path $logs 'conf-create.log') | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Host "[ERROR] CREATEINFOBASE failed, see $(Join-Path $logs 'conf-create.log')"
        exit 1
    }
    $Bind = $true
    $authenticationArguments = @()
}

# Куда выгружать
$worktreeMode = -not [string]::IsNullOrWhiteSpace($Conf)
if ($worktreeMode) {
    $base = $null
    if (-not (Test-GitBranch "conf/$Conf") -and $confName) {
        $base = Get-LatestConfBranch $confName
    }
    $branchCreated = -not (Test-GitBranch "conf/$Conf")
    $worktree = Initialize-ConfWorktree -Conf $Conf -Base $base
    $target = Join-Path $worktree 'conf'
}
else {
    $worktree = $root
    $target = Join-Path $root 'conf'
}
New-Item -ItemType Directory -Path $target -Force | Out-Null

# Хранилище → инфобаза
if ($useRepository) {
    $repositoryArguments = Get-RepositoryArguments -Parameters $parameters

    if ($Bind) {
        Write-Host "Binding infobase configuration to repository $repository"
        $rc = Invoke-Designer -Designer $designer -Log (Join-Path $logs 'conf-bind.log') -Arguments (
            @('DESIGNER') + $infobaseArguments + $authenticationArguments + $repositoryArguments +
            @('/ConfigurationRepositoryBindCfg', '-forceBindAlreadyBindedUser', '-forceReplaceCfg'))
        if ($rc -ne 0) { exit $rc }
    }

    Write-Host "Updating infobase configuration from repository $repository"
    $rc = Invoke-Designer -Designer $designer -Log (Join-Path $logs 'conf-repository.log') -Arguments (
        @('DESIGNER') + $infobaseArguments + $authenticationArguments + $repositoryArguments +
        @('/ConfigurationRepositoryUpdateCfg', '-force'))
    if ($rc -ne 0) { exit $rc }
}

# Инфобаза → файлы
$incremental = (-not $Full) -and (Test-Path -LiteralPath (Join-Path $target 'ConfigDumpInfo.xml') -PathType Leaf)
if ($incremental) {
    Write-Host "Dumping configuration to $target (incremental)"
    $dumpArguments = @('/DumpConfigToFiles', $target, '-update', '-force')
}
else {
    Write-Host "Dumping configuration to $target (full)"
    Get-ChildItem -LiteralPath $target -Force |
        Where-Object Name -NE 'README.md' |
        Remove-Item -Recurse -Force
    $dumpArguments = @('/DumpConfigToFiles', $target)
}
$rc = Invoke-Designer -Designer $designer -Log (Join-Path $logs 'conf-dump.log') -Arguments (
    @('DESIGNER') + $infobaseArguments + $authenticationArguments + $dumpArguments)
if ($rc -ne 0) { exit $rc }

$configurationXml = Join-Path $target 'Configuration.xml'
if (-not (Test-Path -LiteralPath $configurationXml -PathType Leaf)) {
    Write-Host "[ERROR] Dump not created: $configurationXml"
    exit 1
}
$xml = [IO.File]::ReadAllText($configurationXml)
$configurationName = Get-XmlElementText -Xml $xml -Element 'Name'
$version = Get-XmlElementText -Xml $xml -Element 'Version'
Write-Host "[OK] $configurationName $version -> $target"

# Новая версия → новая ветка
if ($worktreeMode -and $confName -and $version) {
    $expected = "${confName}_$version"
    if ($expected -ne $Conf) {
        if (-not $Commit) {
            Write-Host "[WARN] Version $version does not match branch conf/$Conf. Rerun with -Commit to move the dump to conf/$expected."
        }
        elseif (Test-GitBranch "conf/$expected") {
            Write-Host "[ERROR] Version changed to $version, but branch conf/$expected already exists. Dump left uncommitted in $worktree."
            exit 2
        }
        else {
            $newWorktree = Get-ConfWorktreePath $expected
            Write-Host "Version changed: conf/$Conf -> conf/$expected ($newWorktree)"
            Invoke-Git -C $worktree switch -q -c "conf/$expected" | Out-Host
            if ($branchCreated) {
                # Ветку под неверную версию создал этот запуск, коммитов в ней нет.
                Invoke-Git -C $root branch -q -D "conf/$Conf" | Out-Null
            }
            Invoke-Git -C $root worktree move $worktree $newWorktree | Out-Host
            $worktree = $newWorktree
            $Conf = $expected
        }
    }
}

# Коммит
if ($Commit) {
    if (-not $worktreeMode) {
        # conf/ в protected-paths — выгрузка в conf\ только локальная (режим «Расширения и обработки»
        # с выгрузкой в ./conf или режимы с ветками без ключа conf): в main её не коммитим.
        $protectedPaths = Join-Path $root '.githooks\protected-paths'
        if ((Test-Path -LiteralPath $protectedPaths -PathType Leaf) -and
            (@(Get-Content -LiteralPath $protectedPaths -Encoding UTF8 | ForEach-Object { $_.Trim() }) -contains 'conf/')) {
            Write-Host "[ERROR] conf/ is protected for main ($protectedPaths): dump in $target left uncommitted."
            exit 2
        }
        $branch = (Invoke-Git -C $root rev-parse --abbrev-ref HEAD) | Select-Object -First 1
        if ($branch -notin @('main', 'master')) {
            Write-Host "[ERROR] Dump in conf\ is committed only in main (current branch: $branch). Left uncommitted."
            exit 2
        }
        # Режим «Конфигурация в main»: выгрузка отслеживается в main.
        Enable-ConfTracking $root
    }
    $label = if ($worktreeMode) { $Conf } else { "$configurationName $version" }
    $message = "Выгрузка $label от $(Get-Date -Format 'yyyy-MM-dd')"
    if ($useRepository) {
        $message += " из хранилища"
    }
    Add-GitDump $worktree
    & git -C $worktree diff --cached --quiet
    if ($LASTEXITCODE -eq 0) {
        Write-Host '[OK] No changes to commit'
    }
    else {
        Invoke-Git -C $worktree commit -q -m $message | Out-Host
        Write-Host "[OK] Committed: $message"
    }
}

if ($Activate -and $worktreeMode) {
    Set-BuildParameter -Path $parametersFile -Key 'conf' -Value $Conf
    Write-Host "[OK] Active dump: conf: `"$Conf`""
}
