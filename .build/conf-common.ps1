# Общие функции сценариев conf-dump.ps1 и conf-import.ps1.
# Ветки выгрузок основной конфигурации: conf/<имя_версия>, worktree ../<репо>-conf/<имя_версия>.

. (Join-Path $PSScriptRoot 'build-auth.ps1')

$script:RepoRoot = Split-Path -Parent $PSScriptRoot

function Get-ConfWorktreePath {
    param([Parameter(Mandatory = $true)][string]$Conf)

    $parent = Split-Path -Parent $script:RepoRoot
    $leaf = Split-Path -Leaf $script:RepoRoot
    return Join-Path (Join-Path $parent "$leaf-conf") $Conf
}

function Invoke-Git {
    # Простая функция без param(): аргументы как есть уходят в $args (без "--", его съедает PowerShell).
    # stderr git (прогресс, «Preparing worktree») выводится как текст: в Windows PowerShell 5.1 при
    # перенаправлении вывода он иначе превращается в ошибку и прерывает сценарий.
    $Arguments = $args

    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = & git @Arguments 2>&1 | ForEach-Object {
            if ($_ -is [System.Management.Automation.ErrorRecord]) {
                Write-Host $_.ToString()
            }
            else {
                $_
            }
        }
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }
    if ($exitCode -ne 0) {
        throw "git $($Arguments -join ' ') failed (rc=$LASTEXITCODE)"
    }
    return $output
}

function Initialize-GitForDumps {
    # Пути в выгрузке 1С с кириллическими именами часто длиннее 260 символов.
    Invoke-Git -C $script:RepoRoot config core.longpaths true | Out-Null
}

function Add-GitDump {
    # Индексирует выгрузку без предупреждения о замене LF/CRLF на каждый файл.
    param([Parameter(Mandatory = $true)][string]$Worktree)

    Invoke-Git -C $Worktree -c core.safecrlf=false add -A conf .gitignore | Out-Null
}

function Test-GitBranch {
    param([Parameter(Mandatory = $true)][string]$Branch)

    & git -C $script:RepoRoot show-ref --verify --quiet "refs/heads/$Branch"
    return ($LASTEXITCODE -eq 0)
}

function Get-LatestConfBranch {
    # Последняя по дате коммита ветка conf/<Name>_* — база для ветки новой версии.
    param([Parameter(Mandatory = $true)][string]$Name)

    $branches = & git -C $script:RepoRoot for-each-ref --sort=-committerdate --format='%(refname:short)' "refs/heads/conf/${Name}_*"
    return ($branches | Select-Object -First 1)
}

function Enable-ConfTracking {
    # В ветке conf/* выгрузка отслеживается: правило conf/* в .gitignore заменяется на !conf/.
    param([Parameter(Mandatory = $true)][string]$Worktree)

    $path = Join-Path $Worktree '.gitignore'
    $text = [IO.File]::ReadAllText($path)
    $updated = $text -replace '(?m)^conf/\*(?=\r?$)', '!conf/'
    if ($updated -ne $text) {
        [IO.File]::WriteAllText($path, $updated, (New-Object Text.UTF8Encoding $false))
    }
}

function Initialize-ConfWorktree {
    # Возвращает путь worktree ветки conf/<Conf>; при необходимости открывает worktree
    # существующей ветки или создаёт ветку от Base (по умолчанию — main).
    param(
        [Parameter(Mandatory = $true)][string]$Conf,
        [string]$Base
    )

    $worktree = Get-ConfWorktreePath $Conf
    if (Test-Path -LiteralPath $worktree -PathType Container) {
        return $worktree
    }

    $branch = "conf/$Conf"
    New-Item -ItemType Directory -Path (Split-Path -Parent $worktree) -Force | Out-Null
    if (Test-GitBranch $branch) {
        Write-Host "Opening worktree of $branch`: $worktree"
        Invoke-Git -C $script:RepoRoot worktree add $worktree $branch | Out-Host
    }
    else {
        if ([string]::IsNullOrWhiteSpace($Base)) {
            $Base = 'main'
        }
        Write-Host "Creating $branch from $Base`: $worktree"
        Invoke-Git -C $script:RepoRoot worktree add -b $branch $worktree $Base | Out-Host
        Enable-ConfTracking $worktree
    }
    return $worktree
}

