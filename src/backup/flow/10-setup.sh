#####################################
# проверка зависимостей / установка
#####################################
log_init backup "${ORIGINAL_ARGS[@]}"

# Выход до готовности lock и процесса очистки：При сбое сохранить лог и сказать, где он лежит。
backup_early_exit() {
  local rc="$1"
  trap - EXIT
  if ((rc == 0)); then
    log_finish 1
  else
    stage_fail
    [[ -z "${DM_LOG_FILE:-}" ]] || printf 'журнал：%s\n' "$DM_LOG_FILE" >&2
  fi
  exit "$rc"
}
trap 'backup_early_exit $?' EXIT

stage_begin 1 7 "проверка окружения"
PKGMGR="$(pm_detect)"

case "$PKGMGR" in
  apt)
    need_bin curl curl
    need_bin jq jq
    try_optional_bin python3 python3
    need_bin tar tar
    need_bin find findutils
    need_bin gzip gzip
    try_optional_bin pigz pigz
    need_bin openssl openssl
    need_bin docker docker.io
    ;;
  yum | dnf)
    need_bin curl curl
    need_bin jq jq
    try_optional_bin python3 python3
    need_bin tar tar
    need_bin find findutils
    need_bin gzip gzip
    try_optional_bin pigz pigz
    need_bin openssl openssl
    if ! command -v docker >/dev/null 2>&1; then
      pm_install "$PKGMGR" docker || pm_install "$PKGMGR" docker-ce || true
    fi
    ;;
  zypper)
    need_bin curl curl
    need_bin jq jq
    try_optional_bin python3 python3
    need_bin tar tar
    need_bin find findutils
    need_bin gzip gzip
    try_optional_bin pigz pigz
    need_bin openssl openssl
    need_bin docker docker
    ;;
  apk)
    need_bin curl curl
    need_bin jq jq
    try_optional_bin python3 python3
    need_bin tar tar
    need_bin find findutils
    need_bin gzip gzip
    try_optional_bin pigz pigz
    need_bin openssl openssl
    need_bin docker docker
    ;;
  none)
    for required_bin in curl jq tar find gzip openssl docker; do
      if ! command -v "$required_bin" >/dev/null 2>&1; then
        error_user "нет команды ${required_bin}，и нет доступного менеджера пакетов" "установите вручную ${required_bin} затем повторите"
        exit 1
      fi
    done
    ;;
esac
ensure_docker_running

#####################################
# разбор параметров
#####################################
NO_STOP=0
INCLUDE_LIST=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --backup) shift ;;
    --verbose | -v) shift ;;
    --no-stop)
      NO_STOP=1
      shift
      ;;
    --include=*)
      INCLUDE_LIST="${1#*=}"
      shift
      ;;
    --include)
      shift
      INCLUDE_LIST="${1:-}"
      [[ $# -gt 0 ]] && shift || true
      ;;
    --workdir=*)
      DOCKER_MIGRATE_WORKDIR="${1#*=}"
      shift
      ;;
    --workdir)
      shift
      DOCKER_MIGRATE_WORKDIR="${1:-}"
      [[ $# -gt 0 ]] && shift || true
      ;;
    --output=* | --bundle-root=*)
      DOCKER_MIGRATE_BUNDLE_ROOT="${1#*=}"
      shift
      ;;
    --output | --bundle-root)
      shift
      DOCKER_MIGRATE_BUNDLE_ROOT="${1:-}"
      [[ $# -gt 0 ]] && shift || true
      ;;
    -h | --help)
      show_help
      exit 0
      ;;
    *)
      error_user "неизвестный параметр：$1" "работа --help посмотреть доступные параметры"
      exit 1
      ;;
  esac
done

#####################################
# Каталоги: временные файлы (WORKDIR) и итоговый пакет (BUNDLE_ROOT) — можно на разных дисках
#####################################
DEFAULT_PORT="${PORT:-8080}"
PORT="$(pick_free_port "$DEFAULT_PORT")"

