# Выборочное обновление проекта из 1c-dev-starter без слияния веток.
#
#   .\.build\starter-update.ps1                    список изменений стартера с последнего просмотра
#   .\.build\starter-update.ps1 -Apply a,b [-Force] перенести выбранные файлы (пути проекта)
#   .\.build\starter-update.ps1 -Reviewed          запомнить, что стартер просмотрен до текущего коммита
#   .\.build\starter-update.ps1 -Init              найти коммит стартера, от которого создан проект
#
# Настройки — .claude/starter.yml: source (URL или путь стартера), branch, mode (configuration,
# extensions, full), conf_storage (только для extensions: worktree — выгрузки конфигурации в ветках
# conf/* и их worktree, по умолчанию; local — игнорируемый Git каталог ./conf), commit (последний
# просмотренный коммит стартера).
# exclude — пути проекта через запятую (маски, например "extensions/*, .build/build-cfe.ps1"), которые
# проекту не нужны: они не предлагаются.
# Стартер забирается в refs/starter/<branch>. Правила режима из .claude/rule-presets/<набор>/
# сопоставляются с .claude/rules/; README.md и .claude/rules/project-setup.md не переносятся.
#
# Статусы:
#   new      файла в проекте нет — будет добавлен
#   update   в проекте файл не меняли — будет заменён
#   merge    файл изменён и в стартере, и в проекте — трёхстороннее слияние (git merge-file),
#            конфликты помечаются маркерами <<<<<<< проект / >>>>>>> стартер
#   differs  базового коммита нет, файл отличается — заменяется только с -Force
#   delete   удалён в стартере, в проекте не меняли — будет удалён
#   delete?  удалён в стартере, в проекте изменён — удаляется только с -Force

param(
    [switch]$Init,
    [string[]]$Apply,
    [switch]$Force,
    [switch]$Reviewed
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'conf-common.ps1')

$root = $script:RepoRoot
$settingsFile = Join-Path $root '.claude\starter.yml'
$presetSets = @{
    configuration = @('configuration')
    extensions    = @('worktree', 'extensions')
    full          = @('worktree', 'full')
}
# Наборы режима extensions при conf_storage: local (выгрузка в игнорируемом ./conf).
$localPresetSets = @('local')
$skipped = @('README.md', '.claude/rules/project-setup.md', '.claude/starter.yml')

function Read-StarterSettings {
    $settings = @{ source = ''; branch = 'main'; mode = ''; conf_storage = ''; commit = ''; exclude = '' }
    if (Test-Path -LiteralPath $settingsFile -PathType Leaf) {
        foreach ($line in Get-Content -LiteralPath $settingsFile -Encoding UTF8) {
            if ($line -match '^\s*([a-z_]+)\s*:\s*"?([^"#]*?)"?\s*(#.*)?$') {
                $settings[$Matches[1]] = $Matches[2].Trim()
            }
        }
    }
    return $settings
}