function Get-XmlElementText {
    # Текст первого элемента <Element> (в Configuration.xml первым идёт свойство конфигурации).
    param(
        [Parameter(Mandatory = $true)][string]$Xml,
        [Parameter(Mandatory = $true)][string]$Element
    )

    if ($Xml -match "<$Element>([^<]*)</$Element>") {
        return $Matches[1].Trim()
    }
    return $null
}

function Set-BuildParameter {
    # Задаёт ключ в parameters.yml, сохраняя остальные строки.
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Key,
        [Parameter(Mandatory = $true)][string]$Value
    )

    $entry = "${Key}: `"$Value`""
    $lines = @()
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        $lines = @(Get-Content -LiteralPath $Path -Encoding UTF8)
    }
    $found = $false
    $pattern = '^\s*' + [regex]::Escape($Key) + '\s*:'
    $lines = @(foreach ($line in $lines) {
        if ($line -match $pattern) {
            $found = $true
            $entry
        }
        else {
            $line
        }
    })
    if (-not $found) {
        $lines += $entry
    }
    [IO.File]::WriteAllLines($Path, [string[]]$lines, (New-Object Text.UTF8Encoding $false))
}

function Get-RepositoryArguments {
    # Аргументы подключения к хранилищу 1С из parameters.yml: repository, repository_user, repository_password.
    param([Parameter(Mandatory = $true)][hashtable]$Parameters)

    $arguments = @('/ConfigurationRepositoryF', $Parameters['repository'])
    if ($Parameters['repository_user']) {
        $arguments += @('/ConfigurationRepositoryN', $Parameters['repository_user'])
    }
    if ($Parameters['repository_password']) {
        $arguments += @('/ConfigurationRepositoryP', $Parameters['repository_password'])
    }
    return $arguments
}

function Get-DesignerPath {
    param([Parameter(Mandatory = $true)][string]$Platform)

    $designer = "C:\Program Files (x86)\1cv8\$Platform\bin\1cv8.exe"
    if (-not (Test-Path -LiteralPath $designer -PathType Leaf)) {
        Write-Host "[ERROR] Platform not found: `"$designer`""
        $platformRoot = 'C:\Program Files (x86)\1cv8'
        if (Test-Path -LiteralPath $platformRoot -PathType Container) {
            Write-Host 'Installed versions:'
            Get-ChildItem -LiteralPath $platformRoot -Directory |
                Where-Object Name -Match '^8\.' |
                ForEach-Object { Write-Host $_.Name }
        }
        exit 1
    }
    return $designer
}

function Invoke-Designer {
    # Запускает 1cv8.exe с /Out <Log>, дублирует консольный вывод в ConsoleLog, возвращает код возврата.
    param(
        [Parameter(Mandatory = $true)][string]$Designer,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$Log
    )

    $consoleLog = [IO.Path]::ChangeExtension($Log, '.console.log')
    Set-Content -LiteralPath $consoleLog -Value '' -NoNewline
    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & $Designer @Arguments /DisableStartupDialogs /DisableStartupMessages /Out $Log 2>&1 |
            Tee-Object -FilePath $consoleLog | Out-Host
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }

    if ($exitCode -ne 0) {
        Write-Host "[ERROR] Designer failed (rc=$exitCode), see $Log"
        if ((Test-Path -LiteralPath $Log -PathType Leaf) -and (Get-Item -LiteralPath $Log).Length -gt 3) {
            Get-Content -LiteralPath $Log | Out-Host
        }
    }
    return $exitCode
}
