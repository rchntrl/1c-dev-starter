# Переносит доработки конфигурации из Git в хранилище 1С: захватывает объекты, изменённые относительно
# базы, загружает изменённые файлы в инфобазу, подключённую к хранилищу, и помещает их.
#
#   .\.build\conf-repository.ps1 [-Conf <имя_версия>] [-Base <ref>] [-Lock] [-Load] [-Commit] [-Unlock]
#                                [-Comment <текст>] [-KeepLocked] [-Force] [-Platform <версия>]
#
# Без ключей действий только показывает изменённые файлы и список объектов (файлы списков — в .build\logs).
# Источник: -Conf или ключ conf — worktree ветки conf/<имя_версия>, иначе conf\ репозитория.
# База:     -Base, иначе последний коммит выгрузки (сообщение «Выгрузка …», так коммитит conf-dump.ps1).
#           Изменения считаются от базы до рабочего дерева, включая незакоммиченные и новые файлы.
# -Lock     захватить объекты в хранилище с получением (-revised) и проверить, что в хранилище их не
#           меняли после базы (допускается совпадение с рабочим деревом — изменения ветки уже помещены).
#           Новые объекты не захватываются — захватывается их владелец. Захват не атомарен: если часть
#           объектов занята другими, сценарий останавливается и перечисляет захваченное за вами.
# -Load     загрузить изменённые файлы в инфобазу (/LoadConfigFromFiles -partial). Удаления частичная
#           загрузка не переносит: при удалённых объектах шаг останавливается (с -Force — продолжает).
# -Commit   поместить объекты в хранилище с комментарием -Comment (по умолчанию — темы коммитов ветки
#           после базы). Захват при этом снимается со всех названных объектов, в том числе
#           неизменённых; -KeepLocked оставить их захваченными. При удалённых объектах — с -force
#           (платформа очищает ссылки на них).
# -Unlock   отменить захват (с -Force — с потерей изменений в инфобазе).
# Шаги выполняются в порядке Lock, Load, Commit, Unlock.

param(
    [string]$Conf,
    [string]$Base,
    [switch]$Lock,
    [switch]$Load,
    [switch]$Commit,
    [switch]$Unlock,
    [string]$Comment,
    [switch]$KeepLocked,
    [switch]$Force,
    [string]$Platform
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'conf-common.ps1')

# Каталоги выгрузки → типы метаданных в полном имени объекта.
$script:TopTypes = @{
    'AccountingRegisters'         = 'AccountingRegister'
    'AccumulationRegisters'       = 'AccumulationRegister'
    'Bots'                        = 'Bot'
    'BusinessProcesses'           = 'BusinessProcess'
    'CalculationRegisters'        = 'CalculationRegister'
    'Catalogs'                    = 'Catalog'
    'ChartsOfAccounts'            = 'ChartOfAccounts'
    'ChartsOfCalculationTypes'    = 'ChartOfCalculationTypes'
    'ChartsOfCharacteristicTypes' = 'ChartOfCharacteristicTypes'
    'CommandGroups'               = 'CommandGroup'
    'CommonAttributes'            = 'CommonAttribute'
    'CommonCommands'              = 'CommonCommand'
    'CommonForms'                 = 'CommonForm'
    'CommonModules'               = 'CommonModule'
    'CommonPictures'              = 'CommonPicture'
    'CommonTemplates'             = 'CommonTemplate'
    'Constants'                   = 'Constant'
    'DataProcessors'              = 'DataProcessor'
    'DefinedTypes'                = 'DefinedType'
    'DocumentJournals'            = 'DocumentJournal'
    'DocumentNumerators'          = 'DocumentNumerator'
    'Documents'                   = 'Document'
    'Enums'                       = 'Enum'
    'EventSubscriptions'          = 'EventSubscription'
    'ExchangePlans'               = 'ExchangePlan'
    'ExternalDataSources'         = 'ExternalDataSource'
    'FilterCriteria'              = 'FilterCriterion'
    'FunctionalOptions'           = 'FunctionalOption'
    'FunctionalOptionsParameters' = 'FunctionalOptionsParameter'
    'HTTPServices'                = 'HTTPService'
    'InformationRegisters'        = 'InformationRegister'
    'IntegrationServices'         = 'IntegrationService'
    'Languages'                   = 'Language'
    'PaletteColors'               = 'PaletteColor'
    'Reports'                     = 'Report'
    'Roles'                       = 'Role'
    'ScheduledJobs'               = 'ScheduledJob'
    'Sequences'                   = 'Sequence'
    'SessionParameters'           = 'SessionParameter'
    'SettingsStorages'            = 'SettingsStorage'
    'StyleItems'                  = 'StyleItem'
    'Styles'                      = 'Style'
    'Subsystems'                  = 'Subsystem'
    'Tasks'                       = 'Task'
    'WebServices'                 = 'WebService'
    'WebSocketClients'            = 'WebSocketClient'
    'WSReferences'                = 'WSReference'
    'XDTOPackages'                = 'XDTOPackage'
}
# Подчинённые объекты, которые захватываются в хранилище отдельно от владельца.
$script:ChildTypes = @{
    'Forms'          = 'Form'
    'Templates'      = 'Template'
    'Commands'       = 'Command'
    'Recalculations' = 'Recalculation'
}
$script:RootKey = 'Configuration'

