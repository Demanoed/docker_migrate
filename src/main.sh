#!/usr/bin/env bash
# docker_migrate_perfect.sh — миграция Docker-контейнеров (исходный сервер / восстановление)
#
# Требования: bash >= 4.0 (declare -A, mapfile)
# macOS: brew install bash && /usr/local/bin/bash docker_migrate_perfect.sh
#
# Возможности:
# 1. Автопроверка и установка зависимостей (docker / jq / python3 / tar / gzip / curl / openssl)
# 2. Выбор контейнеров (одиночные / группы docker compose)
# 3. Упаковка: образы, тома, bind-монтирования, Compose (если доступен)
# 4. Генерация manifest.json и restore.sh
# 5. Шифрует пакет, сохраняет путь к архиву и .meta с ключами; HTTP-раздача — отдельный пункт меню
# 6. Упаковка .enc+.meta+.plan в один архив; очистка только артефактов скрипта
#
# Исходники: файл собирается ./build.sh из src/; правьте модули в src/, затем пересоберите.
#
# Переменные окружения:
# PORT=8080             порт HTTP-раздачи (при занятости ищется следующий)
# ADVERTISE_HOST=IP     хост/IP в ссылке скачивания (иначе автоопределение)
# RESTORE_KEEP=1        после восстановления сохранить скачанные файлы
# RESTORE_CLEAN_ALL=1   при ошибке восстановления всё равно удалить файлы
# RESTORE_BASE=/path    каталог восстановления на новом сервере
# RESTORE_ROLLBACK_BASE=/path каталог материалов отката (по умолчанию ~/.docker_migrate_rollback)
# DOCKER_MIGRATE_SNAPSHOT=auto|always|never политика снимка RW-слоя контейнера
# DOCKER_MIGRATE_STATE_DIR=/path каталог состояния (last_package, serve.state), по умолчанию ~/.docker_migrate
#
# Параметры:
# --no-stop             бэкап без остановки (риск рассинхрона, осторожно с БД)
# --include=name1,name2 только указанные контейнеры
# --serve / --serve-stop отдельно запустить/остановить раздачу
# --restore-offline=PATH офлайн-восстановление из .enc/.meta
# --export-package      упаковать .enc+.meta+.plan в один архив
# --cleanup             удалить только артефакты docker_migrate
# --workdir=PATH        временные файлы backup (можно отдельный диск)
# --output=PATH         каталог итогового .enc/.meta/.plan

if [[ -z "${BASH_VERSINFO[0]:-}" ]] || ((BASH_VERSINFO[0] < 4)); then
  echo "[ERR] Нужен bash >= 4.0, сейчас: ${BASH_VERSION:-unknown}" >&2
  echo "[ERR] На macOS: brew install bash && /usr/local/bin/bash docker_migrate_perfect.sh" >&2
  exit 1
fi

set -euo pipefail
umask 077

SCRIPT_VERSION="2.7.0"
BUNDLE_ENCRYPTION_SCHEME="aes-256-ctr-hmac-sha256-v1"
declare -a IDS=()
declare -a RUNS=()
declare -a STOPPED_ON_BACKUP=()
declare -a BACKUP_FAILURES=()
declare -a TEMP_IMAGES=()

# @include lib/colors.sh

# @include lib/common.sh

# @include lib/log.sh

# @include lib/screen.sh

# @include lib/errors.sh

# @include lib/ui.sh

# @include lib/system.sh

# @include lib/progress.sh

# @include lib/paths.sh

# @include lib/containers.sh

# @include lib/crypto.sh

# @include lib/bundle.sh

# @include lib/plan.sh

# @include lib/preflight.sh

# @include lib/decisions.sh

# @include lib/package_state.sh

# @include backup/http.sh

# @include backup/capture.sh

# @include backup/serve_ctl.sh

# @include backup/package_ops.sh

# @include templates.sh

# @include restore/client.sh

# @include diagnose.sh

# @include entry.sh

# @include backup/flow/10-setup.sh

# @include backup/flow/20-select.sh

# @include backup/flow/30-metadata.sh

# @include backup/flow/40-snapshot.sh

# @include backup/flow/50-package.sh

# @include backup/flow/60-finish.sh