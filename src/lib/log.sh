# журнал выполнения：общий для главного скрипта и сгенерированного restore。
#
# на экране показываются только этапы、прогресс、предупреждения и итоговый результат；детали каждого шага、Выполняемая команда и её полный
# Весь вывод пишется в лог-файл。После успеха лог удаляется автоматически，При сбое сохранить и указать путь в результате，
# удобно для обратной связи пользователя。дочерний скрипт（restore.sh、скрипт восстановления одного контейнера）Наследовать от родителя через переменные окружения
# файл журнала，Завершение — у процесса, создавшего лог。
#
# DOCKER_MIGRATE_VERBOSE=1（ или  --verbose） время ，Детали одновременно выводятся на экран。
# DOCKER_MIGRATE_LOG_DIR можно указать каталог журнала，по умолчанию ~/docker_migrate_logs。

# Скрыть чувствительные данные перед записью в лог：Ключ в ссылке миграции，а также -e/--env переданный или вида
# *PASSWORD=*、*TOKEN=* значения переменных окружения（В конфиге контейнера часто пароль БД）。
log_redact() {
  sed -E \
    -e 's/((secret|iv|mac)=)[0-9A-Fa-f]+/\1***/g' \
    -e 's/((^|[[:space:]])(-e|--env)[[:space:]]+[A-Za-z_][A-Za-z0-9_]*=)[^[:space:]]*/\1***/g' \
    -e 's/(--env=[A-Za-z_][A-Za-z0-9_]*=)[^[:space:]]*/\1***/g' \
    -e 's/([A-Za-z0-9_]*(PASS|PASSWD|PASSWORD|SECRET|TOKEN|KEY|CREDENTIAL|pass|password|secret|token)[A-Za-z0-9_]*=)[^[:space:]"&]*/\1***/g'
}

log_timestamp() {
  date '+%H:%M:%S'
}

# добавить строку в журнал（не показывать на экране）。
log_line() {
  [[ -n "${DM_LOG_FILE:-}" ]] || return 0
  printf '[%s] %s\n' "$(log_timestamp)" "$*" | log_redact >>"$DM_LOG_FILE" 2>/dev/null || true
}

# детальная информация：всегда писать в журнал，--verbose Также показывать на экране。
detail() {
  log_line "$*"
  if [[ "${DOCKER_MIGRATE_VERBOSE:-0}" == "1" ]]; then
    screen_clear_line
    printf '    %s\n' "$*" >&2
  fi
}

# выполнение команды，Записывать stdout и stderr в лог, а не отбрасывать；Без лога — тишина。
# При сбое команды записать код выхода，Причина сбоя таким образом задокументирована。
dm_quiet() {
  local rc=0
  if [[ -z "${DM_LOG_FILE:-}" ]]; then
    "$@" >/dev/null 2>&1 || rc=$?
    return "$rc"
  fi
  log_line "\$ $*"
  "$@" >>"$DM_LOG_FILE" 2>&1 || rc=$?
  ((rc == 0)) || log_line "  → код выхода ${rc}"
  return "$rc"
}

# В лог записывать только stderr，stdout возвращается вызывающей стороне как обычно（Для команд, где нужно перехватить вывод）。
dm_logged() {
  local rc=0
  if [[ -z "${DM_LOG_FILE:-}" ]]; then
    "$@" 2>/dev/null || rc=$?
    return "$rc"
  fi
  log_line "\$ $*"
  "$@" 2>>"$DM_LOG_FILE" || rc=$?
  ((rc == 0)) || log_line "  → код выхода ${rc}"
  return "$rc"
}

