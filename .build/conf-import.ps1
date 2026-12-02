# Подтягивает актуальную выгрузку конфигурации из conf/ другого Git-репозитория (проекта
# в режиме «Конфигурация в main») в ветку conf/<conf_name>_<версия> и коммитит снимок.
#
#   .\.build\conf-import.ps1 [-Source <url-или-путь>] [-Branch <ветка>] [-Name <conf_name>] [-Activate]
#
# По умолчанию берутся ключи conf_source, conf_source_branch (main) и conf_name из parameters.yml.
# Версия — из conf/Configuration.xml источника. Ветка новой версии создаётся от последней
# conf/<conf_name>_* (или от main), worktree — ..\<репо>-conf\<conf_name>_<версия>.
# -Activate записывает итоговую ветку в ключ conf параметров.

param(
    [string]$Source,
    [string]$Branch,
    [string]$Name,
    [switch]$Activate
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'conf-common.ps1')

$parametersFile = Join-Path $PSScriptRoot 'parameters.yml'
$parameters = Read-BuildParameters -Path $parametersFile
if ([string]::IsNullOrWhiteSpace($Source)) { $Source = $parameters['conf_source'] }
if ([string]::IsNullOrWhiteSpace($Branch)) { $Branch = $parameters['conf_source_branch'] }
if ([string]::IsNullOrWhiteSpace($Branch)) { $Branch = 'main' }
if ([string]::IsNullOrWhiteSpace($Name)) { $Name = $parameters['conf_name'] }
if ([string]::IsNullOrWhiteSpace($Source) -or [string]::IsNullOrWhiteSpace($Name)) {
    Write-Host "[ERROR] Set conf_source and conf_name in $parametersFile (or pass -Source and -Name)."
    exit 1
}

$root = $script:RepoRoot
Initialize-GitForDumps

Write-Host "Fetching $Source ($Branch)"
Invoke-Git -C $root fetch -q --depth 1 --no-tags $Source $Branch | Out-Host
$sha = (Invoke-Git -C $root rev-parse FETCH_HEAD) | Select-Object -First 1
$shortSha = $sha.Substring(0, 8)

& git -C $root rev-parse --verify --quiet "${sha}:conf/Configuration.xml" | Out-Null
if ($LASTEXITCODE -ne 0) {
    Write-Host "[ERROR] $Source ($Branch) has no conf/Configuration.xml."
    exit 1
}
$xml = (Invoke-Git -C $root show "${sha}:conf/Configuration.xml") -join "`n"
$version = Get-XmlElementText -Xml $xml -Element 'Version'
if ([string]::IsNullOrWhiteSpace($version)) {
    Write-Host '[ERROR] Configuration version not found in conf/Configuration.xml.'
    exit 1
}

$conf = "${Name}_$version"
$base = $null
if (-not (Test-GitBranch "conf/$conf")) {
    $base = Get-LatestConfBranch $Name
}
$worktree = Initialize-ConfWorktree -Conf $conf -Base $base

Write-Host "Replacing conf\ in $worktree with $shortSha"
Invoke-Git -C $worktree rm -r -q --ignore-unmatch conf | Out-Null
Invoke-Git -C $worktree restore "--source=$sha" --staged --worktree conf | Out-Null
Add-GitDump $worktree

& git -C $worktree diff --cached --quiet
if ($LASTEXITCODE -eq 0) {
    Write-Host "[OK] conf/$conf is up to date ($shortSha)"
}
else {
    $message = "Выгрузка $conf из $Source ($Branch, $shortSha)"
    Invoke-Git -C $worktree commit -q -m $message | Out-Host
    Write-Host "[OK] Committed to conf/$conf`: $message"
}

if ($Activate) {
    Set-BuildParameter -Path $parametersFile -Key 'conf' -Value $conf
    Write-Host "[OK] Active dump: conf: `"$conf`""
}