function Get-ConfObject {
    # Объект хранилища для файла выгрузки (путь относительно conf/, через /):
    # FullName, Descriptor (его .xml относительно conf/), Owner (полное имя владельца).
    param([Parameter(Mandatory = $true)][string]$Path)

    $segments = $Path -split '/'
    if ($segments.Count -eq 1 -or $segments[0] -eq 'Ext') {
        return [pscustomobject]@{ FullName = $script:RootKey; Descriptor = 'Configuration.xml'; Owner = $null }
    }

    $typeDir = $segments[0]
    $type = $script:TopTypes[$typeDir]
    if (-not $type) {
        $type = $typeDir -replace 's$', ''
        Write-Host "[WARN] Unknown dump folder '$typeDir', assuming type '$type'"
    }
    $index = 0
    $owner = $script:RootKey
    $prefix = ''
    while ($true) {
        $isDescriptor = ($index + 2 -eq $segments.Count) -and $segments[$index + 1].EndsWith('.xml')
        $name = if ($isDescriptor) { $segments[$index + 1] -replace '\.xml$', '' } else { $segments[$index + 1] }
        $fullName = "$prefix$type.$name"
        $descriptor = (($segments[0..$index]) -join '/') + "/$name.xml"
        $next = $index + 2
        if ($isDescriptor -or $next + 1 -ge $segments.Count) {
            break
        }
        $childDir = $segments[$next]
        $childType = if ($type -eq 'Subsystem' -and $childDir -eq 'Subsystems') { 'Subsystem' } else { $script:ChildTypes[$childDir] }
        if (-not $childType) {
            break
        }
        $owner = $fullName
        $prefix = "$fullName."
        $type = $childType
        $index = $next
    }
    return [pscustomobject]@{ FullName = $fullName; Descriptor = $descriptor; Owner = $owner }
}

function Write-ObjectsFile {
    # Файл списка объектов для -objects команд хранилища.
    param([string]$Path, [string[]]$Names)

    $lines = @('<?xml version="1.0" encoding="UTF-8"?>', '<Objects xmlns="http://v8.1c.ru/8.3/config/objects" version="1.0">')
    foreach ($name in $Names) {
        if ($name -eq $script:RootKey) {
            $lines += '  <Configuration includeChildObjects="false"/>'
        }
        else {
            $lines += "  <Object fullName=`"$([Security.SecurityElement]::Escape($name))`" includeChildObjects=`"false`"/>"
        }
    }
    $lines += '</Objects>'
    [IO.File]::WriteAllLines($Path, [string[]]$lines, (New-Object Text.UTF8Encoding $true))
}

