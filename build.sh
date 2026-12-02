#!/usr/bin/env bash
# Объединяет модули из src/ в один публикуемый скрипт docker_migrate_perfect.sh.
#
# Одиночная строка `# @include относительный_путь` заменяется содержимым файла (относительно src/);
# вложенность и heredoc-шаблоны поддерживаются — сгенерированный restore.sh переиспользует общие функции.
#
# Использование:
#   ./build.sh           Пересобрать docker_migrate_perfect.sh
#   ./build.sh --check   Проверить, что опубликованный файл совпадает с src/ (для CI)
#
# Нужен только bash 3.2+ (в том числе на macOS).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_DIR="${ROOT_DIR}/src"
OUTPUT="${ROOT_DIR}/docker_migrate_perfect.sh"
INCLUDE_STACK=" "

expand() {
  local rel="$1" path line target
  path="${SRC_DIR}/${rel}"
  if [[ ! -f "$path" ]]; then
    echo "build.sh: не найден включаемый файл: src/${rel}" >&2
    return 1
  fi
  case "$INCLUDE_STACK" in
    *" ${rel} "*)
      echo "build.sh: обнаружена циклическая ссылка: src/${rel}" >&2
      return 1
      ;;
  esac
  INCLUDE_STACK="${INCLUDE_STACK}${rel} "
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" == "# @include "* ]]; then
      target="${line#\# @include }"
      expand "$target" || return 1
    else
      printf '%s\n' "$line"
    fi
  done <"$path"
  INCLUDE_STACK="${INCLUDE_STACK% "${rel}" }"
  INCLUDE_STACK="${INCLUDE_STACK} "
}

generated="$(mktemp "${TMPDIR:-/tmp}/docker_migrate_build.XXXXXX")"
trap 'rm -f "$generated"' EXIT
expand main.sh >"$generated"

if [[ "${1:-}" == "--check" ]]; then
  if ! cmp -s "$generated" "$OUTPUT"; then
    echo "docker_migrate_perfect.sh не совпадает с src/, выполните ./build.sh и закоммитьте:" >&2
    diff -u "$OUTPUT" "$generated" | head -n 40 >&2 || true
    exit 1
  fi
  echo "docker_migrate_perfect.sh совпадает с src/"
  exit 0
fi

cp "$generated" "$OUTPUT"
chmod +x "$OUTPUT"
echo "Собран docker_migrate_perfect.sh ($(wc -l <"$OUTPUT" | tr -d ' ') строк)"