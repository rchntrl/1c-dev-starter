#!/bin/sh
# Выводит файлы из закрытых для основной ветки каталогов, которые коммиты
# диапазона добавляют или изменяют. README.md каталогов не учитываются.
#
# Использование: sh .githooks/protected-files.sh <аргументы git log для диапазона>
# Каталоги берутся из .githooks/protected-paths (по одному на строку, # — комментарий);
# без этого файла — extensions/ и external/.

list="$(dirname "$0")/protected-paths"

if [ -f "$list" ]; then
	dirs=$(sed -e 's/#.*//' -e 's/[[:space:]]//g' "$list" | grep -v '^$')
else
	dirs="extensions/
external/"
fi

[ -z "$dirs" ] && exit 0

set -- "$@" --
for dir in $dirs; do
	case "$dir" in */) ;; *) dir="$dir/" ;; esac
	set -- "$@" "$dir" ":(exclude)${dir}README.md"
done

git -c core.quotepath=off log --format= --name-only --diff-filter=ACMRT "$@" | sort -u