function Get-GitBlobBytes {
    # Содержимое файла в коммите байт в байт (без преобразования вывода PowerShell) или $null.
    param([string]$Repository, [string]$Commit, [string]$Path)

    & git -C $Repository cat-file -e "${Commit}:$Path" 2>$null
    if ($LASTEXITCODE -ne 0) {
        return $null
    }
    $startInfo = New-Object Diagnostics.ProcessStartInfo 'git'
    $startInfo.Arguments = "-C `"$Repository`" cat-file blob `"${Commit}:$Path`""
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $process = [Diagnostics.Process]::Start($startInfo)
    $buffer = New-Object IO.MemoryStream
    $process.StandardOutput.BaseStream.CopyTo($buffer)
    $process.WaitForExit()
    return $buffer.ToArray()
}

function ConvertTo-ComparableText {
    # Байты файла без BOM и с LF — чтобы сравнивать выгрузки независимо от концов строк.
    param([byte[]]$Bytes)

    $text = [Text.Encoding]::UTF8.GetString($Bytes)
    return $text.TrimStart([char]0xFEFF).Replace("`r`n", "`n")
}

# Вывод git с кириллическими путями (core.quotepath=off) и сообщениями — в UTF-8.
$previousOutputEncoding = [Console]::OutputEncoding
[Console]::OutputEncoding = [Text.Encoding]::UTF8
try {
    $parametersFile = Join-Path $PSScriptRoot 'parameters.yml'
    $parameters = Read-BuildParameters -Path $parametersFile
    if ([string]::IsNullOrWhiteSpace($Conf)) {
        $Conf = $parameters['conf']
    }
    if ([string]::IsNullOrWhiteSpace($parameters['repository'])) {
        Write-Host "[ERROR] Set 'repository' (and repository_user, repository_password) in $parametersFile."
        exit 1
    }
    if ([string]::IsNullOrWhiteSpace($Platform)) {
        # Версия клиента должна совпадать с версией сервера хранилища.
        $Platform = if ($parameters['repository_platform']) { $parameters['repository_platform'] }
            elseif ($parameters['platform']) { $parameters['platform'] }
            else { '8.3.24.1691' }
    }

    $root = $script:RepoRoot
    $worktree = if ([string]::IsNullOrWhiteSpace($Conf)) { $root } else { Get-ConfWorktreePath $Conf }
    $source = Join-Path $worktree 'conf'
    if (-not (Test-Path -LiteralPath (Join-Path $source 'Configuration.xml') -PathType Leaf)) {
        Write-Host "[ERROR] No configuration dump: $source\Configuration.xml"
        exit 1
    }
    $logs = Join-Path $PSScriptRoot 'logs'
    New-Item -ItemType Directory -Path $logs -Force | Out-Null

    # База
    if ([string]::IsNullOrWhiteSpace($Base)) {
        $Base = (Invoke-Git -C $worktree log -1 --format=%H '--grep=^Выгрузка ' -- conf) | Select-Object -First 1
        if (-not $Base) {
            Write-Host '[ERROR] No dump commit (message "Выгрузка …") touching conf/: pass -Base <commit>.'
            exit 1
        }
    }
    $Base = (Invoke-Git -C $worktree rev-parse --verify "$Base^{commit}") | Select-Object -First 1
    $baseSubject = (Invoke-Git -C $worktree log -1 --format=%s $Base) | Select-Object -First 1
    Write-Host "Source: $source"
    Write-Host "Base:   $($Base.Substring(0, 8)) $baseSubject"

    # Изменённые файлы: статус A/M/D относительно базы, пути относительно conf/
    $changes = [ordered]@{}
    foreach ($line in (Invoke-Git -C $worktree -c core.quotepath=off diff --name-status --no-renames $Base -- conf)) {
        $parts = $line -split "`t"
        $changes[$parts[1].Substring(5)] = $parts[0].Substring(0, 1)
    }
    foreach ($path in (Invoke-Git -C $worktree -c core.quotepath=off ls-files --others --exclude-standard -- conf)) {
        $changes[$path.Substring(5)] = 'A'
    }
    foreach ($ignored in @('ConfigDumpInfo.xml', 'README.md')) {
        $changes.Remove($ignored)
    }
    if ($changes.Count -eq 0) {
        Write-Host "[OK] No changes in conf/ since $($Base.Substring(0, 8))"
        exit 0
    }

    # Объекты
    $objects = [ordered]@{}
    foreach ($path in $changes.Keys) {
        $info = Get-ConfObject $path
        if (-not $objects.Contains($info.FullName)) {
            $objects[$info.FullName] = [pscustomobject]@{
                FullName   = $info.FullName
                Descriptor = $info.Descriptor
                Owner      = $info.Owner
                Status     = 'M'
                Files      = New-Object Collections.Generic.List[string]
            }
        }
        $object = $objects[$info.FullName]
        $object.Files.Add($path)
        if ($path -eq $info.Descriptor -and $changes[$path] -in @('A', 'D')) {
            $object.Status = $changes[$path]
        }
    }

    function Get-ExistingOwner {
        # Ближайший владелец, который уже есть в хранилище (не добавлен в этой ветке).
        param([string]$Name)

        $owner = $objects[$Name].Owner
        while ($objects.Contains($owner) -and $objects[$owner].Status -eq 'A') {
            $owner = $objects[$owner].Owner
        }
        return $owner
    }

    $lockNames = New-Object Collections.Generic.List[string]
    foreach ($object in $objects.Values) {
        $names = switch ($object.Status) {
            'A' { @(Get-ExistingOwner $object.FullName) }
            'D' { @($object.FullName, (Get-ExistingOwner $object.FullName)) }
            default { @($object.FullName) }
        }
        foreach ($name in $names) {
            if (-not $lockNames.Contains($name)) {
                $lockNames.Add($name)
            }
        }
    }
    $commitNames = New-Object Collections.Generic.List[string]
    $lockNames | ForEach-Object { $commitNames.Add($_) }
    $objects.Values | Where-Object Status -EQ 'A' | ForEach-Object { if (-not $commitNames.Contains($_.FullName)) { $commitNames.Add($_.FullName) } }
    $deleted = @($objects.Values | Where-Object Status -EQ 'D')

    # Файлы для частичной загрузки: изменённые и новые файлы, а также описания (.xml) их объектов.
    $loadFiles = New-Object Collections.Generic.List[string]
    foreach ($object in ($objects.Values | Where-Object Status -NE 'D')) {
        foreach ($path in @($object.Descriptor) + $object.Files) {
            $full = Join-Path $source ($path -replace '/', '\')
            # Форма загружается целиком по её Ext\Form.xml (модуль и картинки из Ext\Form\ — вместе с ним);
            # сами файлы из Ext\Form\ в списке платформа не принимает
            # («Неизвестный объект метаданных ...Form.<Имя>.Ext»).
            if ($full -notmatch '\\Ext\\Form\\' -and (Test-Path -LiteralPath $full -PathType Leaf) -and -not $loadFiles.Contains($full)) {
                $loadFiles.Add($full)
            }
            if ($full -match '^(.*\\Ext)\\Form\\') {
                $formFile = "$($Matches[1])\Form.xml"
                if ((Test-Path -LiteralPath $formFile -PathType Leaf) -and -not $loadFiles.Contains($formFile)) {
                    $loadFiles.Add($formFile)
                }
            }
        }
    }

    $lockFile = Join-Path $logs 'conf-repository-objects.xml'
    $commitFile = Join-Path $logs 'conf-repository-commit.xml'
    $filesFile = Join-Path $logs 'conf-repository-files.txt'
    Write-ObjectsFile -Path $lockFile -Names $lockNames
    Write-ObjectsFile -Path $commitFile -Names $commitNames
    # В -listFile — пути относительно каталога выгрузки.
    $sourcePrefix = $source.TrimEnd('\') + '\'
    $listLines = [string[]]($loadFiles | ForEach-Object { $_.Substring($sourcePrefix.Length) -replace '\\', '/' })
    [IO.File]::WriteAllLines($filesFile, $listLines, (New-Object Text.UTF8Encoding $true))

    Write-Host ''
    Write-Host "Changed objects ($($objects.Count)):"
    $objects.Values | ForEach-Object { [pscustomobject]@{ Status = $_.Status; Object = $_.FullName; Files = $_.Files.Count } } |
        Format-Table -AutoSize | Out-Host
    Write-Host "To lock ($($lockNames.Count)): $lockFile"
    $lockNames | ForEach-Object { Write-Host "  $_" }
    Write-Host "Files to load ($($loadFiles.Count)): $filesFile"
    if ($deleted.Count -gt 0) {
        Write-Host "[WARN] Deleted objects are not removed by partial load, delete them in Designer: $(($deleted | ForEach-Object FullName) -join ', ')"
    }

    if (-not ($Lock -or $Load -or $Commit -or $Unlock)) {
        Write-Host ''
        Write-Host 'Dry run. Steps: -Lock, -Load, -Commit, -Unlock.'
        exit 0
    }

    $designer = Get-DesignerPath $Platform
    $designerArguments = @('DESIGNER') +
        (Get-DesignerInfobaseArguments -Parameters $parameters -DefaultPath (Join-Path $PSScriptRoot 'ib')) +
        (Get-DesignerAuthenticationArguments -Parameters $parameters)
    $repositoryArguments = Get-RepositoryArguments -Parameters $parameters

    if ($Lock) {
        Write-Host "Locking $($lockNames.Count) object(s) in $($parameters['repository'])"
        $lockLog = Join-Path $logs 'conf-repository-lock.log'
        $rc = Invoke-Designer -Designer $designer -Log $lockLog -Arguments (
            $designerArguments + $repositoryArguments + @('/ConfigurationRepositoryLock', '-objects', $lockFile, '-revised'))

        # Захват не атомарен, а код возврата о результате не говорит: при занятых другими объектах
        # остальные всё равно захватываются, иногда с кодом 0. Итог — по строкам журнала.
        $lockLines = @()
        if (Test-Path -LiteralPath $lockLog -PathType Leaf) {
            $lockLines = @([IO.File]::ReadAllLines($lockLog) | ForEach-Object { $_.Trim() })
        }
        $lockedByOther = @($lockLines | Where-Object { $_ -match '^Объект захвачен для редактирования другим пользователем:' } |
            ForEach-Object { $_ -replace '^Объект захвачен для редактирования другим пользователем:\s*', '' })
        $lockedByMe = @($lockLines | Where-Object { $_ -match '^Объект захвачен для редактирования:' } |
            ForEach-Object { $_ -replace '^Объект захвачен для редактирования:\s*', '' })
        if ($lockedByOther.Count -gt 0 -or $rc -ne 0) {
            if ($lockedByOther.Count -gt 0) {
                Write-Host "[ERROR] $($lockedByOther.Count) object(s) are locked by other users:"
                $lockedByOther | ForEach-Object { Write-Host "  $_" }
            }
            else {
                Write-Host "[ERROR] Lock failed (rc=$rc), see $lockLog"
            }
            if ($lockedByMe.Count -gt 0) {
                Write-Host "Locked by you in this run ($($lockedByMe.Count)): $($lockedByMe -join ', ')"
                Write-Host 'Rerun -Lock when the objects are released, or release yours with -Unlock.'
            }
            exit $(if ($rc -ne 0) { $rc } else { 2 })
        }

        # Хранилище не должно уйти вперёд базы: иначе загрузка затрёт чужие изменения захваченных объектов.
        Write-Host 'Checking locked objects against the base'
        $check = Join-Path ([IO.Path]::GetTempPath()) ("conf-repository-" + [IO.Path]::GetRandomFileName())
        New-Item -ItemType Directory -Path $check | Out-Null
        try {
            $namesFile = Join-Path $logs 'conf-repository-dump.txt'
            [IO.File]::WriteAllLines($namesFile, [string[]]$lockNames, (New-Object Text.UTF8Encoding $true))
            $rc = Invoke-Designer -Designer $designer -Log (Join-Path $logs 'conf-repository-check.log') -Arguments (
                $designerArguments + @('/DumpConfigToFiles', $check, '-listFile', $namesFile))
            if ($rc -ne 0) {
                Write-Host '[WARN] Partial dump failed: check against the base skipped.'
            }
            else {
                $dumped = @(Get-ChildItem -LiteralPath $check -Recurse -File | Where-Object Name -NE 'ConfigDumpInfo.xml')
                if ($dumped.Count -eq 0) {
                    Write-Host '[WARN] Partial dump is empty: check against the base skipped.'
                }
                # Расхождение — файл хранилища отличается и от базы, и от рабочего дерева
                # (совпадение с рабочим деревом — изменения ветки уже помещены).
                $diverged = New-Object Collections.Generic.List[string]
                foreach ($file in $dumped) {
                    $relative = $file.FullName.Substring($check.Length + 1).Replace('\', '/')
                    $repositoryText = ConvertTo-ComparableText ([IO.File]::ReadAllBytes($file.FullName))
                    $baseBytes = Get-GitBlobBytes -Repository $worktree -Commit $Base -Path "conf/$relative"
                    if ($null -ne $baseBytes -and (ConvertTo-ComparableText $baseBytes) -eq $repositoryText) {
                        continue
                    }
                    $current = Join-Path $source ($relative -replace '/', '\')
                    if ((Test-Path -LiteralPath $current -PathType Leaf) -and
                        (ConvertTo-ComparableText ([IO.File]::ReadAllBytes($current))) -eq $repositoryText) {
                        continue
                    }
                    $diverged.Add($relative)
                }
                if ($diverged.Count -gt 0) {
                    Write-Host "[ERROR] Repository differs from the base $($Base.Substring(0, 8)) in $($diverged.Count) file(s) of locked objects:"
                    $diverged | Select-Object -First 50 | ForEach-Object { Write-Host "  $_" }
                    Write-Host 'Objects stay locked. Dump the repository (conf-dump.ps1 -Commit), merge your changes and rerun, or -Unlock.'
                    exit 2
                }
                if ($dumped.Count -gt 0) {
                    Write-Host '[OK] Locked objects match the base or the working tree'
                }
            }
        }
        finally {
            Remove-Item -LiteralPath $check -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    if ($Load) {
        if ($deleted.Count -gt 0 -and -not $Force) {
            Write-Host '[ERROR] Deleted objects are not removed by partial load. Delete them in Designer, then rerun -Load with -Force.'
            exit 2
        }
        Write-Host "Loading $($loadFiles.Count) file(s) from $source"
        $rc = Invoke-Designer -Designer $designer -Log (Join-Path $logs 'conf-repository-load.log') -Arguments (
            $designerArguments + $repositoryArguments + @('/LoadConfigFromFiles', $source, '-listFile', $filesFile, '-partial', '-updateConfigDumpInfo'))
        if ($rc -ne 0) { exit $rc }
        Write-Host '[OK] Loaded'
    }

    if ($Commit) {
        if ([string]::IsNullOrWhiteSpace($Comment)) {
            $subjects = @(Invoke-Git -C $worktree log --reverse --format=%s "$Base..HEAD" -- conf | Where-Object { $_ -notmatch '^Выгрузка ' })
            $Comment = $subjects -join '; '
        }
        if ([string]::IsNullOrWhiteSpace($Comment)) {
            Write-Host '[ERROR] No commit comment: pass -Comment.'
            exit 1
        }
        Write-Host "Committing $($commitNames.Count) object(s): $Comment"
        $commitArguments = @('/ConfigurationRepositoryCommit', '-objects', $commitFile, '-comment', $Comment)
        if ($KeepLocked) {
            $commitArguments += '-keepLocked'
        }
        if ($deleted.Count -gt 0) {
            # Удалённые объекты: платформа очищает ссылки на них вместо ошибки помещения.
            $commitArguments += '-force'
        }
        $rc = Invoke-Designer -Designer $designer -Log (Join-Path $logs 'conf-repository-commit.log') -Arguments (
            $designerArguments + $repositoryArguments + $commitArguments)
        if ($rc -ne 0) { exit $rc }
        Write-Host '[OK] Committed to the repository'
    }

    if ($Unlock) {
        Write-Host "Unlocking $($lockNames.Count) object(s)"
        $unlockArguments = @('/ConfigurationRepositoryUnlock', '-objects', $lockFile)
        if ($Force) {
            $unlockArguments += '-force'
        }
        $rc = Invoke-Designer -Designer $designer -Log (Join-Path $logs 'conf-repository-unlock.log') -Arguments (
            $designerArguments + $repositoryArguments + $unlockArguments)
        if ($rc -ne 0) { exit $rc }
        Write-Host '[OK] Unlocked'
    }
}
finally {
    [Console]::OutputEncoding = $previousOutputEncoding
}