function Save-StarterSetting {
    param([string]$Key, [string]$Value)

    $text = [IO.File]::ReadAllText($settingsFile)
    $pattern = '(?m)^' + [regex]::Escape($Key) + '\s*:.*?(?=\r?$)'
    if ($text -match $pattern) {
        $text = [regex]::Replace($text, $pattern, "${Key}: `"$Value`"")
    }
    else {
        $text = $text.TrimEnd() + "`n${Key}: `"$Value`"`n"
    }
    [IO.File]::WriteAllText($settingsFile, $text, (New-Object Text.UTF8Encoding $false))
}

function Get-ProjectPath {
    # Путь в проекте для файла стартера или $null, если файл не переносится.
    param([string]$StarterPath, [string[]]$Sets, [string[]]$Exclude)

    if ($StarterPath -in $skipped) {
        return $null
    }
    $projectPath = $StarterPath
    if ($StarterPath -match '^\.claude/rule-presets/([^/]+)/(.+)$') {
        if ($Matches[1] -notin $Sets) {
            return $null
        }
        $projectPath = ".claude/rules/$($Matches[2])"
    }
    # exclude — пути проекта (маски -like), которые проекту не нужны: удалены намеренно.
    foreach ($pattern in $Exclude) {
        if ($projectPath -like $pattern) {
            return $null
        }
    }
    return $projectPath
}

function Get-BlobId {
    param([string]$Commit, [string]$Path)

    if (-not $Commit) {
        return $null
    }
    $id = & git -C $root rev-parse --verify --quiet "${Commit}:$Path"
    if ($LASTEXITCODE -ne 0) {
        return $null
    }
    return $id
}

function Get-LocalBlobId {
    param([string]$ProjectPath)

    if (-not (Test-Path -LiteralPath (Join-Path $root $ProjectPath) -PathType Leaf)) {
        return $null
    }
    return (& git -C $root hash-object $ProjectPath)
}

function Save-Blob {
    # Записывает blob в файл байт в байт: с преобразованием концов строк по атрибутам ProjectPath
    # или, с -Raw, как он хранится в Git.
    param([string]$BlobId, [string]$ProjectPath, [string]$Destination, [switch]$Raw)

    New-Item -ItemType Directory -Path (Split-Path -Parent $Destination) -Force | Out-Null
    $startInfo = New-Object Diagnostics.ProcessStartInfo 'git'
    $startInfo.Arguments = if ($Raw) { "-C `"$root`" cat-file blob $BlobId" }
        else { "-C `"$root`" cat-file --filters `"--path=$ProjectPath`" $BlobId" }
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $process = [Diagnostics.Process]::Start($startInfo)
    $stream = [IO.File]::Create($Destination)
    try {
        $process.StandardOutput.BaseStream.CopyTo($stream)
    }
    finally {
        $stream.Close()
    }
    $process.WaitForExit()
    if ($process.ExitCode -ne 0) {
        throw "git cat-file failed for $BlobId ($ProjectPath)"
    }
}

$previousOutputEncoding = [Console]::OutputEncoding
[Console]::OutputEncoding = [Text.Encoding]::UTF8
try {
    $settings = Read-StarterSettings
    if (-not $settings.source) {
        Write-Host "[ERROR] Set source in $settingsFile."
        exit 1
    }
    if ($settings.mode -and -not $presetSets.ContainsKey($settings.mode)) {
        Write-Host "[ERROR] Unknown mode '$($settings.mode)' in $settingsFile. Expected: $($presetSets.Keys -join ', ')."
        exit 1
    }
    if ($settings.conf_storage -notin @('', 'worktree', 'local')) {
        Write-Host "[ERROR] Unknown conf_storage '$($settings.conf_storage)' in $settingsFile. Expected: worktree, local."
        exit 1
    }
    # Наборы правил из .claude/rule-presets/, которые относятся к проекту.
    $sets = @(if ($settings.mode -eq 'extensions' -and $settings.conf_storage -eq 'local') { $localPresetSets }
        elseif ($settings.mode) { $presetSets[$settings.mode] })

    $exclude =@($settings.exclude -split ',' | ForEach-Object { $_.Trim().Replace('\', '/') } | Where-Object { $_ })
    $starterRef = "refs/starter/$($settings.branch)"
    Write-Host "Fetching $($settings.source) ($($settings.branch))"
    Invoke-Git -C $root fetch -q --no-tags $settings.source "+refs/heads/$($settings.branch):$starterRef" | Out-Null
    $target = (Invoke-Git -C $root rev-parse $starterRef) | Select-Object -First 1
    $base = $settings.commit
    if ($base) {
        & git -C $root rev-parse --verify --quiet "$base^{commit}" | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Host "[WARN] Commit $base from $settingsFile not found in the starter; comparing without base."
            $base = ''
        }
    }

    if ($Init) {
        # Клон или форк стартера — общая история; проект из шаблона GitHub — корневой коммит с тем же деревом.
        $found = & git -C $root merge-base HEAD $target 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $found) {
            $found = $null
            $rootTrees = @(& git -C $root rev-list --max-parents=0 HEAD | ForEach-Object { & git -C $root rev-parse "$_^{tree}" })
            foreach ($line in (& git -C $root log --format='%H %T' $target)) {
                $parts = $line -split ' '
                if ($parts[1] -in $rootTrees) {
                    $found = $parts[0]
                    break
                }
            }
        }
        if (-not $found) {
            Write-Host '[WARN] Starter commit not found: the first comparison will run without base (status differs).'
            exit 0
        }
        Save-StarterSetting -Key 'commit' -Value $found
        Write-Host "[OK] commit: $found"
        exit 0
    }

    if ($Reviewed) {
        Save-StarterSetting -Key 'commit' -Value $target
        Write-Host "[OK] Starter reviewed up to $target"
        exit 0
    }

    # Изменения стартера
    if ($base) {
        $starterPaths = @(Invoke-Git -C $root -c core.quotepath=off diff --name-only --no-renames $base $target)
    }
    else {
        $starterPaths = @(Invoke-Git -C $root -c core.quotepath=off ls-tree -r --name-only $target)
    }

    $changes = foreach ($starterPath in $starterPaths) {
        $projectPath = Get-ProjectPath -StarterPath $starterPath -Sets $sets -Exclude $exclude
        if (-not $projectPath) {
            continue
        }
        $baseId = Get-BlobId -Commit $base -Path $starterPath
        $theirsId = Get-BlobId -Commit $target -Path $starterPath
        $oursId = Get-LocalBlobId $projectPath

        $status = if ($theirsId -eq $oursId) { $null }
            elseif (-not $theirsId) { if ($oursId -eq $baseId -or -not $oursId) { if ($oursId) { 'delete' } else { $null } } else { 'delete?' } }
            elseif (-not $oursId) { 'new' }
            elseif (-not $base) { 'differs' }
            elseif ($oursId -eq $baseId) { 'update' }
            elseif (-not $baseId) { 'differs' }
            else { 'merge' }
        if ($status) {
            [pscustomobject]@{
                Status  = $status
                Project = $projectPath
                Starter = $starterPath
                Base    = $baseId
                Theirs  = $theirsId
            }
        }
    }
    $changes = @($changes)

    if (-not $Apply) {
        $range = if ($base) { "$($base.Substring(0, 8))..$($target.Substring(0, 8))" } else { "(no base)..$($target.Substring(0, 8))" }
        Write-Host "Starter: $range, mode: $(if ($settings.mode) { $settings.mode } else { '(not set)' })$(if ($settings.conf_storage) { ", conf_storage: $($settings.conf_storage)" })"
        if ($base) {
            Write-Host 'Commits:'
            Invoke-Git -C $root log --format='  %h %ad %s' --date=short "$base..$target" | Out-Host
        }
        if ($changes.Count -eq 0) {
            Write-Host '[OK] No starter changes for this project.'
        }
        else {
            $changes | Format-Table Status, Project, Starter -AutoSize | Out-Host
            Write-Host "Diff of a file in the starter: git diff $(if ($base) { $base.Substring(0, 8) } else { '<base>' }) $starterRef -- <Starter>"
        }
        exit 0
    }

    # Перенос выбранных файлов
    $exitCode = 0
    foreach ($projectPath in $Apply) {
        $projectPath = $projectPath.Replace('\', '/')
        $change = $changes | Where-Object Project -EQ $projectPath | Select-Object -First 1
        if (-not $change) {
            Write-Host "[SKIP] $projectPath — no starter changes"
            continue
        }
        $file = Join-Path $root $projectPath
        switch ($change.Status) {
            { $_ -in @('new', 'update') -or ($_ -eq 'differs' -and $Force) } {
                Save-Blob -BlobId $change.Theirs -ProjectPath $projectPath -Destination $file
                Write-Host "[OK] $($change.Status): $projectPath"
            }
            'merge' {
                $temp = Join-Path ([IO.Path]::GetTempPath()) ([IO.Path]::GetRandomFileName())
                New-Item -ItemType Directory -Path $temp | Out-Null
                try {
                    # Сливаем версии с LF, затем возвращаем концы строк файла проекта.
                    $latin1 = [Text.Encoding]::GetEncoding(28591)
                    $oursText = $latin1.GetString([IO.File]::ReadAllBytes($file))
                    $crlf = $oursText.Contains("`r`n")
                    $ours = Join-Path $temp 'ours'
                    [IO.File]::WriteAllBytes($ours, $latin1.GetBytes($oursText.Replace("`r`n", "`n")))
                    Save-Blob -Raw -BlobId $change.Base -ProjectPath $projectPath -Destination (Join-Path $temp 'base')
                    Save-Blob -Raw -BlobId $change.Theirs -ProjectPath $projectPath -Destination (Join-Path $temp 'theirs')
                    & git merge-file -L проект -L база -L стартер $ours (Join-Path $temp 'base') (Join-Path $temp 'theirs')
                    $conflicts = $LASTEXITCODE
                    $merged = $latin1.GetString([IO.File]::ReadAllBytes($ours))
                    if ($crlf) {
                        $merged = $merged.Replace("`n", "`r`n")
                    }
                    [IO.File]::WriteAllBytes($file, $latin1.GetBytes($merged))
                }
                finally {
                    Remove-Item -LiteralPath $temp -Recurse -Force
                }
                if ($conflicts -eq 0) {
                    Write-Host "[OK] merged: $projectPath"
                }
                else {
                    Write-Host "[CONFLICT] $projectPath — $conflicts conflict(s), resolve the markers"
                    $exitCode = 3
                }
            }
            { $_ -eq 'delete' -or ($_ -eq 'delete?' -and $Force) } {
                Remove-Item -LiteralPath $file -Force
                Write-Host "[OK] deleted: $projectPath"
            }
            default {
                Write-Host "[SKIP] $projectPath — status $($change.Status), rerun with -Force to take the starter version"
            }
        }
    }
    exit $exitCode
}
finally {
    [Console]::OutputEncoding = $previousOutputEncoding
}