_default_workdir="$(pwd)"
if [[ "${EUID:-$(id -u)}" -eq 0 && "$_default_workdir" == /home/* ]]; then
  _default_workdir="/root/docker_migrate_work"
fi
[[ -n "${DOCKER_MIGRATE_WORKDIR:-}" ]] || DOCKER_MIGRATE_WORKDIR=""
[[ -n "${DOCKER_MIGRATE_BUNDLE_ROOT:-}" ]] || DOCKER_MIGRATE_BUNDLE_ROOT=""

if [[ -z "${DOCKER_MIGRATE_WORKDIR}" || -z "${DOCKER_MIGRATE_BUNDLE_ROOT}" ]]; then
  if [[ -t 0 || -r /dev/tty ]]; then
    printf '\n'
    printf 'На сервере может быть несколько дисков — выберите, куда писать данные.\n'
    printf 'Временные файлы (тома, образы, сжатие) и итоговый .enc могут быть на разных дисках.\n\n'
    dm_print_disk_menu
    printf '\n'
    if [[ -z "${DOCKER_MIGRATE_WORKDIR}" ]]; then
      WORKDIR="$(dm_prompt_storage_path \
        "Временный каталог [Enter=${_default_workdir}]: " \
        "$_default_workdir" \
        "docker_migrate_work")" || exit 1
      DOCKER_MIGRATE_WORKDIR="$WORKDIR"
    fi
    if [[ -z "${DOCKER_MIGRATE_BUNDLE_ROOT}" ]]; then
      _default_output="${DOCKER_MIGRATE_WORKDIR}/bundle"
      BUNDLE_ROOT="$(dm_prompt_storage_path \
        "Каталог итогового пакета .enc/.meta/.plan [Enter=${_default_output}]: " \
        "$_default_output" \
        "docker_migrate_bundle")" || exit 1
      DOCKER_MIGRATE_BUNDLE_ROOT="$BUNDLE_ROOT"
    fi
  fi
fi

WORKDIR="${DOCKER_MIGRATE_WORKDIR:-$_default_workdir}"
# Root в чужом /home/... — не держим workdir там, если путь всё ещё «сырой» pwd.
if [[ -z "${DOCKER_MIGRATE_WORKDIR:-}" && "${EUID:-$(id -u)}" -eq 0 && "$WORKDIR" == /home/* ]]; then
  WORKDIR="/root/docker_migrate_work"
  warn_user "Запуск от root из /home — временный каталог: ${WORKDIR}"
fi
BUNDLE_ROOT="${DOCKER_MIGRATE_BUNDLE_ROOT:-${WORKDIR}/bundle}"

mkdir -p "$WORKDIR" "$BUNDLE_ROOT" || {
  error_user "Не удалось создать WORKDIR/BUNDLE_ROOT" "WORKDIR=${WORKDIR} BUNDLE_ROOT=${BUNDLE_ROOT}"
  exit 1
}
WORKDIR="$(cd "$WORKDIR" && pwd -P)"
BUNDLE_ROOT="$(cd "$BUNDLE_ROOT" && pwd -P)"
export DOCKER_MIGRATE_WORKDIR="$WORKDIR"
export DOCKER_MIGRATE_BUNDLE_ROOT="$BUNDLE_ROOT"

if ! ensure_free_space "$WORKDIR" $((2 * 1024 * 1024 * 1024)) "временные файлы миграции"; then
  warn_user "На диске временного каталога мало места (<2GiB свободно): ${WORKDIR} — лучше выбрать другой диск"
fi
if [[ "$(df -Pk "$WORKDIR" 2>/dev/null | awk 'NR==2{print $1}')" != "$(df -Pk "$BUNDLE_ROOT" 2>/dev/null | awk 'NR==2{print $1}')" ]]; then
  detail "временные файлы и итоговый пакет на разных устройствах：tmp=$(df -Pk "$WORKDIR" 2>/dev/null | awk 'NR==2{print $1}') → out=$(df -Pk "$BUNDLE_ROOT" 2>/dev/null | awk 'NR==2{print $1}')"
fi

STAMP="$(date +%Y%m%d-%H%M%S)"
RID="$(head -c 12 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 10)"
# Промежуточные данные на WORKDIR (часто большой диск); .enc/.meta/.plan — в BUNDLE_ROOT.
BUNDLE="${WORKDIR}/${RID}"
mkdir -p "${BUNDLE}"/{runs,volumes,binds,compose,meta,networks}
detail "временный каталог：${BUNDLE}"
detail "итоговый пакет будет в：${BUNDLE_ROOT}"

#####################################
# блокировка при параллельном доступе：Чтобы два экземпляра на одной машине не мешали друг другу
#####################################
LOCK_BASE="${DOCKER_MIGRATE_LOCK_BASE:-${HOME:-${WORKDIR}}/.docker_migrate_locks}"
mkdir -p "$LOCK_BASE"
chmod 700 "$LOCK_BASE" 2>/dev/null || true
LOCKFILE="${LOCK_BASE}/migration.lock"
LOCK_METHOD="mkdir"
LOCKDIR="${LOCKFILE}.d"
if command -v flock >/dev/null 2>&1; then
  LOCK_METHOD="flock"
  exec 200>"$LOCKFILE"
  if ! flock -n 200 2>/dev/null; then
    error_user "на этой машине уже идёт другая миграция" "Дождитесь завершения и повторите"
    exit 1
  fi
elif ! mkdir "$LOCKDIR" 2>/dev/null; then
  error_user "на этой машине уже идёт другая миграция" "После подтверждения отсутствия других задач，удалить ${LOCKDIR} повторите снова"
  exit 1
fi

SHPID=""
CLEANUP_DONE=0
SOURCE_TASK_STARTED_AT=$SECONDS
SOURCE_PACKAGE_READY=0
SOURCE_TRANSFER_PUBLISHED=0
SOURCE_RESTORE_EXPECTED=0
SOURCE_RESTORED_COUNT=0
HTTP_WAS_STARTED=0
HTTP_EXIT_UNEXPECTED=0
HTTP_DIAGNOSTICS_SHOWN=0
PRESERVE_PACKAGE="${PRESERVE_PACKAGE:-0}"
HTTP_CLEANUP_STATUS="не запускался"
CLEANUP_STATUS="не выполнено"

cleanup_http() {
  if ((HTTP_WAS_STARTED == 0)); then
    HTTP_CLEANUP_STATUS="не запускался"
    return 0
  fi
  if ((HTTP_EXIT_UNEXPECTED == 1)); then
    SHPID=""
    HTTP_CLEANUP_STATUS="аварийное завершение"
    return 1
  fi
  if [[ -n "${SHPID:-}" ]] && kill -0 "${SHPID}" 2>/dev/null; then
    if ! kill "${SHPID}" 2>/dev/null; then
      if kill -0 "${SHPID}" 2>/dev/null; then
        HTTP_EXIT_UNEXPECTED=1
        HTTP_CLEANUP_STATUS="не удалось остановить，проверьте процесс вручную ${SHPID}"
        return 1
      fi
    else
      wait "${SHPID}" 2>/dev/null || true
    fi
  fi
  SHPID=""
  HTTP_CLEANUP_STATUS="остановлен"
}

hard_clean() {
  local preserve_http_log="${1:-0}" failed=0
  cleanup_snapshot_images || failed=1
  [[ -z "${BUNDLE:-}" ]] || rm -rf "${BUNDLE}" 2>/dev/null || failed=1
  [[ -z "${SINGLE_TAR_PATH:-}" ]] || rm -f "${SINGLE_TAR_PATH}" 2>/dev/null || failed=1
  [[ -z "${ENCRYPTED_PARTIAL_PATH:-}" ]] || rm -f "${ENCRYPTED_PARTIAL_PATH}" 2>/dev/null || failed=1
  if [[ "${PRESERVE_PACKAGE:-0}" != "1" ]]; then
    [[ -z "${ENCRYPTED_TAR_PATH:-}" ]] || rm -f "${ENCRYPTED_TAR_PATH}" 2>/dev/null || failed=1
    [[ -z "${PLAN_PATH:-}" ]] || rm -f "${PLAN_PATH}" 2>/dev/null || failed=1
    if [[ -n "${ENCRYPTED_TAR_PATH:-}" ]]; then
      rm -f "$(dm_meta_path_for_archive "$ENCRYPTED_TAR_PATH" 2>/dev/null || true)" 2>/dev/null || true
    fi
  fi
  [[ -z "${BUNDLE_ROOT:-}" ]] || rm -rf "${BUNDLE_ROOT}/_bb_http_serve" 2>/dev/null || failed=1
  [[ -z "${BUNDLE_ROOT:-}" ]] || rm -f "${BUNDLE_ROOT}/nc_http_response.http" 2>/dev/null || failed=1
  if [[ "$preserve_http_log" != "1" && -n "${HTTP_LOG:-}" ]]; then
    rm -f "$HTTP_LOG" 2>/dev/null || failed=1
  fi
  if ((failed == 0)); then
    if [[ "${PRESERVE_PACKAGE:-0}" == "1" ]]; then
      CLEANUP_STATUS="временные файлы удалены; зашифрованный пакет сохранён"
    else
      CLEANUP_STATUS="временные файлы миграции удалены"
    fi
  else
    CLEANUP_STATUS="часть временных файлов не удалена, проверьте вручную"
  fi
  return "$failed"
}

restart_source_containers() {
  if ((${#STOPPED_ON_BACKUP[@]} == 0)); then
    return 0
  fi
  local observed_total attempted
  attempted=${#STOPPED_ON_BACKUP[@]}
  observed_total=$((SOURCE_RESTORED_COUNT + attempted))
  if ((observed_total > SOURCE_RESTORE_EXPECTED)); then
    SOURCE_RESTORE_EXPECTED=$observed_total
  fi
  detail "Восстановить исходное состояние контейнеров на источнике（всего ${#STOPPED_ON_BACKUP[@]}  ）"
  local ok=0 fail=0 record n original_state current_state restore_ok
  local -a remaining=()
  for record in "${STOPPED_ON_BACKUP[@]}"; do
    IFS=$'\t' read -r n original_state <<<"$record"
    detail "восстановить состояние исходного контейнера：${n}（${original_state}）"
    current_state="$(docker inspect -f '{{.State.Status}}' "$n" 2>/dev/null || echo missing)"
    restore_ok=1
    case "$original_state" in
      paused)
        if [[ "$current_state" != "paused" ]]; then
          case "$current_state" in
            running | restarting) ;;
            *)
              run_with_activity "запуск контейнеров на исходном сервере：$n" \
                dm_quiet run_with_timeout 60 docker start "$n" || restore_ok=0
              ;;
          esac
          ((restore_ok == 0)) || dm_quiet docker pause "$n" || restore_ok=0
        fi
        ;;
      *)
        case "$current_state" in
          running | restarting) ;;
          paused) dm_quiet docker unpause "$n" || restore_ok=0 ;;
          *)
            run_with_activity "запуск контейнеров на исходном сервере：$n" \
              dm_quiet run_with_timeout 60 docker start "$n" || restore_ok=0
            ;;
        esac
        ;;
    esac
    if ((restore_ok == 1)); then
      detail "контейнеры на исходном сервере восстановлены：${n}"
      ok=$((ok + 1))
    else
      detail "не удалось восстановить исходный контейнер：${n}"
      fail=$((fail + 1))
      remaining+=("$record")
    fi
  done
  STOPPED_ON_BACKUP=("${remaining[@]}")
  SOURCE_RESTORED_COUNT=$((SOURCE_RESTORE_EXPECTED - ${#STOPPED_ON_BACKUP[@]}))
  if ((fail > 0)); then
    error_user " есть  ${fail} Исходных контейнеров не удалось вернуть в прежнее состояние run" \
      "выполнить немедленно docker ps -a проверка，и использовать docker start <имя контейнера> ручной запуск"
    return 1
  fi
  detail "контейнеры на исходном сервере восстановлены：${ok}/${attempted}"
}

graceful_exit() {
  local rc="${1:-0}" initial_rc status package_line source_line elapsed final_rc
  ((CLEANUP_DONE == 0)) || return "$rc"
  initial_rc="$rc"
  CLEANUP_DONE=1
  trap - EXIT INT TERM HUP
  if ! cleanup_http; then
    print_http_diagnostics_once "${HTTP_LOG:-}"
    ((rc != 0)) || rc=1
  fi
  if ! restart_source_containers; then
    ((rc != 0)) || rc=1
  fi
  # из ещё не восстановленных write-ahead записать результат вывода，Чтобы сигнал не попал между двумя присвоениями ledger
  # Дублирование счётчиков или меньше счётчиков при уже восстановленном состоянии。
  SOURCE_RESTORED_COUNT=$((SOURCE_RESTORE_EXPECTED - ${#STOPPED_ON_BACKUP[@]}))
  if ! run_with_activity "Очистить временные файлы и снимки на источнике" hard_clean "$HTTP_EXIT_UNEXPECTED"; then
    ((rc != 0)) || rc=1
  fi
  if [[ "$LOCK_METHOD" == "flock" ]]; then
    flock -u 200 2>/dev/null || true
  else
    rmdir "$LOCKDIR" 2>/dev/null || true
  fi

  if ((SOURCE_PACKAGE_READY == 1)) && [[ "${PRESERVE_PACKAGE:-0}" == "1" ]]; then
    package_line="зашифрованный пакет сохранён（сервер раздачи не запущен）"
  elif ((SOURCE_TRANSFER_PUBLISHED == 1)); then
    package_line="сгенерировано、Шифрование завершено, доступна загрузка"
  elif ((SOURCE_PACKAGE_READY == 1)); then
    package_line="Сформировано и зашифровано，Но публикация загрузки не удалась"
  else
    package_line="не завершено"
  fi
  if ((SOURCE_RESTORE_EXPECTED == 0)); then
    source_line="восстановление не требуется（Состояние исходных контейнеров в этот раз не менялось）"
  elif ((SOURCE_RESTORED_COUNT == SOURCE_RESTORE_EXPECTED)); then
    source_line="восстановлено ${SOURCE_RESTORED_COUNT}/${SOURCE_RESTORE_EXPECTED}"
  else
    source_line="восстановление неполное ${SOURCE_RESTORED_COUNT}/${SOURCE_RESTORE_EXPECTED}，немедленно проверьте вручную"
  fi
  final_rc="$rc"
  if ((rc == 0)) || {
    [[ "$initial_rc" == "129" || "$initial_rc" == "130" || "$initial_rc" == "143" ]] &&
      ((SOURCE_PACKAGE_READY == 1)) &&
      ((SOURCE_RESTORED_COUNT == SOURCE_RESTORE_EXPECTED)) &&
      {
        [[ "${PRESERVE_PACKAGE:-0}" == "1" ]] ||
        {
          ((SOURCE_TRANSFER_PUBLISHED == 1)) &&
          [[ "$HTTP_CLEANUP_STATUS" == "остановлен" ]] &&
          {
            [[ "$CLEANUP_STATUS" == "временные файлы миграции удалены" ]] ||
            [[ "$CLEANUP_STATUS" == "временные файлы удалены; зашифрованный пакет сохранён" ]]
          }
        }
      }
  }; then
    status="SUCCESS"
    final_rc=0
  elif [[ "$initial_rc" == "129" || "$initial_rc" == "130" || "$initial_rc" == "143" ]]; then
    status="INTERRUPTED"
  else
    status="FAILED"
  fi
  elapsed="$(format_elapsed "$((SECONDS - SOURCE_TASK_STARTED_AT))")"
  ((rc == 0)) || stage_fail
  print_source_result_summary "$status" "$package_line" "$HTTP_CLEANUP_STATUS" \
    "$source_line" "$CLEANUP_STATUS" "$elapsed"
  if [[ "$status" == "SUCCESS" ]]; then
    log_finish 1
  else
    log_finish 0
  fi
  exit "$final_rc"
}

# с момента получения блокировки，любой нормальный выход、При ошибке или сигнале восстановить исходные контейнеры и убрать временные пакеты。
trap 'graceful_exit $?' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
DM_SUMMARY_ARMED=1
stage_end "Docker $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo '?')"
