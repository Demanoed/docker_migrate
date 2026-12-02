#!/usr/bin/env bash
set -euo pipefail
umask 077

BUNDLE_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$BUNDLE_DIR"

# @include lib/colors.sh

# @include lib/common.sh

# @include lib/log.sh

# @include lib/screen.sh

# @include lib/errors.sh

# @include lib/progress.sh

# @include lib/paths.sh

# @include lib/bundle.sh

# @include lib/containers.sh

# @include lib/preflight.sh

# @include lib/decisions.sh

# детали пишутся в журнал（--verbose также показывать при）；Откат и процессы, которые должен видеть пользователь warn。
say() { detail "$*"; }
warn() {
  log_line "$*"
  screen_clear_line
  printf '    %s\n' "$*" >&2
}

# Номер этапа restore-скрипта：При вызове из главного скрипта — сразу после загрузки、после проверки（всего 8 шаг），
# При ручном запуске в каталоге пакета миграции из 1 старт（всего 5 шаг）。
restore_stage() {
  stage_begin "$((${DM_STAGE_OFFSET:-0} + $1))" "${DM_STAGE_TOTAL:-5}" "$2"
}

log_init restore-manual
export DM_SUMMARY_ARMED=1

restore_load_images() {
  local archive="$1" count_file="${2:-}"
  progress_meter "$count_file" <"$archive" | dm_quiet docker load
}