# Сведения об окружении в начале лога：Версия и ресурсы, чаще всего нужные при обращении в поддержку。
log_environment() {
  local kind="$1"
  shift
  printf '===== Docker Migrate %s · %s · %s =====\n' "${SCRIPT_VERSION:-unknown}" "$kind" "$(date '+%Y-%m-%d %H:%M:%S %z')"
  printf 'параметр：%s\n' "$*"
  printf 'система：%s\n' "$(uname -srm 2>/dev/null || echo unknown)"
  if [[ -r /etc/os-release ]]; then
    printf 'дистрибутив：%s\n' "$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-${NAME:-unknown}}")"
  fi
  printf 'bash：%s\n' "${BASH_VERSION:-unknown}"
  printf 'пользователь：uid=%s\n' "$(id -u 2>/dev/null || echo unknown)"
  printf 'Docker：%s\n' "$(docker version --format 'client {{.Client.Version}} / server {{.Server.Version}}' 2>&1 | head -n1)"
  printf 'Docker хранилище：%s\n' "$(docker info --format '{{.Driver}} · {{.DockerRootDir}} · cgroup {{.CgroupVersion}}' 2>&1 | head -n1)"
  printf 'Compose：%s\n' "$({ docker compose version --short 2>/dev/null || docker-compose version --short 2>/dev/null || echo 'не установлено'; } | head -n1)"
  printf 'утилита：jq %s · python3 %s · openssl %s\n' \
    "$(jq --version 2>/dev/null || echo 'не установлено')" \
    "$(python3 --version 2>/dev/null | awk '{print $2}' || true)" \
    "$(openssl version 2>/dev/null | awk '{print $2}' || true)"
  printf 'диск：\n'
  df -h "$PWD" "$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || echo /)" 2>/dev/null | sed 's/^/  /' || true
  printf '%s\n' '=================================================='
}

# создать файл журнала；Если дочерний процесс унаследовал лог от родителя — использовать его。
log_init() {
  local kind="$1" dir
  shift
  if [[ -n "${DM_LOG_FILE:-}" && -f "${DM_LOG_FILE}" ]]; then
    return 0
  fi
  dir="${DOCKER_MIGRATE_LOG_DIR:-${HOME:-/tmp}/docker_migrate_logs}"
  if ! mkdir -p "$dir" 2>/dev/null; then
    dir="${TMPDIR:-/tmp}"
  fi
  chmod 700 "$dir" 2>/dev/null || true
  DM_LOG_FILE="${dir}/${kind}-$(date +%Y%m%d-%H%M%S)-$$.log"
  if ! : >"$DM_LOG_FILE" 2>/dev/null; then
    DM_LOG_FILE=""
    return 0
  fi
  chmod 600 "$DM_LOG_FILE" 2>/dev/null || true
  DM_LOG_OWNER="$$"
  DM_REASON_FILE="${DM_LOG_FILE%.log}.reason"
  DM_WARN_FILE="${DM_LOG_FILE%.log}.warnings"
  DM_TIMING_FILE="${DM_LOG_FILE%.log}.timings"
  : >"$DM_REASON_FILE" 2>/dev/null || true
  : >"$DM_WARN_FILE" 2>/dev/null || true
  : >"$DM_TIMING_FILE" 2>/dev/null || true
  export DM_LOG_FILE DM_LOG_OWNER DM_REASON_FILE DM_WARN_FILE DM_TIMING_FILE
  log_environment "$kind" "$@" 2>&1 | log_redact >>"$DM_LOG_FILE" 2>/dev/null || true
}

# Процесс, создавший лог, вызывает при завершении：При успехе удалить лог и связанные файлы，при сбое сохранить。
log_finish() {
  local success="$1"
  [[ -n "${DM_LOG_FILE:-}" && "${DM_LOG_OWNER:-}" == "$$" ]] || return 0
  # DOCKER_MIGRATE_KEEP_LOG=1 При успехе лог тоже сохранять，удобно для отладки и тестирования。
  [[ "${DOCKER_MIGRATE_KEEP_LOG:-0}" != "1" ]] || success=0
  if [[ "$success" == "1" ]]; then
    rm -f "$DM_LOG_FILE" "${DM_REASON_FILE:-}" "${DM_WARN_FILE:-}" "${DM_TIMING_FILE:-}" 2>/dev/null || true
    rmdir "$(dirname "$DM_LOG_FILE")" 2>/dev/null || true
  else
    rm -f "${DM_WARN_FILE:-}" "${DM_TIMING_FILE:-}" 2>/dev/null || true
  fi
}

# Записать причину сбоя и рекомендации；сохранять только первую，обычно это и есть корневая причина。
fail_reason() {
  local reason="$1" hint="${2:-}"
  log_line "причина сбоя：${reason}${hint:+（совет：${hint}）}"
  [[ -n "${DM_REASON_FILE:-}" ]] || return 0
  if [[ ! -s "$DM_REASON_FILE" ]]; then
    printf '%s\t%s\n' "$reason" "$hint" >"$DM_REASON_FILE" 2>/dev/null || true
  fi
}

# Прочитать зафиксированную причину сбоя，вывод“причина<TAB>совет”。
fail_reason_read() {
  [[ -n "${DM_REASON_FILE:-}" && -s "$DM_REASON_FILE" ]] || return 1
  head -n1 "$DM_REASON_FILE"
}
