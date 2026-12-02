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

# цветной вывод：общий для главного скрипта и сгенерированного restore。
BLUE() { echo -e "\033[1;34m$*\033[0m"; }
YEL() { echo -e "\033[1;33m$*\033[0m"; }
RED() { echo -e "\033[1;31m$*\033[0m"; }
OK() { echo -e "\033[1;32m$*\033[0m"; }

# универсальные утилиты：общий для главного скрипта и сгенерированного restore。

run_with_timeout() {
  local seconds="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$seconds" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then
    gtimeout "$seconds" "$@"
  else
    "$@"
  fi
}

sha256_file() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$file" | awk '{print $NF}'
  else
    return 127
  fi
}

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

# вывод на экран：Поэтапный показ общего прогресса。общий для главного скрипта и сгенерированного restore。
#
# Каждый этап — одна строка на экране：Во время работы прогресс обновляет эту строку на месте，после завершения
# заменить на“✓ результат · длительность”。Предупреждения отдельной строкой и в итоговом результате；детали только в журнал。
# Информация этапа передаётся дочерним скриптам через переменные окружения，Чтобы строки прогресса имели общий префикс этапа。

screen_is_tty() {
  [[ -t 2 ]]
}

screen_clear_line() {
  screen_is_tty || return 0
  printf '\r\033[K' >&2
}

screen_color() {
  local code="$1"
  shift
  if screen_is_tty; then
    printf '\033[%sm%s\033[0m' "$code" "$*"
  else
    printf '%s' "$*"
  fi
}

# префикс текущего этапа，например“[5/7] сохранение образов”；Пусто, если не внутри какого-либо этапа。
stage_prefix() {
  [[ -n "${DM_STAGE_TITLE:-}" ]] || return 0
  printf '[%s/%s] %s' "${DM_STAGE_NUM:-?}" "${DM_STAGE_TOTAL:-?}" "$DM_STAGE_TITLE"
}

# начало строки прогресса：Префикс этапа плюс обрабатываемый объект。
stage_label() {
  local label="${1:-}" prefix
  prefix="$(stage_prefix)"
  # Если подшаг совпадает с этапом — не дублировать название。
  [[ "$label" != "${DM_STAGE_TITLE:-}" ]] || label=""
  if [[ -n "$prefix" && -n "$label" ]]; then
    printf '%s · %s' "$prefix" "$label"
  else
    printf '%s' "${prefix}${label}"
  fi
}

stage_begin() {
  DM_STAGE_NUM="$1"
  DM_STAGE_TOTAL="$2"
  DM_STAGE_TITLE="$3"
  DM_STAGE_STARTED=$SECONDS
  export DM_STAGE_NUM DM_STAGE_TOTAL DM_STAGE_TITLE
  log_line "===== [${DM_STAGE_NUM}/${DM_STAGE_TOTAL}] ${DM_STAGE_TITLE} ====="
  if screen_is_tty; then
    printf '\r%s\033[K' "$(stage_prefix) …" >&2
  else
    printf '%s\n' "$(stage_prefix)" >&2
  fi
}

# Внутри этапа — вопросы или меню，Сначала зафиксировать заголовок этапа целиком в строке。
stage_hold() {
  screen_is_tty || return 0
  [[ -n "${DM_STAGE_TITLE:-}" ]] || return 0
  printf '\r%s\033[K\n' "$(stage_prefix)" >&2
}

stage_record_timing() {
  local elapsed="$1"
  [[ -n "${DM_TIMING_FILE:-}" && -n "${DM_STAGE_TITLE:-}" ]] || return 0
  printf '%s\t%s\n' "$DM_STAGE_TITLE" "$elapsed" >>"$DM_TIMING_FILE" 2>/dev/null || true
}

stage_end() {
  local summary="${1:-}" elapsed
  [[ -n "${DM_STAGE_TITLE:-}" ]] || return 0
  elapsed=$((SECONDS - ${DM_STAGE_STARTED:-$SECONDS}))
  stage_record_timing "$elapsed"
  log_line "готово：$(stage_prefix)${summary:+ · ${summary}} · $(format_elapsed "$elapsed")"
  screen_clear_line
  printf '%s %s %s%s\n' "$(stage_prefix)" "$(screen_color '1;32' '✓')" \
    "${summary:+${summary} · }" "$(format_elapsed "$elapsed")" >&2
  DM_STAGE_TITLE=""
  export DM_STAGE_TITLE
}

stage_fail() {
  local elapsed
  [[ -n "${DM_STAGE_TITLE:-}" ]] || return 0
  elapsed=$((SECONDS - ${DM_STAGE_STARTED:-$SECONDS}))
  stage_record_timing "$elapsed"
  log_line "сбой：$(stage_prefix)"
  screen_clear_line
  printf '%s %s\n' "$(stage_prefix)" "$(screen_color '1;31' '✗')" >&2
  DM_FAILED_STAGE="$(stage_prefix)"
  export DM_FAILED_STAGE
  DM_STAGE_TITLE=""
  export DM_STAGE_TITLE
}

# предупреждение：отдельная строка на экране，запись в журнал，И сводка в итоговом результате。
warn_user() {
  log_line "предупреждение：$*"
  screen_clear_line
  printf '    %s %s\n' "$(screen_color '1;33' '!')" "$*" >&2
  if [[ -n "${DM_WARN_FILE:-}" ]]; then
    printf '%s\n' "$*" >>"$DM_WARN_FILE" 2>/dev/null || true
  fi
}

# ошибка：Записать в лог и зафиксировать как причину сбоя；Полный текст на экране даёт итоговый результат。
error_user() {
  local reason="$1" hint="${2:-}"
  fail_reason "$reason" "$hint"
  if [[ "${DM_SUMMARY_ARMED:-0}" != "1" ]]; then
    screen_clear_line
    printf '%s %s\n' "$(screen_color '1;31' '✗')" "$reason" >&2
    [[ -z "$hint" ]] || printf '  совет：%s\n' "$hint" >&2
  fi
}

# в итоговом результате“время этапов” и “предупреждение”часть。
print_stage_timings() {
  local title seconds line=""
  [[ -n "${DM_TIMING_FILE:-}" && -s "$DM_TIMING_FILE" ]] || return 0
  while IFS=$'\t' read -r title seconds; do
    [[ -n "$title" ]] || continue
    line+="${line:+ · }${title} $(format_elapsed "$seconds")"
  done <"$DM_TIMING_FILE"
  [[ -z "$line" ]] || printf 'время этапов：%s\n' "$line"
}

print_warning_summary() {
  local warning count
  [[ -n "${DM_WARN_FILE:-}" && -s "$DM_WARN_FILE" ]] || return 0
  count="$(awk 'NF' "$DM_WARN_FILE" | wc -l | tr -d ' ')"
  printf 'предупреждение：%s шт.\n' "$count"
  while IFS= read -r warning; do
    [[ -n "$warning" ]] || continue
    printf '  · %s\n' "$warning"
  done < <(awk 'NF && !seen[$0]++' "$DM_WARN_FILE" | head -n 10)
}

# пояснение при сбое：причина、совет、Расположение лога и последнее содержимое。
print_failure_details() {
  local reason hint row
  if row="$(fail_reason_read)"; then
    IFS=$'\t' read -r reason hint <<<"$row"
    [[ -z "$reason" ]] || printf 'причина：%s\n' "$reason"
    [[ -z "$hint" ]] || printf 'совет：%s\n' "$hint"
  fi
  if [[ -n "${DM_LOG_FILE:-}" && -f "$DM_LOG_FILE" ]]; then
    printf 'журнал：%s\n' "$DM_LOG_FILE"
    printf '      при обращении в поддержку приложите этот файл（ключи и пароли скрыты），или выполнить --diagnose создать диагностический пакет。\n'
    printf 'последние записи журнала：\n'
    tail -n 15 "$DM_LOG_FILE" | sed 's/^/  /'
  fi
}

# Разбор типичных ошибок Docker/curl → «причина + рекомендация».

explain_error() {
  local text="$1" port
  shopt -s nocasematch
  case "$text" in
    *"port is already allocated"* | *"address already in use"* | *"failed to bind host port"* | *"Bind for "*" failed"*)
      port="$(grep -oE '(Bind for [^ ]*:|host port |0\.0\.0\.0:|\]:)[0-9]+' <<<"$text" | grep -oE '[0-9]+$' | head -n1 || true)"
      printf 'порт хоста%s уже занят другим процессом\tвыполните ss -lntp%s и остановите процесс или смените порт\n' \
        "${port:+ ${port} }" "${port:+ | grep \":${port} \"}"
      ;;
    *"no space left on device"*)
      printf 'недостаточно места на диске\tсмотрите df -h; при необходимости docker system prune\n'
      ;;
    *"permission denied while trying to connect to the docker"*)
      printf 'нет доступа к Docker от текущего пользователя\tзапустите от root или через sudo\n'
      ;;
    *"cannot connect to the docker daemon"* | *"is the docker daemon running"*)
      printf 'служба Docker не запущена\tвыполните systemctl start docker и повторите\n'
      ;;
    *"exec format error"* | *"does not match the detected host platform"* | *"no matching manifest for"*)
      printf 'архитектура CPU образа не совпадает с этой машиной\tмигрируйте между серверами с одной архитектурой (x86_64 или arm64)\n'
      ;;
    *"pull access denied"* | *"repository does not exist"* | *"manifest unknown"* | *"not found: manifest"*)
      printf 'образ не найден в реестре или нужна авторизация\tпроверьте имя образа; для частных — docker login\n'
      ;;
    *"tls handshake timeout"* | *"i/o timeout"* | *"client.timeout exceeded"* | *"request canceled while waiting"*)
      printf 'таймаут соединения с реестром образов\tпроверьте сеть или зеркала Docker\n'
      ;;
    *"is already in use by container"*)
      printf 'имя контейнера уже занято\tудалите/переименуйте или задайте RESTORE_EXISTING=replace\n'
      ;;
    *"bind source path does not exist"* | *"invalid mount config"*)
      printf 'путь bind-монтирования на хосте не существует\tсоздайте путь и повторите\n'
      ;;
    *"could not resolve host"*)
      printf 'не удалось разрешить имя хоста в ссылке\tпроверьте полноту ссылки и DNS\n'
      ;;
    *"failed to connect"* | *"connection refused"* | *"couldn't connect to server"*)
      printf 'нет соединения с сервером раздачи на исходном хосте\tубедитесь, что раздача запущена и порт открыт в firewall/security group\n'
      ;;
    *"unhealthy"* | *"did not become healthy"* | *"healthcheck timed out"*)
      printf 'контейнер не прошёл healthcheck после запуска\tсмотрите docker logs <имя>; для медленных служб увеличьте RESTORE_HEALTH_TIMEOUT\n'
      ;;
    *"timed out"* | *"connection reset"*)
      printf 'таймаут или обрыв связи с исходным сервером\tпроверьте сеть и firewall/security group, затем повторите\n'
      ;;
    *"returned error: 404"* | *"404 not found"*)
      printf 'адрес скачивания не найден\tраздача могла быть остановлена или ссылка скопирована неполностью; перезапустите раздачу\n'
      ;;
    *"did not remain running"*)
      printf 'контейнер сразу завершился после запуска\tсмотрите docker logs <имя>\n'
      ;;
    *"operation not permitted"* | *"permission denied"*)
      printf 'недостаточно прав\tперезапустите свежим скриптом (bind читается через Docker); если снова ошибка — войдите как root: curl … -o /tmp/dm.sh && bash /tmp/dm.sh\n'
      ;;
    *)
      shopt -u nocasematch
      return 1
      ;;
  esac
  shopt -u nocasematch
}

fail_with_output() {
  local fallback="$1" output="${2:-}" row reason hint
  if [[ -n "$output" ]] && row="$(explain_error "$output")"; then
    IFS=$'\t' read -r reason hint <<<"$row"
    error_user "${fallback}: ${reason}" "$hint"
  else
    error_user "$fallback" "${3:-смотрите последние строки журнала ниже}"
  fi
}

log_tail_text() {
  [[ -n "${DM_LOG_FILE:-}" && -f "$DM_LOG_FILE" ]] || return 0
  tail -n "${1:-30}" "$DM_LOG_FILE" 2>/dev/null || true
}

# Вывод в терминал: цвета, итоги, справка.

result_rule() {
  printf '%s\n' '━━━━━━━━━━ Результат миграции Docker ━━━━━━━━━━'
}

result_end_rule() {
  printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
}

print_restore_result_summary() {
  local status="$1" stage="$2" container_line="$3" data_line="$4"
  local cleanup_line="$5" diagnostic_dir="$6" rollback_dir="$7" elapsed="$8"

  printf '\n'
  result_rule
  case "$status" in
    SUCCESS)
      printf 'Результат: ✅ восстановление успешно\n'
      [[ -z "$container_line" ]] || printf '%s\n' "$container_line"
      [[ -z "$data_line" ]] || printf '%s\n' "$data_line"
      printf 'Проверки: целостность, запуск служб и healthcheck пройдены\n'
      print_stage_timings
      print_warning_summary
      ;;
    FAILED_ROLLED_BACK)
      printf 'Результат: ❌ восстановление не удалось, выполнен безопасный откат\n'
      printf 'Этап ошибки: %s\n' "${stage:-неизвестно}"
      printf 'Новый сервер: прежние службы и данные восстановлены\n'
      ;;
    INTERRUPTED_ROLLED_BACK)
      printf 'Результат: ⚠️ восстановление прервано, выполнен безопасный откат\n'
      printf 'Этап прерывания: %s\n' "${stage:-неизвестно}"
      printf 'Новый сервер: прежние службы и данные восстановлены\n'
      ;;
    FAILED_ROLLBACK_INCOMPLETE | INTERRUPTED_ROLLBACK_INCOMPLETE)
      if [[ "$status" == INTERRUPTED_* ]]; then
        printf 'Результат: ⚠️ восстановление прервано, автооткат завершён не полностью\n'
        printf 'Этап прерывания: %s\n' "${stage:-неизвестно}"
      else
        printf 'Результат: ⚠️ восстановление не удалось, автооткат завершён не полностью\n'
        printf 'Этап ошибки: %s\n' "${stage:-неизвестно}"
      fi
      printf 'Важно: не запускайте связанные контейнеры — разберите по сохранённым материалам отката\n'
      [[ -z "$rollback_dir" ]] || printf 'Материалы отката: %s\n' "$rollback_dir"
      ;;
    FAILED_POST_COMMIT)
      printf 'Результат: ⚠️ службы и данные восстановлены, но финальная очистка не завершена\n'
      printf 'Этап ошибки: %s\n' "${stage:-финальная очистка}"
      [[ -z "$rollback_dir" ]] || printf 'Осталось очистить: %s\n' "$rollback_dir"
      ;;
    INTERRUPTED)
      printf 'Результат: ⚠️ восстановление прервано\n'
      printf 'Этап прерывания: %s\n' "${stage:-неизвестно}"
      ;;
    *)
      printf 'Результат: ❌ восстановление не удалось\n'
      printf 'Этап ошибки: %s\n' "${stage:-неизвестно}"
      ;;
  esac
  [[ -z "$cleanup_line" ]] || printf 'Очистка: %s\n' "$cleanup_line"
  [[ -z "$diagnostic_dir" ]] || printf 'Каталог диагностики: %s\n' "$diagnostic_dir"
  [[ -z "$elapsed" ]] || printf 'Время: %s\n' "$elapsed"
  print_decision_summary "${DM_RESTORE_DECISIONS:-}"
  if [[ "$status" != "SUCCESS" ]]; then
    print_warning_summary
    print_failure_details
  fi
  result_end_rule
}

print_source_result_summary() {
  local status="$1" package_line="$2" http_line="$3" source_line="$4"
  local cleanup_line="$5" elapsed="$6"

  printf '\n'
  result_rule
  case "$status" in
    SUCCESS)
      printf 'Результат: ✅ задача на исходном сервере завершена безопасно\n'
      [[ -z "$package_line" ]] || printf 'Пакет: %s\n' "$package_line"
      [[ -z "$source_line" ]] || printf 'Исходные контейнеры: %s\n' "$source_line"
      [[ -z "$cleanup_line" ]] || printf 'Очистка: %s\n' "$cleanup_line"
      [[ -z "$elapsed" ]] || printf 'Время: %s\n' "$elapsed"
      print_stage_timings
      print_warning_summary
      result_end_rule
      return 0
      ;;
    INTERRUPTED) printf 'Результат: ⚠️ задача на исходном сервере прервана, очистка выполнена\n' ;;
    *) printf 'Результат: ❌ задача на исходном сервере не удалась, очистка выполнена\n' ;;
  esac
  [[ -z "$package_line" ]] || printf 'Пакет: %s\n' "$package_line"
  [[ -z "$http_line" ]] || printf 'HTTP-раздача: %s\n' "$http_line"
  [[ -z "$source_line" ]] || printf 'Исходные контейнеры: %s\n' "$source_line"
  [[ -z "$cleanup_line" ]] || printf 'Очистка: %s\n' "$cleanup_line"
  [[ -z "$elapsed" ]] || printf 'Время: %s\n' "$elapsed"
  print_warning_summary
  print_failure_details
  result_end_rule
}

print_firewall_hint() {
  local port="$1"
  [[ "$port" =~ ^[0-9]+$ ]] || return 0
  printf 'Если скачивание с нового сервера не удаётся, откройте TCP %s на исходном (firewall / security group)' "$port"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
    printf ' (обнаружен ufw: ufw allow %s/tcp)' "$port"
  elif command -v firewall-cmd >/dev/null 2>&1 &&
    [[ "$(firewall-cmd --state 2>/dev/null || true)" == "running" ]]; then
    printf ' (обнаружен firewalld: firewall-cmd --add-port=%s/tcp)' "$port"
  fi
  printf '.\n'
}

print_transfer_instructions() {
  local url="$1" mode="${2:-daemon}" source_pid="${3:-}" port
  port="${url#*://}"
  port="${port%%/*}"
  port="${port##*:}"
  printf '\n%s\n' '━━━━━━━━━━ Раздача пакета активна ━━━━━━━━━━'
  printf 'Ссылка для скачивания (скопируйте целиком):\n%s\n\n' "$url"
  printf 'На новом сервере: тот же скрипт → «Восстановление через сеть» → вставьте ссылку.\n'
  print_firewall_hint "$port"
  case "$mode" in
    interactive)
      printf 'После успешного восстановления нажмите Enter в этом окне, чтобы остановить раздачу.\n'
      ;;
    daemon)
      printf 'Сервер раздачи работает в фоне (PID %s).\n' "${source_pid:-?}"
      printf 'Остановка: тот же скрипт → «Остановить сервер раздачи» (или --serve-stop).\n'
      ;;
    *)
      printf 'Раздача работает, пока жив процесс %s; остановка: --serve-stop.\n' "${source_pid:-?}"
      ;;
  esac
  printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
}

show_banner() {
  echo -e "\033[1;36m"
  cat <<'BANNER'
  ____             _               __  __ _                 _
 |  _ \  ___   ___| | _____ _ __  |  \/  (_) __ _ _ __ __ _| |_ ___
 | | | |/ _ \ / __| |/ / _ \ '__| | |\/| | |/ _` | '__/ _` | __/ _ \
 | |_| | (_) | (__|   <  __/ |    | |  | | | (_| | | | (_| | ||  __/
 |____/ \___/ \___|_|\_\___|_|    |_|  |_|_|\__, |_|  \__,_|\__\___|
                                            |___/
 ---------------------------------------------------------------
   Резервная копия · безопасная передача · полное восстановление
                    Миграция Docker-контейнеров
 ---------------------------------------------------------------
BANNER
  echo -e "\033[0m"
}

show_help() {
  cat <<'HLP'
Использование:
  bash docker_migrate_perfect.sh [--backup] [--no-stop] [--include=name1,name2] [--verbose]
  bash docker_migrate_perfect.sh --backup --workdir=/mnt/big/tmp --output=/mnt/backup/bundle
  bash docker_migrate_perfect.sh --serve [путь_к_.enc|.meta]
  bash docker_migrate_perfect.sh --serve-stop
  bash docker_migrate_perfect.sh --restore[=URL] [--verbose]
  bash docker_migrate_perfect.sh --restore-offline[=PATH] [--verbose]
  bash docker_migrate_perfect.sh --export-package [путь_к_.enc|.meta] [путь_архива]
  bash docker_migrate_perfect.sh --cleanup
  bash docker_migrate_perfect.sh --diagnose

  --verbose                 подробный вывод на экран (иначе детали только в журнале)
  --backup                  создать зашифрованный пакет (без автозапуска HTTP)
  --workdir=PATH            временный каталог (тома/образы/сжатие); можно другой диск
  --output=PATH             каталог итогового .enc/.meta/.plan (синоним --bundle-root)
  --serve / --serve-start   запустить сервер раздачи пакета
  --serve-stop              остановить сервер раздачи
  --restore[=URL]           восстановление через сеть по ссылке
  --restore-offline[=PATH]  офлайн-восстановление из .enc (+ соседний .meta)
  --export-package          упаковать .enc+.meta+.plan в .tar.gz.aes с паролем
                            (путь: каталог bundle или .enc/.meta;
                            пароль: запрос или DOCKER_MIGRATE_EXPORT_PASSWORD)
  --cleanup                 удалить артефакты скрипта и его журналы
  --diagnose                собрать диагностику для issue (секреты маскируются)
  --check=URL               только префлайт, без скачивания и изменений

Переменные окружения:
  PORT=8080                 порт HTTP (при занятости берётся следующий)
  ADVERTISE_HOST=IP         хост/IP в ссылке скачивания
  RESTORE_EXISTING=replace  политика одноимённых контейнеров: replace|skip|fail
  RESTORE_KEEP=1            сохранить файлы после восстановления
  RESTORE_CLEAN_ALL=1       удалять файлы даже при ошибке восстановления
  RESTORE_BASE=/path        каталог восстановления
  DOCKER_MIGRATE_STATE_DIR  каталог состояния (~/.docker_migrate): last_package, serve.state
  DOCKER_MIGRATE_SNAPSHOT=auto
                            снимок RW-слоя: auto|always|never
  STOP_SHARED_MOUNTS=1      в неинтерактиве разрешить кратко останавливать контейнеры с общим mount
  DOCKER_MIGRATE_LOG_DIR    каталог журналов (по умолчанию ~/docker_migrate_logs)
  DOCKER_MIGRATE_KEEP_LOG=1 сохранять журнал даже при успехе
  DOCKER_MIGRATE_COMPOSE_PATHS
                            если compose-файлы не там, куда указывают метки Docker
                            (часто после 1Panel): project:/path,project2:/other
                            пример: DOCKER_MIGRATE_COMPOSE_PATHS=n8n:/n8n
  DOCKER_MIGRATE_WORKDIR    временный каталог (при backup в TTY спросит, если не задан)
  DOCKER_MIGRATE_BUNDLE_ROOT каталог итогового .enc (можно другой диск, чем WORKDIR)
  RESTORE_AUTO_RESOLVE=1    автовыбор рекомендованных решений префлайта
  RESTORE_SKIP_PREFLIGHT=1  пропустить префлайт

Системные пути хоста (/etc/localtime, /proc, /sys, /dev) пересоздаются как mount, содержимое не переносится.
Без аргументов показывается интерактивное меню.
HLP
}

# системные утилиты：sudo、таймаут、менеджер пакетов、Docker служба и место на диске。

asudo() {
  if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    sudo "$@"
  else
    "$@"
  fi
}

pm_detect() {
  if command -v apt-get >/dev/null 2>&1; then
    echo apt
    return
  fi
  if command -v dnf >/dev/null 2>&1; then
    echo dnf
    return
  fi
  if command -v yum >/dev/null 2>&1; then
    echo yum
    return
  fi
  if command -v zypper >/dev/null 2>&1; then
    echo zypper
    return
  fi
  if command -v apk >/dev/null 2>&1; then
    echo apk
    return
  fi
  echo none
}

pm_install() {
  local pm="$1"
  shift
  case "$pm" in
    apt)
      asudo apt-get update -y
      asudo env DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
      ;;
    dnf) asudo dnf install -y "$@" ;;
    yum) asudo yum install -y "$@" ;;
    zypper) asudo zypper --non-interactive install -y "$@" ;;
    apk) asudo apk add --no-cache "$@" ;;
    *)
      return 1
      ;;
  esac
}

# установить пакет ПО：вывод записывается в журнал、на экране только прогресс。требуется ввод sudo при пароле переключить на
# запуск на переднем плане，Чтобы запрос пароля был виден。
install_package() {
  local bin="$1" pkg="$2"
  if [[ ${EUID:-$(id -u)} -eq 0 ]] || sudo -n true 2>/dev/null; then
    DM_PROGRESS_HINT="Установка через системный пакетный менеджер，при медленной сети может занять несколько минут" \
      run_with_activity "установка ${bin}" dm_quiet pm_install "$PKGMGR" "$pkg"
  else
    stage_hold
    printf '    нужно установить %s，введите по подсказке sudo пароль：\n' "$bin" >&2
    pm_install "$PKGMGR" "$pkg"
  fi
}

need_bin() {
  local bin="$1" pkg="$2"
  command -v "$bin" >/dev/null 2>&1 && return 0
  if [[ "${PKGMGR:-none}" == "none" ]] || ! install_package "$bin" "$pkg" ||
    ! command -v "$bin" >/dev/null 2>&1; then
    error_user "нет команды ${bin}，автоустановка не удалась" "установите вручную ${pkg} затем повторите"
    exit 1
  fi
}

try_optional_bin() {
  local bin="$1" pkg="$2"
  command -v "$bin" >/dev/null 2>&1 && return 0
  [[ "${PKGMGR:-none}" != "none" ]] || return 0
  install_package "$bin" "$pkg" || detail "необязательная зависимость ${bin} установка не удалась，продолжить работу"
}

ensure_docker_running() {
  local info_error
  if ! command -v docker >/dev/null 2>&1; then
    error_user "не обнаружено Docker" "сначала установите Docker（https://docs.docker.com/engine/install/）снова запустите этот скрипт"
    exit 1
  fi

  if info_error="$(docker info 2>&1 >/dev/null)"; then
    return 0
  fi
  log_line "docker info сбой：${info_error}"
  if [[ "$info_error" == *"permission denied"* ]]; then
    error_user "У текущего пользователя нет доступа Docker права доступа" "используйте root работа，или использовать sudo запуск скрипта"
    exit 1
  fi

  detail "Docker не запущено，попытка запуска Docker служба"
  if command -v systemctl >/dev/null 2>&1; then
    run_with_activity "запуск Docker служба" dm_quiet asudo systemctl enable --now docker || true
  fi
  if ! docker info >/dev/null 2>&1 && command -v service >/dev/null 2>&1; then
    run_with_activity "запуск Docker служба" dm_quiet asudo service docker start || true
  fi
  if ! docker info >/dev/null 2>&1; then
    detail "Попытка фонового прямого запуска dockerd"
    if command -v dockerd >/dev/null 2>&1; then
      asudo nohup dockerd >/var/log/dockerd.migrate.log 2>&1 &
      sleep 3
    fi
  fi
  if ! docker info >/dev/null 2>&1; then
    error_user "Docker служба не запускается" "выполнение systemctl status docker  и  journalctl -u docker посмотреть причину"
    exit 1
  fi
}

# Свободные байты файловой системы каталога；При невозможности получить — пустой вывод。
free_disk_bytes() {
  df -Pk "$1" 2>/dev/null | awk 'NR == 2 { printf "%.0f\n", $4 * 1024 }'
}

# недостаточно свободного места need при байтах возвращать 1 и вывести подсказку；при невозможности определить — пропустить。
ensure_free_space() {
  local dir="$1" need="$2" label="$3" free
  free="$(free_disk_bytes "$dir")"
  [[ "$free" =~ ^[0-9]+$ && "$need" =~ ^[0-9]+$ ]] || return 0
  ((free >= need)) && return 0
  error_user "недостаточно места на диске：${label}требуется примерно $(human "$need")，${dir} на диске осталось $(human "$free")" \
    "выполнение df -h Освободите место на диске и повторите"
  return 1
}

# Точки монтирования с свободным местом (несколько дисков). Печатает: mount<TAB>avail_human<TAB>fstype<TAB>size_human
dm_list_writable_mounts() {
  local line fs size avail mount
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" == Filesystem* || "$line" == Файловая* ]] && continue
    # GNU df -PTh: fs type size used avail use% mount
    # BusyBox df -Ph:  fs size used avail use% mount (без type)
    if awk '{exit !($2 ~ /^[0-9.]+[KMGTP%]?$/)}' <<<"$line"; then
      fs="?"
      size="$(awk '{print $2}' <<<"$line")"
      avail="$(awk '{print $4}' <<<"$line")"
      mount="$(awk '{for(i=6;i<=NF;i++) printf "%s%s", $i, (i<NF?OFS:ORS)}' <<<"$line")"
    else
      fs="$(awk '{print $2}' <<<"$line")"
      size="$(awk '{print $3}' <<<"$line")"
      avail="$(awk '{print $5}' <<<"$line")"
      mount="$(awk '{for(i=7;i<=NF;i++) printf "%s%s", $i, (i<NF?OFS:ORS)}' <<<"$line")"
    fi
    mount="${mount%"${mount##*[![:space:]]}"}"
    [[ -n "$mount" && -d "$mount" ]] || continue
    case "$fs" in
      tmpfs | devtmpfs | squashfs | overlay | fuse.portal | iso9660 | udf) continue ;;
    esac
    case "$mount" in
      /proc | /proc/* | /sys | /sys/* | /dev | /dev/* | /run | /run/* | /boot | /boot/*) continue ;;
    esac
    [[ -w "$mount" ]] || continue
    printf '%s\t%s\t%s\t%s\n' "$mount" "$avail" "$fs" "$size"
  done < <(df -PTh 2>/dev/null || df -Ph 2>/dev/null || true)
}

dm_print_disk_menu() {
  local i=1 mount avail fs size
  printf 'Доступные диски / точки монтирования (свободное место):\n'
  while IFS=$'\t' read -r mount avail fs size || [[ -n "$mount" ]]; do
    [[ -n "$mount" ]] || continue
    printf '  %d) %-28s свободно %-8s (%s, всего %s)\n' "$i" "$mount" "$avail" "$fs" "$size"
    i=$((i + 1))
  done < <(dm_list_writable_mounts)
  if ((i == 1)); then
    printf '  (не удалось получить список — укажите путь вручную)\n'
  fi
  printf '  Ввод: номер диска, или полный путь к каталогу\n'
}

# Выбор пути: номер из dm_list_writable_mounts или произвольный путь. Печатает абсолютный путь.
# args: prompt default_path [subdir_under_mount]
dm_prompt_storage_path() {
  local prompt="$1" default_path="${2:-}" subdir="${3:-}"
  local -a mounts=()
  local pick mount avail fs size resolved target free tty="/dev/tty"
  [[ -r "$tty" ]] || tty="/dev/stdin"

  while IFS=$'\t' read -r mount avail fs size || [[ -n "$mount" ]]; do
    [[ -n "$mount" ]] || continue
    mounts+=("$mount")
  done < <(dm_list_writable_mounts)

  read -rp "$prompt" pick <"$tty" || true
  pick="${pick:-$default_path}"
  [[ -n "$pick" ]] || return 1

  if [[ "$pick" =~ ^[0-9]+$ ]] && ((pick >= 1 && pick <= ${#mounts[@]})); then
    target="${mounts[$((pick - 1))]}"
    [[ -z "$subdir" ]] || target="${target%/}/${subdir}"
  else
    target="$pick"
  fi
  if [[ "$target" != /* ]]; then
    target="$(pwd -P)/$target"
  fi
  mkdir -p "$target" 2>/dev/null || {
    error_user "Не удалось создать каталог: $target" "Проверьте права и существование диска"
    return 1
  }
  [[ -w "$target" ]] || {
    error_user "Каталог недоступен для записи: $target"
    return 1
  }
  resolved="$(cd "$target" && pwd -P)" || resolved="$target"
  free="$(free_disk_bytes "$resolved" || true)"
  if [[ "$free" =~ ^[0-9]+$ ]]; then
    detail "выбран путь ${resolved} · свободно $(human "$free")"
  else
    detail "выбран путь ${resolved}"
  fi
  printf '%s\n' "$resolved"
}

# Отображение прогресса и форматирование времени：общий для главного скрипта и сгенерированного restore。
#
# Длительные операции единообразно через run_with_progress выполнение，фон watcher в секунду（не в терминале каждый 10 с）
# обновлять одну строку：
#   когда известен общий объём：[5/7] сохранение образов ██████░░░░ 58% · 1.2GB/2.1GB · 45MB/s · осталось около 20 с
#   когда объём неизвестен：[4/7] остановка и упаковка данных · том mysql_data ⠹ обработано 1.2GB · 45MB/s · 1 мин 3 с
#   нет числа байт：[7/8] запуск служб · nginx ⠹ 1 мин 3 с
# При долгом простое — дополнительное пояснение（DM_PROGRESS_HINT），Показать, что программа ещё работает、чего ожидать。

format_elapsed() {
  local seconds="${1:-0}"
  ((seconds < 0)) && seconds=0
  if ((seconds >= 3600)); then
    printf '%d ч %d мин %d с\n' "$((seconds / 3600))" "$(((seconds % 3600) / 60))" "$((seconds % 60))"
  elif ((seconds >= 60)); then
    printf '%d мин %d с\n' "$((seconds / 60))" "$((seconds % 60))"
  else
    printf '%d с\n' "$seconds"
  fi
}

# 1536 → 1.5KB；После двух цифр в целой части дробную не показывать。
human() {
  local b="${1:-0}"
  [[ "$b" =~ ^[0-9]+$ ]] || b=0
  awk -v b="$b" 'BEGIN {
    split("B KB MB GB TB PB", u, " ")
    i = 1
    while (b >= 1024 && i < 6) { b /= 1024; i++ }
    if (i == 1 || b >= 10) printf "%d%s\n", b, u[i]
    else {
      s = sprintf("%.1f", b)
      sub(/\.0$/, "", s)
      printf "%s%s\n", s, u[i]
    }
  }'
}

progress_file_size() {
  local file="$1"
  stat -c %s "$file" 2>/dev/null || stat -f%z "$file" 2>/dev/null || echo 0
}

# Текущее число обработанных байт。spec Если пусто — без счётчика байт；"count:путь" читать файл счётчика
# （  progress_meter запись）；Иначе считать выходной файл растущим。
progress_current() {
  local spec="${1:-}" value
  case "$spec" in
    "") echo 0 ;;
    count:*)
      value="$(cat "${spec#count:}" 2>/dev/null || true)"
      [[ "$value" =~ ^[0-9]+$ ]] || value=0
      echo "$value"
      ;;
    *) progress_file_size "$spec" ;;
  esac
}

# общее число байт。может быть числом，может также быть "header:путь"： из  curl -D в записанных заголовках ответа
# чтение Content-Length（неизвестно до начала скачивания，можно определить только после старта）。
progress_total() {
  local spec="${1:-0}" value
  case "$spec" in
    header:*)
      value="$(tr -d '\r' <"${spec#header:}" 2>/dev/null |
        awk 'tolower($1) == "content-length:" { v = $2 } END { print v + 0 }')"
      ;;
    *) value="$spec" ;;
  esac
  [[ "$value" =~ ^[0-9]+$ ]] || value=0
  echo "$value"
}

# подсчёт в конвейере：Пробросить stdin в stdout без изменений，И записать накопленные байты в файл счётчика。
# нет python3 при этом деградирует до cat（Просто не показывать байты）。
progress_meter() {
  local count_file="${1:-}"
  if [[ -z "$count_file" || "$count_file" == /dev/null ]] || ! command -v python3 >/dev/null 2>&1; then
    cat
    return
  fi
  python3 -c '
import os, sys, time
path = sys.argv[1]
src, dst = sys.stdin.buffer, sys.stdout.buffer
total, last = 0, 0.0
def flush():
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(str(total))
    os.replace(tmp, path)
while True:
    chunk = src.read(1024 * 1024)
    if not chunk:
        break
    dst.write(chunk)
    total += len(chunk)
    now = time.monotonic()
    if now - last >= 0.5:
        flush()
        last = now
dst.flush()
flush()
' "$count_file"
}

progress_bar() {
  local percent="$1" width=20 filled bar empty
  filled=$((percent * width / 100))
  printf -v bar '%*s' "$filled" ''
  printf -v empty '%*s' "$((width - filled))" ''
  printf '%s%s' "${bar// /█}" "${empty// /░}"
}

# Сформировать строку прогресса（без переводов строк）。сохранять чистую функцию，удобно для модульных тестов。
#   label current total elapsed [rate байт/с] [spinner] [hint]
# Проценты только когда известен полный объём，избегать использования“ложный индикатор прогресса”вводит пользователя в заблуждение。
progress_render() {
  local label="$1" current="${2:-0}" total="${3:-0}" elapsed="${4:-0}"
  local rate="${5:-0}" spinner="${6:-}" hint="${7:-}"
  local percent line remaining
  [[ "$current" =~ ^[0-9]+$ ]] || current=0
  [[ "$total" =~ ^[0-9]+$ ]] || total=0
  [[ "$elapsed" =~ ^[0-9]+$ ]] || elapsed=0
  [[ "$rate" =~ ^[0-9]+$ ]] || rate=0
  if ((total > 0)); then
    ((current <= total)) || current=$total
    percent=$((current * 100 / total))
    # когда общий объём — оценка，Не показывать до реального завершения команды 100%。
    ((percent < 100)) || percent=99
    line="${label} $(progress_bar "$percent") ${percent}% · $(human "$current")/$(human "$total")"
    ((rate == 0)) || line+=" · $(human "$rate")/s"
    if ((rate > 0 && total > current)); then
      remaining=$(((total - current) / rate))
      if ((remaining > 0)); then
        line+=" · осталось около $(format_elapsed "$remaining")"
      else
        line+=" · скоро завершится"
      fi
    else
      line+=" · $(format_elapsed "$elapsed")"
    fi
  elif ((current > 0)); then
    line="${label}${spinner:+ ${spinner}} обработано $(human "$current")"
    ((rate == 0)) || line+=" · $(human "$rate")/s"
    line+=" · $(format_elapsed "$elapsed")"
  else
    line="${label}${spinner:+ ${spinner}} $(format_elapsed "$elapsed")"
  fi
  [[ -z "$hint" ]] || line+=" · ${hint}"
  printf '%s' "$line"
}

progress_tty_draw() {
  # Одной записью перезаписать старое содержимое，И убрать остатки справа от нового содержимого；Не выводить сначала целую строку пробелов，
  # иначе SSH Медленный терминал может показывать промежуточные пустые кадры как мерцание。
  printf '\r%s\033[K' "$1" >&2
}

progress_tty_clear() {
  printf '\r\033[K' >&2
}

# При сбое команды — только в лог：Причину сбоя единообразно описывают этап и итоговый результат，Избежать повторных ошибок на экране。
progress_finish() {
  local label="$1" rc="$2" elapsed="$3" current="${4:-0}"
  ((rc != 0)) || return 0
  [[ "$current" =~ ^[0-9]+$ ]] || current=0
  log_line "сбой：${label}（код выхода ${rc}，длительность $(format_elapsed "$elapsed")$( ((current == 0)) || printf '，обработано %s' "$(human "$current")")）"
}

# при поочерёдной обработке объектов（например сканирование контейнеров）показывать в строке этапа“какой по счёту/всего сколько”。
progress_count() {
  local label="$1" current="$2" total="$3" item="${4:-}"
  local line
  printf -v line '%s %d/%d%s' "$label" "$current" "$total" "${item:+（${item}）}"
  if [[ -t 2 ]]; then
    progress_tty_draw "$(stage_label "$line")"
  elif ((current == total || current % 20 == 0)); then
    printf '[прогресс] %s\n' "$(stage_label "$line")" >&2
  fi
}

# не в / отсутствует run_with_progress цикл ожидания в（например healthcheck）им обновлять строку этапа。
# в не-терминале каждые 10 не чаще одной строки в секунду，избегать засорения экрана。
progress_note() {
  local text="$1" now=$SECONDS
  if [[ -t 2 ]]; then
    progress_tty_draw "$(stage_label "$text")"
  elif ((now - ${DM_LAST_NOTE_AT:--100} >= 10)); then
    DM_LAST_NOTE_AT=$now
    printf '[прогресс] %s\n' "$(stage_label "$text")" >&2
  fi
}

progress_watch() {
  local label="$1" spec="$2" total_spec="$3" started="$4" owner_pid="$5"
  local mode="${DOCKER_MIGRATE_PROGRESS_MODE:-auto}" interval current total elapsed line timer_pid=""
  local last_bytes=0 last_time=$SECONDS rate=0 sample changed_at=$SECONDS hint="" tick=0
  local stall="${DM_PROGRESS_STALL:-30}" spinner
  local -a frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
  [[ "$mode" != "plain" && "$mode" != "off" ]] || return 0
  if [[ -n "${DOCKER_MIGRATE_PROGRESS_INTERVAL:-}" ]]; then
    interval="$DOCKER_MIGRATE_PROGRESS_INTERVAL"
  elif [[ -t 2 ]]; then
    interval=1
  else
    interval=10
  fi
  [[ "$interval" =~ ^[1-9][0-9]*$ ]] || interval=10
  [[ "$stall" =~ ^[1-9][0-9]*$ ]] || stall=30
  # watcher при остановке основным процессом，Немедленно завершить и его sleep дочерний процесс。иначе sleep будет продолжаться
  # удерживать подстановку команды/конвейер с подстановкой процесса，Дождаться уже завершённых шагов interval истечение срока。
  trap '
    if [[ -n "${timer_pid:-}" ]]; then
      kill "$timer_pid" 2>/dev/null || true
      wait "$timer_pid" 2>/dev/null || true
    fi
    exit 0
  ' TERM INT HUP
  while kill -0 "$owner_pid" 2>/dev/null; do
    # timer Стандартные потоки не нужны；Явное закрытие не даёт продлить жизнь pipe вызывающей стороны。
    # stdin Перенаправление закрывает унаследованный pipe，не предназначен для sleep чтение。
    # shellcheck disable=SC2217
    sleep "$interval" </dev/null >/dev/null 2>&1 &
    timer_pid=$!
    wait "$timer_pid" 2>/dev/null || true
    timer_pid=""
    kill -0 "$owner_pid" 2>/dev/null || break
    current="$(progress_current "$spec")"
    total="$(progress_total "$total_spec")"
    elapsed=$((SECONDS - started))
    # скорость по экспоненциальному сглаживанию，Чтобы при дёргании сети цифры не прыгали слишком сильно。
    if ((SECONDS > last_time)); then
      sample=$(((current - last_bytes) / (SECONDS - last_time)))
      ((sample >= 0)) || sample=0
      if ((rate == 0)); then rate=$sample; else rate=$(((rate * 7 + sample * 3) / 10)); fi
    fi
    ((current == last_bytes)) || changed_at=$SECONDS
    last_bytes=$current
    last_time=$SECONDS
    hint=""
    if ((SECONDS - changed_at >= stall)); then
      hint="${DM_PROGRESS_HINT:-ещё выполняется，пожалуйста, подождите}"
    fi
    spinner="${frames[$((tick % 10))]}"
    tick=$((tick + 1))
    if [[ -t 2 ]]; then
      line="$(progress_render "$(stage_label "$label")" "$current" "$total" "$elapsed" "$rate" "$spinner" "$hint")"
      progress_tty_draw "$line"
    else
      printf '[прогресс] %s\n' "$(progress_render "$(stage_label "$label")" "$current" "$total" "$elapsed" "$rate" "" "$hint")" >&2
    fi
  done
  trap - TERM INT HUP
}

# Выполнить команду и показать прогресс。spec/total значение см. progress_current / progress_total。
run_with_progress() {
  local label="$1" spec="$2" total="$3"
  shift 3
  local started=$SECONDS watcher_pid rc current=0 restore_errexit=0
  log_line "старт：${label}"
  case $- in *e*) restore_errexit=1 ;; esac
  progress_watch "$label" "$spec" "$total" "$started" "$$" &
  watcher_pid=$!
  set +e
  "$@"
  rc=$?
  ((restore_errexit == 0)) || set -e
  kill "$watcher_pid" 2>/dev/null || true
  wait "$watcher_pid" 2>/dev/null || true
  if [[ -t 2 ]]; then
    # вернуться к строке этапа，Не оставлять текст прогресса завершённых подшагов。
    if [[ -n "${DM_STAGE_TITLE:-}" ]]; then
      progress_tty_draw "$(stage_prefix) …"
    else
      progress_tty_clear
    fi
  fi
  current="$(progress_current "$spec")"
  progress_finish "$label" "$rc" "$((SECONDS - started))" "$current"
  ((rc != 0)) || log_line "готово：${label} · $(format_elapsed "$((SECONDS - started))")$( ((current == 0)) || printf ' · %s' "$(human "$current")")"
  return "$rc"
}

run_with_activity() {
  local label="$1"
  shift
  run_with_progress "$label" "" 0 "$@"
}

run_with_file_progress() {
  local label="$1" file="$2" total="${3:-0}"
  shift 3
  run_with_progress "$label" "$file" "$total" "$@"
}

progress_capture_stdout() {
  local outfile="$1"
  shift
  "$@" >"$outfile"
}

# определение пути монтирования：обнаружение пересечений、Системные пути хоста и разрешение symlink。Общее для главного и restore-скриптов。

mount_paths_overlap() {
  local left="$1" right="$2"
  while [[ "$left" != "/" && "$left" == */ ]]; do left="${left%/}"; done
  while [[ "$right" != "/" && "$right" == */ ]]; do right="${right%/}"; done
  [[ "$left" != "/" && "$right" != "/" ]] || return 0
  [[ "$left" == "$right" || "$left" == "${right}/"* || "$right" == "${left}/"* ]]
}

# Системные пути хоста на целевой стороне — только пересобрать mount，не переносить его содержимое：Эти пути относятся к хосту
# сам по себе（часовой пояс、DNS、модуль ядра、псевдо-ФС и т.д.），Перезапись на целевой стороне разрушит новый сервер。
# Первая группа — сам путь и все вложенные；Вторая группа — крупные каталоги, считающиеся системными путями только при полном совпадении。
SYSTEM_BIND_PREFIXES=(
  /proc /sys /dev /run /var/run /boot /lib/modules /usr/lib/modules
  /var/lib/docker /var/lib/containerd /var/log /etc/docker /etc/systemd
  /lib/systemd /usr/lib/systemd /etc/localtime /etc/timezone /usr/share/zoneinfo
  /etc/hostname /etc/hosts /etc/resolv.conf /etc/machine-id /etc/os-release
  /usr/lib/os-release /etc/passwd /etc/group /etc/shadow /etc/gshadow
  /etc/ssl /etc/pki /etc/ca-certificates
)
SYSTEM_BIND_EXACT=(
  / /etc /usr /usr/lib /usr/bin /usr/local /var /var/lib /lib /lib64 /bin /sbin
  /opt /home /root /srv /mnt /media /tmp
)

bind_path_is_system() {
  local path="$1" prefix
  [[ "$path" == "/" ]] || path="${path%/}"
  for prefix in "${SYSTEM_BIND_EXACT[@]}"; do
    [[ "$path" != "$prefix" ]] || return 0
  done
  for prefix in "${SYSTEM_BIND_PREFIXES[@]}"; do
    [[ "$path" != "$prefix" && "$path" != "${prefix}/"* ]] || return 0
  done
  return 1
}

# bind Когда источник — символьная ссылка（например /srv/app -> /data/app），Docker Смонтирована цель ссылки。
# вернуть реальный путь，для резервного копирования реальных данных；При невозможности разбора — вернуть как есть。
bind_resolve_source() {
  local path="$1" resolved=""
  if [[ -L "$path" ]]; then
    resolved="$(realpath "$path" 2>/dev/null || readlink -f "$path" 2>/dev/null || true)"
  fi
  printf '%s\n' "${resolved:-$path}"
}

# Переименование контейнера и переподключение сети：Скрипт одного контейнера общий с транзакцией восстановления，Для отката к старым контейнерам при сбое。

rename_container_with_retry() {
  local old_name="$1" new_name="$2"
  for _ in {1..20}; do
    if dm_quiet docker rename "$old_name" "$new_name"; then
      return 0
    fi
    sleep 0.1
  done
  return 1
}

restore_container_networks() {
  local container="$1" metadata_file="$2" entry network ip ip6 alias
  local -a connect_args=()
  [[ -f "$metadata_file" ]] || return 1
  while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
    network="$(jq -r '.key' <<<"$entry")"
    case "$network" in "" | host | none) continue ;; esac
    if docker inspect "$container" | jq -e --arg network "$network" \
      '.[0].NetworkSettings.Networks[$network] != null' >/dev/null 2>&1; then
      continue
    fi
    connect_args=()
    if [[ "$network" == "bridge" ]]; then
      dm_quiet docker network connect "$network" "$container" || return 1
      continue
    fi
    ip="$(jq -r '.value.IPAMConfig.IPv4Address // empty' <<<"$entry")"
    ip6="$(jq -r '.value.IPAMConfig.IPv6Address // empty' <<<"$entry")"
    [[ -z "$ip" ]] || connect_args+=(--ip "$ip")
    [[ -z "$ip6" ]] || connect_args+=(--ip6 "$ip6")
    while IFS= read -r alias; do
      [[ -z "$alias" ]] || connect_args+=(--alias "$alias")
    done < <(jq -r '.value.Aliases[]? // empty' <<<"$entry")
    dm_quiet docker network connect "${connect_args[@]}" "$network" "$container" || return 1
  done < <(jq -c 'to_entries[]?' "$metadata_file")
}

# Compose  в  com.docker.compose.project.config_files В label несколько конфигов через запятую
# файл（-f a.yml -f b.yml）。Без запятой поддерживается старый формат с двоеточием（COMPOSE_FILE）。
compose_config_files_split() {
  local raw="$1" sep=","
  [[ -n "$raw" ]] || return 0
  [[ "$raw" == *,* ]] || sep=":"
  local -a parts=()
  IFS="$sep" read -r -a parts <<<"$raw"
  printf '%s\n' "${parts[@]}" | awk 'NF'
}

# Проверить, что все compose-файлы из списка существуют (относительно wdir или абсолютные).
compose_cfgs_all_exist() {
  local wdir="${1:-}" cfgs="${2:-}" cfg src
  [[ -n "$cfgs" ]] || return 1
  while IFS= read -r cfg; do
    cfg="${cfg#./}"
    [[ -n "$cfg" ]] || continue
    if [[ "$cfg" == /* ]]; then
      src="$cfg"
    elif [[ -n "$wdir" ]]; then
      src="${wdir}/${cfg}"
    else
      src="$cfg"
    fi
    [[ -f "$src" ]] || return 1
  done < <(compose_config_files_split "$cfgs")
  return 0
}

compose_dir_has_compose_file() {
  local dir="$1" f
  [[ -n "$dir" && -d "$dir" ]] || return 1
  for f in docker-compose.yml docker-compose.yaml compose.yml compose.yaml; do
    [[ -f "${dir}/${f}" ]] && return 0
  done
  return 1
}

# Найти compose.yml в каталоге → печать абсолютных путей через запятую.
compose_discover_cfgs_in_dir() {
  local dir="$1" f
  local -a found=()
  [[ -d "$dir" ]] || return 1
  for f in docker-compose.yml docker-compose.yaml compose.yml compose.yaml; do
    [[ -f "${dir}/${f}" ]] || continue
    found+=("${dir}/${f}")
  done
  ((${#found[@]} > 0)) || return 1
  # override рядом — тоже берём, если есть
  for f in docker-compose.override.yml compose.override.yml compose.override.yaml; do
    [[ -f "${dir}/${f}" ]] && found+=("${dir}/${f}")
  done
  local IFS=,
  printf '%s\n' "${found[*]}"
}

# Override: DOCKER_MIGRATE_COMPOSE_PATHS=n8n:/n8n,other:/opt/app
compose_override_dir_for_project() {
  local proj="$1" raw="${DOCKER_MIGRATE_COMPOSE_PATHS:-}" entry name path
  [[ -n "$raw" ]] || return 1
  IFS=',' read -r -a entries <<<"$raw"
  for entry in "${entries[@]}"; do
    entry="${entry#"${entry%%[![:space:]]*}"}"
    entry="${entry%"${entry##*[![:space:]]}"}"
    [[ "$entry" == *:* ]] || continue
    name="${entry%%:*}"
    path="${entry#*:}"
    [[ "$name" == "$proj" && -n "$path" ]] || continue
    printf '%s\n' "$path"
    return 0
  done
  return 1
}

compose_guess_project_dirs() {
  local proj="$1"
  local -a candidates=(
    "/${proj}"
    "${HOME}/${proj}"
    "/opt/${proj}"
    "/srv/${proj}"
    "/var/lib/${proj}"
    "/data/${proj}"
    "${PWD}/${proj}"
  )
  local d
  for d in "${candidates[@]}"; do
    compose_dir_has_compose_file "$d" && printf '%s\n' "$d"
  done
}

# Из docker compose ls — ConfigFiles для проекта (если команда доступна).
compose_ls_config_files() {
  local proj="$1" json
  docker compose version >/dev/null 2>&1 || return 1
  json="$(docker compose ls -a --format json 2>/dev/null || true)"
  [[ -n "$json" ]] || return 1
  # ls может вернуть массив или NDJSON
  printf '%s' "$json" | jq -r --arg p "$proj" '
    (if type == "array" then . else [.] end)
    | map(select((.Name // .name // "") == $p))
    | .[0].ConfigFiles // .[0].configFiles // empty
  ' 2>/dev/null
}

# Подобрать актуальный каталог/файлы Compose, если путь из Docker labels устарел
# (типично после 1Panel/панелей: /data/compose/N/v1/... при реальных файлах в /project).
# Печатает: wdir<TAB>cfgs_csv
compose_resolve_project_files() {
  local proj="$1" labeled_wdir="${2:-}" labeled_cfgs="${3:-}"
  local override dir ls_cfgs first guess

  if compose_cfgs_all_exist "$labeled_wdir" "$labeled_cfgs"; then
    printf '%s\t%s\n' "$labeled_wdir" "$labeled_cfgs"
    return 0
  fi

  # Метки битые, но working_dir ещё существует и содержит compose.yml
  if compose_dir_has_compose_file "$labeled_wdir"; then
    printf '%s\t%s\n' "$labeled_wdir" "$(compose_discover_cfgs_in_dir "$labeled_wdir")"
    return 0
  fi

  if override="$(compose_override_dir_for_project "$proj")" && compose_dir_has_compose_file "$override"; then
    dir="$(cd "$override" && pwd -P)"
    printf '%s\t%s\n' "$dir" "$(compose_discover_cfgs_in_dir "$dir")"
    log_line "Compose проект ${proj}: путь из DOCKER_MIGRATE_COMPOSE_PATHS → ${dir}"
    return 0
  fi

  if ls_cfgs="$(compose_ls_config_files "$proj")" && [[ -n "$ls_cfgs" ]]; then
    if compose_cfgs_all_exist "" "$ls_cfgs"; then
      first="${ls_cfgs%%,*}"
      first="${first%%:*}"
      [[ "$first" == /* ]] || first="${labeled_wdir}/${first}"
      dir="$(dirname "$first")"
      printf '%s\t%s\n' "$dir" "$ls_cfgs"
      log_line "Compose проект ${proj}: путь из docker compose ls → ${dir}"
      return 0
    fi
  fi

  while IFS= read -r guess; do
    [[ -n "$guess" ]] || continue
    dir="$(cd "$guess" && pwd -P)"
    printf '%s\t%s\n' "$dir" "$(compose_discover_cfgs_in_dir "$dir")"
    warn_user "Compose проект ${proj}: файлы из меток Docker недоступны (${labeled_cfgs:-$labeled_wdir}); найден каталог ${dir}"
    return 0
  done < <(compose_guess_project_dirs "$proj")

  if [[ -t 0 ]]; then
    stage_hold
    printf '\n' >&2
    YEL "Compose-проект «${proj}»: файлы из меток Docker не найдены." >&2
    printf '  Метка указывала: %s\n' "${labeled_cfgs:-$labeled_wdir}" >&2
    printf '  Укажите каталог, где сейчас лежит docker-compose.yml / compose.yml\n' >&2
    printf '  (или задайте заранее DOCKER_MIGRATE_COMPOSE_PATHS=%s:/путь)\n' "$proj" >&2
    local input=""
    while true; do
      read -rp "Каталог Compose для «${proj}»: " input || true
      input="${input/#\~/$HOME}"
      if [[ -z "$input" ]]; then
        printf 'Нужен путь к каталогу с compose-файлом.\n' >&2
        continue
      fi
      if [[ ! -d "$input" ]]; then
        printf 'Каталог не найден: %s\n' "$input" >&2
        continue
      fi
      if ! compose_dir_has_compose_file "$input"; then
        printf 'В %s нет docker-compose.yml / compose.yml\n' "$input" >&2
        continue
      fi
      dir="$(cd "$input" && pwd -P)"
      printf '%s\t%s\n' "$dir" "$(compose_discover_cfgs_in_dir "$dir")"
      OK "Для проекта ${proj} используем ${dir}"
      return 0
    done
  fi

  return 1
}

# Максимальное время ожидания healthcheck：как минимум RESTORE_HEALTH_TIMEOUT（по умолчанию 60 с），и необходимо
# Дождаться первого прохода healthcheck контейнера。у некоторых образов каждые 60 проверять раз в несколько секунд（например Vaultwarden），
# фиксированное и т.д. 60 Секунды до первого ответа проверки будут считаться таймаутом。
health_wait_seconds() {
  local base="${1:-60}" needed
  shift
  (($# > 0)) || {
    printf '%s\n' "$base"
    return 0
  }
  needed="$(docker inspect "$@" 2>/dev/null | jq '[.[] | .Config.Healthcheck // empty |
    select((.Test[0] // "") != "NONE") |
    ((.StartPeriod // 0) + (if (.Interval // 0) > 0 then .Interval else 30000000000 end) +
      (if (.Timeout // 0) > 0 then .Timeout else 30000000000 end)) / 1000000000 + 30 | floor] |
    max // 0' 2>/dev/null || echo 0)"
  [[ "$needed" =~ ^[0-9]+$ ]] || needed=0
  ((needed > base)) || needed="$base"
  ((needed <= 3600)) || needed=3600
  printf '%s\n' "$needed"
}

# сводка пакета миграции、шифрование и расшифровка。

bundle_download_url() {
  printf '%s\n' "${1%%#*}"
}

bundle_fragment_value() {
  local url="$1" key="$2" fragment pair
  local -a fragment_parts=()
  [[ "$url" == *#* ]] || {
    printf '\n'
    return 0
  }
  fragment="${url#*#}"
  IFS='&' read -r -a fragment_parts <<<"$fragment"
  for pair in "${fragment_parts[@]}"; do
    if [[ "${pair%%=*}" == "$key" && "$pair" == *=* ]]; then
      printf '%s\n' "${pair#*=}"
      return 0
    fi
  done
  printf '\n'
}

bundle_expected_sha256() {
  bundle_fragment_value "$1" sha256
}

bundle_encryption_scheme() {
  bundle_fragment_value "$1" enc
}

bundle_encryption_secret() {
  bundle_fragment_value "$1" secret
}

bundle_encryption_iv() {
  bundle_fragment_value "$1" iv
}

bundle_encryption_mac() {
  bundle_fragment_value "$1" mac
}

valid_sha256() {
  [[ "$1" =~ ^[[:xdigit:]]{64}$ ]]
}

valid_hex_length() {
  local value="$1" expected_length="$2"
  [[ "$expected_length" =~ ^[0-9]+$ ]] || return 2
  ((${#value} == expected_length)) && [[ "$value" =~ ^[[:xdigit:]]+$ ]]
}

bundle_secret_encryption_key() {
  local secret="$1"
  valid_hex_length "$secret" 128 || return 1
  printf '%s\n' "${secret:0:64}"
}

bundle_secret_mac_key() {
  local secret="$1"
  valid_hex_length "$secret" 128 || return 1
  printf '%s\n' "${secret:64:64}"
}

bundle_hmac_sha256_file() {
  local file="$1" mac_key="$2" iv="$3" digest
  [[ -f "$file" ]] || return 1
  valid_hex_length "$mac_key" 64 || return 2
  valid_hex_length "$iv" 32 || return 2
  command -v openssl >/dev/null 2>&1 || return 127
  # openssl enc не предоставляется AEAD；Аутентификация отдельным ключом“версия + IV + шифротекст”，и проверить перед расшифровкой。
  digest="$({
    printf 'docker-migrate:%s\0%s\0' "$BUNDLE_ENCRYPTION_SCHEME" "${iv,,}"
    cat -- "$file"
  } | openssl dgst -sha256 -mac HMAC -macopt "hexkey:${mac_key}" 2>/dev/null | awk '{print $NF}')" || return 1
  valid_sha256 "$digest" || return 1
  printf '%s\n' "${digest,,}"
}

bundle_file_digests() {
  local file="$1" mac_key="$2" iv="$3"
  local result sha mac extra
  [[ -f "$file" ]] || return 1
  valid_hex_length "$mac_key" 64 || return 2
  valid_hex_length "$iv" 32 || return 2

  # Python За один последовательный проход можно вычислить источник SHA  и  encrypt-then-MAC сводка。
  # Это необязательный ускоренный путь；На минимальных системах — по-прежнему использовать существующий OpenSSL/SHA утилита，не влияет на доступность。
  if command -v python3 >/dev/null 2>&1; then
    result="$(python3 -c '
import hashlib
import hmac
import sys

path, key_hex, iv, scheme = sys.argv[1:]
sha = hashlib.sha256()
mac = hmac.new(bytes.fromhex(key_hex), digestmod=hashlib.sha256)
mac.update(b"docker-migrate:" + scheme.encode() + b"\0" + iv.lower().encode() + b"\0")
with open(path, "rb", buffering=0) as source:
    while True:
        chunk = source.read(1024 * 1024)
        if not chunk:
            break
        sha.update(chunk)
        mac.update(chunk)
print(sha.hexdigest() + "\t" + mac.hexdigest())
' "$file" "$mac_key" "$iv" "$BUNDLE_ENCRYPTION_SCHEME")" || return 1
  else
    sha="$(sha256_file "$file")" || return 1
    mac="$(bundle_hmac_sha256_file "$file" "$mac_key" "$iv")" || return 1
    result="${sha}"$'\t'"${mac}"
  fi

  IFS=$'\t' read -r sha mac extra <<<"$result"
  [[ -z "$extra" ]] || return 1
  valid_sha256 "$sha" && valid_sha256 "$mac" || return 1
  printf '%s\t%s\n' "${sha,,}" "${mac,,}"
}

verify_bundle_digests() {
  local file="$1" mac_key="$2" iv="$3" expected_sha="$4" expected_mac="$5"
  local actual_sha actual_mac extra
  valid_sha256 "$expected_sha" && valid_sha256 "$expected_mac" || return 2
  IFS=$'\t' read -r actual_sha actual_mac extra < <(
    bundle_file_digests "$file" "$mac_key" "$iv"
  ) || return 1
  [[ -z "$extra" ]] || return 1
  [[ "${actual_sha,,}" == "${expected_sha,,}" &&
    "${actual_mac,,}" == "${expected_mac,,}" ]]
}

gzip_compress_stream() {
  local level="${DOCKER_MIGRATE_GZIP_LEVEL:-6}"
  [[ "$level" =~ ^[1-9]$ ]] || level=6
  if command -v pigz >/dev/null 2>&1; then
    pigz "-${level}" -c
  else
    gzip "-${level}" -c
  fi
}

bundle_pack_encrypt_directory() {
  local bundle_root="$1" member="$2" output="$3"
  local encryption_key="$4" mac_key="$5" iv="$6" count_file="${7:-}"
  local result sha mac extra rc=0
  [[ -d "${bundle_root}/${member}" ]] || return 1
  valid_hex_length "$encryption_key" 64 || return 2
  valid_hex_length "$mac_key" 64 || return 2
  valid_hex_length "$iv" 32 || return 2
  command -v openssl >/dev/null 2>&1 || return 127
  rm -f -- "$output"

  if command -v python3 >/dev/null 2>&1; then
    # сжатие、шифрование、Запись на диск и оба summary в одном пайплайне：больше не генерировать открытый текст tar.gz，
    # для шифротекста также не нужно ради HMAC/SHA Ещё раз полностью прочитать с диска。
    if result="$(
      tar -C "$bundle_root" -cf - "$member" |
        progress_meter "$count_file" |
        gzip_compress_stream |
        openssl enc -aes-256-ctr -nosalt -K "$encryption_key" -iv "$iv" |
        python3 -c '
import hashlib
import hmac
import sys

output, key_hex, iv, scheme = sys.argv[1:]
sha = hashlib.sha256()
mac = hmac.new(bytes.fromhex(key_hex), digestmod=hashlib.sha256)
mac.update(b"docker-migrate:" + scheme.encode() + b"\0" + iv.lower().encode() + b"\0")
with open(output, "wb", buffering=0) as target:
    while True:
        chunk = sys.stdin.buffer.read(1024 * 1024)
        if not chunk:
            break
        target.write(chunk)
        sha.update(chunk)
        mac.update(chunk)
print(sha.hexdigest() + "\t" + mac.hexdigest())
' "$output" "$mac_key" "$iv" "$BUNDLE_ENCRYPTION_SCHEME"
    )"; then
      :
    else
      rc=$?
      rm -f -- "$output"
      return "$rc"
    fi
  else
    #  нет  Python Сохранить потоковое сжатие, шифрование и совместимость формата，После генерации откатиться к сканированию по digest。
    if tar -C "$bundle_root" -cf - "$member" |
      progress_meter "$count_file" |
      gzip_compress_stream |
      openssl enc -aes-256-ctr -nosalt -K "$encryption_key" -iv "$iv" \
        -out "$output"; then
      result="$(bundle_file_digests "$output" "$mac_key" "$iv")" || {
        rc=$?
        rm -f -- "$output"
        return "$rc"
      }
    else
      rc=$?
      rm -f -- "$output"
      return "$rc"
    fi
  fi

  IFS=$'\t' read -r sha mac extra <<<"$result"
  if [[ -n "$extra" ]] || ! valid_sha256 "$sha" || ! valid_sha256 "$mac"; then
    rm -f -- "$output"
    return 1
  fi
  printf '%s\t%s\n' "${sha,,}" "${mac,,}"
}

bundle_decrypt_file() {
  local input="$1" output="$2" encryption_key="$3" iv="$4"
  local partial="${output}.partial.$$"
  [[ -f "$input" && "$input" != "$output" ]] || return 1
  valid_hex_length "$encryption_key" 64 || return 2
  valid_hex_length "$iv" 32 || return 2
  command -v openssl >/dev/null 2>&1 || return 127
  rm -f "$partial"
  if openssl enc -d -aes-256-ctr -nosalt -K "$encryption_key" -iv "$iv" \
    -in "$input" -out "$partial"; then
    mv "$partial" "$output"
  else
    rm -f "$partial"
    return 1
  fi
}

# структура пакета миграции：контрольный список проверки、manifest и проверка безопасности архива、статистика результатов восстановления。

json_array_from_lines() {
  if [[ $# -eq 0 ]]; then
    echo '[]'
    return 0
  fi
  # отфильтровать пустые строки，Избежать сериализации пустого массива в [""]。
  printf '%s\n' "$@" | awk 'NF' | jq -R . | jq -cs .
}

generate_bundle_checksums() {
  local bundle_dir="$1"
  local manifest="${bundle_dir}/checksums.sha256"
  local file rel digest
  : >"$manifest"
  while IFS= read -r -d '' file; do
    rel="${file#"${bundle_dir}/"}"
    case "$rel" in checksums.sha256 | restore.sh | .docker_migrate_rollback/*) continue ;; esac
    digest="$(sha256_file "$file")" || {
      RED "[ERR] в системе отсутствует SHA-256 утилита（sha256sum/shasum/openssl）。"
      return 1
    }
    printf '%s\t%s\n' "$digest" "$rel" >>"$manifest"
  done < <(find "$bundle_dir" -type f -print0)
}

verify_bundle_checksums() {
  local bundle_dir="$1"
  local manifest="${bundle_dir}/checksums.sha256"
  local expected rel file actual count=0
  local -A verified_paths=()
  [[ -f "$manifest" ]] || {
    RED "[ERR] в пакете миграции отсутствует checksums.sha256。"
    return 1
  }
  while IFS=$'\t' read -r expected rel; do
    [[ -n "$expected" && -n "$rel" ]] || continue
    case "$rel" in
      /* | .. | ../* | */../* | */..)
        RED "[ERR] Контрольный список содержит опасные пути：$rel"
        return 1
        ;;
    esac
    file="${bundle_dir}/${rel}"
    [[ -f "$file" ]] || {
      RED "[ERR] в пакете миграции отсутствует файл：$rel"
      return 1
    }
    actual="$(sha256_file "$file")" || return 1
    [[ "$actual" == "$expected" ]] || {
      RED "[ERR] Проверка целостности файла не пройдена：$rel"
      return 1
    }
    verified_paths["$rel"]=1
    count=$((count + 1))
  done <"$manifest"
  ((count > 0)) || {
    RED "[ERR] список проверки пуст。"
    return 1
  }
  while IFS= read -r -d '' file; do
    rel="${file#"${bundle_dir}/"}"
    case "$rel" in checksums.sha256 | restore.sh | .docker_migrate_rollback/*) continue ;; esac
    if [[ -z "${verified_paths["$rel"]+present}" ]]; then
      RED "[ERR] Миграция включает файлы вне контрольного списка：$rel"
      return 1
    fi
  done < <(find "$bundle_dir" -type f -print0)
}

bundle_manifest_is_safe() {
  local bundle_dir="$1" manifest run name metadata_name
  manifest="${bundle_dir}/manifest.json"
  [[ -f "$manifest" ]] || return 1
  jq -e '
    type == "object" and
    (.images | type == "array") and
    (.networks | type == "array") and
    (.projects | type == "array") and
    (.volumes | type == "array") and
    (.binds | type == "array") and
    (.runs | type == "array") and
    all(.networks[]; type == "object" and (.name | type == "string")) and
    all(.runs[]; type == "string" and test("^runs/[A-Za-z0-9][A-Za-z0-9_.-]*\\.sh$")) and
    all(.projects[];
      (.name | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9_.-]*$")) and
      (.working_dir // "" | type == "string" and
        (. == "" or (startswith("/") and (test("(^|/)\\.\\.(/|$)") | not) and
          all(explode[]; . >= 32 and . != 127))))
    ) and
    all(.volumes[]; (.name | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9_.-]*$"))) and
    all(.binds[];
      (.host | type == "string" and startswith("/") and . != "/" and
        (test("(^|/)\\.\\.(/|$)") | not) and
        all(explode[]; . >= 32 and . != 127)) and
      (.file | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9_.-]*\\.tgz$")) and
      ((.link // null) == null or (.link | type == "string" and startswith("/") and . != "/" and
        (test("(^|/)\\.\\.(/|$)") | not) and
        all(explode[]; . >= 32 and . != 127)))
    )
  ' "$manifest" >/dev/null || return 1

  while IFS= read -r run; do
    [[ -f "${bundle_dir}/${run}" ]] || return 1
    name="${run#runs/}"
    name="${name%.sh}"
    [[ -f "${bundle_dir}/meta/${name}.inspect.json" ]] || return 1
    metadata_name="$(jq -r '.[0].Name | ltrimstr("/")' \
      "${bundle_dir}/meta/${name}.inspect.json" 2>/dev/null || true)"
    [[ "$metadata_name" == "$name" ]] || return 1
  done < <(jq -r '.runs[]' "$manifest")
}

archive_layout_is_safe() {
  local archive="$1"
  local entry
  # В одном проходе по списку членов архива одновременно проверить читаемость и пути；pipefail будет сохранено tar
  # Состояние при сбое распаковки списка，Чтобы не распаковывать целиком ради кода выхода gzip поток。
  tar -tzf "$archive" 2>/dev/null |
    while IFS= read -r entry; do
      case "$entry" in
        /* | .. | ../* | */../* | */..) exit 1 ;;
      esac
    done || return 1
  # Верхний пакет миграции не должен содержать symlink или hard link；Отклонение не даёт обойти путь распаковки。
  ! tar -tvzf "$archive" | awk 'substr($1,1,1) ~ /^[lh]$/ { bad=1 } END { exit bad ? 0 : 1 }'
}

restore_target_container_names() {
  local bundle_dir="$1" run project service found_service inspect_file
  [[ -f "${bundle_dir}/manifest.json" ]] || return 0
  while IFS= read -r run; do
    [[ -n "$run" ]] || continue
    basename "${run%.sh}"
  done < <(jq -r '.runs[]?' "${bundle_dir}/manifest.json" 2>/dev/null || true)
  while IFS= read -r project; do
    [[ -n "$project" ]] || continue
    found_service=0
    for inspect_file in "${bundle_dir}"/meta/*.inspect.json; do
      [[ -f "$inspect_file" ]] || continue
      service="$(jq -r --arg project "$project" '
        if (.[0].Config.Labels["com.docker.compose.project"] // "") == $project
        then .[0].Config.Labels["com.docker.compose.service"] // empty
        else empty end
      ' "$inspect_file" 2>/dev/null || true)"
      [[ -n "$service" ]] || continue
      found_service=1
      docker ps -a --filter "label=com.docker.compose.project=${project}" \
        --filter "label=com.docker.compose.service=${service}" \
        --format '{{.Names}}' 2>/dev/null || true
    done
    if ((found_service == 0)); then
      docker ps -a --filter "label=com.docker.compose.project=${project}" \
        --format '{{.Names}}' 2>/dev/null || true
    fi
  done < <(jq -r '.projects[]?.name' "${bundle_dir}/manifest.json" 2>/dev/null || true)
}

collect_restore_result_metrics() {
  local bundle_dir="$1" name state
  local total=0 running=0 paused=0 stopped=0 missing=0 volumes=0 binds=0
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    total=$((total + 1))
    state="$(docker inspect -f '{{.State.Status}}' "$name" 2>/dev/null || true)"
    case "$state" in
      running | restarting) running=$((running + 1)) ;;
      paused) paused=$((paused + 1)) ;;
      created | exited | dead | removing) stopped=$((stopped + 1)) ;;
      *) missing=$((missing + 1)) ;;
    esac
  done < <(restore_target_container_names "$bundle_dir" | awk 'NF && !seen[$0]++')
  if [[ -f "${bundle_dir}/manifest.json" ]]; then
    volumes="$(jq -r '.volumes | length' "${bundle_dir}/manifest.json" 2>/dev/null || echo 0)"
    binds="$(jq -r '.binds | length' "${bundle_dir}/manifest.json" 2>/dev/null || echo 0)"
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$total" "$running" "$paused" "$stopped" "$missing" "$volumes" "$binds"
}

# план миграции（plan.json）：На новом сервере до загрузки пакета миграции использовать это для префлайта。
#
# На источнике упаковка по списку миграции и конфигурации контейнеров，содержимое только“что нужно для миграции”：CPU архитектура、
# порт контейнера、сетевой сегмент、Размеры volume и каталогов и т. п.，Нет рабочих данных。он также включается в пакет миграции，
# Отдельно шифруется и выкладывается вместе с пакетом миграции；Новый сервер вычисляет адрес из той же ссылки，
# Пользователю достаточно скопировать одну ссылку。

# ссылка скачивания → адрес плана миграции：под тем же случайным путём， .tar.gz.enc заменить на .plan。
plan_url_from_bundle_url() {
  local url="${1%%#*}"
  [[ "$url" == *.tar.gz.enc ]] || return 1
  printf '%s.plan\n' "${url%.tar.gz.enc}"
}

# Планируется иное, чем в пакете миграции IV：тот же CTR Ключ нельзя использовать повторно IV。
plan_iv() {
  printf 'docker-migrate-plan:%s' "${1,,}" | openssl dgst -sha256 2>/dev/null | awk '{print substr($NF, 1, 32)}'
}

# создать план миграции（вывод в stdout）。
plan_build() {
  local bundle_dir="$1" images_bytes="${2:-0}" plain_bytes
  plain_bytes="$(path_size_bytes "$bundle_dir")"
  jq -n \
    --arg arch "$(docker info --format '{{.Architecture}}' 2>/dev/null || uname -m)" \
    --arg docker "$(docker version --format '{{.Server.Version}}' 2>/dev/null || true)" \
    --argjson images_bytes "${images_bytes:-0}" \
    --argjson plain_bytes "${plain_bytes:-0}" \
    --slurpfile manifest "${bundle_dir}/manifest.json" \
    --slurpfile metas <(cat "${bundle_dir}"/meta/*.inspect.json 2>/dev/null || true) '
    ($manifest[0]) as $m |
    ([$m.projects[]?.name]) as $projects |
    {
      version: 1,
      source: {arch: $arch, docker: $docker},
      sizes: {
        bundle: $plain_bytes,
        images: $images_bytes,
        volumes: ([$m.volumes[]?.bytes // 0] | add // 0),
        binds: ([$m.binds[]?.bytes // 0] | add // 0)
      },
      needs_compose: (($projects | length) > 0),
      projects: $projects,
      containers: [$metas[] | .[0] |
        (.Config.Labels["com.docker.compose.project"] // "") as $project |
        {
          name: (.Name | ltrimstr("/")),
          project: (if ($projects | index($project)) then $project else "" end),
          network_mode: (.HostConfig.NetworkMode // "default"),
          runtime: (.HostConfig.Runtime // ""),
          devices: [.HostConfig.Devices[]?.PathOnHost],
          memory: (.HostConfig.Memory // 0),
          ports: [(.HostConfig.PortBindings // {}) | to_entries[] | .key as $c | .value[]? |
            select((.HostPort // "") != "") |
            {host_ip: (.HostIp // ""), host_port: .HostPort,
             container_port: ($c | split("/")[0]), proto: ($c | split("/")[1] // "tcp")}],
          networks: [(.NetworkSettings.Networks // {}) | to_entries[] |
            {name: .key, ip: (.value.IPAMConfig.IPv4Address // "")}],
          volumes: [.Mounts[]? | select(.Type == "volume") | .Name],
          binds: [.Mounts[]? | select(.Type == "bind") | .Source]
        }],
      volumes: [$m.volumes[]? | {name, driver: (.driver // "local"), opts: (.opts // {}), bytes: (.bytes // 0)}],
      binds: [$m.binds[]? | {host, link: (.link // ""), bytes: (.bytes // 0)}],
      networks: [$m.networks[]? | {name, driver: (.driver // "bridge"),
        subnets: [.ipam.config[]?.Subnet // empty],
        compose: ((.labels // {})["com.docker.compose.network"] != null)}]
    }'
}

# зашифровать план миграции：Первая строка выходного файла — подпись（HMAC），далее следует шифротекст。
plan_encrypt() {
  local input="$1" output="$2" encryption_key="$3" mac_key="$4" iv="$5" piv tmp mac
  piv="$(plan_iv "$iv")"
  valid_hex_length "$piv" 32 || return 1
  tmp="${output}.cipher.$$"
  openssl enc -aes-256-ctr -nosalt -K "$encryption_key" -iv "$piv" -in "$input" -out "$tmp" || {
    rm -f "$tmp"
    return 1
  }
  mac="$(bundle_hmac_sha256_file "$tmp" "$mac_key" "$piv")" || {
    rm -f "$tmp"
    return 1
  }
  {
    printf '%s\n' "$mac"
    cat "$tmp"
  } >"$output"
  rm -f "$tmp"
}

# Проверить подпись и расшифровать план миграции。при несовпадении подписи возвращает 2（Файл изменён или ссылка неполная）。
plan_decrypt() {
  local input="$1" output="$2" encryption_key="$3" mac_key="$4" iv="$5" piv tmp mac
  piv="$(plan_iv "$iv")"
  valid_hex_length "$piv" 32 || return 1
  mac="$(head -n1 "$input" 2>/dev/null || true)"
  valid_sha256 "$mac" || return 2
  tmp="${output}.cipher.$$"
  tail -c +66 "$input" >"$tmp" || return 1
  if [[ "$(bundle_hmac_sha256_file "$tmp" "$mac_key" "$piv" 2>/dev/null || true)" != "${mac,,}" ]]; then
    rm -f "$tmp"
    return 2
  fi
  openssl enc -d -aes-256-ctr -nosalt -K "$encryption_key" -iv "$piv" -in "$tmp" -out "$output" ||
    {
      rm -f "$tmp"
      return 1
    }
  rm -f "$tmp"
  jq -e '.version == 1' "$output" >/dev/null 2>&1 || return 1
}

# префлайт миграции：при скачивании пакета миграции、До изменений на новом сервере，По плану миграции найти проблемы, из‑за которых миграция провалится。
#
# проблемы трёх уровней：
#   info  только уведомление，без остановки（например Docker версия устарела）
#   ask   Миграция провалится, но это можно обработать，Остановиться, чтобы пользователь выбрал целенаправленно（если порт занят）
#   stop  невозможно продолжить（например CPU архитектура отличается）
# выбор пользователя записывается в“решения восстановления”файл（JSON），Restore-скрипт выполняет по нему：сменить порт、пропустить проект、
# переключить на автоназначение IP  и т.д.。для логики проверки python3 реализация（На новом сервере при восстановлении это и так нужно）。

# вывести результат проверки JSON：{"issues": [...], "summary": {...}}。
preflight_collect() {
  local plan="$1" decisions="$2" base_dir="$3"
  python3 - "$plan" "$decisions" "$base_dir" <<'PREFLIGHT_PY'
import ipaddress
import json
import os
import re
import shutil
import subprocess
import sys

plan_path, decisions_path, base_dir = sys.argv[1:4]
plan = json.load(open(plan_path))
try:
    decisions = json.load(open(decisions_path))
except (OSError, ValueError):
    decisions = {}
issues = []


def run(cmd):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=30)
        return p.returncode, p.stdout.decode("utf-8", "replace")
    except (OSError, subprocess.TimeoutExpired):
        return 127, ""


def human(n):
    n = float(n or 0)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            if unit == "B" or n >= 10:
                return "%d%s" % (n, unit)
            return ("%.1f" % n).rstrip("0").rstrip(".") + unit
        n /= 1024


def cjk_spaced(text):
    """китайская вёрстка текста：Пробел рядом с латиницей или цифрами，Рядом с китайским или полноширинными символами — без пробела。"""
    if not text:
        return text
    left = " " if ord(text[0]) < 128 and text[0].isalnum() else ""
    right = " " if ord(text[-1]) < 128 and text[-1].isalnum() else ""
    return left + text + right


def add(level, kind, title, hint="", **data):
    item = {"level": level, "type": kind, "title": title, "hint": hint}
    item.update(data)
    issues.append(item)


def free_bytes(path):
    path = os.path.abspath(path or "/")
    while not os.path.exists(path) and path != "/":
        path = os.path.dirname(path)
    try:
        st = os.statvfs(path)
        return st.f_bavail * st.f_frsize, os.stat(path).st_dev
    except OSError:
        return None, None


skip_projects = set(decisions.get("skip_projects", []))
skip_containers = set(decisions.get("skip_containers", []))
replace_containers = set(decisions.get("replace_containers", []))
replace_projects = set(decisions.get("replace_projects", []))
keep_volumes = set(decisions.get("keep_volumes", []))
auto_subnet = set(decisions.get("auto_subnet", []))
reuse_network = set(decisions.get("reuse_network", []))
auto_ip = {(x.get("container"), x.get("network")) for x in decisions.get("auto_ip", [])}
port_map = {}
for item in decisions.get("port_map", []):
    key = (item.get("container"), item.get("host_ip", ""), str(item.get("host_port")),
           str(item.get("container_port")), item.get("proto", "tcp"))
    port_map[key] = str(item.get("new_port", ""))

containers = [c for c in plan.get("containers", [])
              if c.get("project", "") not in skip_projects and c["name"] not in skip_containers]
plan_names = {c["name"] for c in containers}
used_volumes = {v for c in containers for v in c.get("volumes", [])}
used_binds = {b for c in containers for b in c.get("binds", [])}

# ---------- Docker окружение ----------
rc, out = run(["docker", "info", "--format", "{{json .}}"])
try:
    info = json.loads(out) if rc == 0 else {}
except ValueError:
    info = {}

arch_alias = {"x86_64": "amd64", "amd64": "amd64", "aarch64": "arm64", "arm64": "arm64",
              "armv7l": "arm", "armhf": "arm", "arm": "arm"}
src_arch = plan.get("source", {}).get("arch", "")
dst_arch = info.get("Architecture", "") or os.uname().machine
if src_arch and dst_arch and arch_alias.get(src_arch, src_arch) != arch_alias.get(dst_arch, dst_arch):
    add("stop", "arch",
        "двух серверов CPU разный тип：исходный сервер — %s，новый сервер — %s" % (src_arch, dst_arch),
        "Образ контейнера можно запускать только на CPU сервере того же типа，Используйте новый сервер того же типа, что и старый")


def version_tuple(v):
    nums = re.findall(r"\d+", v or "")
    return tuple(int(x) for x in nums[:2]) if len(nums) >= 2 else None


src_ver = plan.get("source", {}).get("docker", "")
dst_ver = info.get("ServerVersion", "")
if version_tuple(src_ver) and version_tuple(dst_ver) and version_tuple(dst_ver) < version_tuple(src_ver):
    add("info", "docker_version",
        "нового сервера Docker（%s）чем на исходном сервере（%s）старый，обычно не влияет на миграцию" % (dst_ver, src_ver))

if any(c.get("project") for c in containers):
    has_plugin = run(["docker", "compose", "version"])[0] == 0
    if not has_plugin and not shutil.which("docker-compose"):
        add("stop", "compose",
            "для миграции Compose проект，Но на новом сервере не установлено Docker Compose",
            "сначала установить Docker Compose（например apt install docker-compose-plugin）повторите снова")

runtimes = set((info.get("Runtimes") or {}).keys())
for c in containers:
    rt = c.get("runtime", "")
    if rt and rt != "runc" and runtimes and rt not in runtimes:
        add("stop", "runtime", "контейнер %s нужно %s runtime，на новом сервере не установлено" % (c["name"], rt),
            "Сначала установите на новом сервере（например NVIDIA для GPU нужна установка NVIDIA Container Toolkit）повторите снова")
    for dev in c.get("devices", []):
        if dev and not os.path.exists(dev):
            add("stop", "device", "контейнер %s требуется устройство %s，на новом сервере нет" % (c["name"], dev),
                "Убедиться, что на новом сервере есть это железо и установлен драйвер")

volume_plugins = set((info.get("Plugins") or {}).get("Volume") or [])
for v in plan.get("volumes", []):
    if v["name"] not in used_volumes:
        continue
    driver = v.get("driver", "local")
    if driver != "local" and volume_plugins and driver not in volume_plugins:
        add("stop", "volume_plugin", "том данных %s использовать %s хранилище плагинов，На новом сервере не установлен этот plugin" % (v["name"], driver),
            "Сначала установите на новом сервере %s повторите после плагина томов" % driver)

mem_total = info.get("MemTotal") or 0
mem_need = sum(int(c.get("memory") or 0) for c in containers)
if mem_total and mem_need > mem_total:
    add("info", "memory", "Суммарный лимит памяти контейнеров %s，Превышает объём памяти нового сервера %s，При нехватке памяти контейнер может быть убит системой"
        % (human(mem_need), human(mem_total)))

# ---------- место на диске ----------
sizes = plan.get("sizes", {})
bundle = int(sizes.get("bundle") or 0)
kept_volume_bytes = sum(int(v.get("bytes") or 0) for v in plan.get("volumes", [])
                        if v["name"] in keep_volumes or v["name"] not in used_volumes)
docker_need = int(sizes.get("images") or 0) + int(sizes.get("volumes") or 0) - kept_volume_bytes
# При ручном восстановлении в уже распакованном пакете，Место уже занято загрузкой и распаковкой，больше не вычислять。
skip_base = os.environ.get("PREFLIGHT_SKIP_BASE_DISK") == "1"
if skip_base:
    bundle = 0
base_need = 2 * bundle
base_free, base_dev = free_bytes(base_dir)
root_free, root_dev = free_bytes(info.get("DockerRootDir") or "/var/lib/docker")
if base_free is not None and root_free is not None and base_dev == root_dev:
    # тот же диск：Распакованный пакет и загруженные образы、Volume будут существовать одновременно。
    total = max(base_need, bundle + docker_need)
    if base_free < total:
        add("ask", "disk_base",
            "недостаточно места на диске：для миграции нужно примерно %s，%s на диске осталось %s" % (human(total), base_dir, human(base_free)),
            "освободите диск и проверьте снова，или укажите другой каталог с большим свободным местом для скачивания",
            need=total, free=base_free)
    elif base_free < total * 1.2:
        add("info", "disk_tight", "мало места на диске：для миграции нужно примерно %s，остаток %s" % (human(total), human(base_free)))
else:
    if base_free is not None and base_free < base_need:
        add("ask", "disk_base",
            "недостаточно места на диске：Загрузка и распаковка займут около %s，%s на диске осталось %s" % (human(base_need), base_dir, human(base_free)),
            "освободите диск и проверьте снова，или укажите другой каталог с большим свободным местом для скачивания",
            need=base_need, free=base_free)
    root = info.get("DockerRootDir") or "/var/lib/docker"
    if root_free is not None and root_free < docker_need:
        add("ask", "disk_docker",
            "недостаточно места на диске：Docker Для образов и volume нужно около %s，%s на диске осталось %s" % (human(docker_need), root, human(root_free)),
            "освободите диск и проверьте снова（docker system prune Можно очистить неиспользуемые образы и контейнеры）",
            need=docker_need, free=root_free)

for b in plan.get("binds", []):
    if b["host"] not in used_binds and (not b.get("link") or b["link"] not in used_binds):
        continue
    need = int(b.get("bytes") or 0)
    free, _ = free_bytes(b["host"])
    if free is not None and need and free < need:
        add("ask", "disk_bind",
            "недостаточно места на диске：каталог %s требуется примерно %s，на диске осталось %s" % (b["host"], human(need), human(free)),
            "Освободите место на диске и проверьте снова", need=need, free=free)

# ---------- уже существующего одноимённого контейнера、Compose проект、том данных ----------
rc, out = run(["docker", "ps", "-a", "--format",
               '{{.Names}}\t{{.Label "com.docker.compose.project"}}\t{{.Ports}}'])
existing = {}
for line in out.splitlines():
    parts = line.split("\t")
    if len(parts) >= 3:
        existing[parts[0]] = {"project": parts[1], "ports": parts[2]}
existing_projects = {e["project"] for e in existing.values() if e["project"]}
policy = os.environ.get("RESTORE_EXISTING", "")

for c in containers:
    if c.get("project") or c["name"] not in existing or c["name"] in replace_containers:
        continue
    if policy == "fail":
        add("stop", "existing_container", "на новом сервере уже есть контейнер с таким именем %s（RESTORE_EXISTING=fail замена запрещена）" % c["name"],
            "удалить этот контейнер，или используйте RESTORE_EXISTING=replace")
    elif policy not in ("replace", "skip"):
        add("ask", "existing_container", "на новом сервере уже есть контейнер с таким именем %s" % c["name"], container=c["name"])
for project in sorted({c["project"] for c in containers if c.get("project")}):
    if project not in existing_projects or project in replace_projects:
        continue
    if policy == "fail":
        add("stop", "existing_project", "на новом сервере уже есть одноимённый Compose проект %s（RESTORE_EXISTING=fail замена запрещена）" % project,
            "Удалить контейнеры этого проекта，или используйте RESTORE_EXISTING=replace")
    elif policy not in ("replace", "skip"):
        add("ask", "existing_project", "на новом сервере уже есть одноимённый Compose проект %s" % project, project=project)

for v in plan.get("volumes", []):
    if v["name"] not in used_volumes or v["name"] in keep_volumes:
        continue
    rc, out = run(["docker", "volume", "inspect", v["name"]])
    if rc != 0:
        continue
    try:
        cur = json.loads(out)[0]
    except (ValueError, IndexError):
        continue
    if (cur.get("Driver") or "local") != v.get("driver", "local") or (cur.get("Options") or {}) != (v.get("opts") or {}):
        add("ask", "volume_mismatch",
            "На новом сервере уже есть volume с тем же именем %s，Но способ хранения отличается от старого сервера" % v["name"], volume=v["name"])
    else:
        add("info", "volume_replace", "том данных %s уже существует，Перенесённые данные его заменят（при сбое автоматически откатывается）" % v["name"])

# ---------- сеть ----------
target_nets = {}
rc, out = run(["docker", "network", "ls", "-q"])
ids = out.split()
if ids:
    rc, out = run(["docker", "network", "inspect"] + ids)
    try:
        for n in json.loads(out) if rc == 0 else []:
            target_nets[n["Name"]] = {
                "driver": n.get("Driver", ""),
                "subnets": [c.get("Subnet") for c in (n.get("IPAM") or {}).get("Config") or [] if c.get("Subnet")],
                "ips": {(v.get("IPv4Address") or "").split("/")[0]: v.get("Name", "")
                        for v in (n.get("Containers") or {}).values()},
            }
    except ValueError:
        pass

plan_nets = {n["name"]: n for n in plan.get("networks", [])}
used_nets = {net["name"] for c in containers for net in c.get("networks", [])}
for name, net in plan_nets.items():
    if name not in used_nets or name in ("bridge", "host", "none") or net.get("compose"):
        continue
    if net.get("driver") in ("macvlan", "ipvlan"):
        add("info", "macvlan", "сеть %s использовать %s，Нужно, чтобы имя сетевой карты на новом сервере совпадало со старым" % (name, net["driver"]))
    if name in reuse_network or name in auto_subnet:
        continue
    wanted = [s for s in net.get("subnets", []) if s]
    if name in target_nets:
        have = target_nets[name]
        if sorted(have["subnets"]) != sorted(wanted) or have["driver"] != net.get("driver", "bridge"):
            add("ask", "network_mismatch",
                "На новом сервере уже есть сеть с таким именем %s，но подсеть другая（исходный сервер %s，новый сервер %s）"
                % (name, "、".join(wanted) or "авто", "、".join(have["subnets"]) or "авто"), network=name)
        continue
    for subnet in wanted:
        try:
            mine = ipaddress.ip_network(subnet, strict=False)
        except ValueError:
            continue
        clash = None
        for other, have in target_nets.items():
            for s in have["subnets"]:
                try:
                    if mine.overlaps(ipaddress.ip_network(s, strict=False)):
                        clash = (other, s)
                except (ValueError, TypeError):
                    pass
        if clash:
            add("ask", "subnet_conflict",
                "сеть %s подсеть для использования %s И сеть на новом сервере %s（%s）перекрытие" % (name, subnet, clash[0], clash[1]),
                network=name)
            break

for c in containers:
    for net in c.get("networks", []):
        ip = net.get("ip", "")
        name = net["name"]
        if not ip or name in reuse_network or name in auto_subnet or (c["name"], name) in auto_ip:
            continue
        holder = target_nets.get(name, {}).get("ips", {}).get(ip)
        if holder and holder != c["name"] and holder not in plan_names:
            add("ask", "ip_conflict", "сеть %s  в  IP %s занят контейнером %s использовать，контейнер %s он необходим" % (name, ip, holder, c["name"]),
                container=c["name"], network=name)

# ---------- порт ----------
WILD = {"", "0.0.0.0", "::", "*", "[::]"}


def parse_listeners():
    found = []
    tool = None
    for proto, flag in (("tcp", "-Hltnp"), ("udp", "-Hlunp")):
        rc, out = run(["ss", flag])
        if rc != 0:
            rc, out = run(["ss", flag.replace("p", "")])
        if rc != 0:
            continue
        tool = "ss"
        for line in out.splitlines():
            cols = line.split()
            if len(cols) < 5:
                continue
            local = cols[3]
            host, _, port = local.rpartition(":")
            host = host.strip("[]").split("%")[0]
            proc = ""
            m = re.search(r'users:\(\("([^"]+)",pid=(\d+)', line)
            if m:
                proc = "%s（процесс %s）" % (m.group(1), m.group(2))
            if port.isdigit():
                found.append((proto, host, port, proc))
    return tool, found


tool, listeners = parse_listeners()
docker_ports = {}
for cname, e in existing.items():
    for m in re.finditer(r"([0-9a-fA-F:.\[\]]*):(\d+)->\d+/(tcp|udp)", e["ports"]):
        docker_ports.setdefault((m.group(3), m.group(2)), cname)


def port_holder(proto, host_ip, port):
    owner = docker_ports.get((proto, port))
    if owner:
        return "контейнер %s" % owner, owner
    for p, host, lport, proc in listeners:
        if p == proto and lport == port and (host_ip in WILD or host in WILD or host == host_ip):
            if "docker-proxy" in proc:
                continue
            return proc or "другие программы", None
    return None, None


requested = set()
for c in containers:
    if c.get("network_mode", "") == "host" or c.get("network_mode", "").startswith("container:"):
        continue
    for p in c.get("ports", []):
        key = (c["name"], p.get("host_ip", ""), str(p["host_port"]), str(p["container_port"]), p.get("proto", "tcp"))
        port = port_map.get(key, str(p["host_port"]))
        if not port:
            continue
        requested.add((p.get("proto", "tcp"), port))
        holder, owner = port_holder(p.get("proto", "tcp"), p.get("host_ip", ""), port)
        if not holder:
            continue
        # Порт занимает одноимённый контейнер, который будет заменён：При восстановлении сначала остановит，не считается конфликтом。
        if owner and owner in plan_names:
            continue
        busy = {(pr, po) for pr, _, po, _ in listeners} | set(docker_ports.keys()) | requested
        suggest = next((str(x) for x in range(int(port) + 1, min(int(port) + 200, 65536))
                        if (p.get("proto", "tcp"), str(x)) not in busy), "")
        add("ask", "port",
            "порт %s занят %sзанятость，%sнужно использовать его" % (port, cjk_spaced(holder),
                ("Compose проект %s контейнер %s " % (c["project"], c["name"])) if c.get("project") else ("контейнер %s " % c["name"])),
            container=c["name"], project=c.get("project", ""), host_ip=p.get("host_ip", ""),
            host_port=str(p["host_port"]), current_port=port, container_port=str(p["container_port"]),
            proto=p.get("proto", "tcp"), holder=holder, suggest=suggest)
if tool is None and any(c.get("ports") for c in containers):
    add("info", "port_unchecked", "на новом сервере нет ss команда，Заранее нельзя проверить занятость порта")

need = max(base_need, bundle + docker_need)
json.dump({"issues": issues, "summary": {"containers": len(containers), "need_bytes": need}},
          sys.stdout, ensure_ascii=False)
PREFLIGHT_PY
}

# ---------- файл решений восстановления ----------

preflight_decide() {
  local file="$1" filter="$2"
  shift 2
  local tmp="${file}.tmp.$$"
  [[ -s "$file" ]] || printf '{}\n' >"$file"
  jq "$@" "$filter" "$file" >"$tmp" && mv "$tmp" "$file"
}

# Прочитать номер варианта；Enter — значение по умолчанию。В неинтерактивном режиме — значения по умолчанию。
preflight_choose() {
  local max="$1" default="$2" answer
  while :; do
    printf 'выберите [%s]：' "$default" >&2
    read -r answer </dev/tty || answer=""
    answer="${answer:-$default}"
    if [[ "$answer" =~ ^[0-9]+$ ]] && ((answer >= 1 && answer <= max)); then
      printf '%s\n' "$answer"
      return 0
    fi
    printf 'введите 1  до  %s число между。\n' "$max" >&2
  done
}

preflight_option() {
  printf '  %s) %s\n' "$1" "$2" >&2
}

# обработать один“требуется выбор пользователя”проблема。вернуться 0 означает обработано（Или выбрана повторная проверка），
# вернуться 1 Означает отмену пользователем。auto=1 Автоматически применяется рекомендуемый подход，При невозможности автообработки — вернуть 1。
preflight_resolve() {
  local issue="$1" decisions="$2" index="$3" total="$4" auto="$5"
  local kind title choice container project port new_port network volume
  kind="$(jq -r '.type' <<<"$issue")"
  title="$(jq -r '.title' <<<"$issue")"
  container="$(jq -r '.container // ""' <<<"$issue")"
  project="$(jq -r '.project // ""' <<<"$issue")"
  network="$(jq -r '.network // ""' <<<"$issue")"
  volume="$(jq -r '.volume // ""' <<<"$issue")"

  if [[ "$auto" != "1" ]]; then
    printf '\nпроблема %s/%s：' "$index" "$total" >&2
  fi
  case "$kind" in
    port)
      port="$(jq -r '.current_port' <<<"$issue")"
      new_port="$(jq -r '.suggest // ""' <<<"$issue")"
      if [[ -n "$project" ]]; then
        if [[ "$auto" == "1" ]]; then
          log_line "нельзя обработать автоматически：${title}"
          return 1
        fi
        printf '%s\n' "$(screen_color '1;33' "⚠️  порт занят，Compose проект ${project} не удалось запустить")" >&2
        printf '  %s\n' "$title" >&2
        printf '  Остановите программу, занимающую порт, самостоятельно，или изменить %s   compose После портов в файле — продолжить。\n' "$project" >&2
        preflight_option 1 "я уже обработал，проверить снова（рекомендуется）"
        preflight_option 2 "временно пропустить ${project} проект，Продолжить миграцию других контейнеров"
        preflight_option 3 "отменить восстановление"
        choice="$(preflight_choose 3 1)"
        case "$choice" in
          2) preflight_decide "$decisions" '.skip_projects = ((.skip_projects // []) + [$p] | unique) |
               .skipped_reasons = ((.skipped_reasons // []) + [{project: $p, reason: $r}])' \
            --arg p "$project" --arg r "порт ${port} занят" ;;
          3) return 1 ;;
        esac
        return 0
      fi
      if [[ "$auto" == "1" ]]; then
        [[ -n "$new_port" ]] || return 1
        choice=1
      else
        printf '%s\n' "$title" >&2
        if [[ -n "$new_port" ]]; then
          preflight_option 1 "использовать свободный порт ${new_port}（рекомендуется）"
        else
          preflight_option 1 "использовать другой порт（Рядом не найден свободный порт，требуется ввод вручную）"
        fi
        preflight_option 2 "введите другой порт"
        preflight_option 3 "Сначала остановлю программу, занимающую порт，затем проверьте снова"
        preflight_option 4 "Этот порт не открывать наружу"
        preflight_option 5 "отменить восстановление"
        choice="$(preflight_choose 5 1)"
      fi
      if [[ "$choice" == 1 && -z "$new_port" ]] || [[ "$choice" == 2 ]]; then
        while :; do
          printf 'новый порт：' >&2
          read -r new_port </dev/tty || new_port=""
          [[ "$new_port" =~ ^[0-9]+$ ]] && ((new_port >= 1 && new_port <= 65535)) && break
          printf 'введите 1  до  65535 номер порта между。\n' >&2
        done
        choice=1
      fi
      case "$choice" in
        1 | 4)
          [[ "$choice" == 1 ]] || new_port=""
          preflight_decide "$decisions" '
            .port_map = ([(.port_map // [])[] | select((.container == $c and .host_ip == $ip and
              .host_port == $hp and .container_port == $cp and .proto == $proto) | not)] +
              [{container: $c, host_ip: $ip, host_port: $hp, container_port: $cp, proto: $proto, new_port: $np}])' \
            --arg c "$container" --arg ip "$(jq -r '.host_ip' <<<"$issue")" \
            --arg hp "$(jq -r '.host_port' <<<"$issue")" --arg cp "$(jq -r '.container_port' <<<"$issue")" \
            --arg proto "$(jq -r '.proto' <<<"$issue")" --arg np "$new_port"
          ;;
        5) return 1 ;;
      esac
      ;;
    existing_container | existing_project)
      if [[ "$auto" == "1" ]]; then
        choice=1
      else
        printf '%s\n' "$title" >&2
        preflight_option 1 "заменить его（рекомендуется，При сбое миграции выполнится автоматический откат）"
        if [[ "$kind" == existing_project ]]; then
          preflight_option 2 "оставить существующее，пропустить этот проект"
        else
          preflight_option 2 "оставить существующее，пропустить этот контейнер"
        fi
        preflight_option 3 "отменить восстановление"
        choice="$(preflight_choose 3 1)"
      fi
      case "$kind:$choice" in
        existing_container:1) preflight_decide "$decisions" '.replace_containers = ((.replace_containers // []) + [$c] | unique)' --arg c "$container" ;;
        existing_container:2) preflight_decide "$decisions" '.skip_containers = ((.skip_containers // []) + [$c] | unique) |
          .skipped_reasons = ((.skipped_reasons // []) + [{container: $c, reason: "Сохранить существующие контейнеры на новом сервере"}])' --arg c "$container" ;;
        existing_project:1) preflight_decide "$decisions" '.replace_projects = ((.replace_projects // []) + [$p] | unique)' --arg p "$project" ;;
        existing_project:2) preflight_decide "$decisions" '.skip_projects = ((.skip_projects // []) + [$p] | unique) |
          .skipped_reasons = ((.skipped_reasons // []) + [{project: $p, reason: "Сохранить существующие проекты на новом сервере"}])' --arg p "$project" ;;
        *:3) return 1 ;;
      esac
      ;;
    ip_conflict | subnet_conflict | network_mismatch)
      if [[ "$auto" == "1" ]]; then
        choice=1
      else
        printf '%s\n' "$title" >&2
        case "$kind" in
          ip_conflict) preflight_option 1 "изменить на Docker автоназначение IP（рекомендуется）" ;;
          subnet_conflict) preflight_option 1 "  Docker Автовыбор подсети без конфликта，Контейнеры в сети — auto-assign IP（рекомендуется）" ;;
          network_mismatch) preflight_option 1 "Продолжить использовать уже существующую сеть на новом сервере，Контейнеру назначить автоматически IP（рекомендуется）" ;;
        esac
        preflight_option 2 "отменить восстановление"
        choice="$(preflight_choose 2 1)"
      fi
      [[ "$choice" == 1 ]] || return 1
      case "$kind" in
        ip_conflict) preflight_decide "$decisions" '.auto_ip = ((.auto_ip // []) + [{container: $c, network: $n}] | unique)' \
          --arg c "$container" --arg n "$network" ;;
        subnet_conflict) preflight_decide "$decisions" '.auto_subnet = ((.auto_subnet // []) + [$n] | unique)' --arg n "$network" ;;
        network_mismatch) preflight_decide "$decisions" '.reuse_network = ((.reuse_network // []) + [$n] | unique)' --arg n "$network" ;;
      esac
      ;;
    volume_mismatch)
      [[ "$auto" != "1" ]] || return 1
      printf '%s\n' "$title" >&2
      preflight_option 1 "отменить восстановление，Сначала обработаю этот volume（рекомендуется）"
      preflight_option 2 "Сохранить существующие volume，Не записывать перенесённые данные"
      choice="$(preflight_choose 2 1)"
      [[ "$choice" == 2 ]] || return 1
      preflight_decide "$decisions" '.keep_volumes = ((.keep_volumes // []) + [$v] | unique)' --arg v "$volume"
      ;;
    disk_base)
      [[ "$auto" != "1" ]] || return 1
      printf '%s\n' "$title" >&2
      preflight_option 1 "сначала освобожу диск，затем проверьте снова（рекомендуется）"
      preflight_option 2 "Выберите другой каталог для загрузки"
      preflight_option 3 "отменить восстановление"
      choice="$(preflight_choose 3 1)"
      case "$choice" in
        2)
          local dir
          printf 'каталог（например /data/restore）：' >&2
          read -r dir </dev/tty || dir=""
          [[ "$dir" == /* ]] && preflight_decide "$decisions" '.restore_base = $d' --arg d "$dir"
          ;;
        3) return 1 ;;
      esac
      ;;
    disk_docker | disk_bind | *)
      [[ "$auto" != "1" ]] || return 1
      printf '%s\n' "$title" >&2
      preflight_option 1 "сначала освобожу диск，затем проверьте снова（рекомендуется）"
      preflight_option 2 "отменить восстановление"
      choice="$(preflight_choose 2 1)"
      [[ "$choice" == 1 ]] || return 1
      ;;
  esac
  return 0
}

# выполнить предварительную проверку，интерактивная обработка проблем，Пока не останется проблем для обработки。
# вернуться 0 можно продолжить；вернуться 1 нельзя продолжить（причина сбоя записана）。
# PREFLIGHT_NEED_BYTES、PREFLIGHT_CONTAINERS будет установлено，для отображения в итогах этапа。
preflight_run() {
  local plan="$1" decisions="$2" base_dir="$3"
  local result asks stops i total row interactive=0 auto="${RESTORE_AUTO_RESOLVE:-0}" round=0
  local -A shown_infos=()
  [[ -s "$decisions" ]] || printf '{}\n' >"$decisions"
  if [[ -t 0 || -r /dev/tty ]] && [[ -t 2 ]]; then
    interactive=1
  fi
  while :; do
    round=$((round + 1))
    base_dir="$(jq -r --arg d "$base_dir" '.restore_base // $d' "$decisions")"
    if ! result="$(preflight_collect "$plan" "$decisions" "$base_dir" 2>>"${DM_LOG_FILE:-/dev/null}")"; then
      log_line "Сбой запуска скрипта предпроверки，пропустить префлайт"
      warn_user "префлайт не завершён，сразу начать миграцию（Проблемы обнаружатся в процессе миграции с автоматическим откатом）"
      return 0
    fi
    log_line "результат префлайта（№ ${round} раунд / цикл）：${result}"
    # Для отображения в результате этапа вызывающей стороне。
    export PREFLIGHT_NEED_BYTES PREFLIGHT_CONTAINERS
    PREFLIGHT_NEED_BYTES="$(jq -r '.summary.need_bytes // 0' <<<"$result")"
    PREFLIGHT_CONTAINERS="$(jq -r '.summary.containers // 0' <<<"$result")"
    while IFS= read -r row; do
      [[ -n "$row" && -z "${shown_infos[$row]:-}" ]] || continue
      shown_infos["$row"]=1
      warn_user "$row"
    done < <(jq -r '.issues[] | select(.level == "info") | .title' <<<"$result")

    stops="$(jq -c '[.issues[] | select(.level == "stop")]' <<<"$result")"
    if [[ "$(jq 'length' <<<"$stops")" -gt 0 ]]; then
      stage_hold
      printf '%s\n' "$(screen_color '1;31' 'Обнаружена проблема, мешающая продолжению，ещё ничего не скачано и не изменено：')" >&2
      while IFS=$'\t' read -r row hint; do
        printf '  ✗ %s\n' "$row" >&2
        [[ -z "$hint" ]] || printf '    совет：%s\n' "$hint" >&2
      done < <(jq -r '.[] | [.title, .hint] | @tsv' <<<"$stops")
      fail_reason "$(jq -r '.[0].title' <<<"$stops")" "$(jq -r '.[0].hint' <<<"$stops")"
      return 1
    fi

    asks="$(jq -c '[.issues[] | select(.level == "ask")]' <<<"$result")"
    total="$(jq 'length' <<<"$asks")"
    ((total > 0)) || return 0

    if ((interactive == 0)) && [[ "$auto" != "1" ]]; then
      stage_hold
      printf '%s\n' "$(screen_color '1;33' "обнаружено ${total} проблем, требующих решения，ещё ничего не скачано и не изменено：")" >&2
      while IFS=$'\t' read -r row hint; do
        printf '  ! %s\n' "$row" >&2
        [[ -z "$hint" ]] || printf '    совет：%s\n' "$hint" >&2
      done < <(jq -r '.[] | [.title, .hint] | @tsv' <<<"$asks")
      printf 'После обработки — просто запустите снова；можно также настроить RESTORE_AUTO_RESOLVE=1，Автоматически принять рекомендуемый вариант（Например автоматически свободный порт）。\n' >&2
      fail_reason "$(jq -r '.[0].title' <<<"$asks")" \
        "после обработки запустить снова；или задайте RESTORE_AUTO_RESOLVE=1 Автоматически рекомендуемый подход（например автосмена порта）"
      return 1
    fi

    if ((interactive == 1)) && [[ "$auto" != "1" ]]; then
      stage_hold
      printf '%s\n' "$(screen_color '1;33' "обнаружено ${total} проблем, требующих решения（ещё ничего не скачано и не изменено）")" >&2
    fi
    for ((i = 0; i < total; i++)); do
      if ! preflight_resolve "$(jq -c ".[$i]" <<<"$asks")" "$decisions" "$((i + 1))" "$total" \
        "$([[ "$auto" == "1" ]] && echo 1 || echo 0)"; then
        fail_reason "$(jq -r ".[$i].title" <<<"$asks")" \
          "$([[ "$auto" == "1" ]] && echo "Эту проблему нельзя обработать автоматически，Обработайте вручную и запустите снова" || echo "После обработки вставьте ту же ссылку снова, чтобы продолжить")"
        return 1
      fi
    done
    # Автообработка только один проход：При повторной проверке с проблемами — передать пользователю。
    if [[ "$auto" == "1" ]] && ((round >= 2)); then
      auto=0
      ((interactive == 1)) || {
        fail_reason "После автообработки проблемы остались нерешёнными" "Подробности — в логе"
        return 1
      }
    fi
    printf '\nпроверить снова……\n' >&2
  done
}

# В результате восстановления перечислить правки префлайта，Показать пользователю, что отличается от старого сервера。
print_decision_summary() {
  local decisions="${1:-}"
  [[ -n "$decisions" && -s "$decisions" ]] || return 0
  jq -r '
    ([.port_map[]? | if .new_port == "" then
        "больше не доступен снаружи：\(.container)  порт  \(.host_port)"
      else "смена порта：\(.container) \(.host_port) → \(.new_port)" end]) +
    ([.skipped_reasons[]? | if .project then "⚠️ не перенесено：Compose проект \(.project)（\(.reason)）"
      else "⚠️ не перенесено：контейнер \(.container)（\(.reason)）" end]) +
    ([.auto_ip[]? | "автоназначение IP：\(.container) в сети \(.network) "]) +
    ([.auto_subnet[]? | "автовыбор подсети：сеть \(.)"]) +
    ([.reuse_network[]? | "Использовать существующую сеть на новом сервере：\(.)"]) +
    ([.keep_volumes[]? | "сохранить существующие тома данных、данные миграции не записаны：\(.)"]) | .[]' "$decisions" 2>/dev/null
  if jq -e '(.skipped_reasons // []) | any(.project)' "$decisions" >/dev/null 2>&1; then
    printf '   после обработки，На новом сервере вставьте ту же ссылку снова — докачаете（Служба передачи на старом сервере должна ещё работать）。\n'
  fi
}

# решения восстановления：В предпроверке перед миграцией пользователь（ или  RESTORE_AUTO_RESOLVE）сделанный выбор， 
# DM_RESTORE_DECISIONS на который указывает JSON Файл передаётся скрипту восстановления и скрипту одного контейнера。
# Без этого файла все запросы возвращают пустой результат“нет особого решения”，Восстановление по исходной конфигурации。

decisions_present() {
  [[ -n "${DM_RESTORE_DECISIONS:-}" && -s "${DM_RESTORE_DECISIONS}" ]]
}

# decision_listed имя списка значение：Значение в списке, определяющем файл（например skip_projects）。
decision_listed() {
  decisions_present || return 1
  jq -e --arg k "$1" --arg v "$2" '(.[$k] // []) | index($v) != null' \
    "$DM_RESTORE_DECISIONS" >/dev/null 2>&1
}

# Менять ли auto-assign в сети контейнера IP（выбор по отдельности、При auto-подсети или использовании существующей сети — одинаково）。
decision_auto_ip() {
  local container="$1" network="$2"
  decisions_present || return 1
  jq -e --arg c "$container" --arg n "$network" '(.auto_ip // []) | any(.container == $c and .network == $n)' \
    "$DM_RESTORE_DECISIONS" >/dev/null 2>&1 ||
    decision_listed auto_subnet "$network" || decision_listed reuse_network "$network"
}

# Новый порт хоста в port mapping；Пустой вывод — больше не снаружи；при отсутствии изменений возвращает 1。
decision_port() {
  local container="$1" host_ip="$2" host_port="$3" container_port="$4" proto="$5"
  decisions_present || return 1
  jq -er --arg c "$container" --arg ip "$host_ip" --arg hp "$host_port" \
    --arg cp "$container_port" --arg proto "$proto" '
    [(.port_map // [])[] | select(.container == $c and .host_ip == $ip and .host_port == $hp and
      .container_port == $cp and .proto == $proto) | .new_port] | first // empty | tostring' \
    "$DM_RESTORE_DECISIONS" 2>/dev/null || {
    jq -e --arg c "$container" --arg ip "$host_ip" --arg hp "$host_port" \
      --arg cp "$container_port" --arg proto "$proto" '
      (.port_map // []) | any(.container == $c and .host_ip == $ip and .host_port == $hp and
        .container_port == $cp and .proto == $proto and .new_port == "")' \
      "$DM_RESTORE_DECISIONS" >/dev/null 2>&1 || return 1
    printf '\n'
  }
}

# Безопасное хранение метаданных зашифрованного пакета и состояния HTTP-раздачи.
# Секреты (secret/iv/mac) пишутся только в файлы с правами 0600 внутри каталога 0700.

dm_state_dir() {
  # Root с HOME=/home/user (su без «-», sudo) часто не может нормально писать в чужой home —
  # держим состояние в /root/.docker_migrate, как и docker_migrate_work.
  local dir="${DOCKER_MIGRATE_STATE_DIR:-}"
  if [[ -z "$dir" ]]; then
    if [[ "${EUID:-$(id -u)}" -eq 0 && "${HOME:-}" == /home/* ]]; then
      dir="/root/.docker_migrate"
    else
      dir="${HOME:-/tmp}/.docker_migrate"
    fi
  fi
  mkdir -p "$dir" 2>/dev/null || true
  chmod 700 "$dir" 2>/dev/null || true
  printf '%s\n' "$dir"
}

dm_last_package_pointer() {
  printf '%s/last_package.path\n' "$(dm_state_dir)"
}

# Все возможные каталоги состояния (для поиска last_package после смены HOME/пользователя).
dm_state_dir_candidates() {
  local -A seen=()
  local d resolved
  for d in \
    "${DOCKER_MIGRATE_STATE_DIR:-}" \
    "$(dm_state_dir)" \
    "${HOME:-}/.docker_migrate" \
    /root/.docker_migrate \
    /home/*/.docker_migrate; do
    [[ -n "$d" && -d "$d" ]] || continue
    resolved="$(cd "$d" 2>/dev/null && pwd -P)" || resolved="$d"
    [[ -z "${seen[$resolved]:-}" ]] || continue
    seen[$resolved]=1
    printf '%s\n' "$resolved"
  done
}

dm_serve_state_path() {
  printf '%s/serve.state\n' "$(dm_state_dir)"
}

# Нормализует путь и отклоняет пустые/опасные значения.
# Важно: нельзя использовать *$'\0'* в [[ ]] / case — в bash NUL обрезает шаблон до «*»,
# и проверка начинает совпадать с любым путём (ложный «архив не найден»).
dm_resolve_existing_path() {
  local raw="$1" resolved=""
  [[ -n "$raw" ]] || return 1
  # BusyBox realpath не знает -e и трактует его как имя файла; GNU realpath без флагов достаточен.
  if command -v readlink >/dev/null 2>&1; then
    resolved="$(readlink -f "$raw" 2>/dev/null || true)"
  fi
  if [[ -z "$resolved" ]] && command -v realpath >/dev/null 2>&1; then
    resolved="$(realpath "$raw" 2>/dev/null || true)"
  fi
  if [[ -z "$resolved" && -e "$raw" ]]; then
    if [[ "$raw" == /* ]]; then
      resolved="$raw"
    else
      resolved="$(pwd -P)/$raw"
    fi
  fi
  [[ -n "$resolved" && "$resolved" == /* && -e "$resolved" ]] || return 1
  case "$resolved" in
    *'..'*) return 1 ;;
  esac
  printf '%s\n' "$resolved"
}

dm_is_regular_file() {
  local path="$1"
  [[ -f "$path" && ! -L "$path" ]] || {
    # Разрешаем symlink только если конечная цель — обычный файл в безопасном пути.
    [[ -L "$path" && -f "$path" ]] || return 1
  }
  return 0
}

dm_meta_path_for_archive() {
  local archive="$1" base
  [[ "$archive" == *.tar.gz.enc ]] || return 1
  base="${archive%.tar.gz.enc}"
  printf '%s.meta\n' "$base"
}

dm_plan_path_for_archive() {
  local archive="$1"
  [[ "$archive" == *.tar.gz.enc ]] || return 1
  printf '%s.plan\n' "${archive%.tar.gz.enc}"
}

# Атомарная запись секретных данных: tmp рядом с целью → rename → chmod 600.
dm_write_secret_file() {
  local target="$1" content="$2" dir tmp
  dir="$(dirname "$target")"
  if ! mkdir -p "$dir" 2>/dev/null; then
    log_line "dm_write_secret_file: нельзя создать каталог $dir"
    return 1
  fi
  chmod u+rwx "$dir" 2>/dev/null || true
  tmp="${target}.tmp.$$"
  umask 077
  if ! printf '%s' "$content" >"$tmp" 2>/dev/null; then
    log_line "dm_write_secret_file: нельзя записать $tmp (квота/права/диск?)"
    rm -f "$tmp"
    return 1
  fi
  chmod 600 "$tmp" 2>/dev/null || true
  if ! mv -f "$tmp" "$target" 2>/dev/null; then
    log_line "dm_write_secret_file: нельзя переместить $tmp → $target"
    rm -f "$tmp"
    return 1
  fi
  chmod 600 "$target" 2>/dev/null || true
  return 0
}

dm_package_meta_content() {
  local archive_path="$1" plan_name="$2" fragment="$3"
  cat <<EOF
# docker-migrate package meta v1 — содержит ключи расшифровки; права должны быть 0600
version=1
created_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
archive=$(basename "$archive_path")
archive_path=${archive_path}
plan=${plan_name}
fragment=${fragment}
EOF
}

dm_write_package_meta() {
  local archive_path="$1" plan_path="${2:-}" fragment="$3" meta_path content archive_name plan_name fallback
  archive_path="$(dm_resolve_existing_path "$archive_path")" || {
    log_line "dm_write_package_meta: архив не найден/не резолвится: $1"
    return 1
  }
  dm_is_regular_file "$archive_path" || {
    log_line "dm_write_package_meta: архив не обычный файл: $archive_path"
    return 1
  }
  [[ "$archive_path" == *.tar.gz.enc ]] || {
    log_line "dm_write_package_meta: ожидался *.tar.gz.enc: $archive_path"
    return 1
  }
  [[ "$fragment" == \#sha256=* ]] || {
    log_line "dm_write_package_meta: некорректный fragment"
    return 1
  }

  meta_path="$(dm_meta_path_for_archive "$archive_path")" || return 1
  archive_name="$(basename "$archive_path")"
  plan_name=""
  if [[ -n "$plan_path" && -f "$plan_path" ]]; then
    plan_path="$(dm_resolve_existing_path "$plan_path")" || plan_path=""
    [[ -z "$plan_path" ]] || plan_name="$(basename "$plan_path")"
  fi

  content="$(dm_package_meta_content "$archive_path" "$plan_name" "$fragment")"$'\n'
  if ! dm_write_secret_file "$meta_path" "$content"; then
    # Частый случай: root пишет в /home/user/bundle при квоте пользователя или root_squash.
    fallback="$(dm_state_dir)/$(basename "$meta_path")"
    log_line "dm_write_package_meta: запись рядом с архивом не удалась, пробуем $fallback"
    if ! dm_write_secret_file "$fallback" "$content"; then
      log_line "dm_write_package_meta: запасной путь тоже недоступен"
      return 1
    fi
    meta_path="$fallback"
    warn_user "Метаданные записаны в ${meta_path} (рядом с архивом записать не удалось — часто квота на /home). Храните .meta вместе с .enc!"
  fi

  # Указатель на последний пакет — только путь, без секретов.
  dm_write_secret_file "$(dm_last_package_pointer)" "${meta_path}"$'\n' || true
  printf '%s\n' "$meta_path"
}

dm_meta_get() {
  local meta_file="$1" key="$2" line
  [[ -f "$meta_file" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" == \#* || -z "$line" ]] && continue
    if [[ "${line%%=*}" == "$key" && "$line" == *=* ]]; then
      printf '%s\n' "${line#*=}"
      return 0
    fi
  done <"$meta_file"
  return 1
}

dm_load_package_meta() {
  # Экспортирует в переменные вызывающего: DM_PKG_ARCHIVE DM_PKG_PLAN DM_PKG_FRAGMENT DM_PKG_META
  local input="$1" meta archive_dir archive_name plan_name fragment archive_path plan_path
  input="$(dm_resolve_existing_path "$input")" || return 1

  if [[ "$input" == *.meta ]]; then
    meta="$input"
  elif [[ "$input" == *.tar.gz.enc ]]; then
    meta="$(dm_meta_path_for_archive "$input")"
    [[ -f "$meta" ]] || return 2
  else
    return 1
  fi

  [[ -f "$meta" ]] || return 1
  # Метафайл должен быть недоступен «миру»; предупреждаем, если права слабее 0600.
  if command -v stat >/dev/null 2>&1; then
    local mode
    mode="$(stat -c '%a' "$meta" 2>/dev/null || stat -f '%OLp' "$meta" 2>/dev/null || echo '')"
    if [[ "$mode" =~ ^[0-9]+$ ]] && ((mode % 100 > 0 || mode % 10 > 0)); then
      warn_user "Файл метаданных ${meta} доступен другим пользователям (режим ${mode}). Исправьте: chmod 600 \"${meta}\""
    fi
  fi

  archive_name="$(dm_meta_get "$meta" archive)" || return 1
  plan_name="$(dm_meta_get "$meta" plan || true)"
  fragment="$(dm_meta_get "$meta" fragment)" || return 1
  [[ "$fragment" == \#sha256=* ]] || return 1
  [[ "$archive_name" == *.tar.gz.enc ]] || return 1
  case "$archive_name" in
    */* | *..*) return 1 ;;
  esac
  if [[ -n "$plan_name" ]]; then
    case "$plan_name" in
      */* | *..*) return 1 ;;
    esac
  fi

  archive_dir="$(dirname "$meta")"
  archive_path="$(dm_meta_get "$meta" archive_path || true)"
  if [[ -n "$archive_path" && -f "$archive_path" ]]; then
    :
  else
    archive_path="${archive_dir}/${archive_name}"
  fi
  [[ -f "$archive_path" ]] || return 1
  plan_path=""
  if [[ -n "$plan_name" ]]; then
    if [[ -f "${archive_dir}/${plan_name}" ]]; then
      plan_path="${archive_dir}/${plan_name}"
    elif [[ -f "$(dirname "$archive_path")/${plan_name}" ]]; then
      plan_path="$(dirname "$archive_path")/${plan_name}"
    fi
  fi

  DM_PKG_META="$meta"
  DM_PKG_ARCHIVE="$archive_path"
  DM_PKG_PLAN="$plan_path"
  DM_PKG_FRAGMENT="$fragment"
  return 0
}

dm_synthetic_file_url() {
  local archive_path="$1" fragment="$2"
  # file:// URL для локального восстановления; фрагмент несёт параметры AEAD/HMAC.
  printf 'file://%s%s\n' "$archive_path" "$fragment"
}

dm_print_package_ready() {
  local archive_path="$1" meta_path="$2" plan_path="${3:-}"
  printf '\n'
  printf '%s\n' '━━━━━━━━━━ Пакет миграции готов ━━━━━━━━━━'
  printf 'Зашифрованный архив:\n  %s\n' "$archive_path"
  printf 'Метаданные (ключи, храните так же секретно):\n  %s\n' "$meta_path"
  if [[ -n "$plan_path" && -f "$plan_path" ]]; then
    printf 'План миграции (для префлайта):\n  %s\n' "$plan_path"
  fi
  printf '\nСервер раздачи НЕ запущен.\n'
  printf 'Чтобы раздать пакет по сети: запустите скрипт снова → пункт «Запустить сервер раздачи».\n'
  printf 'Офлайн-восстановление: пункт «Восстановление из архива (офлайн)» и укажите путь к .enc или .meta.\n'
  printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
}

# исходная сторона HTTP Служба загрузки и проверка внешнего адреса。

http_log_event() {
  local message="$1"
  [[ -n "${HTTP_LOG:-}" ]] || return 0
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')" "$message" >>"$HTTP_LOG"
}

print_http_diagnostics() {
  local log_file="${1:-}"
  printf 'HTTP диагностика сервиса（в конце / последний 20 стр.）：\n' >&2
  if [[ -n "$log_file" && -s "$log_file" ]]; then
    tail -n 20 "$log_file" >&2 || true
  else
    printf 'HTTP Сервис не предоставляет дополнительных логов。\n' >&2
  fi
  [[ -z "$log_file" ]] || printf 'полный журнал：%s\n' "$log_file" >&2
}

print_http_diagnostics_once() {
  local log_file="${1:-}"
  ((${HTTP_DIAGNOSTICS_SHOWN:-0} == 0)) || return 0
  HTTP_DIAGNOSTICS_SHOWN=1
  print_http_diagnostics "$log_file"
}

netcat_http_serve() {
  local port="$1" response_file="$2" transfer_file="$3"
  while true; do
    if {
      cat "$response_file"
      cat "$transfer_file"
    } | nc -l -p "$port" -q 0; then
      continue
    fi
    if {
      cat "$response_file"
      cat "$transfer_file"
    } | nc -l -p "$port"; then
      continue
    fi
    if {
      cat "$response_file"
      cat "$transfer_file"
    } | nc -l "$port"; then
      continue
    fi
    return 1
  done
}

is_private_ipv4() {
  local ip="$1"
  [[ "$ip" =~ ^10\. ]] && return 0
  [[ "$ip" =~ ^192\.168\. ]] && return 0
  [[ "$ip" =~ ^172\.(1[6-9]|2[0-9]|3[0-1])\. ]] && return 0
  [[ "$ip" =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]] && return 0
  [[ "$ip" =~ ^127\. ]] && return 0
  [[ "$ip" =~ ^169\.254\. ]] && return 0
  return 1
}

get_public_ip_external() {
  local ip
  for svc in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me; do
    ip="$(curl -fsS --max-time 2 "$svc" 2>/dev/null | tr -d '\r\n' || true)"
    if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      echo "$ip"
      return 0
    fi
  done
  return 1
}

get_public_ipv6() {
  local ip
  ip="$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true)"
  if [[ "$ip" == *:* && "$ip" != fe80:* && "$ip" != fd* && "$ip" != fc* && "$ip" != ::1 ]]; then
    echo "$ip"
    return 0
  fi
  ip="$(curl -6 -fsS --max-time 2 https://api64.ipify.org 2>/dev/null | tr -d '\r\n' || true)"
  if [[ "$ip" =~ ^[0-9A-Fa-f:]+$ && "$ip" == *:* ]]; then
    echo "$ip"
    return 0
  fi
  return 1
}

# URL  в  IPv6 Адрес должен быть в квадратных скобках，Иначе порт попадёт в часть адреса。
url_host() {
  local host="$1"
  if [[ "$host" == *:* && "$host" != \[* ]]; then
    printf '[%s]\n' "$host"
  else
    printf '%s\n' "$host"
  fi
}

pick_advertise_url() {
  local port="$1"
  local host=""
  if [[ -n "${ADVERTISE_HOST:-}" ]]; then
    host="$ADVERTISE_HOST"
  else
    local via_route=""
    via_route="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true)"
    if [[ -n "$via_route" ]] && ! is_private_ipv4 "$via_route"; then
      host="$via_route"
    fi
    [[ -z "$host" ]] && host="$(get_public_ip_external || true)"
    # чистый IPv6 На сервере нет доступного IPv4 адрес。
    [[ -z "$host" ]] && host="$(get_public_ipv6 || true)"
    [[ -z "$host" ]] && host="$(ip -4 -o addr show 2>/dev/null | awk '!/ lo| docker| veth| br-| kube/ {print $4}' | cut -d/ -f1 | head -n1 || true)"
    if [[ -z "$host" ]]; then
      host="127.0.0.1"
      YEL "[WARN] Не удалось определить внешний адрес этой машины，ссылка временная 127.0.0.1，Новый сервер недоступен；используйте ADVERTISE_HOST=публичная сетьIPили доменное имя запустить снова。" >&2
    fi
  fi
  echo "http://$(url_host "$host"):${port}"
}

pick_free_port() {
  local p="${1:-8080}"
  local i
  for i in $(seq 0 50); do
    if command -v ss >/dev/null 2>&1; then
      if ! ss -lnt 2>/dev/null | awk '{print $4}' | grep -q ":$p$"; then
        echo "$p"
        return 0
      fi
    elif command -v netstat >/dev/null 2>&1; then
      if ! netstat -lnt 2>/dev/null | awk '{print $4}' | grep -q ":$p$"; then
        echo "$p"
        return 0
      fi
    else
      echo "$p"
      return 0
    fi
    p=$((p + 1))
  done
  echo "${1:-8080}"
}

# сбор данных на исходной стороне：обнаружение общего монтирования、архивация томов и каталогов、Остановка и снимок writable layer。

compose_env_file_refs() {
  # Best-effort fallback parser for common Compose env_file scalar/list/long syntax.
  # В норме восстановление использует `docker compose config` Сформированная разобранная конфигурация。
  awk '
    function trim(v) {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
      gsub(/^["'"'"']|["'"'"']$/, "", v)
      return v
    }
    /^[[:space:]]*env_file[[:space:]]*:/ {
      in_env = 1
      value = $0
      sub(/^[^:]*:[[:space:]]*/, "", value)
      value = trim(value)
      if (value != "") {
        print value
        in_env = 0
      }
      next
    }
    in_env && /^[[:space:]]*-[[:space:]]*/ {
      value = $0
      sub(/^[[:space:]]*-[[:space:]]*/, "", value)
      if (value ~ /^path[[:space:]]*:/) {
        sub(/^path[[:space:]]*:[[:space:]]*/, "", value)
      }
      value = trim(value)
      if (value != "" && value !~ /^(required|format)[[:space:]]*:/) print value
      next
    }
    in_env && /^[[:space:]]*path[[:space:]]*:/ {
      value = $0
      sub(/^[[:space:]]*path[[:space:]]*:[[:space:]]*/, "", value)
      value = trim(value)
      if (value != "") print value
      next
    }
    in_env && /^[^[:space:]#]/ { in_env = 0 }
  ' "$1"
}

collect_shared_running_containers() {
  local selected_id selected_full_id id name inspect mount type source selected_path reason
  declare -A selected_ids=() selected_volumes=()
  local -a selected_binds=()

  for selected_id in "$@"; do
    selected_ids["$selected_id"]=1
    if declare -p SELECTED_INSPECT_JSON >/dev/null 2>&1 &&
      [[ -n "${SELECTED_INSPECT_JSON[$selected_id]+cached}" ]]; then
      inspect="${SELECTED_INSPECT_JSON[$selected_id]}"
    else
      inspect="$(docker inspect "$selected_id")" || return 1
    fi
    selected_full_id="$(jq -r '.[0].Id' <<<"$inspect")"
    selected_ids["$selected_full_id"]=1
    selected_ids["${selected_full_id:0:12}"]=1
    while IFS= read -r source; do
      [[ -n "$source" ]] && selected_volumes["$source"]=1
    done < <(jq -r '.[0].Mounts[]? | select(.Type == "volume") | .Name' <<<"$inspect")
    while IFS= read -r source; do
      # Системные пути — данные не переносятся，Контейнеры, которые ими пользуются（если всё смонтировано /etc/localtime）без остановки сервиса。
      if [[ -n "$source" ]] && ! bind_path_is_system "$source"; then
        selected_binds+=("$(bind_resolve_source "$source")")
      fi
    done < <(jq -r '.[0].Mounts[]? | select(.Type == "bind") | .Source' <<<"$inspect")
  done

  while IFS=$'\t' read -r id name; do
    [[ -n "$id" && -z "${selected_ids[$id]:-}" ]] || continue
    case ",${DOCKER_MIGRATE_IGNORE_CONTAINERS:-}," in
      *,"$name",*) continue ;;
    esac
    inspect="$(docker inspect "$id")" || return 1
    reason=""
    while IFS= read -r mount; do
      type="$(jq -r '.Type' <<<"$mount")"
      case "$type" in
        volume)
          source="$(jq -r '.Name' <<<"$mount")"
          if [[ -n "${selected_volumes[$source]:-}" ]]; then
            reason="volume:${source}"
            break
          fi
          ;;
        bind)
          source="$(jq -r '.Source' <<<"$mount")"
          bind_path_is_system "$source" && continue
          source="$(bind_resolve_source "$source")"
          for selected_path in "${selected_binds[@]}"; do
            if mount_paths_overlap "$source" "$selected_path"; then
              reason="bind:${source}"
              break 2
            fi
          done
          ;;
      esac
    done < <(jq -c '.[0].Mounts[]?' <<<"$inspect")
    [[ -z "$reason" ]] || printf '%s\t%s\t%s\n' "$id" "$name" "$reason"
  done < <(docker ps --format '{{.ID}}\t{{.Names}}')
}

# Оценить размер volume（байт），Для отображения процента прогресса；При невозможности прочитать точку mount — вывести 0。
volume_size_bytes() {
  local mountpoint
  mountpoint="$(docker volume inspect -f '{{.Mountpoint}}' "$1" 2>/dev/null || true)"
  [[ -n "$mountpoint" && -d "$mountpoint" ]] || {
    echo 0
    return 0
  }
  path_size_bytes "$mountpoint"
}

path_size_bytes() {
  du -sk "$1" 2>/dev/null | awk '{ printf "%.0f\n", $1 * 1024 } END { if (NR == 0) print 0 }'
}

# count_file Если не пусто — считать исходные байты упаковки，Для отображения прогресса。
archive_volume_to_gzip() {
  local volume="$1" output="$2" count_file="${3:-/dev/null}" rc=0
  rm -f -- "$output"
  if docker run --rm -v "${volume}:/from:ro" alpine:3.20 \
    tar -C /from -cf - . 2>>"${DM_LOG_FILE:-/dev/null}" |
    progress_meter "$count_file" | gzip_compress_stream >"$output"; then
    return 0
  else
    rc=$?
  fi
  rm -f -- "$output"
  return "$rc"
}

archive_bind_to_gzip() {
  local source="$1" output="$2" count_file="${3:-/dev/null}" rc=0
  rm -f -- "$output"
  [[ -e "$source" ]] || {
    log_line "bind-путь не существует：$source"
    return 1
  }

  # Как у volume: tar внутри alpine от имени root Docker, иначе host-tar
  # не читает каталоги вроде /…/letsencrypt (права 0700 у root).
  if docker run --rm \
    -v "${source}:/from:ro" \
    alpine:3.20 \
    tar -C /from -cf - . 2>>"${DM_LOG_FILE:-/dev/null}" |
    progress_meter "$count_file" | gzip_compress_stream >"$output"; then
    return 0
  fi
  rc=$?
  rm -f -- "$output"

  # Fallback: если Docker не смог смонтировать — пробуем host tar (нужны права ОС).
  log_line "Docker-упаковка bind не удалась (код ${rc}), пробуем tar от текущего пользователя：$source"
  if tar -C / -cf - "${source#/}" 2>>"${DM_LOG_FILE:-/dev/null}" |
    progress_meter "$count_file" | gzip_compress_stream >"$output"; then
    return 0
  fi
  rc=$?
  rm -f -- "$output"
  return "$rc"
}

docker_stop_batch_verified() {
  local label="$1"
  shift
  local name running stop_rc=0 verify_rc=0
  (($# > 0)) || return 0

  DM_PROGRESS_HINT="Контейнер обрабатывает сигнал завершения，максимальное ожидание около 10 через сек. будет принудительно остановлен" \
    run_with_activity "$label" dm_quiet docker stop "$@" || stop_rc=$?
  # Docker CLI Агрегированный код выхода не указывает конкретный сбой；с помощью / по daemon За окончательное состояние брать，
  # одновременно подтверждать по одному，Избегать ощущения, что после частичной остановки уже есть согласованный снимок。
  for name in "$@"; do
    if ! running="$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null)"; then
      log_line "После остановки нельзя подтвердить состояние контейнеров：$name"
      verify_rc=1
    elif [[ "$running" != "false" ]]; then
      log_line "контейнер всё ещё работает：$name"
      verify_rc=1
    fi
  done
  ((verify_rc == 0)) || return 1
  if ((stop_rc != 0)); then
    log_line "docker stop вернулась ошибка，Но по одному подтверждено, что все целевые контейнеры остановлены"
  fi
  return 0
}

# сохранить образ в images.tar，Прогресс по суммарному размеру слоёв образа。
progress_docker_save() {
  local outfile="$1" total="$2"
  shift 2
  DM_PROGRESS_HINT="большой образ может качаться несколько минут，пожалуйста, подождите" \
    run_with_progress "сохранение образов" "$outfile" "$total" \
    progress_capture_stdout "$outfile" dm_logged "$@"
}

# сумма размеров образов，как / в качестве docker save Оценка размера вывода。
images_total_bytes() {
  (($# > 0)) || {
    echo 0
    return 0
  }
  docker image inspect -f '{{.Size}}' "$@" 2>/dev/null | awk '{ s += $1 } END { printf "%.0f\n", s }'
}

snapshot_image_ref() {
  local rid="$1" container_id="$2"
  printf 'docker-migrate-snapshot:%s-%s\n' "${rid,,}" "${container_id:0:12}"
}

snapshot_container_image() {
  local container_id="$1" metadata_file="$2" snapshot_image="$3"
  local original_image running tmp
  local -a commit_args=(docker commit)

  original_image="$(jq -r '.[0].Config.Image' "$metadata_file")"
  # Здесь нужно читать соседние commit текущее состояние в реальном времени；--no-stop В этом режиме контейнер может стартовать после сбора метаданных。
  running="$(docker inspect -f '{{.State.Running}}' "$container_id" 2>/dev/null || echo false)"
  # При выборе без остановки не останавливать сервисы тихо；В этом режиме уже явно предупреждают, что снимок может быть несогласованным。
  [[ "$running" != "true" ]] || commit_args+=(--pause=false)
  if ! dm_quiet "${commit_args[@]}" "$container_id" "$snapshot_image"; then
    return 1
  fi
  TEMP_IMAGES+=("$snapshot_image")

  tmp="${metadata_file}.snapshot.tmp"
  if ! jq --arg original "$original_image" --arg snapshot "$snapshot_image" '
      .[0].Config.Image = $snapshot |
      .[0].DockerMigrate = ((.[0].DockerMigrate // {}) + {
        original_image: $original,
        snapshot_image: $snapshot,
        writable_layer_captured: true
      })
    ' "$metadata_file" >"$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  mv "$tmp" "$metadata_file"
}

# docker diff Есть ли в writable layer изменения, стоящие миграции。Перечислить только помеченные из‑за изменения подпункта
# C родительский каталог、А также временные каталоги runtime，не считаются изменениями。При невозможности определить — вернуть консервативно“есть изменения”。
container_writable_layer_changed() {
  local container_id="$1" diff_output
  diff_output="$(docker diff "$container_id" 2>/dev/null)" || return 0
  awk '
    NF >= 2 {
      kind[NR] = $1
      path = substr($0, index($0, " ") + 1)
      paths[NR] = path
      parent = path
      while (sub(/\/[^\/]*$/, "", parent) && parent != "") parents[parent] = 1
    }
    END {
      for (i in paths) {
        p = paths[i]
        if (kind[i] == "C" && (p in parents)) continue
        if (p ~ /^\/(tmp|var\/tmp|run|var\/run|var\/cache|root\/\.cache|dev|proc|sys)(\/|$)/) continue
        found = 1
        exit
      }
      exit found ? 0 : 1
    }
  ' <<<"$diff_output"
}

# Вывести причину, по которой для контейнера нужен снимок writable layer；Без снимка — пустой вывод。По умолчанию только writable layer
# действительно есть изменения、Или когда тег исходного образа указывает на другую версию — снимок，Остальные контейнеры сохраняют прежние имена образов，для удобства
# затем использовать docker pull / compose pull / watchtower обычное обновление。
# DOCKER_MIGRATE_SNAPSHOT=always восстановить прежнее поведение；never Отказаться от изменений writable layer。
container_snapshot_reason() {
  local container_id="$1" metadata_file="$2" mode="${DOCKER_MIGRATE_SNAPSHOT:-auto}"
  local original_image container_image_id tag_id
  original_image="$(jq -r '.[0].Config.Image' "$metadata_file")"
  container_image_id="$(jq -r '.[0].Image // empty' "$metadata_file")"
  tag_id="$(docker image inspect -f '{{.Id}}' "$original_image" 2>/dev/null || true)"
  if [[ -z "$tag_id" || "$tag_id" != "$container_image_id" ]]; then
    printf 'Исходный тег образа отсутствует или указывает на другую версию\n'
    return 0
  fi
  case "$mode" in
    always)
      printf 'DOCKER_MIGRATE_SNAPSHOT=always\n'
      return 0
      ;;
    never) return 0 ;;
  esac
  if container_writable_layer_changed "$container_id"; then
    printf 'есть изменения в RW-слое\n'
  fi
}

write_compose_snapshot_override() {
  local file="$1" service="$2" image="$3" tmp
  if [[ ! -f "$file" ]]; then
    printf '{"services":{}}\n' >"$file"
  fi
  tmp="${file}.tmp"
  jq --arg service "$service" --arg image "$image" \
    '.services[$service].image = $image' "$file" >"$tmp"
  mv "$tmp" "$file"
}

cleanup_snapshot_images() {
  local image rc=0
  local -a remaining=()
  for image in "${TEMP_IMAGES[@]}"; do
    if dm_quiet docker image rm "$image"; then
      continue
    fi
    # rm после сбоя，только когда Docker daemon Считать очищенным только если доступен и образ явно не найден；
    # daemon/Аномалии прав доступа обязательно фиксировать в записи，Для повторной очистки при выходе и отражения в итоговом результате。
    if docker info >/dev/null 2>&1 &&
      ! docker image inspect "$image" >/dev/null 2>&1; then
      continue
    fi
    remaining+=("$image")
    rc=1
  done
  TEMP_IMAGES=("${remaining[@]}")
  return "$rc"
}

# Управление HTTP-раздачей пакета миграции (отдельные пункты меню).
# ИБ: только python3 (allowlist путей + секретный токен в URL).
# netcat-fallback отключён — он отдавал файл без секретного пути.

serve_state_write() {
  local pid="$1" port="$2" token="$3" archive="$4" plan="${5:-}" url="$6" root="$7" log_file="$8"
  local content
  content="$(cat <<EOF
version=1
pid=${pid}
port=${port}
token=${token}
archive=${archive}
plan=${plan}
root=${root}
log=${log_file}
url=${url}
started_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
EOF
)"
  dm_write_secret_file "$(dm_serve_state_path)" "$content"$'\n'
}

serve_state_get() {
  local key="$1" file
  file="$(dm_serve_state_path)"
  [[ -f "$file" ]] || return 1
  dm_meta_get "$file" "$key"
}

serve_pid_is_ours() {
  local pid="$1" cmdline=""
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  if [[ -r "/proc/${pid}/cmdline" ]]; then
    cmdline="$(tr '\0' ' ' <"/proc/${pid}/cmdline" 2>/dev/null || true)"
    # Маркер нашего python HTTP-сервера / busybox httpd из этого инструмента.
    [[ "$cmdline" == *'docker_migrate_http_serve'* || "$cmdline" == *'busybox httpd'* || "$cmdline" == *'httpd'* ]] && return 0
    # Python -c/heredoc часто выглядит как "python3 - PORT TOKEN ..."
    [[ "$cmdline" == *python* && "$cmdline" == *" ${pid} "* ]] && return 0
    [[ "$cmdline" == *python3* ]] && return 0
  fi
  # Без /proc (macOS и т.п.) — доверяем PID только если процесс жив и порт совпадает.
  return 0
}

serve_is_running() {
  local pid
  pid="$(serve_state_get pid 2>/dev/null || true)"
  [[ -n "$pid" ]] || return 1
  serve_pid_is_ours "$pid"
}

start_package_http_server() {
  # Требует: TRANSFER_PATH TRANSFER_NAME TRANSFER_FRAGMENT PORT
  # Опционально: PLAN_PATH PLAN_NAME BUNDLE_ROOT
  # Результат: SHPID FINAL_URL SECRET_TOKEN HTTP_LOG HTTP_WAS_STARTED
  local backend=""
  SECRET_TOKEN="$(head -c 12 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)"
  [[ ${#SECRET_TOKEN} -ge 16 ]] || {
    error_user "Не удалось сгенерировать секретный токен раздачи" "Проверьте /dev/urandom"
    return 1
  }
  BASE_URL="$(pick_advertise_url "$PORT")"
  FINAL_URL=""
  SHPID=""
  BUNDLE_ROOT="${BUNDLE_ROOT:-$(dirname "$TRANSFER_PATH")}"
  HTTP_LOG="${BUNDLE_ROOT}/http_server_$(date +%s).log"
  : >"$HTTP_LOG"
  chmod 600 "$HTTP_LOG" 2>/dev/null || true
  log_line "Журнал HTTP-раздачи: ${HTTP_LOG}"

  cd "${BUNDLE_ROOT}" || return 1
  TRANSFER_SIZE="$(stat -c%s "$TRANSFER_PATH" 2>/dev/null || stat -f%z "$TRANSFER_PATH" 2>/dev/null || echo 0)"

  if command -v python3 >/dev/null 2>&1; then
    backend=python3
    http_log_event "старт backend=python3 port=${PORT} file=${TRANSFER_NAME} size=${TRANSFER_SIZE}"
    # sys.argv[0] помечаем маркером для проверки PID при остановке.
    python3 - "$PORT" "$SECRET_TOKEN" "$TRANSFER_NAME" "${PLAN_PATH:+$PLAN_NAME}" <<'PY' >>"${HTTP_LOG}" 2>&1 &
import http.server
import os
import sys
from socketserver import ThreadingTCPServer
import socket

# Маркер процесса: docker_migrate_http_serve
sys.argv[0] = "docker_migrate_http_serve"

port = int(sys.argv[1])
secret = sys.argv[2]
fname = sys.argv[3]
plan_name = sys.argv[4] if len(sys.argv) > 4 else ""
allowed = {"/" + secret + "/" + fname: fname}
if plan_name:
    allowed["/" + secret + "/" + plan_name] = plan_name
root = os.getcwd()

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path.split("?", 1)[0].split("#", 1)[0]
        name = allowed.get(path)
        if not name:
            self.send_response(404)
            self.end_headers()
            return
        fpath = os.path.join(root, name)
        root_real = os.path.realpath(root)
        try:
            real = os.path.realpath(fpath)
        except OSError:
            self.send_response(404)
            self.end_headers()
            return
        # Запрет path escape через symlink/.. вне каталога раздачи.
        if real != root_real and not real.startswith(root_real + os.sep):
            self.send_response(404)
            self.end_headers()
            return
        if not os.path.isfile(real):
            self.send_response(404)
            self.end_headers()
            return
        try:
            st = os.stat(real)
        except FileNotFoundError:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(st.st_size))
        self.send_header("Content-Disposition", 'attachment; filename="' + name + '"')
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        with open(real, "rb") as f:
            while True:
                chunk = f.read(64 * 1024)
                if not chunk:
                    break
                self.wfile.write(chunk)

    def do_HEAD(self):
        self.do_GET()

    def log_message(self, format, *args):
        message = format % args
        message = message.replace(secret, "<token>")
        sys.stderr.write(
            "%s client=%s %s\n"
            % (self.log_date_time_string(), self.client_address[0], message)
        )
        sys.stderr.flush()


class Server(ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True

    def server_bind(self):
        if self.address_family == socket.AF_INET6:
            try:
                self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
            except (AttributeError, OSError):
                pass
        super().server_bind()


try:
    Server.address_family = socket.AF_INET6
    httpd = Server(("::", port), Handler)
except OSError:
    Server.address_family = socket.AF_INET
    httpd = Server(("", port), Handler)

with httpd:
    httpd.serve_forever()
PY
    SHPID=$!
    FINAL_URL="${BASE_URL}/${SECRET_TOKEN}/${TRANSFER_NAME}${TRANSFER_FRAGMENT}"

  elif command -v busybox >/dev/null 2>&1; then
    backend=busybox
    http_log_event "старт backend=busybox-httpd port=${PORT} file=${TRANSFER_NAME} size=${TRANSFER_SIZE}"
    BUSYBOX_WEB="${BUNDLE_ROOT}/_bb_http_serve"
    rm -rf "$BUSYBOX_WEB"
    mkdir -p "$BUSYBOX_WEB/$SECRET_TOKEN"
    chmod 700 "$BUSYBOX_WEB" "$BUSYBOX_WEB/$SECRET_TOKEN" 2>/dev/null || true
    printf 'Not found\n' >"$BUSYBOX_WEB/index.html"
    # Копируем, а не symlink наружу каталога раздачи — меньше риск path escape.
    cp -f "$TRANSFER_PATH" "$BUSYBOX_WEB/$SECRET_TOKEN/$TRANSFER_NAME"
    chmod 600 "$BUSYBOX_WEB/$SECRET_TOKEN/$TRANSFER_NAME" 2>/dev/null || true
    if [[ -n "${PLAN_PATH:-}" && -f "${PLAN_PATH}" ]]; then
      cp -f "$PLAN_PATH" "$BUSYBOX_WEB/$SECRET_TOKEN/$PLAN_NAME"
      chmod 600 "$BUSYBOX_WEB/$SECRET_TOKEN/$PLAN_NAME" 2>/dev/null || true
    fi
    busybox httpd -f -p "$PORT" -h "$BUSYBOX_WEB" >>"${HTTP_LOG}" 2>&1 &
    SHPID=$!
    FINAL_URL="${BASE_URL}/${SECRET_TOKEN}/${TRANSFER_NAME}${TRANSFER_FRAGMENT}"
  else
    error_user "Нет безопасного HTTP-сервера (нужен python3 или busybox httpd)" \
      "Установите python3. Раздача через netcat отключена по соображениям безопасности"
    return 1
  fi

  sleep 1
  if ! kill -0 "$SHPID" 2>/dev/null; then
    error_user "Не удалось запустить сервер раздачи (порт ${PORT})" \
      "Смените порт или смотрите журнал: ${HTTP_LOG}"
    print_http_diagnostics_once "$HTTP_LOG"
    return 1
  fi

  HTTP_WAS_STARTED=1
  serve_state_write "$SHPID" "$PORT" "$SECRET_TOKEN" "$TRANSFER_PATH" \
    "${PLAN_PATH:-}" "$FINAL_URL" "$BUNDLE_ROOT" "$HTTP_LOG" || {
    warn_user "Сервер запущен, но не удалось сохранить serve.state — остановите процесс вручную: kill ${SHPID}"
  }
  detail "HTTP backend=${backend} pid=${SHPID} port=${PORT}"
  return 0
}

serve_start_main() {
  local input="${1:-}" meta_hint port_in
  show_banner
  if serve_is_running; then
    error_user "Сервер раздачи уже запущен (PID $(serve_state_get pid))" \
      "Сначала остановите его пунктом меню «Остановить сервер раздачи»"
    exit 1
  fi

  if [[ -z "$input" ]]; then
    meta_hint="$(cat "$(dm_last_package_pointer)" 2>/dev/null || true)"
    if [[ -n "$meta_hint" && -f "$meta_hint" ]]; then
      printf 'Последний пакет: %s\n' "$meta_hint"
      read -rp "Путь к .enc/.meta [Enter = последний]: " input || true
      input="${input:-$meta_hint}"
    else
      read -rp "Путь к зашифрованному архиву (.enc) или .meta: " input || true
    fi
  fi
  [[ -n "$input" ]] || {
    error_user "Путь к пакету не указан"
    exit 1
  }

  if ! dm_load_package_meta "$input"; then
    error_user "Не удалось загрузить метаданные пакета" \
      "Укажите .enc рядом с одноимённым .meta (создаётся при резервном копировании)"
    exit 1
  fi

  TRANSFER_PATH="$DM_PKG_ARCHIVE"
  TRANSFER_NAME="$(basename "$TRANSFER_PATH")"
  TRANSFER_FRAGMENT="$DM_PKG_FRAGMENT"
  PLAN_PATH="${DM_PKG_PLAN:-}"
  PLAN_NAME=""
  [[ -z "$PLAN_PATH" ]] || PLAN_NAME="$(basename "$PLAN_PATH")"
  BUNDLE_ROOT="$(dirname "$TRANSFER_PATH")"

  DEFAULT_PORT="${PORT:-8080}"
  PORT="$(pick_free_port "$DEFAULT_PORT")"
  if [[ -t 0 ]]; then
    read -rp "Порт сервера раздачи [Enter=${PORT}]: " port_in || true
    if [[ -n "${port_in:-}" ]]; then
      if [[ "$port_in" =~ ^[0-9]+$ ]] && ((port_in >= 1 && port_in <= 65535)); then
        NEW_PORT="$(pick_free_port "$port_in")"
        if [[ "$NEW_PORT" != "$port_in" ]]; then
          warn_user "Порт ${port_in} занят, используем ${NEW_PORT}"
        fi
        PORT="$NEW_PORT"
      else
        warn_user "Некорректный порт, остаётся ${PORT}"
      fi
    fi
  fi

  need_bin_for_serve || exit 1
  if ! start_package_http_server; then
    exit 1
  fi

  # Демонизируем: не ждём Enter и не убиваем сервер при выходе.
  disown "$SHPID" 2>/dev/null || true
  print_transfer_instructions "$FINAL_URL" daemon "$SHPID"
  OK "Сервер раздачи запущен (PID ${SHPID}). Остановка — отдельным пунктом меню."
  exit 0
}

need_bin_for_serve() {
  if command -v python3 >/dev/null 2>&1 || command -v busybox >/dev/null 2>&1; then
    return 0
  fi
  error_user "Для раздачи нужен python3 (рекомендуется) или busybox" "Установите python3 и повторите"
  return 1
}

serve_stop_main() {
  local pid port url file rc=0
  file="$(dm_serve_state_path)"
  if [[ ! -f "$file" ]]; then
    YEL "Сервер раздачи не запущен (нет файла состояния)."
    exit 0
  fi
  pid="$(serve_state_get pid || true)"
  port="$(serve_state_get port || true)"
  url="$(serve_state_get url || true)"

  if [[ -z "$pid" ]] || ! kill -0 "$pid" 2>/dev/null; then
    YEL "Процесс раздачи уже не работает. Очищаю состояние."
    rm -f "$file"
    rm -rf "$(serve_state_get root 2>/dev/null)/_bb_http_serve" 2>/dev/null || true
    exit 0
  fi

  if ! serve_pid_is_ours "$pid"; then
    error_user "PID ${pid} не похож на сервер раздачи docker_migrate" \
      "Остановите процесс вручную после проверки: ps -p ${pid} -o args="
    exit 1
  fi

  if kill -TERM "$pid" 2>/dev/null; then
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.5
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL "$pid" 2>/dev/null || rc=1
    fi
  else
    rc=1
  fi

  rm -rf "$(serve_state_get root 2>/dev/null)/_bb_http_serve" 2>/dev/null || true
  rm -f "$file"
  if ((rc == 0)); then
    OK "Сервер раздачи остановлен (был PID ${pid}${port:+, порт ${port}})."
    [[ -z "$url" ]] || detail "Ссылка больше недействительна"
  else
    error_user "Не удалось полностью остановить процесс ${pid}" "Проверьте вручную: ps -p ${pid}"
    exit 1
  fi
  exit 0
}

# Экспорт пакета (.enc/.meta/.plan) и очистка только артефактов docker_migrate.

dm_path_abs() {
  local p="$1"
  [[ -n "$p" ]] || return 1
  if [[ -d "$p" ]]; then
    (cd "$p" && pwd -P) 2>/dev/null && return 0
  fi
  if [[ -e "$p" ]]; then
    local dir base
    dir="$(cd "$(dirname "$p")" && pwd -P)" || return 1
    base="$(basename "$p")"
    printf '%s/%s\n' "$dir" "$base"
    return 0
  fi
  if [[ "$p" == /* ]]; then
    printf '%s\n' "$p"
  else
    printf '%s/%s\n' "$(pwd -P)" "$p"
  fi
}

# Каталоги, которые создаёт/использует этот скрипт (выбор назначения и очистка).
dm_owned_directories() {
  local -a raw=()
  local p meta root hint st
  raw+=("$(dm_state_dir)")
  raw+=("${DOCKER_MIGRATE_LOG_DIR:-${HOME:-/tmp}/docker_migrate_logs}")
  raw+=("${DOCKER_MIGRATE_LOCK_BASE:-${HOME:-$(pwd)}/.docker_migrate_locks}")
  raw+=("${RESTORE_ROLLBACK_BASE:-${HOME:-/tmp}/.docker_migrate_rollback}")
  [[ -z "${DOCKER_MIGRATE_BUNDLE_ROOT:-}" ]] || raw+=("$DOCKER_MIGRATE_BUNDLE_ROOT")
  if [[ -n "${DOCKER_MIGRATE_WORKDIR:-}" ]]; then
    raw+=("$DOCKER_MIGRATE_WORKDIR" "${DOCKER_MIGRATE_WORKDIR}/bundle")
  fi
  # Типичные пути backup от root (в т.ч. когда HOME=/home/... при EUID=0).
  raw+=(/root/docker_migrate_work /root/docker_migrate_work/bundle)
  raw+=(/root/docker_migrate_bundle)
  raw+=(/root/.docker_migrate)
  if [[ -d "$(pwd)/bundle" ]]; then
    raw+=("$(pwd)/bundle")
  fi
  hint="${HOME:-}/docker_migrate_work"
  raw+=("$hint" "${hint}/bundle")
  while IFS= read -r st || [[ -n "$st" ]]; do
    [[ -n "$st" ]] || continue
    raw+=("$st")
    meta="$(cat "${st}/last_package.path" 2>/dev/null || true)"
    meta="${meta//$'\r'/}"
    meta="${meta#"${meta%%[![:space:]]*}"}"
    meta="${meta%"${meta##*[![:space:]]}"}"
    if [[ -n "$meta" && -e "$meta" ]]; then
      raw+=("$(dirname "$meta")")
    fi
  done < <(dm_state_dir_candidates 2>/dev/null || true)
  meta="$(cat "$(dm_last_package_pointer)" 2>/dev/null || true)"
  meta="${meta//$'\r'/}"
  if [[ -n "$meta" && -e "$meta" ]]; then
    raw+=("$(dirname "$meta")")
  fi
  root="$(serve_state_get root 2>/dev/null || true)"
  [[ -z "$root" ]] || raw+=("$root")

  local -A seen=()
  for p in "${raw[@]}"; do
    [[ -n "$p" ]] || continue
    # Не требуем -d заранее: путь может появиться после mkdir у вызывающего.
    if [[ -d "$p" ]]; then
      p="$(dm_path_abs "$p" 2>/dev/null || printf '%s' "$p")"
    fi
    [[ -n "$p" ]] || continue
    [[ -z "${seen[$p]:-}" ]] || continue
    seen[$p]=1
    printf '%s\n' "$p"
  done
}

dm_is_package_enc_name() {
  [[ "$(basename "$1")" == docker_migrate_*.tar.gz.enc ]]
}

dm_register_package_enc() {
  # stdin unused; args: enc path → печатает абсолютный путь, если рядом есть .meta
  local enc="$1" meta
  [[ -f "$enc" ]] || return 1
  dm_is_package_enc_name "$enc" || return 1
  meta="$(dm_meta_path_for_archive "$enc" 2>/dev/null || true)"
  [[ -n "$meta" && -f "$meta" ]] || return 1
  dm_path_abs "$enc" 2>/dev/null || printf '%s\n' "$enc"
}

dm_enc_from_meta_pointer() {
  local pointer="$1" enc name
  [[ -f "$pointer" ]] || return 1
  if [[ "$pointer" == *.tar.gz.enc ]]; then
    printf '%s\n' "$pointer"
    return 0
  fi
  [[ "$pointer" == *.meta ]] || return 1
  enc="$(dm_meta_get "$pointer" archive_path 2>/dev/null || true)"
  if [[ -n "$enc" && -f "$enc" ]]; then
    printf '%s\n' "$enc"
    return 0
  fi
  name="$(dm_meta_get "$pointer" archive 2>/dev/null || true)"
  if [[ -n "$name" && -f "$(dirname "$pointer")/${name}" ]]; then
    printf '%s\n' "$(dirname "$pointer")/${name}"
    return 0
  fi
  # docker_migrate_X.meta → docker_migrate_X.tar.gz.enc
  enc="${pointer%.meta}.tar.gz.enc"
  [[ -f "$enc" ]] || return 1
  printf '%s\n' "$enc"
}

# Сканирует один каталог (и на 1 уровень ниже) на .enc+.meta.
dm_discover_packages_in_dir() {
  local dir="$1" enc
  [[ -d "$dir" ]] || return 1
  for enc in "$dir"/docker_migrate_*.tar.gz.enc; do
    [[ -f "$enc" ]] || continue
    dm_register_package_enc "$enc" 2>/dev/null || true
  done
  while IFS= read -r enc || [[ -n "$enc" ]]; do
    [[ -f "$enc" ]] || continue
    dm_register_package_enc "$enc" 2>/dev/null || true
  done < <(find "$dir" -maxdepth 2 -type f -name 'docker_migrate_*.tar.gz.enc' 2>/dev/null || true)
}

# Печатает абсолютные пути к .enc с существующим .meta.
dm_discover_packages() {
  local dir enc pointer
  local -A seen=()

  _dm_emit_enc() {
    local e="$1"
    e="$(dm_register_package_enc "$e" 2>/dev/null || true)"
    [[ -n "$e" ]] || return 0
    [[ -z "${seen[$e]:-}" ]] || return 0
    seen[$e]=1
    printf '%s\n' "$e"
  }

  # 1) Указатели last_package из всех известных state-dir.
  while IFS= read -r dir || [[ -n "$dir" ]]; do
    [[ -n "$dir" ]] || continue
    pointer="$(cat "${dir}/last_package.path" 2>/dev/null || true)"
    pointer="${pointer//$'\r'/}"
    pointer="${pointer#"${pointer%%[![:space:]]*}"}"
    pointer="${pointer%"${pointer##*[![:space:]]}"}"
    [[ -n "$pointer" ]] || continue
    enc="$(dm_enc_from_meta_pointer "$pointer" 2>/dev/null || true)"
    [[ -n "$enc" ]] || continue
    _dm_emit_enc "$enc"
  done < <(dm_state_dir_candidates 2>/dev/null || true)

  # 2) Обход каталогов скрипта (включая /root/docker_migrate_work/bundle).
  while IFS= read -r dir || [[ -n "$dir" ]]; do
    [[ -d "$dir" ]] || continue
    while IFS= read -r enc || [[ -n "$enc" ]]; do
      [[ -n "$enc" ]] || continue
      [[ -z "${seen[$enc]:-}" ]] || continue
      seen[$enc]=1
      printf '%s\n' "$enc"
    done < <(dm_discover_packages_in_dir "$dir")
  done < <(dm_owned_directories)

  unset -f _dm_emit_enc
}

# Принимает путь к .enc/.meta или к каталогу с bundle; печатает путь к .enc (или список).
# Если каталог с несколькими пакетами — возвращает код 2 и печатает все .enc в stdout.
dm_resolve_package_input() {
  local input="$1" enc
  local -a found=()
  [[ -n "$input" ]] || return 1
  if [[ -d "$input" ]]; then
    while IFS= read -r enc || [[ -n "$enc" ]]; do
      [[ -n "$enc" ]] || continue
      found+=("$enc")
    done < <(dm_discover_packages_in_dir "$input" | awk 'NF && !seen[$0]++')
    if ((${#found[@]} == 0)); then
      return 1
    fi
    if ((${#found[@]} == 1)); then
      printf '%s\n' "${found[0]}"
      return 0
    fi
    printf '%s\n' "${found[@]}"
    return 2
  fi
  if [[ -f "$input" ]]; then
    if [[ "$input" == *.meta ]]; then
      enc="$(dm_enc_from_meta_pointer "$input")" || return 1
      dm_register_package_enc "$enc" || return 1
      return 0
    fi
    dm_register_package_enc "$input" || return 1
    return 0
  fi
  return 1
}

# Выбор из аргументов-пунктов; ввод — с /dev/tty, чтобы не конфликтовать с пайпами.
dm_pick_from_list() {
  local prompt="$1"
  shift
  local -a items=("$@")
  local i pick tty
  ((${#items[@]} > 0)) || return 1
  for i in "${!items[@]}"; do
    printf '  %d) %s\n' "$((i + 1))" "${items[$i]}"
  done
  if [[ ! -t 0 && ! -r /dev/tty ]]; then
    printf '%s\n' "${items[0]}"
    return 0
  fi
  tty="/dev/tty"
  [[ -r "$tty" ]] || tty="/dev/stdin"
  read -rp "$prompt" pick <"$tty" || true
  [[ -n "${pick:-}" ]] || pick=1
  [[ "$pick" =~ ^[0-9]+$ ]] || return 1
  ((pick >= 1 && pick <= ${#items[@]})) || return 1
  printf '%s\n' "${items[$((pick - 1))]}"
}

dm_read_tty() {
  local prompt="$1" silent="${2:-0}" value="" tty="/dev/tty"
  [[ -r "$tty" ]] || tty="/dev/stdin"
  if [[ "$silent" == "1" ]]; then
    read -rsp "$prompt" value <"$tty" || true
    printf '\n' >"$tty" 2>/dev/null || printf '\n'
  else
    read -rp "$prompt" value <"$tty" || true
  fi
  printf '%s' "$value"
}

dm_export_resolve_out_path() {
  local dest="$1" stamp passworded="${2:-1}" out dir
  stamp="$(date +%Y%m%d-%H%M%S)"
  if [[ -z "$dest" ]]; then
    return 1
  fi
  # Каталог (существует или путь оканчивается на /) → имя файла внутри.
  if [[ -d "$dest" || "$dest" == */ ]]; then
    mkdir -p "$dest" || return 1
    dest="$(dm_path_abs "$dest")" || return 1
    if [[ "$passworded" == "1" ]]; then
      out="${dest}/docker_migrate_export_${stamp}.tar.gz.aes"
    else
      out="${dest}/docker_migrate_export_${stamp}.tar.gz"
    fi
  else
    dir="$(dirname "$dest")"
    mkdir -p "$dir" || return 1
    if [[ "$dest" != /* ]]; then
      dest="$(pwd -P)/$dest"
    fi
    out="$dest"
    # Если указали каталог-имя без слэша, но после mkdir это каталог — кладём файл внутрь.
    if [[ -d "$out" ]]; then
      if [[ "$passworded" == "1" ]]; then
        out="${out}/docker_migrate_export_${stamp}.tar.gz.aes"
      else
        out="${out}/docker_migrate_export_${stamp}.tar.gz"
      fi
    elif [[ "$passworded" == "1" ]]; then
      case "$out" in
        *.tar.gz.aes | *.aes | *.AES) ;;
        *.tar.gz) out="${out}.aes" ;;
        *) out="${out}.tar.gz.aes" ;;
      esac
    fi
  fi
  if [[ -e "$out" ]]; then
    if [[ "$passworded" == "1" ]]; then
      out="$(dirname "$out")/docker_migrate_export_${stamp}_$$.tar.gz.aes"
    else
      out="$(dirname "$out")/docker_migrate_export_${stamp}_$$.tar.gz"
    fi
  fi
  printf '%s\n' "$out"
}

# Внутренний пайплайн упаковки (для run_with_progress).
# args: archive_dir count_file out pass_file_or_empty member...
dm_export_run_pack() {
  local archive_dir="$1" count_file="$2" out="$3" pass_file="$4"
  shift 4
  if [[ -n "$pass_file" ]]; then
    tar -C "$archive_dir" -cf - "$@" |
      progress_meter "$count_file" |
      gzip -c |
      openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt \
        -pass "file:${pass_file}" -out "$out"
  else
    tar -C "$archive_dir" -cf - "$@" |
      progress_meter "$count_file" |
      gzip -c >"$out"
  fi
}

# archive dest [password] — password непустой → AES-256-CBC+PBKDF2 (openssl).
# Путь к готовому файлу печатает в stdout; прогресс — в stderr (как backup).
dm_export_package_to_dir() {
  local archive="$1" dest="$2" password="${3:-}" meta plan out
  local -a members=()
  local pass_file="" archive_dir total=0 m sz count_file
  archive="$(dm_resolve_existing_path "$archive")" || return 1
  dm_is_package_enc_name "$archive" || return 1
  meta="$(dm_meta_path_for_archive "$archive")" || return 1
  [[ -f "$meta" ]] || return 1
  plan="$(dm_plan_path_for_archive "$archive" 2>/dev/null || true)"
  [[ -n "$plan" && -f "$plan" ]] || plan=""

  if [[ -n "$password" ]]; then
    out="$(dm_export_resolve_out_path "$dest" 1)" || return 1
  else
    out="$(dm_export_resolve_out_path "$dest" 0)" || return 1
  fi

  members+=("$(basename "$archive")")
  members+=("$(basename "$meta")")
  [[ -z "$plan" ]] || members+=("$(basename "$plan")")
  archive_dir="$(dirname "$archive")"
  for m in "${members[@]}"; do
    sz="$(progress_file_size "${archive_dir}/${m}")"
    [[ "$sz" =~ ^[0-9]+$ ]] || sz=0
    total=$((total + sz))
  done

  count_file="${out}.count.$$"
  : >"$count_file"
  pass_file=""
  if [[ -n "$password" ]]; then
    command -v openssl >/dev/null 2>&1 || {
      rm -f -- "$count_file"
      return 127
    }
    pass_file="$(mktemp "${TMPDIR:-/tmp}/dm_export_pass.XXXXXX")" || {
      rm -f -- "$count_file"
      return 1
    }
    umask 077
    if ! printf '%s' "$password" >"$pass_file"; then
      rm -f -- "$out" "$pass_file" "$count_file"
      return 1
    fi
  fi

  printf 'Упаковка %s → %s\n' "$(human "$total")" "$out" >&2
  if ! DM_PROGRESS_HINT="идёт упаковка экспорта，для больших .enc может заняться несколько минут" \
    run_with_progress "упаковка экспорта" "count:${count_file}" "$total" \
    dm_export_run_pack "$archive_dir" "$count_file" "$out" "$pass_file" "${members[@]}"; then
    rm -f -- "$out" "$pass_file" "$count_file"
    return 1
  fi
  rm -f -- "$pass_file" "$count_file"
  chmod 600 "$out" 2>/dev/null || true
  printf '%s\n' "$out"
}

package_export_main() {
  local input="${1:-}" dest="${2:-}" enc meta plan out resolved_rc
  local password="" password2="" default_dest="" line manual_path=""
  local -a pkg_list=() dir_list=() resolved_list=()
  show_banner
  printf 'Упаковка файлов пакета (.enc + .meta + .plan) в один архив с паролем.\n'
  printf 'Внимание: архив содержит ключи расшифровки — храните пароль отдельно.\n\n'

  if [[ -z "$input" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      [[ -n "$line" ]] || continue
      pkg_list+=("$line")
    done < <(dm_discover_packages)

    printf 'Можно указать каталог с bundle (где лежат .enc/.meta/.plan) или файл .enc/.meta.\n'
    if ((${#pkg_list[@]} > 0)); then
      printf '\nНайденные пакеты:\n'
      local i
      for i in "${!pkg_list[@]}"; do
        printf '  %d) %s\n' "$((i + 1))" "${pkg_list[$i]}"
      done
      printf '  0) Указать путь к каталогу bundle или к файлу вручную\n'
      line="$(dm_read_tty "Номер пакета или 0 [Enter=1]: ")"
      line="${line:-1}"
      if [[ "$line" == "0" ]]; then
        input=""
      elif [[ "$line" =~ ^[0-9]+$ ]] && ((line >= 1 && line <= ${#pkg_list[@]})); then
        input="${pkg_list[$((line - 1))]}"
      else
        # Пользователь сразу ввёл путь вместо номера
        if [[ -e "$line" || "$line" == /* ]]; then
          input="$line"
        else
          error_user "Неверный выбор: $line"
          exit 1
        fi
      fi
    fi

    if [[ -z "$input" ]]; then
      printf '\nПримеры каталогов:\n'
      printf '  /root/docker_migrate_work/bundle\n'
      printf '  /root/docker_migrate_bundle\n'
      printf '  %s\n' "${DOCKER_MIGRATE_BUNDLE_ROOT:-/path/to/bundle}"
      dm_print_disk_menu 2>/dev/null || true
      manual_path="$(dm_read_tty "Путь к каталогу bundle или к .enc/.meta: ")"
      [[ -n "$manual_path" ]] || {
        error_user "Путь не указан"
        exit 1
      }
      # Номер диска из меню → каталог bundle на этом диске
      if [[ "$manual_path" =~ ^[0-9]+$ ]]; then
        local -a mounts=()
        local m a f s disk_idx disk_base
        disk_idx="$manual_path"
        while IFS=$'\t' read -r m a f s || [[ -n "$m" ]]; do
          [[ -n "$m" ]] || continue
          mounts+=("$m")
        done < <(dm_list_writable_mounts 2>/dev/null || true)
        if ((disk_idx >= 1 && disk_idx <= ${#mounts[@]})); then
          disk_base="${mounts[$((disk_idx - 1))]}"
          manual_path="$(dm_read_tty "Каталог на ${disk_base} [Enter=${disk_base}/docker_migrate_bundle]: ")"
          manual_path="${manual_path:-${disk_base}/docker_migrate_bundle}"
        fi
      fi
      input="$manual_path"
    fi
  fi

  [[ -n "$input" ]] || {
    error_user "Путь к пакету не указан"
    exit 1
  }

  # Каталог или файл → .enc (rc из process-substitution в bash теряется — пишем во временный файл).
  local resolve_out
  resolve_out="$(mktemp "${TMPDIR:-/tmp}/dm_resolve_pkg.XXXXXX")" || exit 1
  set +e
  dm_resolve_package_input "$input" >"$resolve_out"
  resolved_rc=$?
  set -e
  mapfile -t resolved_list <"$resolve_out"
  rm -f "$resolve_out"
  if ((resolved_rc == 1)) || ((${#resolved_list[@]} == 0)); then
    error_user "В «${input}» нет пакета docker_migrate (нужны .enc и рядом .meta)" \
      "Укажите каталог bundle или файл .meta/.enc"
    exit 1
  fi
  if ((${#resolved_list[@]} > 1)); then
    printf '\nВ каталоге несколько пакетов:\n'
    if ! input="$(dm_pick_from_list "Номер пакета [Enter=1]: " "${resolved_list[@]}")"; then
      error_user "Пакет не выбран"
      exit 1
    fi
  else
    input="${resolved_list[0]}"
  fi

  if ! dm_load_package_meta "$input"; then
    error_user "Не удалось загрузить пакет" "Нужны .enc и рядом одноимённый .meta"
    exit 1
  fi
  enc="$DM_PKG_ARCHIVE"
  meta="$DM_PKG_META"
  plan="${DM_PKG_PLAN:-}"

  printf '\nФайлы для упаковки:\n'
  printf '  · %s\n' "$enc"
  printf '  · %s\n' "$meta"
  if [[ -n "$plan" && -f "$plan" ]]; then
    printf '  · %s\n' "$plan"
  else
    printf '  · план: отсутствует (необязателен)\n'
  fi

  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -n "$line" ]] || continue
    if [[ -d "$line" ]] || mkdir -p "$line" 2>/dev/null; then
      [[ -w "$line" ]] || continue
      dir_list+=("$line")
    fi
  done < <(dm_owned_directories)
  if ((${#dir_list[@]} > 0)); then
    default_dest="${dir_list[0]}"
    printf '\nКаталоги скрипта (можно указать любой из них или свой путь):\n'
    local i
    for i in "${!dir_list[@]}"; do
      printf '  %d) %s\n' "$((i + 1))" "${dir_list[$i]}"
    done
  fi

  if [[ -z "$dest" ]]; then
    dest="$(dm_read_tty "Куда сохранить итоговый архив (файл или каталог)${default_dest:+ [Enter=${default_dest}]}: ")"
    dest="${dest:-$default_dest}"
    # Если ввели номер из списка подсказок — подставить путь.
    if [[ "$dest" =~ ^[0-9]+$ ]] && ((dest >= 1 && dest <= ${#dir_list[@]})); then
      dest="${dir_list[$((dest - 1))]}"
    fi
  fi
  [[ -n "$dest" ]] || {
    error_user "Путь для итогового архива не указан"
    exit 1
  }

  if [[ -n "${DOCKER_MIGRATE_EXPORT_PASSWORD:-}" ]]; then
    password="$DOCKER_MIGRATE_EXPORT_PASSWORD"
  else
    password="$(dm_read_tty "Пароль для архива: " 1)"
    printf '\n'
    [[ -n "$password" ]] || {
      error_user "Пароль не может быть пустым"
      exit 1
    }
    password2="$(dm_read_tty "Повтор пароля: " 1)"
    printf '\n'
    [[ "$password" == "$password2" ]] || {
      error_user "Пароли не совпадают"
      exit 1
    }
  fi
  [[ -n "$password" ]] || {
    error_user "Пароль не может быть пустым"
    exit 1
  }

  printf '\n'
  # Не глотать stderr — там прогресс-бар; stdout только путь к файлу.
  if ! out="$(dm_export_package_to_dir "$enc" "$dest" "$password")"; then
    error_user "Не удалось создать архив пакета" "Проверьте путь «${dest}», место на диске и openssl"
    exit 1
  fi
  password=""
  password2=""
  printf '\n'
  OK "Зашифрованный архив для переноса создан:"
  printf '  %s\n' "$out"
  printf 'Размер: %s\n' "$(human "$(progress_file_size "$out")")"
  if [[ -n "$plan" && -f "$plan" ]]; then
    printf 'Состав: .enc + .meta + .plan (AES-256-CBC, PBKDF2)\n'
  else
    printf 'Состав: .enc + .meta (AES-256-CBC, PBKDF2)\n'
  fi
  printf '\nРасшифровка на другой машине:\n'
  printf '  openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -in %s -out docker_migrate_export.tar.gz\n' "$(basename "$out")"
  printf '  tar -tzf docker_migrate_export.tar.gz\n'
  exit 0
}

dm_log_dir_path() {
  dm_path_abs "${DOCKER_MIGRATE_LOG_DIR:-${HOME:-/tmp}/docker_migrate_logs}" 2>/dev/null ||
    printf '%s\n' "${DOCKER_MIGRATE_LOG_DIR:-${HOME:-/tmp}/docker_migrate_logs}"
}

dm_is_utility_log_dir() {
  local dir="$1" configured base
  configured="$(dm_log_dir_path)"
  base="$(basename "$dir")"
  [[ "$dir" == "$configured" || "$base" == "docker_migrate_logs" ]]
}

# Все журналы и sidecar-файлы утилиты в каталоге логов (и одноимённые шаблоны в других наших dirs).
dm_collect_log_targets_in_dir() {
  local dir="$1" f
  local -A seen=()
  [[ -d "$dir" ]] || return 0
  # Полная очистка выделенного каталога журналов — это исключительно файлы утилиты.
  if dm_is_utility_log_dir "$dir"; then
    for f in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
      [[ -e "$f" ]] || continue
      [[ "$(basename "$f")" == "." || "$(basename "$f")" == ".." ]] && continue
      f="$(dm_path_abs "$f" 2>/dev/null || printf '%s' "$f")"
      [[ -z "${seen[$f]:-}" ]] || continue
      seen[$f]=1
      printf '%s\n' "$f"
    done
    return 0
  fi
  # В прочих каталогах — только узнаваемые имена логов утилиты.
  for f in "$dir"/backup-*.log "$dir"/restore-*.log "$dir"/restore-manual-*.log \
    "$dir"/diagnose-*.log "$dir"/http_server_*.log \
    "$dir"/docker_migrate_diagnose-*.txt \
    "$dir"/*.reason "$dir"/*.warnings "$dir"/*.timings; do
    [[ -e "$f" ]] || continue
    f="$(dm_path_abs "$f" 2>/dev/null || printf '%s' "$f")"
    [[ -z "${seen[$f]:-}" ]] || continue
    seen[$f]=1
    printf '%s\n' "$f"
  done
}

dm_collect_cleanup_targets() {
  local dir f base log_dir
  local -A seen=()
  local -a scan_dirs=()
  log_dir="$(dm_log_dir_path)"

  while IFS= read -r dir || [[ -n "$dir" ]]; do
    [[ -n "$dir" ]] || continue
    scan_dirs+=("$dir")
  done < <({
    dm_owned_directories
    printf '%s\n' "$log_dir"
    # Диагностические отчёты часто пишутся в текущий каталог.
    printf '%s\n' "$(pwd -P 2>/dev/null || pwd)"
  } | awk 'NF && !seen[$0]++')

  for dir in "${scan_dirs[@]}"; do
    [[ -d "$dir" ]] || continue
    for f in "$dir"/docker_migrate_*.tar.gz.enc \
      "$dir"/docker_migrate_*.meta \
      "$dir"/docker_migrate_*.plan \
      "$dir"/docker_migrate_export_*.tar.gz \
      "$dir"/docker_migrate_export_*.tar.gz.aes \
      "$dir"/docker_migrate_export_*.aes \
      "$dir"/http_server_*.log \
      "$dir"/nc_http_response.http \
      "$dir"/docker_migrate_diagnose-*.txt; do
      [[ -e "$f" ]] || continue
      f="$(dm_path_abs "$f" 2>/dev/null || printf '%s' "$f")"
      [[ -z "${seen[$f]:-}" ]] || continue
      seen[$f]=1
      printf '%s\n' "$f"
    done
    if [[ -d "${dir}/_bb_http_serve" ]]; then
      f="$(dm_path_abs "${dir}/_bb_http_serve" 2>/dev/null || printf '%s' "${dir}/_bb_http_serve")"
      if [[ -z "${seen[$f]:-}" ]]; then
        seen[$f]=1
        printf '%s\n' "$f"
      fi
    fi
    # Журналы утилиты: весь каталог логов + шаблоны в bundle/cwd.
    while IFS= read -r f || [[ -n "$f" ]]; do
      [[ -n "$f" ]] || continue
      [[ -z "${seen[$f]:-}" ]] || continue
      seen[$f]=1
      printf '%s\n' "$f"
    done < <(dm_collect_log_targets_in_dir "$dir")

    base="$(basename "$dir")"
    if [[ "$base" == ".docker_migrate" ]]; then
      for f in "$dir"/last_package.path "$dir"/serve.state "$dir"/*.meta; do
        [[ -e "$f" ]] || continue
        f="$(dm_path_abs "$f" 2>/dev/null || printf '%s' "$f")"
        [[ -z "${seen[$f]:-}" ]] || continue
        seen[$f]=1
        printf '%s\n' "$f"
      done
    fi
    if [[ "$base" == ".docker_migrate_locks" || "$base" == ".docker_migrate_rollback" ]]; then
      for f in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
        [[ -e "$f" ]] || continue
        f="$(dm_path_abs "$f" 2>/dev/null || printf '%s' "$f")"
        [[ -z "${seen[$f]:-}" ]] || continue
        seen[$f]=1
        printf '%s\n' "$f"
      done
    fi
  done
}

dm_cleanup_orphan_snapshots() {
  local images img
  images="$(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep '^docker-migrate-snapshot:' || true)"
  [[ -n "$images" ]] || return 0
  while IFS= read -r img || [[ -n "$img" ]]; do
    [[ -n "$img" ]] || continue
    docker image rm -f "$img" >/dev/null 2>&1 || true
  done <<<"$images"
}

dm_stop_serve_quiet() {
  local pid file
  file="$(dm_serve_state_path)"
  [[ -f "$file" ]] || return 0
  pid="$(serve_state_get pid || true)"
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null && serve_pid_is_ours "$pid"; then
    kill -TERM "$pid" 2>/dev/null || true
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.3
    done
    kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null || true
  fi
  rm -rf "$(serve_state_get root 2>/dev/null)/_bb_http_serve" 2>/dev/null || true
  rm -f "$file"
}

package_cleanup_main() {
  local confirm t count=0 bytes=0 sz serve_was=0 failed=0 d
  local -a targets=()
  show_banner
  printf 'Очистка данных docker_migrate: удаляются только артефакты этого скрипта\n'
  printf '(.enc/.meta/.plan/export, журналы утилиты ~/docker_migrate_logs,\n'
  printf ' диагностические отчёты, состояние раздачи, locks, откаты).\n'
  printf 'Контейнеры, тома и ваши данные Docker не затрагиваются.\n\n'

  if serve_is_running; then
    serve_was=1
    printf 'Обнаружен запущенный сервер раздачи (PID %s) — будет остановлен.\n\n' \
      "$(serve_state_get pid 2>/dev/null || echo '?')"
  fi

  while IFS= read -r t || [[ -n "$t" ]]; do
    [[ -n "$t" ]] || continue
    targets+=("$t")
  done < <(dm_collect_cleanup_targets)

  if ((${#targets[@]} == 0)) && ((serve_was == 0)); then
    if ! docker images --format '{{.Repository}}' 2>/dev/null | grep -qx 'docker-migrate-snapshot'; then
      YEL "Нечего удалять — артефакты скрипта не найдены."
      exit 0
    fi
  fi

  if ((${#targets[@]} > 0)); then
    printf 'Будут удалены:\n'
    for t in "${targets[@]}"; do
      count=$((count + 1))
      if [[ -f "$t" ]]; then
        sz="$(progress_file_size "$t")"
        bytes=$((bytes + sz))
        printf '  · %s (%s)\n' "$t" "$(human "$sz")"
      else
        printf '  · %s/\n' "$t"
      fi
    done
    printf '\nВсего объектов: %d' "$count"
    ((bytes > 0)) && printf ' · файлы ≈ %s' "$(human "$bytes")"
    printf '\n'
  fi
  if docker images --format '{{.Repository}}' 2>/dev/null | grep -qx 'docker-migrate-snapshot'; then
    printf '  · образы Docker docker-migrate-snapshot:* (временные снимки)\n'
  fi

  if [[ -t 0 || -r /dev/tty ]]; then
    read -rp "Удалить перечисленное? [y/N]: " confirm </dev/tty || true
    case "${confirm:-}" in
      y | Y | yes | YES | да | Да) ;;
      *)
        YEL "Отменено."
        exit 0
        ;;
    esac
  else
    error_user "Очистка требует интерактивного подтверждения"
    exit 1
  fi

  ((serve_was == 0)) || dm_stop_serve_quiet

  for t in "${targets[@]}"; do
    if [[ -d "$t" ]]; then
      rm -rf "$t" 2>/dev/null || failed=1
    else
      rm -f "$t" 2>/dev/null || failed=1
    fi
  done

  dm_cleanup_orphan_snapshots

  while IFS= read -r d || [[ -n "$d" ]]; do
    [[ -d "$d" ]] || continue
    case "$(basename "$d")" in
      bundle | docker_migrate_work | docker_migrate_logs | .docker_migrate | .docker_migrate_locks | .docker_migrate_rollback)
        rmdir "$d" 2>/dev/null || true
        ;;
    esac
  done < <(dm_owned_directories)

  if ((failed == 0)); then
    OK "Очистка завершена: удалены только артефакты docker_migrate."
  else
    warn_user "Очистка завершена с ошибками — часть путей не удалилась (права/занятость)."
    exit 1
  fi
  exit 0
}

#####################################
# генерация скрипта восстановления одного контейнера
#####################################
write_run_script() {
  local name="$1"
  local out="$2"
  cat >"$out" <<'RUN_SH'
#!/usr/bin/env bash
set -euo pipefail
umask 077

BUNDLE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
META="${BUNDLE_DIR}/meta/__NAME__.inspect.json"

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

# вывод на экран：Поэтапный показ общего прогресса。общий для главного скрипта и сгенерированного restore。
#
# Каждый этап — одна строка на экране：Во время работы прогресс обновляет эту строку на месте，после завершения
# заменить на“✓ результат · длительность”。Предупреждения отдельной строкой и в итоговом результате；детали только в журнал。
# Информация этапа передаётся дочерним скриптам через переменные окружения，Чтобы строки прогресса имели общий префикс этапа。

screen_is_tty() {
  [[ -t 2 ]]
}

screen_clear_line() {
  screen_is_tty || return 0
  printf '\r\033[K' >&2
}

screen_color() {
  local code="$1"
  shift
  if screen_is_tty; then
    printf '\033[%sm%s\033[0m' "$code" "$*"
  else
    printf '%s' "$*"
  fi
}

# префикс текущего этапа，например“[5/7] сохранение образов”；Пусто, если не внутри какого-либо этапа。
stage_prefix() {
  [[ -n "${DM_STAGE_TITLE:-}" ]] || return 0
  printf '[%s/%s] %s' "${DM_STAGE_NUM:-?}" "${DM_STAGE_TOTAL:-?}" "$DM_STAGE_TITLE"
}

# начало строки прогресса：Префикс этапа плюс обрабатываемый объект。
stage_label() {
  local label="${1:-}" prefix
  prefix="$(stage_prefix)"
  # Если подшаг совпадает с этапом — не дублировать название。
  [[ "$label" != "${DM_STAGE_TITLE:-}" ]] || label=""
  if [[ -n "$prefix" && -n "$label" ]]; then
    printf '%s · %s' "$prefix" "$label"
  else
    printf '%s' "${prefix}${label}"
  fi
}

stage_begin() {
  DM_STAGE_NUM="$1"
  DM_STAGE_TOTAL="$2"
  DM_STAGE_TITLE="$3"
  DM_STAGE_STARTED=$SECONDS
  export DM_STAGE_NUM DM_STAGE_TOTAL DM_STAGE_TITLE
  log_line "===== [${DM_STAGE_NUM}/${DM_STAGE_TOTAL}] ${DM_STAGE_TITLE} ====="
  if screen_is_tty; then
    printf '\r%s\033[K' "$(stage_prefix) …" >&2
  else
    printf '%s\n' "$(stage_prefix)" >&2
  fi
}

# Внутри этапа — вопросы или меню，Сначала зафиксировать заголовок этапа целиком в строке。
stage_hold() {
  screen_is_tty || return 0
  [[ -n "${DM_STAGE_TITLE:-}" ]] || return 0
  printf '\r%s\033[K\n' "$(stage_prefix)" >&2
}

stage_record_timing() {
  local elapsed="$1"
  [[ -n "${DM_TIMING_FILE:-}" && -n "${DM_STAGE_TITLE:-}" ]] || return 0
  printf '%s\t%s\n' "$DM_STAGE_TITLE" "$elapsed" >>"$DM_TIMING_FILE" 2>/dev/null || true
}

stage_end() {
  local summary="${1:-}" elapsed
  [[ -n "${DM_STAGE_TITLE:-}" ]] || return 0
  elapsed=$((SECONDS - ${DM_STAGE_STARTED:-$SECONDS}))
  stage_record_timing "$elapsed"
  log_line "готово：$(stage_prefix)${summary:+ · ${summary}} · $(format_elapsed "$elapsed")"
  screen_clear_line
  printf '%s %s %s%s\n' "$(stage_prefix)" "$(screen_color '1;32' '✓')" \
    "${summary:+${summary} · }" "$(format_elapsed "$elapsed")" >&2
  DM_STAGE_TITLE=""
  export DM_STAGE_TITLE
}

stage_fail() {
  local elapsed
  [[ -n "${DM_STAGE_TITLE:-}" ]] || return 0
  elapsed=$((SECONDS - ${DM_STAGE_STARTED:-$SECONDS}))
  stage_record_timing "$elapsed"
  log_line "сбой：$(stage_prefix)"
  screen_clear_line
  printf '%s %s\n' "$(stage_prefix)" "$(screen_color '1;31' '✗')" >&2
  DM_FAILED_STAGE="$(stage_prefix)"
  export DM_FAILED_STAGE
  DM_STAGE_TITLE=""
  export DM_STAGE_TITLE
}

# предупреждение：отдельная строка на экране，запись в журнал，И сводка в итоговом результате。
warn_user() {
  log_line "предупреждение：$*"
  screen_clear_line
  printf '    %s %s\n' "$(screen_color '1;33' '!')" "$*" >&2
  if [[ -n "${DM_WARN_FILE:-}" ]]; then
    printf '%s\n' "$*" >>"$DM_WARN_FILE" 2>/dev/null || true
  fi
}

# ошибка：Записать в лог и зафиксировать как причину сбоя；Полный текст на экране даёт итоговый результат。
error_user() {
  local reason="$1" hint="${2:-}"
  fail_reason "$reason" "$hint"
  if [[ "${DM_SUMMARY_ARMED:-0}" != "1" ]]; then
    screen_clear_line
    printf '%s %s\n' "$(screen_color '1;31' '✗')" "$reason" >&2
    [[ -z "$hint" ]] || printf '  совет：%s\n' "$hint" >&2
  fi
}

# в итоговом результате“время этапов” и “предупреждение”часть。
print_stage_timings() {
  local title seconds line=""
  [[ -n "${DM_TIMING_FILE:-}" && -s "$DM_TIMING_FILE" ]] || return 0
  while IFS=$'\t' read -r title seconds; do
    [[ -n "$title" ]] || continue
    line+="${line:+ · }${title} $(format_elapsed "$seconds")"
  done <"$DM_TIMING_FILE"
  [[ -z "$line" ]] || printf 'время этапов：%s\n' "$line"
}

print_warning_summary() {
  local warning count
  [[ -n "${DM_WARN_FILE:-}" && -s "$DM_WARN_FILE" ]] || return 0
  count="$(awk 'NF' "$DM_WARN_FILE" | wc -l | tr -d ' ')"
  printf 'предупреждение：%s шт.\n' "$count"
  while IFS= read -r warning; do
    [[ -n "$warning" ]] || continue
    printf '  · %s\n' "$warning"
  done < <(awk 'NF && !seen[$0]++' "$DM_WARN_FILE" | head -n 10)
}

# пояснение при сбое：причина、совет、Расположение лога и последнее содержимое。
print_failure_details() {
  local reason hint row
  if row="$(fail_reason_read)"; then
    IFS=$'\t' read -r reason hint <<<"$row"
    [[ -z "$reason" ]] || printf 'причина：%s\n' "$reason"
    [[ -z "$hint" ]] || printf 'совет：%s\n' "$hint"
  fi
  if [[ -n "${DM_LOG_FILE:-}" && -f "$DM_LOG_FILE" ]]; then
    printf 'журнал：%s\n' "$DM_LOG_FILE"
    printf '      при обращении в поддержку приложите этот файл（ключи и пароли скрыты），или выполнить --diagnose создать диагностический пакет。\n'
    printf 'последние записи журнала：\n'
    tail -n 15 "$DM_LOG_FILE" | sed 's/^/  /'
  fi
}

# Разбор типичных ошибок Docker/curl → «причина + рекомендация».

explain_error() {
  local text="$1" port
  shopt -s nocasematch
  case "$text" in
    *"port is already allocated"* | *"address already in use"* | *"failed to bind host port"* | *"Bind for "*" failed"*)
      port="$(grep -oE '(Bind for [^ ]*:|host port |0\.0\.0\.0:|\]:)[0-9]+' <<<"$text" | grep -oE '[0-9]+$' | head -n1 || true)"
      printf 'порт хоста%s уже занят другим процессом\tвыполните ss -lntp%s и остановите процесс или смените порт\n' \
        "${port:+ ${port} }" "${port:+ | grep \":${port} \"}"
      ;;
    *"no space left on device"*)
      printf 'недостаточно места на диске\tсмотрите df -h; при необходимости docker system prune\n'
      ;;
    *"permission denied while trying to connect to the docker"*)
      printf 'нет доступа к Docker от текущего пользователя\tзапустите от root или через sudo\n'
      ;;
    *"cannot connect to the docker daemon"* | *"is the docker daemon running"*)
      printf 'служба Docker не запущена\tвыполните systemctl start docker и повторите\n'
      ;;
    *"exec format error"* | *"does not match the detected host platform"* | *"no matching manifest for"*)
      printf 'архитектура CPU образа не совпадает с этой машиной\tмигрируйте между серверами с одной архитектурой (x86_64 или arm64)\n'
      ;;
    *"pull access denied"* | *"repository does not exist"* | *"manifest unknown"* | *"not found: manifest"*)
      printf 'образ не найден в реестре или нужна авторизация\tпроверьте имя образа; для частных — docker login\n'
      ;;
    *"tls handshake timeout"* | *"i/o timeout"* | *"client.timeout exceeded"* | *"request canceled while waiting"*)
      printf 'таймаут соединения с реестром образов\tпроверьте сеть или зеркала Docker\n'
      ;;
    *"is already in use by container"*)
      printf 'имя контейнера уже занято\tудалите/переименуйте или задайте RESTORE_EXISTING=replace\n'
      ;;
    *"bind source path does not exist"* | *"invalid mount config"*)
      printf 'путь bind-монтирования на хосте не существует\tсоздайте путь и повторите\n'
      ;;
    *"could not resolve host"*)
      printf 'не удалось разрешить имя хоста в ссылке\tпроверьте полноту ссылки и DNS\n'
      ;;
    *"failed to connect"* | *"connection refused"* | *"couldn't connect to server"*)
      printf 'нет соединения с сервером раздачи на исходном хосте\tубедитесь, что раздача запущена и порт открыт в firewall/security group\n'
      ;;
    *"unhealthy"* | *"did not become healthy"* | *"healthcheck timed out"*)
      printf 'контейнер не прошёл healthcheck после запуска\tсмотрите docker logs <имя>; для медленных служб увеличьте RESTORE_HEALTH_TIMEOUT\n'
      ;;
    *"timed out"* | *"connection reset"*)
      printf 'таймаут или обрыв связи с исходным сервером\tпроверьте сеть и firewall/security group, затем повторите\n'
      ;;
    *"returned error: 404"* | *"404 not found"*)
      printf 'адрес скачивания не найден\tраздача могла быть остановлена или ссылка скопирована неполностью; перезапустите раздачу\n'
      ;;
    *"did not remain running"*)
      printf 'контейнер сразу завершился после запуска\tсмотрите docker logs <имя>\n'
      ;;
    *"operation not permitted"* | *"permission denied"*)
      printf 'недостаточно прав\tперезапустите свежим скриптом (bind читается через Docker); если снова ошибка — войдите как root: curl … -o /tmp/dm.sh && bash /tmp/dm.sh\n'
      ;;
    *)
      shopt -u nocasematch
      return 1
      ;;
  esac
  shopt -u nocasematch
}

fail_with_output() {
  local fallback="$1" output="${2:-}" row reason hint
  if [[ -n "$output" ]] && row="$(explain_error "$output")"; then
    IFS=$'\t' read -r reason hint <<<"$row"
    error_user "${fallback}: ${reason}" "$hint"
  else
    error_user "$fallback" "${3:-смотрите последние строки журнала ниже}"
  fi
}

log_tail_text() {
  [[ -n "${DM_LOG_FILE:-}" && -f "$DM_LOG_FILE" ]] || return 0
  tail -n "${1:-30}" "$DM_LOG_FILE" 2>/dev/null || true
}

# Отображение прогресса и форматирование времени：общий для главного скрипта и сгенерированного restore。
#
# Длительные операции единообразно через run_with_progress выполнение，фон watcher в секунду（не в терминале каждый 10 с）
# обновлять одну строку：
#   когда известен общий объём：[5/7] сохранение образов ██████░░░░ 58% · 1.2GB/2.1GB · 45MB/s · осталось около 20 с
#   когда объём неизвестен：[4/7] остановка и упаковка данных · том mysql_data ⠹ обработано 1.2GB · 45MB/s · 1 мин 3 с
#   нет числа байт：[7/8] запуск служб · nginx ⠹ 1 мин 3 с
# При долгом простое — дополнительное пояснение（DM_PROGRESS_HINT），Показать, что программа ещё работает、чего ожидать。

format_elapsed() {
  local seconds="${1:-0}"
  ((seconds < 0)) && seconds=0
  if ((seconds >= 3600)); then
    printf '%d ч %d мин %d с\n' "$((seconds / 3600))" "$(((seconds % 3600) / 60))" "$((seconds % 60))"
  elif ((seconds >= 60)); then
    printf '%d мин %d с\n' "$((seconds / 60))" "$((seconds % 60))"
  else
    printf '%d с\n' "$seconds"
  fi
}

# 1536 → 1.5KB；После двух цифр в целой части дробную не показывать。
human() {
  local b="${1:-0}"
  [[ "$b" =~ ^[0-9]+$ ]] || b=0
  awk -v b="$b" 'BEGIN {
    split("B KB MB GB TB PB", u, " ")
    i = 1
    while (b >= 1024 && i < 6) { b /= 1024; i++ }
    if (i == 1 || b >= 10) printf "%d%s\n", b, u[i]
    else {
      s = sprintf("%.1f", b)
      sub(/\.0$/, "", s)
      printf "%s%s\n", s, u[i]
    }
  }'
}

progress_file_size() {
  local file="$1"
  stat -c %s "$file" 2>/dev/null || stat -f%z "$file" 2>/dev/null || echo 0
}

# Текущее число обработанных байт。spec Если пусто — без счётчика байт；"count:путь" читать файл счётчика
# （  progress_meter запись）；Иначе считать выходной файл растущим。
progress_current() {
  local spec="${1:-}" value
  case "$spec" in
    "") echo 0 ;;
    count:*)
      value="$(cat "${spec#count:}" 2>/dev/null || true)"
      [[ "$value" =~ ^[0-9]+$ ]] || value=0
      echo "$value"
      ;;
    *) progress_file_size "$spec" ;;
  esac
}

# общее число байт。может быть числом，может также быть "header:путь"： из  curl -D в записанных заголовках ответа
# чтение Content-Length（неизвестно до начала скачивания，можно определить только после старта）。
progress_total() {
  local spec="${1:-0}" value
  case "$spec" in
    header:*)
      value="$(tr -d '\r' <"${spec#header:}" 2>/dev/null |
        awk 'tolower($1) == "content-length:" { v = $2 } END { print v + 0 }')"
      ;;
    *) value="$spec" ;;
  esac
  [[ "$value" =~ ^[0-9]+$ ]] || value=0
  echo "$value"
}

# подсчёт в конвейере：Пробросить stdin в stdout без изменений，И записать накопленные байты в файл счётчика。
# нет python3 при этом деградирует до cat（Просто не показывать байты）。
progress_meter() {
  local count_file="${1:-}"
  if [[ -z "$count_file" || "$count_file" == /dev/null ]] || ! command -v python3 >/dev/null 2>&1; then
    cat
    return
  fi
  python3 -c '
import os, sys, time
path = sys.argv[1]
src, dst = sys.stdin.buffer, sys.stdout.buffer
total, last = 0, 0.0
def flush():
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(str(total))
    os.replace(tmp, path)
while True:
    chunk = src.read(1024 * 1024)
    if not chunk:
        break
    dst.write(chunk)
    total += len(chunk)
    now = time.monotonic()
    if now - last >= 0.5:
        flush()
        last = now
dst.flush()
flush()
' "$count_file"
}

progress_bar() {
  local percent="$1" width=20 filled bar empty
  filled=$((percent * width / 100))
  printf -v bar '%*s' "$filled" ''
  printf -v empty '%*s' "$((width - filled))" ''
  printf '%s%s' "${bar// /█}" "${empty// /░}"
}

# Сформировать строку прогресса（без переводов строк）。сохранять чистую функцию，удобно для модульных тестов。
#   label current total elapsed [rate байт/с] [spinner] [hint]
# Проценты только когда известен полный объём，избегать использования“ложный индикатор прогресса”вводит пользователя в заблуждение。
progress_render() {
  local label="$1" current="${2:-0}" total="${3:-0}" elapsed="${4:-0}"
  local rate="${5:-0}" spinner="${6:-}" hint="${7:-}"
  local percent line remaining
  [[ "$current" =~ ^[0-9]+$ ]] || current=0
  [[ "$total" =~ ^[0-9]+$ ]] || total=0
  [[ "$elapsed" =~ ^[0-9]+$ ]] || elapsed=0
  [[ "$rate" =~ ^[0-9]+$ ]] || rate=0
  if ((total > 0)); then
    ((current <= total)) || current=$total
    percent=$((current * 100 / total))
    # когда общий объём — оценка，Не показывать до реального завершения команды 100%。
    ((percent < 100)) || percent=99
    line="${label} $(progress_bar "$percent") ${percent}% · $(human "$current")/$(human "$total")"
    ((rate == 0)) || line+=" · $(human "$rate")/s"
    if ((rate > 0 && total > current)); then
      remaining=$(((total - current) / rate))
      if ((remaining > 0)); then
        line+=" · осталось около $(format_elapsed "$remaining")"
      else
        line+=" · скоро завершится"
      fi
    else
      line+=" · $(format_elapsed "$elapsed")"
    fi
  elif ((current > 0)); then
    line="${label}${spinner:+ ${spinner}} обработано $(human "$current")"
    ((rate == 0)) || line+=" · $(human "$rate")/s"
    line+=" · $(format_elapsed "$elapsed")"
  else
    line="${label}${spinner:+ ${spinner}} $(format_elapsed "$elapsed")"
  fi
  [[ -z "$hint" ]] || line+=" · ${hint}"
  printf '%s' "$line"
}

progress_tty_draw() {
  # Одной записью перезаписать старое содержимое，И убрать остатки справа от нового содержимого；Не выводить сначала целую строку пробелов，
  # иначе SSH Медленный терминал может показывать промежуточные пустые кадры как мерцание。
  printf '\r%s\033[K' "$1" >&2
}

progress_tty_clear() {
  printf '\r\033[K' >&2
}

# При сбое команды — только в лог：Причину сбоя единообразно описывают этап и итоговый результат，Избежать повторных ошибок на экране。
progress_finish() {
  local label="$1" rc="$2" elapsed="$3" current="${4:-0}"
  ((rc != 0)) || return 0
  [[ "$current" =~ ^[0-9]+$ ]] || current=0
  log_line "сбой：${label}（код выхода ${rc}，длительность $(format_elapsed "$elapsed")$( ((current == 0)) || printf '，обработано %s' "$(human "$current")")）"
}

# при поочерёдной обработке объектов（например сканирование контейнеров）показывать в строке этапа“какой по счёту/всего сколько”。
progress_count() {
  local label="$1" current="$2" total="$3" item="${4:-}"
  local line
  printf -v line '%s %d/%d%s' "$label" "$current" "$total" "${item:+（${item}）}"
  if [[ -t 2 ]]; then
    progress_tty_draw "$(stage_label "$line")"
  elif ((current == total || current % 20 == 0)); then
    printf '[прогресс] %s\n' "$(stage_label "$line")" >&2
  fi
}

# не в / отсутствует run_with_progress цикл ожидания в（например healthcheck）им обновлять строку этапа。
# в не-терминале каждые 10 не чаще одной строки в секунду，избегать засорения экрана。
progress_note() {
  local text="$1" now=$SECONDS
  if [[ -t 2 ]]; then
    progress_tty_draw "$(stage_label "$text")"
  elif ((now - ${DM_LAST_NOTE_AT:--100} >= 10)); then
    DM_LAST_NOTE_AT=$now
    printf '[прогресс] %s\n' "$(stage_label "$text")" >&2
  fi
}

progress_watch() {
  local label="$1" spec="$2" total_spec="$3" started="$4" owner_pid="$5"
  local mode="${DOCKER_MIGRATE_PROGRESS_MODE:-auto}" interval current total elapsed line timer_pid=""
  local last_bytes=0 last_time=$SECONDS rate=0 sample changed_at=$SECONDS hint="" tick=0
  local stall="${DM_PROGRESS_STALL:-30}" spinner
  local -a frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
  [[ "$mode" != "plain" && "$mode" != "off" ]] || return 0
  if [[ -n "${DOCKER_MIGRATE_PROGRESS_INTERVAL:-}" ]]; then
    interval="$DOCKER_MIGRATE_PROGRESS_INTERVAL"
  elif [[ -t 2 ]]; then
    interval=1
  else
    interval=10
  fi
  [[ "$interval" =~ ^[1-9][0-9]*$ ]] || interval=10
  [[ "$stall" =~ ^[1-9][0-9]*$ ]] || stall=30
  # watcher при остановке основным процессом，Немедленно завершить и его sleep дочерний процесс。иначе sleep будет продолжаться
  # удерживать подстановку команды/конвейер с подстановкой процесса，Дождаться уже завершённых шагов interval истечение срока。
  trap '
    if [[ -n "${timer_pid:-}" ]]; then
      kill "$timer_pid" 2>/dev/null || true
      wait "$timer_pid" 2>/dev/null || true
    fi
    exit 0
  ' TERM INT HUP
  while kill -0 "$owner_pid" 2>/dev/null; do
    # timer Стандартные потоки не нужны；Явное закрытие не даёт продлить жизнь pipe вызывающей стороны。
    # stdin Перенаправление закрывает унаследованный pipe，не предназначен для sleep чтение。
    # shellcheck disable=SC2217
    sleep "$interval" </dev/null >/dev/null 2>&1 &
    timer_pid=$!
    wait "$timer_pid" 2>/dev/null || true
    timer_pid=""
    kill -0 "$owner_pid" 2>/dev/null || break
    current="$(progress_current "$spec")"
    total="$(progress_total "$total_spec")"
    elapsed=$((SECONDS - started))
    # скорость по экспоненциальному сглаживанию，Чтобы при дёргании сети цифры не прыгали слишком сильно。
    if ((SECONDS > last_time)); then
      sample=$(((current - last_bytes) / (SECONDS - last_time)))
      ((sample >= 0)) || sample=0
      if ((rate == 0)); then rate=$sample; else rate=$(((rate * 7 + sample * 3) / 10)); fi
    fi
    ((current == last_bytes)) || changed_at=$SECONDS
    last_bytes=$current
    last_time=$SECONDS
    hint=""
    if ((SECONDS - changed_at >= stall)); then
      hint="${DM_PROGRESS_HINT:-ещё выполняется，пожалуйста, подождите}"
    fi
    spinner="${frames[$((tick % 10))]}"
    tick=$((tick + 1))
    if [[ -t 2 ]]; then
      line="$(progress_render "$(stage_label "$label")" "$current" "$total" "$elapsed" "$rate" "$spinner" "$hint")"
      progress_tty_draw "$line"
    else
      printf '[прогресс] %s\n' "$(progress_render "$(stage_label "$label")" "$current" "$total" "$elapsed" "$rate" "" "$hint")" >&2
    fi
  done
  trap - TERM INT HUP
}

# Выполнить команду и показать прогресс。spec/total значение см. progress_current / progress_total。
run_with_progress() {
  local label="$1" spec="$2" total="$3"
  shift 3
  local started=$SECONDS watcher_pid rc current=0 restore_errexit=0
  log_line "старт：${label}"
  case $- in *e*) restore_errexit=1 ;; esac
  progress_watch "$label" "$spec" "$total" "$started" "$$" &
  watcher_pid=$!
  set +e
  "$@"
  rc=$?
  ((restore_errexit == 0)) || set -e
  kill "$watcher_pid" 2>/dev/null || true
  wait "$watcher_pid" 2>/dev/null || true
  if [[ -t 2 ]]; then
    # вернуться к строке этапа，Не оставлять текст прогресса завершённых подшагов。
    if [[ -n "${DM_STAGE_TITLE:-}" ]]; then
      progress_tty_draw "$(stage_prefix) …"
    else
      progress_tty_clear
    fi
  fi
  current="$(progress_current "$spec")"
  progress_finish "$label" "$rc" "$((SECONDS - started))" "$current"
  ((rc != 0)) || log_line "готово：${label} · $(format_elapsed "$((SECONDS - started))")$( ((current == 0)) || printf ' · %s' "$(human "$current")")"
  return "$rc"
}

run_with_activity() {
  local label="$1"
  shift
  run_with_progress "$label" "" 0 "$@"
}

run_with_file_progress() {
  local label="$1" file="$2" total="${3:-0}"
  shift 3
  run_with_progress "$label" "$file" "$total" "$@"
}

progress_capture_stdout() {
  local outfile="$1"
  shift
  "$@" >"$outfile"
}

# Переименование контейнера и переподключение сети：Скрипт одного контейнера общий с транзакцией восстановления，Для отката к старым контейнерам при сбое。

rename_container_with_retry() {
  local old_name="$1" new_name="$2"
  for _ in {1..20}; do
    if dm_quiet docker rename "$old_name" "$new_name"; then
      return 0
    fi
    sleep 0.1
  done
  return 1
}

restore_container_networks() {
  local container="$1" metadata_file="$2" entry network ip ip6 alias
  local -a connect_args=()
  [[ -f "$metadata_file" ]] || return 1
  while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
    network="$(jq -r '.key' <<<"$entry")"
    case "$network" in "" | host | none) continue ;; esac
    if docker inspect "$container" | jq -e --arg network "$network" \
      '.[0].NetworkSettings.Networks[$network] != null' >/dev/null 2>&1; then
      continue
    fi
    connect_args=()
    if [[ "$network" == "bridge" ]]; then
      dm_quiet docker network connect "$network" "$container" || return 1
      continue
    fi
    ip="$(jq -r '.value.IPAMConfig.IPv4Address // empty' <<<"$entry")"
    ip6="$(jq -r '.value.IPAMConfig.IPv6Address // empty' <<<"$entry")"
    [[ -z "$ip" ]] || connect_args+=(--ip "$ip")
    [[ -z "$ip6" ]] || connect_args+=(--ip6 "$ip6")
    while IFS= read -r alias; do
      [[ -z "$alias" ]] || connect_args+=(--alias "$alias")
    done < <(jq -r '.value.Aliases[]? // empty' <<<"$entry")
    dm_quiet docker network connect "${connect_args[@]}" "$network" "$container" || return 1
  done < <(jq -c 'to_entries[]?' "$metadata_file")
}

# Compose  в  com.docker.compose.project.config_files В label несколько конфигов через запятую
# файл（-f a.yml -f b.yml）。Без запятой поддерживается старый формат с двоеточием（COMPOSE_FILE）。
compose_config_files_split() {
  local raw="$1" sep=","
  [[ -n "$raw" ]] || return 0
  [[ "$raw" == *,* ]] || sep=":"
  local -a parts=()
  IFS="$sep" read -r -a parts <<<"$raw"
  printf '%s\n' "${parts[@]}" | awk 'NF'
}

# Проверить, что все compose-файлы из списка существуют (относительно wdir или абсолютные).
compose_cfgs_all_exist() {
  local wdir="${1:-}" cfgs="${2:-}" cfg src
  [[ -n "$cfgs" ]] || return 1
  while IFS= read -r cfg; do
    cfg="${cfg#./}"
    [[ -n "$cfg" ]] || continue
    if [[ "$cfg" == /* ]]; then
      src="$cfg"
    elif [[ -n "$wdir" ]]; then
      src="${wdir}/${cfg}"
    else
      src="$cfg"
    fi
    [[ -f "$src" ]] || return 1
  done < <(compose_config_files_split "$cfgs")
  return 0
}

compose_dir_has_compose_file() {
  local dir="$1" f
  [[ -n "$dir" && -d "$dir" ]] || return 1
  for f in docker-compose.yml docker-compose.yaml compose.yml compose.yaml; do
    [[ -f "${dir}/${f}" ]] && return 0
  done
  return 1
}

# Найти compose.yml в каталоге → печать абсолютных путей через запятую.
compose_discover_cfgs_in_dir() {
  local dir="$1" f
  local -a found=()
  [[ -d "$dir" ]] || return 1
  for f in docker-compose.yml docker-compose.yaml compose.yml compose.yaml; do
    [[ -f "${dir}/${f}" ]] || continue
    found+=("${dir}/${f}")
  done
  ((${#found[@]} > 0)) || return 1
  # override рядом — тоже берём, если есть
  for f in docker-compose.override.yml compose.override.yml compose.override.yaml; do
    [[ -f "${dir}/${f}" ]] && found+=("${dir}/${f}")
  done
  local IFS=,
  printf '%s\n' "${found[*]}"
}

# Override: DOCKER_MIGRATE_COMPOSE_PATHS=n8n:/n8n,other:/opt/app
compose_override_dir_for_project() {
  local proj="$1" raw="${DOCKER_MIGRATE_COMPOSE_PATHS:-}" entry name path
  [[ -n "$raw" ]] || return 1
  IFS=',' read -r -a entries <<<"$raw"
  for entry in "${entries[@]}"; do
    entry="${entry#"${entry%%[![:space:]]*}"}"
    entry="${entry%"${entry##*[![:space:]]}"}"
    [[ "$entry" == *:* ]] || continue
    name="${entry%%:*}"
    path="${entry#*:}"
    [[ "$name" == "$proj" && -n "$path" ]] || continue
    printf '%s\n' "$path"
    return 0
  done
  return 1
}

compose_guess_project_dirs() {
  local proj="$1"
  local -a candidates=(
    "/${proj}"
    "${HOME}/${proj}"
    "/opt/${proj}"
    "/srv/${proj}"
    "/var/lib/${proj}"
    "/data/${proj}"
    "${PWD}/${proj}"
  )
  local d
  for d in "${candidates[@]}"; do
    compose_dir_has_compose_file "$d" && printf '%s\n' "$d"
  done
}

# Из docker compose ls — ConfigFiles для проекта (если команда доступна).
compose_ls_config_files() {
  local proj="$1" json
  docker compose version >/dev/null 2>&1 || return 1
  json="$(docker compose ls -a --format json 2>/dev/null || true)"
  [[ -n "$json" ]] || return 1
  # ls может вернуть массив или NDJSON
  printf '%s' "$json" | jq -r --arg p "$proj" '
    (if type == "array" then . else [.] end)
    | map(select((.Name // .name // "") == $p))
    | .[0].ConfigFiles // .[0].configFiles // empty
  ' 2>/dev/null
}

# Подобрать актуальный каталог/файлы Compose, если путь из Docker labels устарел
# (типично после 1Panel/панелей: /data/compose/N/v1/... при реальных файлах в /project).
# Печатает: wdir<TAB>cfgs_csv
compose_resolve_project_files() {
  local proj="$1" labeled_wdir="${2:-}" labeled_cfgs="${3:-}"
  local override dir ls_cfgs first guess

  if compose_cfgs_all_exist "$labeled_wdir" "$labeled_cfgs"; then
    printf '%s\t%s\n' "$labeled_wdir" "$labeled_cfgs"
    return 0
  fi

  # Метки битые, но working_dir ещё существует и содержит compose.yml
  if compose_dir_has_compose_file "$labeled_wdir"; then
    printf '%s\t%s\n' "$labeled_wdir" "$(compose_discover_cfgs_in_dir "$labeled_wdir")"
    return 0
  fi

  if override="$(compose_override_dir_for_project "$proj")" && compose_dir_has_compose_file "$override"; then
    dir="$(cd "$override" && pwd -P)"
    printf '%s\t%s\n' "$dir" "$(compose_discover_cfgs_in_dir "$dir")"
    log_line "Compose проект ${proj}: путь из DOCKER_MIGRATE_COMPOSE_PATHS → ${dir}"
    return 0
  fi

  if ls_cfgs="$(compose_ls_config_files "$proj")" && [[ -n "$ls_cfgs" ]]; then
    if compose_cfgs_all_exist "" "$ls_cfgs"; then
      first="${ls_cfgs%%,*}"
      first="${first%%:*}"
      [[ "$first" == /* ]] || first="${labeled_wdir}/${first}"
      dir="$(dirname "$first")"
      printf '%s\t%s\n' "$dir" "$ls_cfgs"
      log_line "Compose проект ${proj}: путь из docker compose ls → ${dir}"
      return 0
    fi
  fi

  while IFS= read -r guess; do
    [[ -n "$guess" ]] || continue
    dir="$(cd "$guess" && pwd -P)"
    printf '%s\t%s\n' "$dir" "$(compose_discover_cfgs_in_dir "$dir")"
    warn_user "Compose проект ${proj}: файлы из меток Docker недоступны (${labeled_cfgs:-$labeled_wdir}); найден каталог ${dir}"
    return 0
  done < <(compose_guess_project_dirs "$proj")

  if [[ -t 0 ]]; then
    stage_hold
    printf '\n' >&2
    YEL "Compose-проект «${proj}»: файлы из меток Docker не найдены." >&2
    printf '  Метка указывала: %s\n' "${labeled_cfgs:-$labeled_wdir}" >&2
    printf '  Укажите каталог, где сейчас лежит docker-compose.yml / compose.yml\n' >&2
    printf '  (или задайте заранее DOCKER_MIGRATE_COMPOSE_PATHS=%s:/путь)\n' "$proj" >&2
    local input=""
    while true; do
      read -rp "Каталог Compose для «${proj}»: " input || true
      input="${input/#\~/$HOME}"
      if [[ -z "$input" ]]; then
        printf 'Нужен путь к каталогу с compose-файлом.\n' >&2
        continue
      fi
      if [[ ! -d "$input" ]]; then
        printf 'Каталог не найден: %s\n' "$input" >&2
        continue
      fi
      if ! compose_dir_has_compose_file "$input"; then
        printf 'В %s нет docker-compose.yml / compose.yml\n' "$input" >&2
        continue
      fi
      dir="$(cd "$input" && pwd -P)"
      printf '%s\t%s\n' "$dir" "$(compose_discover_cfgs_in_dir "$dir")"
      OK "Для проекта ${proj} используем ${dir}"
      return 0
    done
  fi

  return 1
}

# Максимальное время ожидания healthcheck：как минимум RESTORE_HEALTH_TIMEOUT（по умолчанию 60 с），и необходимо
# Дождаться первого прохода healthcheck контейнера。у некоторых образов каждые 60 проверять раз в несколько секунд（например Vaultwarden），
# фиксированное и т.д. 60 Секунды до первого ответа проверки будут считаться таймаутом。
health_wait_seconds() {
  local base="${1:-60}" needed
  shift
  (($# > 0)) || {
    printf '%s\n' "$base"
    return 0
  }
  needed="$(docker inspect "$@" 2>/dev/null | jq '[.[] | .Config.Healthcheck // empty |
    select((.Test[0] // "") != "NONE") |
    ((.StartPeriod // 0) + (if (.Interval // 0) > 0 then .Interval else 30000000000 end) +
      (if (.Timeout // 0) > 0 then .Timeout else 30000000000 end)) / 1000000000 + 30 | floor] |
    max // 0' 2>/dev/null || echo 0)"
  [[ "$needed" =~ ^[0-9]+$ ]] || needed=0
  ((needed > base)) || needed="$base"
  ((needed <= 3600)) || needed=3600
  printf '%s\n' "$needed"
}

# решения восстановления：В предпроверке перед миграцией пользователь（ или  RESTORE_AUTO_RESOLVE）сделанный выбор， 
# DM_RESTORE_DECISIONS на который указывает JSON Файл передаётся скрипту восстановления и скрипту одного контейнера。
# Без этого файла все запросы возвращают пустой результат“нет особого решения”，Восстановление по исходной конфигурации。

decisions_present() {
  [[ -n "${DM_RESTORE_DECISIONS:-}" && -s "${DM_RESTORE_DECISIONS}" ]]
}

# decision_listed имя списка значение：Значение в списке, определяющем файл（например skip_projects）。
decision_listed() {
  decisions_present || return 1
  jq -e --arg k "$1" --arg v "$2" '(.[$k] // []) | index($v) != null' \
    "$DM_RESTORE_DECISIONS" >/dev/null 2>&1
}

# Менять ли auto-assign в сети контейнера IP（выбор по отдельности、При auto-подсети или использовании существующей сети — одинаково）。
decision_auto_ip() {
  local container="$1" network="$2"
  decisions_present || return 1
  jq -e --arg c "$container" --arg n "$network" '(.auto_ip // []) | any(.container == $c and .network == $n)' \
    "$DM_RESTORE_DECISIONS" >/dev/null 2>&1 ||
    decision_listed auto_subnet "$network" || decision_listed reuse_network "$network"
}

# Новый порт хоста в port mapping；Пустой вывод — больше не снаружи；при отсутствии изменений возвращает 1。
decision_port() {
  local container="$1" host_ip="$2" host_port="$3" container_port="$4" proto="$5"
  decisions_present || return 1
  jq -er --arg c "$container" --arg ip "$host_ip" --arg hp "$host_port" \
    --arg cp "$container_port" --arg proto "$proto" '
    [(.port_map // [])[] | select(.container == $c and .host_ip == $ip and .host_port == $hp and
      .container_port == $cp and .proto == $proto) | .new_port] | first // empty | tostring' \
    "$DM_RESTORE_DECISIONS" 2>/dev/null || {
    jq -e --arg c "$container" --arg ip "$host_ip" --arg hp "$host_port" \
      --arg cp "$container_port" --arg proto "$proto" '
      (.port_map // []) | any(.container == $c and .host_ip == $ip and .host_port == $hp and
        .container_port == $cp and .proto == $proto and .new_port == "")' \
      "$DM_RESTORE_DECISIONS" >/dev/null 2>&1 || return 1
    printf '\n'
  }
}

dm_capture_command() {
  local output_file="$1"
  shift
  "$@" >"$output_file" 2>&1
}

if [[ ! -f "$META" ]]; then
  error_user "в пакете миграции нет контейнера __NAME__ файл конфигурации" "заново создайте резервную копию на исходном сервере"
  exit 1
fi
if ! command -v jq >/dev/null 2>&1; then
  error_user "восстановить контейнеры __NAME__ нужно jq" "установка jq затем повторите"
  exit 1
fi

resolve_container_mode() {
  local mode="$1"
  local ref f cid2 cname
  [[ "$mode" == container:* ]] || {
    printf '%s\n' "$mode"
    return 0
  }
  ref="${mode#container:}"
  [[ "$ref" =~ ^[0-9a-f]{12,}$ ]] || {
    printf '%s\n' "$mode"
    return 0
  }
  for f in "${BUNDLE_DIR}"/meta/*.inspect.json; do
    [[ -f "$f" ]] || continue
    cid2="$(jq -r '.[0].Id' "$f")"
    if [[ "$cid2" == "$ref" || "${cid2:0:12}" == "$ref" ]]; then
      cname="$(jq -r '.[0].Name | ltrimstr("/")' "$f")"
      printf 'container:%s\n' "$cname"
      return 0
    fi
  done
  log_line "зависимый контейнер ${ref:0:12} нет в пакете миграции"
  fail_reason "зависимый контейнер ${ref:0:12} нет в пакете миграции" "На старом сервере перенесите его вместе с зависимыми контейнерами"
  printf '%s\n' "$mode"
}

decode_base64() {
  if [[ "$(uname -s)" == "Darwin" ]]; then
    base64 -D
  else
    base64 -d
  fi
}

name="$(jq -r '.[0].Name | ltrimstr("/")' "$META")"
image="$(jq -r '.[0].Config.Image' "$META")"
if [[ -z "$name" || -z "$image" || "$image" == "null" ]]; then
  error_user "контейнер __NAME__ недействительный файл конфигурации" "заново создайте резервную копию на исходном сервере"
  exit 1
fi

replacement_backup_name=""
replacement_original_state=""
replacement_networks_file=""
replacement_active=0
transaction_mode=0
if [[ -n "${RESTORE_TRANSACTION_DIR:-}" && -d "${RESTORE_TRANSACTION_DIR}" ]]; then
  transaction_mode=1
fi

disconnect_container_networks() {
  local container="$1" metadata_file="$2" network
  while IFS= read -r network; do
    case "$network" in "" | host | none) continue ;; esac
    dm_quiet docker network disconnect -f "$network" "$container" || return 1
  done < <(jq -r 'keys[]?' "$metadata_file")
}

restore_previous_container() {
  ((replacement_active == 1)) || return 0
  log_line "новый контейнер ${name} проверка не пройдена，Удалить и откатить старые контейнеры"
  dm_quiet docker rm -f "$name" || true
  if ((transaction_mode == 1)); then
    # Данные сначала откатывает главный скрипт восстановления；Старый контейнер вернёт прежнее имя и состояние только после этого。
    replacement_active=0
    return 0
  fi
  if ! rename_container_with_retry "$replacement_backup_name" "$name"; then
    warn_user "Автоматический откат старых контейнеров не удался，его текущее имя ${replacement_backup_name}"
    return 1
  fi
  if ! restore_container_networks "$name" "$replacement_networks_file"; then
    warn_user "прежний контейнер ${name} исходное имя восстановлено，Но сеть восстановлена не полностью"
    return 1
  fi
  case "$replacement_original_state" in
    running | restarting)
      dm_quiet docker start "$name" || return 1
      ;;
    paused)
      dm_quiet docker start "$name" || return 1
      dm_quiet docker pause "$name" || return 1
      ;;
  esac
  replacement_active=0
  log_line "старый контейнер восстановлен：${name}"
}

replacement_exit_handler() {
  local rc=$?
  trap - EXIT
  if ((rc != 0 && replacement_active == 1)); then
    restore_previous_container || rc=1
  fi
  if ((transaction_mode == 0)) && [[ -n "$replacement_networks_file" ]]; then
    rm -f "$replacement_networks_file" >/dev/null 2>&1 || true
  fi
  exit "$rc"
}
trap replacement_exit_handler EXIT

if ! docker image inspect "$image" >/dev/null 2>&1; then
  detail "образ ${image} не на этой машине，сначала скачать онлайн（Существующие контейнеры ещё не изменены）"
  DM_PROGRESS_HINT="Загрузка из реестра образов，при медленной сети может занять несколько минут" \
    run_with_activity "загрузка образа ${image}" dm_quiet docker pull "$image" || {
    fail_with_output "контейнер ${name} образ ${image} сбой загрузки（существующие контейнеры не меняются）" "$(log_tail_text 10)"
    exit 1
  }
fi

if docker container inspect "$name" >/dev/null 2>&1; then
  existing_state="$(docker inspect -f '{{.State.Status}}' "$name" 2>/dev/null || true)"
  if ((transaction_mode == 1)) && [[ -f "${RESTORE_TRANSACTION_DIR}/standalone.tsv" ]]; then
    transaction_state="$(awk -F '\t' -v name="$name" '$1 == name && $2 == "1" { print $3; exit }' \
      "${RESTORE_TRANSACTION_DIR}/standalone.tsv")"
    [[ -z "$transaction_state" ]] || existing_state="$transaction_state"
  fi
  case "${RESTORE_EXISTING:-replace}" in
    replace)
      detail "На новом сервере уже есть контейнер с таким именем ${name}，Заменить его, чтобы восстановить полную конфигурацию（при сбое будет откат）"
      replacement_original_state="$existing_state"
      replacement_backup_name="${name}.docker-migrate-backup-$$"
      if docker container inspect "$replacement_backup_name" >/dev/null 2>&1; then
        error_user "имя контейнера для отката ${replacement_backup_name} уже занят" "Удалите или переименуйте этот контейнер и повторите"
        exit 1
      fi
      if ((transaction_mode == 1)); then
        mkdir -p "${RESTORE_TRANSACTION_DIR}/standalone_networks"
        replacement_networks_file="${RESTORE_TRANSACTION_DIR}/standalone_networks/${name}.json"
      else
        replacement_networks_file="$(mktemp "${TMPDIR:-/tmp}/docker-migrate-networks.XXXXXX")" || exit 1
      fi
      if ! docker inspect "$name" | jq '.[0].NetworkSettings.Networks // {}' \
        >"$replacement_networks_file"; then
        error_user "Не удалось зафиксировать существующие контейнеры ${name} сетевая конфигурация（существующие контейнеры не меняются）"
        exit 1
      fi
      if ((transaction_mode == 1)); then
        # Write-ahead：прежний контейнер rename Сначала зарегистрировать имена для отката；При сбое регистрации цель ещё не тронута。
        printf '%s\t%s\t%s\n' "$name" "$replacement_backup_name" "$replacement_original_state" \
          >>"${RESTORE_TRANSACTION_DIR}/standalone_backups.tsv" || exit 1
      fi
      [[ "$existing_state" == "paused" ]] && dm_quiet docker unpause "$name" || true
      case "$existing_state" in
        running | restarting | paused)
          run_with_activity "остановить существующий контейнер ${name}" dm_quiet docker stop "$name" || {
            fail_with_output "Не удалось остановить существующие контейнеры ${name}（оно не изменяется）" "$(log_tail_text 10)"
            exit 1
          }
          ;;
      esac
      dm_quiet docker rename "$name" "$replacement_backup_name" || {
        fail_with_output "Не удалось сначала сделать резервную копию существующих контейнеров ${name}（оно не изменяется）" "$(log_tail_text 10)"
        exit 1
      }
      replacement_active=1
      if ! disconnect_container_networks "$replacement_backup_name" "$replacement_networks_file"; then
        fail_with_output "Не удалось освободить существующие контейнеры ${name} занятый сетевой адрес" "$(log_tail_text 10)"
        exit 1
      fi
      ;;
    skip)
      warn_user "контейнер ${name} уже существует，по RESTORE_EXISTING=skip без изменений"
      exit 0
      ;;
    fail)
      error_user "контейнер ${name} уже существует（RESTORE_EXISTING=fail замена запрещена）" "удалить этот контейнер，или используйте RESTORE_EXISTING=replace"
      exit 1
      ;;
    *)
      error_user "RESTORE_EXISTING  недопустимое значение ：${RESTORE_EXISTING}" "допустимые значения replace、skip  или  fail"
      exit 1
      ;;
  esac
fi

original_running="$(jq -r '.[0].State.Running // false' "$META")"
original_paused="$(jq -r '.[0].State.Paused // false' "$META")"
if [[ "$original_running" == "true" ]]; then
  args=(docker run -d --name "$name")
else
  args=(docker create --name "$name")
fi
cmd_args=()

mapfile -t entrypoint < <(jq -r '.[0].Config.Entrypoint[]?' "$META")
mapfile -t cmd < <(jq -r '.[0].Config.Cmd[]?' "$META")
# docker run --entrypoint можно записать только один фрагмент：точка входа для нескольких сегментов（например dumb-init -- entrypoint.sh）
# будет разбито в команде，Конфигурация уже не совпадает с исходной，После обновления образа команда тоже фиксируется。
# Части, совпадающие с дефолтом образа, не передавать，предоставляется самим образом。
image_entry_cmd="$(docker image inspect "$image" 2>/dev/null |
  jq -c '.[0].Config | [.Entrypoint // [], .Cmd // []]' 2>/dev/null || echo null)"
container_entry_cmd="$(jq -c '.[0].Config | [.Entrypoint // [], .Cmd // []]' "$META")"
if [[ "$image_entry_cmd" != "null" ]] &&
  [[ "$(jq -c '.[0]' <<<"$image_entry_cmd")" == "$(jq -c '.[0]' <<<"$container_entry_cmd")" ]]; then
  entrypoint=()
  if [[ "$(jq -c '.[1]' <<<"$image_entry_cmd")" == "$(jq -c '.[1]' <<<"$container_entry_cmd")" ]]; then
    cmd=()
  fi
fi
if ((${#entrypoint[@]})); then
  args+=(--entrypoint "${entrypoint[0]}")
  if ((${#entrypoint[@]} > 1)); then
    cmd_args+=("${entrypoint[@]:1}")
  fi
fi
if ((${#cmd[@]})); then
  cmd_args+=("${cmd[@]}")
fi

user="$(jq -r '.[0].Config.User // empty' "$META")"
[[ -n "$user" ]] && args+=(-u "$user")

workdir="$(jq -r '.[0].Config.WorkingDir // empty' "$META")"
[[ -n "$workdir" ]] && args+=(-w "$workdir")

# общий host Или в network namespace другого контейнера，hostname、DNS、hosts и порты наследуются от
# хост/зависимый контейнер：inspect Там записано значение с другой стороны，передать далее docker run будет отклонено
# （conflicting options: hostname and the network mode）Или искажение на новом сервере。
raw_network_mode="$(jq -r '.[0].HostConfig.NetworkMode // empty' "$META")"
netns_shared=""
case "$raw_network_mode" in
  host) netns_shared="host" ;;
  container:*) netns_shared="container" ;;
esac

cid="$(jq -r '.[0].Id' "$META")"
default_host="${cid:0:12}"
hostname="$(jq -r '.[0].Config.Hostname // empty' "$META")"
if [[ -z "$netns_shared" && -n "$hostname" && "$hostname" != "$default_host" ]]; then
  args+=(--hostname "$hostname")
fi

domainname="$(jq -r '.[0].Config.Domainname // empty' "$META")"
[[ -n "$netns_shared" || -z "$domainname" ]] || args+=(--domainname "$domainname")

mapfile -t envs < <(jq -r '.[0].Config.Env[]?' "$META")
for e in "${envs[@]}"; do args+=(-e "$e"); done

mapfile -t labels < <(jq -r '.[0].Config.Labels // {} | to_entries[]? | "\(.key)=\(.value)"' "$META")
for l in "${labels[@]}"; do args+=(--label "$l"); done

restart_name="$(jq -r '.[0].HostConfig.RestartPolicy.Name // empty' "$META")"
restart_max="$(jq -r '.[0].HostConfig.RestartPolicy.MaximumRetryCount // 0' "$META")"
if [[ -n "$restart_name" && "$restart_name" != "no" ]]; then
  if [[ "$restart_name" == "on-failure" && "$restart_max" -gt 0 ]]; then
    args+=(--restart "${restart_name}:${restart_max}")
  else
    args+=(--restart "$restart_name")
  fi
fi

jq -e '.[0].HostConfig.Privileged == true' "$META" >/dev/null 2>&1 && args+=(--privileged)
jq -e '.[0].HostConfig.ReadonlyRootfs == true' "$META" >/dev/null 2>&1 && args+=(--read-only)
jq -e '.[0].HostConfig.Init == true' "$META" >/dev/null 2>&1 && args+=(--init)

# --- отображение устройств: --device ---
mapfile -t devices < <(jq -r '.[0].HostConfig.Devices[]? | "\(.PathOnHost):\(.PathInContainer)\(if .CgroupPermissions then ":\(.CgroupPermissions)" else "" end)"' "$META")
for d in "${devices[@]}"; do args+=(--device "$d"); done

# --- лимиты ресурсов: --memory, --cpus, --shm-size ---
shm_size="$(jq -r '.[0].HostConfig.ShmSize // 0' "$META")"
if [[ "$shm_size" != "0" && "$shm_size" != "null" ]]; then args+=(--shm-size "${shm_size}b"); fi

mem="$(jq -r '.[0].HostConfig.Memory // 0' "$META")"
if [[ "$mem" != "0" && "$mem" != "null" ]]; then args+=(--memory "$mem"); fi

mem_swap="$(jq -r '.[0].HostConfig.MemorySwap // 0' "$META")"
if [[ "$mem_swap" != "0" && "$mem_swap" != "null" ]]; then args+=(--memory-swap "$mem_swap"); fi

mem_res="$(jq -r '.[0].HostConfig.MemoryReservation // 0' "$META")"
if [[ "$mem_res" != "0" && "$mem_res" != "null" ]]; then args+=(--memory-reservation "$mem_res"); fi

nano_cpus="$(jq -r '.[0].HostConfig.NanoCpus // 0' "$META")"
if [[ "$nano_cpus" != "0" && "$nano_cpus" != "null" ]]; then
  cpus="$(awk -v n="$nano_cpus" 'BEGIN { printf "%.9g", n / 1000000000 }')"
  args+=(--cpus "$cpus")
fi

cpu_shares="$(jq -r '.[0].HostConfig.CpuShares // 0' "$META")"
if [[ "$cpu_shares" != "0" && "$cpu_shares" != "null" ]]; then args+=(--cpu-shares "$cpu_shares"); fi

cpu_period="$(jq -r '.[0].HostConfig.CpuPeriod // 0' "$META")"
if [[ "$cpu_period" != "0" && "$cpu_period" != "null" ]]; then args+=(--cpu-period "$cpu_period"); fi

cpu_quota="$(jq -r '.[0].HostConfig.CpuQuota // 0' "$META")"
if [[ "$cpu_quota" != "0" && "$cpu_quota" != "null" ]]; then args+=(--cpu-quota "$cpu_quota"); fi

cpuset_cpus="$(jq -r '.[0].HostConfig.CpusetCpus // empty' "$META")"
[[ -n "$cpuset_cpus" ]] && args+=(--cpuset-cpus "$cpuset_cpus")

cpuset_mems="$(jq -r '.[0].HostConfig.CpusetMems // empty' "$META")"
[[ -n "$cpuset_mems" ]] && args+=(--cpuset-mems "$cpuset_mems")

oom_kill_disable="$(jq -r '.[0].HostConfig.OomKillDisable // false' "$META")"
[[ "$oom_kill_disable" == "true" ]] && args+=(--oom-kill-disable)

# --- режим namespace: --pid, --ipc, --uts ---
pid_mode="$(jq -r '.[0].HostConfig.PidMode // empty' "$META")"
if [[ -n "$pid_mode" && "$pid_mode" != "null" ]]; then
  pid_mode="$(resolve_container_mode "$pid_mode")"
  args+=(--pid "$pid_mode")
fi

ipc_mode="$(jq -r '.[0].HostConfig.IpcMode // empty' "$META")"
if [[ -n "$ipc_mode" && "$ipc_mode" != "null" ]]; then
  ipc_mode="$(resolve_container_mode "$ipc_mode")"
  args+=(--ipc "$ipc_mode")
fi

uts_mode="$(jq -r '.[0].HostConfig.UTSMode // empty' "$META")"
if [[ -n "$uts_mode" && "$uts_mode" != "null" && "$uts_mode" != "default" ]]; then
  args+=(--uts "$uts_mode")
fi

# --- healthcheck: корректно различать NONE / CMD / CMD-SHELL ---
# образ（содержит docker commit сгенерированный снимок-образ）Если уже тот же healthcheck — параметры не передавать：
# docker run может выражать только CMD-SHELL， exec в форме CMD переписать как shell форма приведёт к
# нет /bin/sh образ（например distroless）Health check всегда падает。
hc_kind="$(jq -r '.[0].Config.Healthcheck.Test[0] // empty' "$META" 2>/dev/null || true)"
meta_hc="$(jq -cS '.[0].Config.Healthcheck // null' "$META" 2>/dev/null || echo null)"
image_hc="$(docker image inspect "$image" 2>/dev/null | jq -cS '.[0].Config.Healthcheck // null' 2>/dev/null || echo null)"
if [[ "$meta_hc" == "$image_hc" ]]; then
  :
elif [[ "$hc_kind" == "NONE" ]]; then
  args+=(--no-healthcheck)
elif [[ "$hc_kind" == "CMD" || "$hc_kind" == "CMD-SHELL" ]]; then
  if [[ "$hc_kind" == "CMD-SHELL" ]]; then
    hc_test="$(jq -r '.[0].Config.Healthcheck.Test[1] // empty' "$META")"
  else
    hc_test="$(jq -r '.[0].Config.Healthcheck.Test[1:] | map(@sh) | join(" ")' "$META")"
    warn_user "контейнер ${name} health check переписан как shell форма（образ должен содержать /bin/sh）：${hc_test}"
  fi
  hc_interval="$(jq -r '.[0].Config.Healthcheck.Interval // 30000000000' "$META")"
  hc_timeout="$(jq -r '.[0].Config.Healthcheck.Timeout // 30000000000' "$META")"
  hc_retries="$(jq -r '.[0].Config.Healthcheck.Retries // 3' "$META")"
  hc_start_period="$(jq -r '.[0].Config.Healthcheck.StartPeriod // 0' "$META")"
  hc_start_interval="$(jq -r '.[0].Config.Healthcheck.StartInterval // 5000000000' "$META")"
  args+=(--health-cmd "$hc_test")
  args+=(--health-interval "${hc_interval}ns")
  args+=(--health-timeout "${hc_timeout}ns")
  args+=(--health-retries "$hc_retries")
  [[ "$hc_start_period" != "0" ]] && args+=(--health-start-period "${hc_start_period}ns")
  if [[ "$hc_start_interval" != "0" ]] && docker run --help 2>/dev/null | grep -q -- '--health-start-interval'; then
    args+=(--health-start-interval "${hc_start_interval}ns")
  fi
fi

# --- runtime: --runtime (например nvidia) ---
runtime="$(jq -r '.[0].HostConfig.Runtime // empty' "$META")"
if [[ -n "$runtime" && "$runtime" != "null" && "$runtime" != "runc" ]]; then
  args+=(--runtime "$runtime")
fi

# --- --group-add ---
mapfile -t group_add < <(jq -r '.[0].HostConfig.GroupAdd[]?' "$META")
for g in "${group_add[@]}"; do args+=(--group-add "$g"); done

# --- storage opt: --storage-opt ---
mapfile -t storage_opts < <(jq -r '.[0].HostConfig.StorageOpt // {} | to_entries[]? | "\(.key)=\(.value)"' "$META")
for s in "${storage_opts[@]}"; do args+=(--storage-opt "$s"); done

if [[ "$netns_shared" != "container" ]]; then
  mapfile -t extra_hosts < <(jq -r '.[0].HostConfig.ExtraHosts[]?' "$META")
  for h in "${extra_hosts[@]}"; do args+=(--add-host "$h"); done

  mapfile -t dns_list < <(jq -r '.[0].HostConfig.Dns[]?' "$META")
  for d in "${dns_list[@]}"; do args+=(--dns "$d"); done
  mapfile -t dns_search < <(jq -r '.[0].HostConfig.DnsSearch[]?' "$META")
  for d in "${dns_search[@]}"; do args+=(--dns-search "$d"); done
  mapfile -t dns_opts < <(jq -r '.[0].HostConfig.DnsOptions[]?' "$META")
  for d in "${dns_opts[@]}"; do args+=(--dns-option "$d"); done
fi

mapfile -t cap_add < <(jq -r '.[0].HostConfig.CapAdd[]?' "$META")
for c in "${cap_add[@]}"; do args+=(--cap-add "$c"); done
mapfile -t cap_drop < <(jq -r '.[0].HostConfig.CapDrop[]?' "$META")
for c in "${cap_drop[@]}"; do args+=(--cap-drop "$c"); done
mapfile -t sec_opts < <(jq -r '.[0].HostConfig.SecurityOpt[]?' "$META")
for s in "${sec_opts[@]}"; do args+=(--security-opt "$s"); done
mapfile -t sysctls < <(jq -r '.[0].HostConfig.Sysctls // {} | to_entries[]? | "\(.key)=\(.value)"' "$META")
for s in "${sysctls[@]}"; do args+=(--sysctl "$s"); done
mapfile -t ulimits < <(jq -r '.[0].HostConfig.Ulimits[]? | "\(.Name)=\(.Soft):\(.Hard)"' "$META")
for u in "${ulimits[@]}"; do args+=(--ulimit "$u"); done
mapfile -t tmpfs < <(jq -r '.[0].HostConfig.Tmpfs // {} | to_entries[]? | "\(.key):\(.value)"' "$META")
for t in "${tmpfs[@]}"; do args+=(--tmpfs "$t"); done

log_driver="$(jq -r '.[0].HostConfig.LogConfig.Type // empty' "$META")"
if [[ -n "$log_driver" && "$log_driver" != "json-file" ]]; then
  args+=(--log-driver "$log_driver")
fi
mapfile -t log_opts < <(jq -r '.[0].HostConfig.LogConfig.Config // {} | to_entries[]? | "\(.key)=\(.value)"' "$META")
for o in "${log_opts[@]}"; do args+=(--log-opt "$o"); done

publish_all="$(jq -r '.[0].HostConfig.PublishAllPorts // false' "$META")"
if [[ "$publish_all" == "true" && -z "$netns_shared" ]]; then
  args+=(-P)
fi

# критическое исправление：надёжное восстановление PortBindings。
# старый скрипт в HostPort пустое или IPv6 HostIp В таком сценарии легко получить недействительный -p；здесь пропускать пустые HostPort，и задать IPv6 добавить []。
port_bindings=()
# host Порт в сети напрямую на хосте，container Порт в сети принадлежит зависимому контейнеру；
# оба режима не могут（также не требуется） снова  -p выпуск。
if [[ -z "$netns_shared" ]]; then
  mapfile -t port_bindings < <(jq -r '.[0].HostConfig.PortBindings // {} | to_entries[]? | .key as $c | .value[]? | "\(.HostIp // "")|\(.HostPort // "")|\($c)"' "$META")
fi
published_ports=()
for p in "${port_bindings[@]}"; do
  host_ip="${p%%|*}"
  rest="${p#*|}"
  host_port="${rest%%|*}"
  cont_port="${rest#*|}"

  # пусто HostPort   Docker случайное назначение порта（например -p 80  или  -p 0.0.0.0::80），сохранить пустым HostPort   Docker заново назначить случайно
  [[ -z "$cont_port" ]] && continue

  # Когда на префлайте выбран другой порт или отказ от внешнего доступа，скорректировать по выбору。
  if [[ -n "$host_port" ]] &&
    decided_port="$(decision_port "$name" "$host_ip" "$host_port" "${cont_port%%/*}" "$([[ "$cont_port" == */* ]] && echo "${cont_port#*/}" || echo tcp)")"; then
    if [[ -z "$decided_port" ]]; then
      detail "порт ${host_port} По выбору префлайта — без внешнего доступа"
      continue
    fi
    detail "Порт по выбору префлайта изменён на：${host_port} -> ${decided_port}"
    host_port="$decided_port"
  fi

  if [[ -z "$host_port" || "$host_port" == "null" ]]; then
    # случайный порт：формат: -p [ip::]containerPort[/proto]
    host_port=""
  fi

  if [[ -n "$host_ip" && "$host_ip" != "0.0.0.0" ]]; then
    if [[ "$host_ip" == *:* ]]; then
      port_binding="[${host_ip}]:${host_port}:${cont_port}"
    else
      port_binding="${host_ip}:${host_port}:${cont_port}"
    fi
  else
    port_binding="${host_port}:${cont_port}"
  fi
  args+=(-p "$port_binding")
  published_ports+=("$port_binding")
  detail "отображение портов：${host_ip:-0.0.0.0}:${host_port} -> ${cont_port}"
done

mapfile -t mounts < <(jq -r '.[0].Mounts[]? | @base64' "$META")
for m in "${mounts[@]}"; do
  _jq() { echo "$m" | decode_base64 | jq -r "$1"; }
  m_type="$(_jq '.Type')"
  dest="$(_jq '.Destination')"
  rw="$(_jq '.RW')"
  mode="$(_jq '.Mode // empty')"
  src=""
  case "$m_type" in
    volume) src="$(_jq '.Name')" ;;
    bind) src="$(_jq '.Source')" ;;
    tmpfs) continue ;;
    *) continue ;;
  esac
  [[ -z "$src" || -z "$dest" || "$src" == "null" || "$dest" == "null" ]] && continue

  opts=()
  if [[ -n "$mode" && "$mode" != "null" ]]; then
    IFS=',' read -r -a mode_parts <<<"$mode"
    # Mode  в  ro/rw  и  RW дублирование поля；атрибуты чтения/записи единообразно задаются RW решение，иначе будет создан
    # Docker отклонённое ro,ro。
    for part in "${mode_parts[@]}"; do
      case "$part" in "" | ro | rw) ;; *) opts+=("$part") ;; esac
    done
  fi
  [[ "$rw" != "true" ]] && opts+=(ro)
  if ((${#opts[@]})); then
    optstr="$(
      IFS=,
      echo "${opts[*]}"
    )"
    args+=(-v "${src}:${dest}:${optstr}")
  else
    args+=(-v "${src}:${dest}")
  fi
done

network_mode="$(jq -r '.[0].HostConfig.NetworkMode // empty' "$META")"
network_mode="$(resolve_container_mode "$network_mode")"

primary_net=""
if [[ -n "$network_mode" && "$network_mode" != "default" && "$network_mode" != "bridge" ]]; then
  args+=(--network "$network_mode")
  primary_net="$network_mode"
else
  primary_net="bridge"
fi

if [[ "$primary_net" != "bridge" && "$primary_net" != "host" &&
  "$primary_net" != "none" && "$primary_net" != container:* ]]; then
  # Восстанавливать только явно указанные static-привязки IP（IPAMConfig）。Docker Если динамически назначенный адрес
  # зафиксировать，Конфликт с другими контейнерами в той же сети на целевой стороне，Также изменена исходная конфигурация。
  primary_ip="$(jq -r --arg n "$primary_net" '.[0].NetworkSettings.Networks[$n].IPAMConfig.IPv4Address // empty' "$META")"
  primary_ip6="$(jq -r --arg n "$primary_net" '.[0].NetworkSettings.Networks[$n].IPAMConfig.IPv6Address // empty' "$META")"
  if decision_auto_ip "$name" "$primary_net"; then
    detail "сеть ${primary_net} По выбору префлайта — auto-assign IP"
    primary_ip=""
    primary_ip6=""
  fi
  [[ -z "$primary_ip" ]] || args+=(--ip "$primary_ip")
  [[ -z "$primary_ip6" ]] || args+=(--ip6 "$primary_ip6")
  mapfile -t primary_aliases < <(jq -r --arg n "$primary_net" '.[0].NetworkSettings.Networks[$n].Aliases[]? // empty' "$META")
  for primary_alias in "${primary_aliases[@]}"; do
    [[ -z "$primary_alias" || "$primary_alias" == "$name" ]] || args+=(--network-alias "$primary_alias")
  done
fi

args+=("$image")
if ((${#cmd_args[@]})); then
  args+=("${cmd_args[@]}")
fi

run_output=""
run_log="$(mktemp "${TMPDIR:-/tmp}/docker-migrate-run.XXXXXX")" || exit 1
set +e
log_line "\$ ${args[*]}"
run_with_activity "${name}" dm_capture_command "$run_log" "${args[@]}"
run_rc=$?
set -e
run_output="$(cat "$run_log")"
rm -f "$run_log"

if [[ $run_rc -ne 0 ]]; then
  log_line "контейнер ${name} создание не удалось（код выхода ${run_rc}）：${run_output}"
  ((${#published_ports[@]} == 0)) || log_line "Порт, к которому привязывались в этой попытке：${published_ports[*]}"
  fail_with_output "контейнер ${name} создание не удалось" "$run_output"
  exit "$run_rc"
fi

# подключить дополнительную сеть。
network_restore_failed=0
if [[ "$network_mode" != "host" && "$network_mode" != "none" && "$network_mode" != container:* ]]; then
  mapfile -t net_entries < <(jq -r '.[0].NetworkSettings.Networks | to_entries[]? | @base64' "$META")
  for entry in "${net_entries[@]}"; do
    _net() { echo "$entry" | decode_base64 | jq -r "$1"; }
    net_name="$(_net '.key')"
    [[ -z "$net_name" || "$net_name" == "$primary_net" || "$net_name" == "bridge" ]] && continue
    ip="$(_net '.value.IPAMConfig.IPv4Address // empty')"
    ip6="$(_net '.value.IPAMConfig.IPv6Address // empty')"
    aliases_raw="$(_net '.value.Aliases // empty | join(" ")')"
    conn_args=()
    if decision_auto_ip "$name" "$net_name"; then
      ip=""
      ip6=""
    fi
    [[ -n "$ip" && "$ip" != "null" ]] && conn_args+=(--ip "$ip")
    [[ -n "$ip6" && "$ip6" != "null" ]] && conn_args+=(--ip6 "$ip6")
    if [[ -n "$aliases_raw" && "$aliases_raw" != "null" ]]; then
      for a in $aliases_raw; do conn_args+=(--alias "$a"); done
    fi
    dm_quiet docker network connect "${conn_args[@]}" "$net_name" "$name" || {
      network_restore_failed=1
      fail_with_output "контейнер ${name} не удаётся подключиться к сети ${net_name}" "$(log_tail_text 10)" \
        "macvlan、ipvlan、overlay Сеть нужно сначала создать вручную на новом сервере"
    }
  done
fi
if ((network_restore_failed == 1)); then
  exit 1
fi

# Работающие исходные контейнеры должны пройти проверку запуска，чтобы избежать“docker run -d Успех, но процесс сразу завершился” после 
# преждевременное удаление старого контейнера。явно healthcheck Сохранить полное ожидание health；нет healthcheck требуется при
# Контейнер в коротком окне продолжает работать running。
health_kind="$(jq -r '.[0].Config.Healthcheck.Test[0] // empty' "$META" 2>/dev/null || true)"
if [[ "$original_running" == "true" &&
  ("$health_kind" == "CMD" || "$health_kind" == "CMD-SHELL") ]]; then
  health_timeout="${RESTORE_HEALTH_TIMEOUT:-60}"
  if ! [[ "$health_timeout" =~ ^[1-9][0-9]*$ ]] || ((health_timeout > 3600)); then
    error_user "RESTORE_HEALTH_TIMEOUT  недопустимое значение ：$health_timeout" "задайте 1  до  3600 секунд между"
    exit 1
  fi
  health_timeout="$(health_wait_seconds "$health_timeout" "$name")"
  health_deadline=$((SECONDS + health_timeout))
  health_started=$SECONDS
  health_next_report=0
  health_last_status=""
  while ((SECONDS < health_deadline)); do
    health_status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$name" 2>/dev/null || true)"
    health_elapsed=$((SECONDS - health_started))
    case "$health_status" in
      healthy)
        log_line "[готово] healthcheck контейнера：$name · ${health_elapsed}с"
        break
        ;;
      unhealthy | exited | dead)
        error_user "контейнер ${name} healthcheck не прошёл（${health_status}）" "выполнение docker logs ${name} смотрите журнал приложения"
        exit 1
        ;;
    esac
    if [[ "$health_status" != "$health_last_status" ]] || ((health_elapsed >= health_next_report)); then
      log_line "[прогресс] healthcheck контейнера：$name · ${health_status:-неизвестно} · ${health_elapsed}/${health_timeout}с"
      health_last_status="$health_status"
      health_next_report=$((health_elapsed + 5))
    fi
    progress_note "${name} healthcheck · ${health_status:-starting} · ${health_elapsed}/${health_timeout} с"
    sleep 1
  done
  if [[ "${health_status:-}" != "healthy" ]]; then
    error_user "контейнер ${name} таймаут healthcheck（${health_timeout} с）" \
      "выполнение docker logs ${name} смотрите журнал приложения；Для медленного старта службы увеличьте таймаут RESTORE_HEALTH_TIMEOUT"
    exit 1
  fi
elif [[ "$original_running" == "true" ]]; then
  startup_grace="${RESTORE_STARTUP_GRACE:-3}"
  if ! [[ "$startup_grace" =~ ^[1-9][0-9]*$ ]] || ((startup_grace > 300)); then
    error_user "RESTORE_STARTUP_GRACE  недопустимое значение ：$startup_grace" "задайте 1  до  300 секунд между"
    exit 1
  fi
  startup_deadline=$((SECONDS + startup_grace))
  startup_started=$SECONDS
  startup_next_report=5
  while :; do
    startup_status="$(docker inspect -f '{{.State.Status}}' "$name" 2>/dev/null || true)"
    case "$startup_status" in
      running) ;;
      *)
        error_user "контейнер ${name} сразу завершается после запуска（${startup_status:-missing}）" "выполнение docker logs ${name} смотрите журнал приложения"
        exit 1
        ;;
    esac
    startup_elapsed=$((SECONDS - startup_started))
    if ((startup_elapsed >= startup_next_report)); then
      log_line "[прогресс] проверка запуска контейнера：$name · running · ${startup_elapsed}/${startup_grace}с"
      startup_next_report=$((startup_elapsed + 5))
    fi
    ((SECONDS >= startup_deadline)) && break
    sleep 1
  done
  log_line "[готово] проверка запуска контейнера：$name · $((SECONDS - startup_started))с"
fi

snapshot_original="$(jq -r '.[0].DockerMigrate.original_image // empty' "$META")"
if [[ -n "$snapshot_original" ]]; then
  warn_user "${name} Снимок образа сохранил изменения внутри контейнера，При обновлении используйте исходный образ ${snapshot_original} пересоздание"
fi

if [[ "$original_paused" == "true" ]]; then
  dm_quiet docker pause "$name" || {
    error_user "нельзя поместить контейнер ${name} восстановить в состояние паузы"
    exit 1
  }
fi

if ((replacement_active == 1)); then
  if ((transaction_mode == 1)); then
    # Глобальной транзакцией по всему проекту、После успеха данных и healthcheck единообразно удалить контейнеры отката。
    replacement_active=0
    log_line "замена проверена，откат контейнера ${replacement_backup_name} сохранять до фиксации транзакции"
  elif dm_quiet docker rm -f "$replacement_backup_name"; then
    replacement_active=0
    log_line "замена проверена，контейнер отката удалён ${replacement_backup_name}"
  else
    warn_user "новый контейнер запущен，но контейнер отката ${replacement_backup_name} не удалось удалить，можно выполнить вручную docker rm -f ${replacement_backup_name}"
  fi
fi
RUN_SH
  # Безопасное экранирование в имени контейнера \ / &，предотвратить sed ошибка при замене
  local escaped_name="$name"
  escaped_name="${escaped_name//\\/\\\\}" # \ → \\
  escaped_name="${escaped_name//\//\\/}"  # / → \/
  escaped_name="${escaped_name//&/\\&}"   # & → \&
  local rendered="${out}.rendered"
  sed "s/__NAME__/${escaped_name}/g" "$out" >"$rendered"
  mv "$rendered" "$out"
  chmod +x "$out"
}

#####################################
# Сформировать главный restore-скрипт
#####################################
write_bundle_restore_script() {
  local out="$1"
  cat >"$out" <<'REST_SH'
#!/usr/bin/env bash
set -euo pipefail
umask 077

BUNDLE_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$BUNDLE_DIR"

# цветной вывод：общий для главного скрипта и сгенерированного restore。
BLUE() { echo -e "\033[1;34m$*\033[0m"; }
YEL() { echo -e "\033[1;33m$*\033[0m"; }
RED() { echo -e "\033[1;31m$*\033[0m"; }
OK() { echo -e "\033[1;32m$*\033[0m"; }

# универсальные утилиты：общий для главного скрипта и сгенерированного restore。

run_with_timeout() {
  local seconds="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$seconds" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then
    gtimeout "$seconds" "$@"
  else
    "$@"
  fi
}

sha256_file() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$file" | awk '{print $NF}'
  else
    return 127
  fi
}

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

# вывод на экран：Поэтапный показ общего прогресса。общий для главного скрипта и сгенерированного restore。
#
# Каждый этап — одна строка на экране：Во время работы прогресс обновляет эту строку на месте，после завершения
# заменить на“✓ результат · длительность”。Предупреждения отдельной строкой и в итоговом результате；детали только в журнал。
# Информация этапа передаётся дочерним скриптам через переменные окружения，Чтобы строки прогресса имели общий префикс этапа。

screen_is_tty() {
  [[ -t 2 ]]
}

screen_clear_line() {
  screen_is_tty || return 0
  printf '\r\033[K' >&2
}

screen_color() {
  local code="$1"
  shift
  if screen_is_tty; then
    printf '\033[%sm%s\033[0m' "$code" "$*"
  else
    printf '%s' "$*"
  fi
}

# префикс текущего этапа，например“[5/7] сохранение образов”；Пусто, если не внутри какого-либо этапа。
stage_prefix() {
  [[ -n "${DM_STAGE_TITLE:-}" ]] || return 0
  printf '[%s/%s] %s' "${DM_STAGE_NUM:-?}" "${DM_STAGE_TOTAL:-?}" "$DM_STAGE_TITLE"
}

# начало строки прогресса：Префикс этапа плюс обрабатываемый объект。
stage_label() {
  local label="${1:-}" prefix
  prefix="$(stage_prefix)"
  # Если подшаг совпадает с этапом — не дублировать название。
  [[ "$label" != "${DM_STAGE_TITLE:-}" ]] || label=""
  if [[ -n "$prefix" && -n "$label" ]]; then
    printf '%s · %s' "$prefix" "$label"
  else
    printf '%s' "${prefix}${label}"
  fi
}

stage_begin() {
  DM_STAGE_NUM="$1"
  DM_STAGE_TOTAL="$2"
  DM_STAGE_TITLE="$3"
  DM_STAGE_STARTED=$SECONDS
  export DM_STAGE_NUM DM_STAGE_TOTAL DM_STAGE_TITLE
  log_line "===== [${DM_STAGE_NUM}/${DM_STAGE_TOTAL}] ${DM_STAGE_TITLE} ====="
  if screen_is_tty; then
    printf '\r%s\033[K' "$(stage_prefix) …" >&2
  else
    printf '%s\n' "$(stage_prefix)" >&2
  fi
}

# Внутри этапа — вопросы или меню，Сначала зафиксировать заголовок этапа целиком в строке。
stage_hold() {
  screen_is_tty || return 0
  [[ -n "${DM_STAGE_TITLE:-}" ]] || return 0
  printf '\r%s\033[K\n' "$(stage_prefix)" >&2
}

stage_record_timing() {
  local elapsed="$1"
  [[ -n "${DM_TIMING_FILE:-}" && -n "${DM_STAGE_TITLE:-}" ]] || return 0
  printf '%s\t%s\n' "$DM_STAGE_TITLE" "$elapsed" >>"$DM_TIMING_FILE" 2>/dev/null || true
}

stage_end() {
  local summary="${1:-}" elapsed
  [[ -n "${DM_STAGE_TITLE:-}" ]] || return 0
  elapsed=$((SECONDS - ${DM_STAGE_STARTED:-$SECONDS}))
  stage_record_timing "$elapsed"
  log_line "готово：$(stage_prefix)${summary:+ · ${summary}} · $(format_elapsed "$elapsed")"
  screen_clear_line
  printf '%s %s %s%s\n' "$(stage_prefix)" "$(screen_color '1;32' '✓')" \
    "${summary:+${summary} · }" "$(format_elapsed "$elapsed")" >&2
  DM_STAGE_TITLE=""
  export DM_STAGE_TITLE
}

stage_fail() {
  local elapsed
  [[ -n "${DM_STAGE_TITLE:-}" ]] || return 0
  elapsed=$((SECONDS - ${DM_STAGE_STARTED:-$SECONDS}))
  stage_record_timing "$elapsed"
  log_line "сбой：$(stage_prefix)"
  screen_clear_line
  printf '%s %s\n' "$(stage_prefix)" "$(screen_color '1;31' '✗')" >&2
  DM_FAILED_STAGE="$(stage_prefix)"
  export DM_FAILED_STAGE
  DM_STAGE_TITLE=""
  export DM_STAGE_TITLE
}

# предупреждение：отдельная строка на экране，запись в журнал，И сводка в итоговом результате。
warn_user() {
  log_line "предупреждение：$*"
  screen_clear_line
  printf '    %s %s\n' "$(screen_color '1;33' '!')" "$*" >&2
  if [[ -n "${DM_WARN_FILE:-}" ]]; then
    printf '%s\n' "$*" >>"$DM_WARN_FILE" 2>/dev/null || true
  fi
}

# ошибка：Записать в лог и зафиксировать как причину сбоя；Полный текст на экране даёт итоговый результат。
error_user() {
  local reason="$1" hint="${2:-}"
  fail_reason "$reason" "$hint"
  if [[ "${DM_SUMMARY_ARMED:-0}" != "1" ]]; then
    screen_clear_line
    printf '%s %s\n' "$(screen_color '1;31' '✗')" "$reason" >&2
    [[ -z "$hint" ]] || printf '  совет：%s\n' "$hint" >&2
  fi
}

# в итоговом результате“время этапов” и “предупреждение”часть。
print_stage_timings() {
  local title seconds line=""
  [[ -n "${DM_TIMING_FILE:-}" && -s "$DM_TIMING_FILE" ]] || return 0
  while IFS=$'\t' read -r title seconds; do
    [[ -n "$title" ]] || continue
    line+="${line:+ · }${title} $(format_elapsed "$seconds")"
  done <"$DM_TIMING_FILE"
  [[ -z "$line" ]] || printf 'время этапов：%s\n' "$line"
}

print_warning_summary() {
  local warning count
  [[ -n "${DM_WARN_FILE:-}" && -s "$DM_WARN_FILE" ]] || return 0
  count="$(awk 'NF' "$DM_WARN_FILE" | wc -l | tr -d ' ')"
  printf 'предупреждение：%s шт.\n' "$count"
  while IFS= read -r warning; do
    [[ -n "$warning" ]] || continue
    printf '  · %s\n' "$warning"
  done < <(awk 'NF && !seen[$0]++' "$DM_WARN_FILE" | head -n 10)
}

# пояснение при сбое：причина、совет、Расположение лога и последнее содержимое。
print_failure_details() {
  local reason hint row
  if row="$(fail_reason_read)"; then
    IFS=$'\t' read -r reason hint <<<"$row"
    [[ -z "$reason" ]] || printf 'причина：%s\n' "$reason"
    [[ -z "$hint" ]] || printf 'совет：%s\n' "$hint"
  fi
  if [[ -n "${DM_LOG_FILE:-}" && -f "$DM_LOG_FILE" ]]; then
    printf 'журнал：%s\n' "$DM_LOG_FILE"
    printf '      при обращении в поддержку приложите этот файл（ключи и пароли скрыты），или выполнить --diagnose создать диагностический пакет。\n'
    printf 'последние записи журнала：\n'
    tail -n 15 "$DM_LOG_FILE" | sed 's/^/  /'
  fi
}

# Разбор типичных ошибок Docker/curl → «причина + рекомендация».

explain_error() {
  local text="$1" port
  shopt -s nocasematch
  case "$text" in
    *"port is already allocated"* | *"address already in use"* | *"failed to bind host port"* | *"Bind for "*" failed"*)
      port="$(grep -oE '(Bind for [^ ]*:|host port |0\.0\.0\.0:|\]:)[0-9]+' <<<"$text" | grep -oE '[0-9]+$' | head -n1 || true)"
      printf 'порт хоста%s уже занят другим процессом\tвыполните ss -lntp%s и остановите процесс или смените порт\n' \
        "${port:+ ${port} }" "${port:+ | grep \":${port} \"}"
      ;;
    *"no space left on device"*)
      printf 'недостаточно места на диске\tсмотрите df -h; при необходимости docker system prune\n'
      ;;
    *"permission denied while trying to connect to the docker"*)
      printf 'нет доступа к Docker от текущего пользователя\tзапустите от root или через sudo\n'
      ;;
    *"cannot connect to the docker daemon"* | *"is the docker daemon running"*)
      printf 'служба Docker не запущена\tвыполните systemctl start docker и повторите\n'
      ;;
    *"exec format error"* | *"does not match the detected host platform"* | *"no matching manifest for"*)
      printf 'архитектура CPU образа не совпадает с этой машиной\tмигрируйте между серверами с одной архитектурой (x86_64 или arm64)\n'
      ;;
    *"pull access denied"* | *"repository does not exist"* | *"manifest unknown"* | *"not found: manifest"*)
      printf 'образ не найден в реестре или нужна авторизация\tпроверьте имя образа; для частных — docker login\n'
      ;;
    *"tls handshake timeout"* | *"i/o timeout"* | *"client.timeout exceeded"* | *"request canceled while waiting"*)
      printf 'таймаут соединения с реестром образов\tпроверьте сеть или зеркала Docker\n'
      ;;
    *"is already in use by container"*)
      printf 'имя контейнера уже занято\tудалите/переименуйте или задайте RESTORE_EXISTING=replace\n'
      ;;
    *"bind source path does not exist"* | *"invalid mount config"*)
      printf 'путь bind-монтирования на хосте не существует\tсоздайте путь и повторите\n'
      ;;
    *"could not resolve host"*)
      printf 'не удалось разрешить имя хоста в ссылке\tпроверьте полноту ссылки и DNS\n'
      ;;
    *"failed to connect"* | *"connection refused"* | *"couldn't connect to server"*)
      printf 'нет соединения с сервером раздачи на исходном хосте\tубедитесь, что раздача запущена и порт открыт в firewall/security group\n'
      ;;
    *"unhealthy"* | *"did not become healthy"* | *"healthcheck timed out"*)
      printf 'контейнер не прошёл healthcheck после запуска\tсмотрите docker logs <имя>; для медленных служб увеличьте RESTORE_HEALTH_TIMEOUT\n'
      ;;
    *"timed out"* | *"connection reset"*)
      printf 'таймаут или обрыв связи с исходным сервером\tпроверьте сеть и firewall/security group, затем повторите\n'
      ;;
    *"returned error: 404"* | *"404 not found"*)
      printf 'адрес скачивания не найден\tраздача могла быть остановлена или ссылка скопирована неполностью; перезапустите раздачу\n'
      ;;
    *"did not remain running"*)
      printf 'контейнер сразу завершился после запуска\tсмотрите docker logs <имя>\n'
      ;;
    *"operation not permitted"* | *"permission denied"*)
      printf 'недостаточно прав\tперезапустите свежим скриптом (bind читается через Docker); если снова ошибка — войдите как root: curl … -o /tmp/dm.sh && bash /tmp/dm.sh\n'
      ;;
    *)
      shopt -u nocasematch
      return 1
      ;;
  esac
  shopt -u nocasematch
}

fail_with_output() {
  local fallback="$1" output="${2:-}" row reason hint
  if [[ -n "$output" ]] && row="$(explain_error "$output")"; then
    IFS=$'\t' read -r reason hint <<<"$row"
    error_user "${fallback}: ${reason}" "$hint"
  else
    error_user "$fallback" "${3:-смотрите последние строки журнала ниже}"
  fi
}

log_tail_text() {
  [[ -n "${DM_LOG_FILE:-}" && -f "$DM_LOG_FILE" ]] || return 0
  tail -n "${1:-30}" "$DM_LOG_FILE" 2>/dev/null || true
}

# Отображение прогресса и форматирование времени：общий для главного скрипта и сгенерированного restore。
#
# Длительные операции единообразно через run_with_progress выполнение，фон watcher в секунду（не в терминале каждый 10 с）
# обновлять одну строку：
#   когда известен общий объём：[5/7] сохранение образов ██████░░░░ 58% · 1.2GB/2.1GB · 45MB/s · осталось около 20 с
#   когда объём неизвестен：[4/7] остановка и упаковка данных · том mysql_data ⠹ обработано 1.2GB · 45MB/s · 1 мин 3 с
#   нет числа байт：[7/8] запуск служб · nginx ⠹ 1 мин 3 с
# При долгом простое — дополнительное пояснение（DM_PROGRESS_HINT），Показать, что программа ещё работает、чего ожидать。

format_elapsed() {
  local seconds="${1:-0}"
  ((seconds < 0)) && seconds=0
  if ((seconds >= 3600)); then
    printf '%d ч %d мин %d с\n' "$((seconds / 3600))" "$(((seconds % 3600) / 60))" "$((seconds % 60))"
  elif ((seconds >= 60)); then
    printf '%d мин %d с\n' "$((seconds / 60))" "$((seconds % 60))"
  else
    printf '%d с\n' "$seconds"
  fi
}

# 1536 → 1.5KB；После двух цифр в целой части дробную не показывать。
human() {
  local b="${1:-0}"
  [[ "$b" =~ ^[0-9]+$ ]] || b=0
  awk -v b="$b" 'BEGIN {
    split("B KB MB GB TB PB", u, " ")
    i = 1
    while (b >= 1024 && i < 6) { b /= 1024; i++ }
    if (i == 1 || b >= 10) printf "%d%s\n", b, u[i]
    else {
      s = sprintf("%.1f", b)
      sub(/\.0$/, "", s)
      printf "%s%s\n", s, u[i]
    }
  }'
}

progress_file_size() {
  local file="$1"
  stat -c %s "$file" 2>/dev/null || stat -f%z "$file" 2>/dev/null || echo 0
}

# Текущее число обработанных байт。spec Если пусто — без счётчика байт；"count:путь" читать файл счётчика
# （  progress_meter запись）；Иначе считать выходной файл растущим。
progress_current() {
  local spec="${1:-}" value
  case "$spec" in
    "") echo 0 ;;
    count:*)
      value="$(cat "${spec#count:}" 2>/dev/null || true)"
      [[ "$value" =~ ^[0-9]+$ ]] || value=0
      echo "$value"
      ;;
    *) progress_file_size "$spec" ;;
  esac
}

# общее число байт。может быть числом，может также быть "header:путь"： из  curl -D в записанных заголовках ответа
# чтение Content-Length（неизвестно до начала скачивания，можно определить только после старта）。
progress_total() {
  local spec="${1:-0}" value
  case "$spec" in
    header:*)
      value="$(tr -d '\r' <"${spec#header:}" 2>/dev/null |
        awk 'tolower($1) == "content-length:" { v = $2 } END { print v + 0 }')"
      ;;
    *) value="$spec" ;;
  esac
  [[ "$value" =~ ^[0-9]+$ ]] || value=0
  echo "$value"
}

# подсчёт в конвейере：Пробросить stdin в stdout без изменений，И записать накопленные байты в файл счётчика。
# нет python3 при этом деградирует до cat（Просто не показывать байты）。
progress_meter() {
  local count_file="${1:-}"
  if [[ -z "$count_file" || "$count_file" == /dev/null ]] || ! command -v python3 >/dev/null 2>&1; then
    cat
    return
  fi
  python3 -c '
import os, sys, time
path = sys.argv[1]
src, dst = sys.stdin.buffer, sys.stdout.buffer
total, last = 0, 0.0
def flush():
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(str(total))
    os.replace(tmp, path)
while True:
    chunk = src.read(1024 * 1024)
    if not chunk:
        break
    dst.write(chunk)
    total += len(chunk)
    now = time.monotonic()
    if now - last >= 0.5:
        flush()
        last = now
dst.flush()
flush()
' "$count_file"
}

progress_bar() {
  local percent="$1" width=20 filled bar empty
  filled=$((percent * width / 100))
  printf -v bar '%*s' "$filled" ''
  printf -v empty '%*s' "$((width - filled))" ''
  printf '%s%s' "${bar// /█}" "${empty// /░}"
}

# Сформировать строку прогресса（без переводов строк）。сохранять чистую функцию，удобно для модульных тестов。
#   label current total elapsed [rate байт/с] [spinner] [hint]
# Проценты только когда известен полный объём，избегать использования“ложный индикатор прогресса”вводит пользователя в заблуждение。
progress_render() {
  local label="$1" current="${2:-0}" total="${3:-0}" elapsed="${4:-0}"
  local rate="${5:-0}" spinner="${6:-}" hint="${7:-}"
  local percent line remaining
  [[ "$current" =~ ^[0-9]+$ ]] || current=0
  [[ "$total" =~ ^[0-9]+$ ]] || total=0
  [[ "$elapsed" =~ ^[0-9]+$ ]] || elapsed=0
  [[ "$rate" =~ ^[0-9]+$ ]] || rate=0
  if ((total > 0)); then
    ((current <= total)) || current=$total
    percent=$((current * 100 / total))
    # когда общий объём — оценка，Не показывать до реального завершения команды 100%。
    ((percent < 100)) || percent=99
    line="${label} $(progress_bar "$percent") ${percent}% · $(human "$current")/$(human "$total")"
    ((rate == 0)) || line+=" · $(human "$rate")/s"
    if ((rate > 0 && total > current)); then
      remaining=$(((total - current) / rate))
      if ((remaining > 0)); then
        line+=" · осталось около $(format_elapsed "$remaining")"
      else
        line+=" · скоро завершится"
      fi
    else
      line+=" · $(format_elapsed "$elapsed")"
    fi
  elif ((current > 0)); then
    line="${label}${spinner:+ ${spinner}} обработано $(human "$current")"
    ((rate == 0)) || line+=" · $(human "$rate")/s"
    line+=" · $(format_elapsed "$elapsed")"
  else
    line="${label}${spinner:+ ${spinner}} $(format_elapsed "$elapsed")"
  fi
  [[ -z "$hint" ]] || line+=" · ${hint}"
  printf '%s' "$line"
}

progress_tty_draw() {
  # Одной записью перезаписать старое содержимое，И убрать остатки справа от нового содержимого；Не выводить сначала целую строку пробелов，
  # иначе SSH Медленный терминал может показывать промежуточные пустые кадры как мерцание。
  printf '\r%s\033[K' "$1" >&2
}

progress_tty_clear() {
  printf '\r\033[K' >&2
}

# При сбое команды — только в лог：Причину сбоя единообразно описывают этап и итоговый результат，Избежать повторных ошибок на экране。
progress_finish() {
  local label="$1" rc="$2" elapsed="$3" current="${4:-0}"
  ((rc != 0)) || return 0
  [[ "$current" =~ ^[0-9]+$ ]] || current=0
  log_line "сбой：${label}（код выхода ${rc}，длительность $(format_elapsed "$elapsed")$( ((current == 0)) || printf '，обработано %s' "$(human "$current")")）"
}

# при поочерёдной обработке объектов（например сканирование контейнеров）показывать в строке этапа“какой по счёту/всего сколько”。
progress_count() {
  local label="$1" current="$2" total="$3" item="${4:-}"
  local line
  printf -v line '%s %d/%d%s' "$label" "$current" "$total" "${item:+（${item}）}"
  if [[ -t 2 ]]; then
    progress_tty_draw "$(stage_label "$line")"
  elif ((current == total || current % 20 == 0)); then
    printf '[прогресс] %s\n' "$(stage_label "$line")" >&2
  fi
}

# не в / отсутствует run_with_progress цикл ожидания в（например healthcheck）им обновлять строку этапа。
# в не-терминале каждые 10 не чаще одной строки в секунду，избегать засорения экрана。
progress_note() {
  local text="$1" now=$SECONDS
  if [[ -t 2 ]]; then
    progress_tty_draw "$(stage_label "$text")"
  elif ((now - ${DM_LAST_NOTE_AT:--100} >= 10)); then
    DM_LAST_NOTE_AT=$now
    printf '[прогресс] %s\n' "$(stage_label "$text")" >&2
  fi
}

progress_watch() {
  local label="$1" spec="$2" total_spec="$3" started="$4" owner_pid="$5"
  local mode="${DOCKER_MIGRATE_PROGRESS_MODE:-auto}" interval current total elapsed line timer_pid=""
  local last_bytes=0 last_time=$SECONDS rate=0 sample changed_at=$SECONDS hint="" tick=0
  local stall="${DM_PROGRESS_STALL:-30}" spinner
  local -a frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
  [[ "$mode" != "plain" && "$mode" != "off" ]] || return 0
  if [[ -n "${DOCKER_MIGRATE_PROGRESS_INTERVAL:-}" ]]; then
    interval="$DOCKER_MIGRATE_PROGRESS_INTERVAL"
  elif [[ -t 2 ]]; then
    interval=1
  else
    interval=10
  fi
  [[ "$interval" =~ ^[1-9][0-9]*$ ]] || interval=10
  [[ "$stall" =~ ^[1-9][0-9]*$ ]] || stall=30
  # watcher при остановке основным процессом，Немедленно завершить и его sleep дочерний процесс。иначе sleep будет продолжаться
  # удерживать подстановку команды/конвейер с подстановкой процесса，Дождаться уже завершённых шагов interval истечение срока。
  trap '
    if [[ -n "${timer_pid:-}" ]]; then
      kill "$timer_pid" 2>/dev/null || true
      wait "$timer_pid" 2>/dev/null || true
    fi
    exit 0
  ' TERM INT HUP
  while kill -0 "$owner_pid" 2>/dev/null; do
    # timer Стандартные потоки не нужны；Явное закрытие не даёт продлить жизнь pipe вызывающей стороны。
    # stdin Перенаправление закрывает унаследованный pipe，не предназначен для sleep чтение。
    # shellcheck disable=SC2217
    sleep "$interval" </dev/null >/dev/null 2>&1 &
    timer_pid=$!
    wait "$timer_pid" 2>/dev/null || true
    timer_pid=""
    kill -0 "$owner_pid" 2>/dev/null || break
    current="$(progress_current "$spec")"
    total="$(progress_total "$total_spec")"
    elapsed=$((SECONDS - started))
    # скорость по экспоненциальному сглаживанию，Чтобы при дёргании сети цифры не прыгали слишком сильно。
    if ((SECONDS > last_time)); then
      sample=$(((current - last_bytes) / (SECONDS - last_time)))
      ((sample >= 0)) || sample=0
      if ((rate == 0)); then rate=$sample; else rate=$(((rate * 7 + sample * 3) / 10)); fi
    fi
    ((current == last_bytes)) || changed_at=$SECONDS
    last_bytes=$current
    last_time=$SECONDS
    hint=""
    if ((SECONDS - changed_at >= stall)); then
      hint="${DM_PROGRESS_HINT:-ещё выполняется，пожалуйста, подождите}"
    fi
    spinner="${frames[$((tick % 10))]}"
    tick=$((tick + 1))
    if [[ -t 2 ]]; then
      line="$(progress_render "$(stage_label "$label")" "$current" "$total" "$elapsed" "$rate" "$spinner" "$hint")"
      progress_tty_draw "$line"
    else
      printf '[прогресс] %s\n' "$(progress_render "$(stage_label "$label")" "$current" "$total" "$elapsed" "$rate" "" "$hint")" >&2
    fi
  done
  trap - TERM INT HUP
}

# Выполнить команду и показать прогресс。spec/total значение см. progress_current / progress_total。
run_with_progress() {
  local label="$1" spec="$2" total="$3"
  shift 3
  local started=$SECONDS watcher_pid rc current=0 restore_errexit=0
  log_line "старт：${label}"
  case $- in *e*) restore_errexit=1 ;; esac
  progress_watch "$label" "$spec" "$total" "$started" "$$" &
  watcher_pid=$!
  set +e
  "$@"
  rc=$?
  ((restore_errexit == 0)) || set -e
  kill "$watcher_pid" 2>/dev/null || true
  wait "$watcher_pid" 2>/dev/null || true
  if [[ -t 2 ]]; then
    # вернуться к строке этапа，Не оставлять текст прогресса завершённых подшагов。
    if [[ -n "${DM_STAGE_TITLE:-}" ]]; then
      progress_tty_draw "$(stage_prefix) …"
    else
      progress_tty_clear
    fi
  fi
  current="$(progress_current "$spec")"
  progress_finish "$label" "$rc" "$((SECONDS - started))" "$current"
  ((rc != 0)) || log_line "готово：${label} · $(format_elapsed "$((SECONDS - started))")$( ((current == 0)) || printf ' · %s' "$(human "$current")")"
  return "$rc"
}

run_with_activity() {
  local label="$1"
  shift
  run_with_progress "$label" "" 0 "$@"
}

run_with_file_progress() {
  local label="$1" file="$2" total="${3:-0}"
  shift 3
  run_with_progress "$label" "$file" "$total" "$@"
}

progress_capture_stdout() {
  local outfile="$1"
  shift
  "$@" >"$outfile"
}

# определение пути монтирования：обнаружение пересечений、Системные пути хоста и разрешение symlink。Общее для главного и restore-скриптов。

mount_paths_overlap() {
  local left="$1" right="$2"
  while [[ "$left" != "/" && "$left" == */ ]]; do left="${left%/}"; done
  while [[ "$right" != "/" && "$right" == */ ]]; do right="${right%/}"; done
  [[ "$left" != "/" && "$right" != "/" ]] || return 0
  [[ "$left" == "$right" || "$left" == "${right}/"* || "$right" == "${left}/"* ]]
}

# Системные пути хоста на целевой стороне — только пересобрать mount，не переносить его содержимое：Эти пути относятся к хосту
# сам по себе（часовой пояс、DNS、модуль ядра、псевдо-ФС и т.д.），Перезапись на целевой стороне разрушит новый сервер。
# Первая группа — сам путь и все вложенные；Вторая группа — крупные каталоги, считающиеся системными путями только при полном совпадении。
SYSTEM_BIND_PREFIXES=(
  /proc /sys /dev /run /var/run /boot /lib/modules /usr/lib/modules
  /var/lib/docker /var/lib/containerd /var/log /etc/docker /etc/systemd
  /lib/systemd /usr/lib/systemd /etc/localtime /etc/timezone /usr/share/zoneinfo
  /etc/hostname /etc/hosts /etc/resolv.conf /etc/machine-id /etc/os-release
  /usr/lib/os-release /etc/passwd /etc/group /etc/shadow /etc/gshadow
  /etc/ssl /etc/pki /etc/ca-certificates
)
SYSTEM_BIND_EXACT=(
  / /etc /usr /usr/lib /usr/bin /usr/local /var /var/lib /lib /lib64 /bin /sbin
  /opt /home /root /srv /mnt /media /tmp
)

bind_path_is_system() {
  local path="$1" prefix
  [[ "$path" == "/" ]] || path="${path%/}"
  for prefix in "${SYSTEM_BIND_EXACT[@]}"; do
    [[ "$path" != "$prefix" ]] || return 0
  done
  for prefix in "${SYSTEM_BIND_PREFIXES[@]}"; do
    [[ "$path" != "$prefix" && "$path" != "${prefix}/"* ]] || return 0
  done
  return 1
}

# bind Когда источник — символьная ссылка（например /srv/app -> /data/app），Docker Смонтирована цель ссылки。
# вернуть реальный путь，для резервного копирования реальных данных；При невозможности разбора — вернуть как есть。
bind_resolve_source() {
  local path="$1" resolved=""
  if [[ -L "$path" ]]; then
    resolved="$(realpath "$path" 2>/dev/null || readlink -f "$path" 2>/dev/null || true)"
  fi
  printf '%s\n' "${resolved:-$path}"
}

# структура пакета миграции：контрольный список проверки、manifest и проверка безопасности архива、статистика результатов восстановления。

json_array_from_lines() {
  if [[ $# -eq 0 ]]; then
    echo '[]'
    return 0
  fi
  # отфильтровать пустые строки，Избежать сериализации пустого массива в [""]。
  printf '%s\n' "$@" | awk 'NF' | jq -R . | jq -cs .
}

generate_bundle_checksums() {
  local bundle_dir="$1"
  local manifest="${bundle_dir}/checksums.sha256"
  local file rel digest
  : >"$manifest"
  while IFS= read -r -d '' file; do
    rel="${file#"${bundle_dir}/"}"
    case "$rel" in checksums.sha256 | restore.sh | .docker_migrate_rollback/*) continue ;; esac
    digest="$(sha256_file "$file")" || {
      RED "[ERR] в системе отсутствует SHA-256 утилита（sha256sum/shasum/openssl）。"
      return 1
    }
    printf '%s\t%s\n' "$digest" "$rel" >>"$manifest"
  done < <(find "$bundle_dir" -type f -print0)
}

verify_bundle_checksums() {
  local bundle_dir="$1"
  local manifest="${bundle_dir}/checksums.sha256"
  local expected rel file actual count=0
  local -A verified_paths=()
  [[ -f "$manifest" ]] || {
    RED "[ERR] в пакете миграции отсутствует checksums.sha256。"
    return 1
  }
  while IFS=$'\t' read -r expected rel; do
    [[ -n "$expected" && -n "$rel" ]] || continue
    case "$rel" in
      /* | .. | ../* | */../* | */..)
        RED "[ERR] Контрольный список содержит опасные пути：$rel"
        return 1
        ;;
    esac
    file="${bundle_dir}/${rel}"
    [[ -f "$file" ]] || {
      RED "[ERR] в пакете миграции отсутствует файл：$rel"
      return 1
    }
    actual="$(sha256_file "$file")" || return 1
    [[ "$actual" == "$expected" ]] || {
      RED "[ERR] Проверка целостности файла не пройдена：$rel"
      return 1
    }
    verified_paths["$rel"]=1
    count=$((count + 1))
  done <"$manifest"
  ((count > 0)) || {
    RED "[ERR] список проверки пуст。"
    return 1
  }
  while IFS= read -r -d '' file; do
    rel="${file#"${bundle_dir}/"}"
    case "$rel" in checksums.sha256 | restore.sh | .docker_migrate_rollback/*) continue ;; esac
    if [[ -z "${verified_paths["$rel"]+present}" ]]; then
      RED "[ERR] Миграция включает файлы вне контрольного списка：$rel"
      return 1
    fi
  done < <(find "$bundle_dir" -type f -print0)
}

bundle_manifest_is_safe() {
  local bundle_dir="$1" manifest run name metadata_name
  manifest="${bundle_dir}/manifest.json"
  [[ -f "$manifest" ]] || return 1
  jq -e '
    type == "object" and
    (.images | type == "array") and
    (.networks | type == "array") and
    (.projects | type == "array") and
    (.volumes | type == "array") and
    (.binds | type == "array") and
    (.runs | type == "array") and
    all(.networks[]; type == "object" and (.name | type == "string")) and
    all(.runs[]; type == "string" and test("^runs/[A-Za-z0-9][A-Za-z0-9_.-]*\\.sh$")) and
    all(.projects[];
      (.name | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9_.-]*$")) and
      (.working_dir // "" | type == "string" and
        (. == "" or (startswith("/") and (test("(^|/)\\.\\.(/|$)") | not) and
          all(explode[]; . >= 32 and . != 127))))
    ) and
    all(.volumes[]; (.name | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9_.-]*$"))) and
    all(.binds[];
      (.host | type == "string" and startswith("/") and . != "/" and
        (test("(^|/)\\.\\.(/|$)") | not) and
        all(explode[]; . >= 32 and . != 127)) and
      (.file | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9_.-]*\\.tgz$")) and
      ((.link // null) == null or (.link | type == "string" and startswith("/") and . != "/" and
        (test("(^|/)\\.\\.(/|$)") | not) and
        all(explode[]; . >= 32 and . != 127)))
    )
  ' "$manifest" >/dev/null || return 1

  while IFS= read -r run; do
    [[ -f "${bundle_dir}/${run}" ]] || return 1
    name="${run#runs/}"
    name="${name%.sh}"
    [[ -f "${bundle_dir}/meta/${name}.inspect.json" ]] || return 1
    metadata_name="$(jq -r '.[0].Name | ltrimstr("/")' \
      "${bundle_dir}/meta/${name}.inspect.json" 2>/dev/null || true)"
    [[ "$metadata_name" == "$name" ]] || return 1
  done < <(jq -r '.runs[]' "$manifest")
}

archive_layout_is_safe() {
  local archive="$1"
  local entry
  # В одном проходе по списку членов архива одновременно проверить читаемость и пути；pipefail будет сохранено tar
  # Состояние при сбое распаковки списка，Чтобы не распаковывать целиком ради кода выхода gzip поток。
  tar -tzf "$archive" 2>/dev/null |
    while IFS= read -r entry; do
      case "$entry" in
        /* | .. | ../* | */../* | */..) exit 1 ;;
      esac
    done || return 1
  # Верхний пакет миграции не должен содержать symlink или hard link；Отклонение не даёт обойти путь распаковки。
  ! tar -tvzf "$archive" | awk 'substr($1,1,1) ~ /^[lh]$/ { bad=1 } END { exit bad ? 0 : 1 }'
}

restore_target_container_names() {
  local bundle_dir="$1" run project service found_service inspect_file
  [[ -f "${bundle_dir}/manifest.json" ]] || return 0
  while IFS= read -r run; do
    [[ -n "$run" ]] || continue
    basename "${run%.sh}"
  done < <(jq -r '.runs[]?' "${bundle_dir}/manifest.json" 2>/dev/null || true)
  while IFS= read -r project; do
    [[ -n "$project" ]] || continue
    found_service=0
    for inspect_file in "${bundle_dir}"/meta/*.inspect.json; do
      [[ -f "$inspect_file" ]] || continue
      service="$(jq -r --arg project "$project" '
        if (.[0].Config.Labels["com.docker.compose.project"] // "") == $project
        then .[0].Config.Labels["com.docker.compose.service"] // empty
        else empty end
      ' "$inspect_file" 2>/dev/null || true)"
      [[ -n "$service" ]] || continue
      found_service=1
      docker ps -a --filter "label=com.docker.compose.project=${project}" \
        --filter "label=com.docker.compose.service=${service}" \
        --format '{{.Names}}' 2>/dev/null || true
    done
    if ((found_service == 0)); then
      docker ps -a --filter "label=com.docker.compose.project=${project}" \
        --format '{{.Names}}' 2>/dev/null || true
    fi
  done < <(jq -r '.projects[]?.name' "${bundle_dir}/manifest.json" 2>/dev/null || true)
}

collect_restore_result_metrics() {
  local bundle_dir="$1" name state
  local total=0 running=0 paused=0 stopped=0 missing=0 volumes=0 binds=0
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    total=$((total + 1))
    state="$(docker inspect -f '{{.State.Status}}' "$name" 2>/dev/null || true)"
    case "$state" in
      running | restarting) running=$((running + 1)) ;;
      paused) paused=$((paused + 1)) ;;
      created | exited | dead | removing) stopped=$((stopped + 1)) ;;
      *) missing=$((missing + 1)) ;;
    esac
  done < <(restore_target_container_names "$bundle_dir" | awk 'NF && !seen[$0]++')
  if [[ -f "${bundle_dir}/manifest.json" ]]; then
    volumes="$(jq -r '.volumes | length' "${bundle_dir}/manifest.json" 2>/dev/null || echo 0)"
    binds="$(jq -r '.binds | length' "${bundle_dir}/manifest.json" 2>/dev/null || echo 0)"
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$total" "$running" "$paused" "$stopped" "$missing" "$volumes" "$binds"
}

# Переименование контейнера и переподключение сети：Скрипт одного контейнера общий с транзакцией восстановления，Для отката к старым контейнерам при сбое。

rename_container_with_retry() {
  local old_name="$1" new_name="$2"
  for _ in {1..20}; do
    if dm_quiet docker rename "$old_name" "$new_name"; then
      return 0
    fi
    sleep 0.1
  done
  return 1
}

restore_container_networks() {
  local container="$1" metadata_file="$2" entry network ip ip6 alias
  local -a connect_args=()
  [[ -f "$metadata_file" ]] || return 1
  while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
    network="$(jq -r '.key' <<<"$entry")"
    case "$network" in "" | host | none) continue ;; esac
    if docker inspect "$container" | jq -e --arg network "$network" \
      '.[0].NetworkSettings.Networks[$network] != null' >/dev/null 2>&1; then
      continue
    fi
    connect_args=()
    if [[ "$network" == "bridge" ]]; then
      dm_quiet docker network connect "$network" "$container" || return 1
      continue
    fi
    ip="$(jq -r '.value.IPAMConfig.IPv4Address // empty' <<<"$entry")"
    ip6="$(jq -r '.value.IPAMConfig.IPv6Address // empty' <<<"$entry")"
    [[ -z "$ip" ]] || connect_args+=(--ip "$ip")
    [[ -z "$ip6" ]] || connect_args+=(--ip6 "$ip6")
    while IFS= read -r alias; do
      [[ -z "$alias" ]] || connect_args+=(--alias "$alias")
    done < <(jq -r '.value.Aliases[]? // empty' <<<"$entry")
    dm_quiet docker network connect "${connect_args[@]}" "$network" "$container" || return 1
  done < <(jq -c 'to_entries[]?' "$metadata_file")
}

# Compose  в  com.docker.compose.project.config_files В label несколько конфигов через запятую
# файл（-f a.yml -f b.yml）。Без запятой поддерживается старый формат с двоеточием（COMPOSE_FILE）。
compose_config_files_split() {
  local raw="$1" sep=","
  [[ -n "$raw" ]] || return 0
  [[ "$raw" == *,* ]] || sep=":"
  local -a parts=()
  IFS="$sep" read -r -a parts <<<"$raw"
  printf '%s\n' "${parts[@]}" | awk 'NF'
}

# Проверить, что все compose-файлы из списка существуют (относительно wdir или абсолютные).
compose_cfgs_all_exist() {
  local wdir="${1:-}" cfgs="${2:-}" cfg src
  [[ -n "$cfgs" ]] || return 1
  while IFS= read -r cfg; do
    cfg="${cfg#./}"
    [[ -n "$cfg" ]] || continue
    if [[ "$cfg" == /* ]]; then
      src="$cfg"
    elif [[ -n "$wdir" ]]; then
      src="${wdir}/${cfg}"
    else
      src="$cfg"
    fi
    [[ -f "$src" ]] || return 1
  done < <(compose_config_files_split "$cfgs")
  return 0
}

compose_dir_has_compose_file() {
  local dir="$1" f
  [[ -n "$dir" && -d "$dir" ]] || return 1
  for f in docker-compose.yml docker-compose.yaml compose.yml compose.yaml; do
    [[ -f "${dir}/${f}" ]] && return 0
  done
  return 1
}

# Найти compose.yml в каталоге → печать абсолютных путей через запятую.
compose_discover_cfgs_in_dir() {
  local dir="$1" f
  local -a found=()
  [[ -d "$dir" ]] || return 1
  for f in docker-compose.yml docker-compose.yaml compose.yml compose.yaml; do
    [[ -f "${dir}/${f}" ]] || continue
    found+=("${dir}/${f}")
  done
  ((${#found[@]} > 0)) || return 1
  # override рядом — тоже берём, если есть
  for f in docker-compose.override.yml compose.override.yml compose.override.yaml; do
    [[ -f "${dir}/${f}" ]] && found+=("${dir}/${f}")
  done
  local IFS=,
  printf '%s\n' "${found[*]}"
}

# Override: DOCKER_MIGRATE_COMPOSE_PATHS=n8n:/n8n,other:/opt/app
compose_override_dir_for_project() {
  local proj="$1" raw="${DOCKER_MIGRATE_COMPOSE_PATHS:-}" entry name path
  [[ -n "$raw" ]] || return 1
  IFS=',' read -r -a entries <<<"$raw"
  for entry in "${entries[@]}"; do
    entry="${entry#"${entry%%[![:space:]]*}"}"
    entry="${entry%"${entry##*[![:space:]]}"}"
    [[ "$entry" == *:* ]] || continue
    name="${entry%%:*}"
    path="${entry#*:}"
    [[ "$name" == "$proj" && -n "$path" ]] || continue
    printf '%s\n' "$path"
    return 0
  done
  return 1
}

compose_guess_project_dirs() {
  local proj="$1"
  local -a candidates=(
    "/${proj}"
    "${HOME}/${proj}"
    "/opt/${proj}"
    "/srv/${proj}"
    "/var/lib/${proj}"
    "/data/${proj}"
    "${PWD}/${proj}"
  )
  local d
  for d in "${candidates[@]}"; do
    compose_dir_has_compose_file "$d" && printf '%s\n' "$d"
  done
}

# Из docker compose ls — ConfigFiles для проекта (если команда доступна).
compose_ls_config_files() {
  local proj="$1" json
  docker compose version >/dev/null 2>&1 || return 1
  json="$(docker compose ls -a --format json 2>/dev/null || true)"
  [[ -n "$json" ]] || return 1
  # ls может вернуть массив или NDJSON
  printf '%s' "$json" | jq -r --arg p "$proj" '
    (if type == "array" then . else [.] end)
    | map(select((.Name // .name // "") == $p))
    | .[0].ConfigFiles // .[0].configFiles // empty
  ' 2>/dev/null
}

# Подобрать актуальный каталог/файлы Compose, если путь из Docker labels устарел
# (типично после 1Panel/панелей: /data/compose/N/v1/... при реальных файлах в /project).
# Печатает: wdir<TAB>cfgs_csv
compose_resolve_project_files() {
  local proj="$1" labeled_wdir="${2:-}" labeled_cfgs="${3:-}"
  local override dir ls_cfgs first guess

  if compose_cfgs_all_exist "$labeled_wdir" "$labeled_cfgs"; then
    printf '%s\t%s\n' "$labeled_wdir" "$labeled_cfgs"
    return 0
  fi

  # Метки битые, но working_dir ещё существует и содержит compose.yml
  if compose_dir_has_compose_file "$labeled_wdir"; then
    printf '%s\t%s\n' "$labeled_wdir" "$(compose_discover_cfgs_in_dir "$labeled_wdir")"
    return 0
  fi

  if override="$(compose_override_dir_for_project "$proj")" && compose_dir_has_compose_file "$override"; then
    dir="$(cd "$override" && pwd -P)"
    printf '%s\t%s\n' "$dir" "$(compose_discover_cfgs_in_dir "$dir")"
    log_line "Compose проект ${proj}: путь из DOCKER_MIGRATE_COMPOSE_PATHS → ${dir}"
    return 0
  fi

  if ls_cfgs="$(compose_ls_config_files "$proj")" && [[ -n "$ls_cfgs" ]]; then
    if compose_cfgs_all_exist "" "$ls_cfgs"; then
      first="${ls_cfgs%%,*}"
      first="${first%%:*}"
      [[ "$first" == /* ]] || first="${labeled_wdir}/${first}"
      dir="$(dirname "$first")"
      printf '%s\t%s\n' "$dir" "$ls_cfgs"
      log_line "Compose проект ${proj}: путь из docker compose ls → ${dir}"
      return 0
    fi
  fi

  while IFS= read -r guess; do
    [[ -n "$guess" ]] || continue
    dir="$(cd "$guess" && pwd -P)"
    printf '%s\t%s\n' "$dir" "$(compose_discover_cfgs_in_dir "$dir")"
    warn_user "Compose проект ${proj}: файлы из меток Docker недоступны (${labeled_cfgs:-$labeled_wdir}); найден каталог ${dir}"
    return 0
  done < <(compose_guess_project_dirs "$proj")

  if [[ -t 0 ]]; then
    stage_hold
    printf '\n' >&2
    YEL "Compose-проект «${proj}»: файлы из меток Docker не найдены." >&2
    printf '  Метка указывала: %s\n' "${labeled_cfgs:-$labeled_wdir}" >&2
    printf '  Укажите каталог, где сейчас лежит docker-compose.yml / compose.yml\n' >&2
    printf '  (или задайте заранее DOCKER_MIGRATE_COMPOSE_PATHS=%s:/путь)\n' "$proj" >&2
    local input=""
    while true; do
      read -rp "Каталог Compose для «${proj}»: " input || true
      input="${input/#\~/$HOME}"
      if [[ -z "$input" ]]; then
        printf 'Нужен путь к каталогу с compose-файлом.\n' >&2
        continue
      fi
      if [[ ! -d "$input" ]]; then
        printf 'Каталог не найден: %s\n' "$input" >&2
        continue
      fi
      if ! compose_dir_has_compose_file "$input"; then
        printf 'В %s нет docker-compose.yml / compose.yml\n' "$input" >&2
        continue
      fi
      dir="$(cd "$input" && pwd -P)"
      printf '%s\t%s\n' "$dir" "$(compose_discover_cfgs_in_dir "$dir")"
      OK "Для проекта ${proj} используем ${dir}"
      return 0
    done
  fi

  return 1
}

# Максимальное время ожидания healthcheck：как минимум RESTORE_HEALTH_TIMEOUT（по умолчанию 60 с），и необходимо
# Дождаться первого прохода healthcheck контейнера。у некоторых образов каждые 60 проверять раз в несколько секунд（например Vaultwarden），
# фиксированное и т.д. 60 Секунды до первого ответа проверки будут считаться таймаутом。
health_wait_seconds() {
  local base="${1:-60}" needed
  shift
  (($# > 0)) || {
    printf '%s\n' "$base"
    return 0
  }
  needed="$(docker inspect "$@" 2>/dev/null | jq '[.[] | .Config.Healthcheck // empty |
    select((.Test[0] // "") != "NONE") |
    ((.StartPeriod // 0) + (if (.Interval // 0) > 0 then .Interval else 30000000000 end) +
      (if (.Timeout // 0) > 0 then .Timeout else 30000000000 end)) / 1000000000 + 30 | floor] |
    max // 0' 2>/dev/null || echo 0)"
  [[ "$needed" =~ ^[0-9]+$ ]] || needed=0
  ((needed > base)) || needed="$base"
  ((needed <= 3600)) || needed=3600
  printf '%s\n' "$needed"
}

# префлайт миграции：при скачивании пакета миграции、До изменений на новом сервере，По плану миграции найти проблемы, из‑за которых миграция провалится。
#
# проблемы трёх уровней：
#   info  только уведомление，без остановки（например Docker версия устарела）
#   ask   Миграция провалится, но это можно обработать，Остановиться, чтобы пользователь выбрал целенаправленно（если порт занят）
#   stop  невозможно продолжить（например CPU архитектура отличается）
# выбор пользователя записывается в“решения восстановления”файл（JSON），Restore-скрипт выполняет по нему：сменить порт、пропустить проект、
# переключить на автоназначение IP  и т.д.。для логики проверки python3 реализация（На новом сервере при восстановлении это и так нужно）。

# вывести результат проверки JSON：{"issues": [...], "summary": {...}}。
preflight_collect() {
  local plan="$1" decisions="$2" base_dir="$3"
  python3 - "$plan" "$decisions" "$base_dir" <<'PREFLIGHT_PY'
import ipaddress
import json
import os
import re
import shutil
import subprocess
import sys

plan_path, decisions_path, base_dir = sys.argv[1:4]
plan = json.load(open(plan_path))
try:
    decisions = json.load(open(decisions_path))
except (OSError, ValueError):
    decisions = {}
issues = []


def run(cmd):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=30)
        return p.returncode, p.stdout.decode("utf-8", "replace")
    except (OSError, subprocess.TimeoutExpired):
        return 127, ""


def human(n):
    n = float(n or 0)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            if unit == "B" or n >= 10:
                return "%d%s" % (n, unit)
            return ("%.1f" % n).rstrip("0").rstrip(".") + unit
        n /= 1024


def cjk_spaced(text):
    """китайская вёрстка текста：Пробел рядом с латиницей или цифрами，Рядом с китайским или полноширинными символами — без пробела。"""
    if not text:
        return text
    left = " " if ord(text[0]) < 128 and text[0].isalnum() else ""
    right = " " if ord(text[-1]) < 128 and text[-1].isalnum() else ""
    return left + text + right


def add(level, kind, title, hint="", **data):
    item = {"level": level, "type": kind, "title": title, "hint": hint}
    item.update(data)
    issues.append(item)


def free_bytes(path):
    path = os.path.abspath(path or "/")
    while not os.path.exists(path) and path != "/":
        path = os.path.dirname(path)
    try:
        st = os.statvfs(path)
        return st.f_bavail * st.f_frsize, os.stat(path).st_dev
    except OSError:
        return None, None


skip_projects = set(decisions.get("skip_projects", []))
skip_containers = set(decisions.get("skip_containers", []))
replace_containers = set(decisions.get("replace_containers", []))
replace_projects = set(decisions.get("replace_projects", []))
keep_volumes = set(decisions.get("keep_volumes", []))
auto_subnet = set(decisions.get("auto_subnet", []))
reuse_network = set(decisions.get("reuse_network", []))
auto_ip = {(x.get("container"), x.get("network")) for x in decisions.get("auto_ip", [])}
port_map = {}
for item in decisions.get("port_map", []):
    key = (item.get("container"), item.get("host_ip", ""), str(item.get("host_port")),
           str(item.get("container_port")), item.get("proto", "tcp"))
    port_map[key] = str(item.get("new_port", ""))

containers = [c for c in plan.get("containers", [])
              if c.get("project", "") not in skip_projects and c["name"] not in skip_containers]
plan_names = {c["name"] for c in containers}
used_volumes = {v for c in containers for v in c.get("volumes", [])}
used_binds = {b for c in containers for b in c.get("binds", [])}

# ---------- Docker окружение ----------
rc, out = run(["docker", "info", "--format", "{{json .}}"])
try:
    info = json.loads(out) if rc == 0 else {}
except ValueError:
    info = {}

arch_alias = {"x86_64": "amd64", "amd64": "amd64", "aarch64": "arm64", "arm64": "arm64",
              "armv7l": "arm", "armhf": "arm", "arm": "arm"}
src_arch = plan.get("source", {}).get("arch", "")
dst_arch = info.get("Architecture", "") or os.uname().machine
if src_arch and dst_arch and arch_alias.get(src_arch, src_arch) != arch_alias.get(dst_arch, dst_arch):
    add("stop", "arch",
        "двух серверов CPU разный тип：исходный сервер — %s，новый сервер — %s" % (src_arch, dst_arch),
        "Образ контейнера можно запускать только на CPU сервере того же типа，Используйте новый сервер того же типа, что и старый")


def version_tuple(v):
    nums = re.findall(r"\d+", v or "")
    return tuple(int(x) for x in nums[:2]) if len(nums) >= 2 else None


src_ver = plan.get("source", {}).get("docker", "")
dst_ver = info.get("ServerVersion", "")
if version_tuple(src_ver) and version_tuple(dst_ver) and version_tuple(dst_ver) < version_tuple(src_ver):
    add("info", "docker_version",
        "нового сервера Docker（%s）чем на исходном сервере（%s）старый，обычно не влияет на миграцию" % (dst_ver, src_ver))

if any(c.get("project") for c in containers):
    has_plugin = run(["docker", "compose", "version"])[0] == 0
    if not has_plugin and not shutil.which("docker-compose"):
        add("stop", "compose",
            "для миграции Compose проект，Но на новом сервере не установлено Docker Compose",
            "сначала установить Docker Compose（например apt install docker-compose-plugin）повторите снова")

runtimes = set((info.get("Runtimes") or {}).keys())
for c in containers:
    rt = c.get("runtime", "")
    if rt and rt != "runc" and runtimes and rt not in runtimes:
        add("stop", "runtime", "контейнер %s нужно %s runtime，на новом сервере не установлено" % (c["name"], rt),
            "Сначала установите на новом сервере（например NVIDIA для GPU нужна установка NVIDIA Container Toolkit）повторите снова")
    for dev in c.get("devices", []):
        if dev and not os.path.exists(dev):
            add("stop", "device", "контейнер %s требуется устройство %s，на новом сервере нет" % (c["name"], dev),
                "Убедиться, что на новом сервере есть это железо и установлен драйвер")

volume_plugins = set((info.get("Plugins") or {}).get("Volume") or [])
for v in plan.get("volumes", []):
    if v["name"] not in used_volumes:
        continue
    driver = v.get("driver", "local")
    if driver != "local" and volume_plugins and driver not in volume_plugins:
        add("stop", "volume_plugin", "том данных %s использовать %s хранилище плагинов，На новом сервере не установлен этот plugin" % (v["name"], driver),
            "Сначала установите на новом сервере %s повторите после плагина томов" % driver)

mem_total = info.get("MemTotal") or 0
mem_need = sum(int(c.get("memory") or 0) for c in containers)
if mem_total and mem_need > mem_total:
    add("info", "memory", "Суммарный лимит памяти контейнеров %s，Превышает объём памяти нового сервера %s，При нехватке памяти контейнер может быть убит системой"
        % (human(mem_need), human(mem_total)))

# ---------- место на диске ----------
sizes = plan.get("sizes", {})
bundle = int(sizes.get("bundle") or 0)
kept_volume_bytes = sum(int(v.get("bytes") or 0) for v in plan.get("volumes", [])
                        if v["name"] in keep_volumes or v["name"] not in used_volumes)
docker_need = int(sizes.get("images") or 0) + int(sizes.get("volumes") or 0) - kept_volume_bytes
# При ручном восстановлении в уже распакованном пакете，Место уже занято загрузкой и распаковкой，больше не вычислять。
skip_base = os.environ.get("PREFLIGHT_SKIP_BASE_DISK") == "1"
if skip_base:
    bundle = 0
base_need = 2 * bundle
base_free, base_dev = free_bytes(base_dir)
root_free, root_dev = free_bytes(info.get("DockerRootDir") or "/var/lib/docker")
if base_free is not None and root_free is not None and base_dev == root_dev:
    # тот же диск：Распакованный пакет и загруженные образы、Volume будут существовать одновременно。
    total = max(base_need, bundle + docker_need)
    if base_free < total:
        add("ask", "disk_base",
            "недостаточно места на диске：для миграции нужно примерно %s，%s на диске осталось %s" % (human(total), base_dir, human(base_free)),
            "освободите диск и проверьте снова，или укажите другой каталог с большим свободным местом для скачивания",
            need=total, free=base_free)
    elif base_free < total * 1.2:
        add("info", "disk_tight", "мало места на диске：для миграции нужно примерно %s，остаток %s" % (human(total), human(base_free)))
else:
    if base_free is not None and base_free < base_need:
        add("ask", "disk_base",
            "недостаточно места на диске：Загрузка и распаковка займут около %s，%s на диске осталось %s" % (human(base_need), base_dir, human(base_free)),
            "освободите диск и проверьте снова，или укажите другой каталог с большим свободным местом для скачивания",
            need=base_need, free=base_free)
    root = info.get("DockerRootDir") or "/var/lib/docker"
    if root_free is not None and root_free < docker_need:
        add("ask", "disk_docker",
            "недостаточно места на диске：Docker Для образов и volume нужно около %s，%s на диске осталось %s" % (human(docker_need), root, human(root_free)),
            "освободите диск и проверьте снова（docker system prune Можно очистить неиспользуемые образы и контейнеры）",
            need=docker_need, free=root_free)

for b in plan.get("binds", []):
    if b["host"] not in used_binds and (not b.get("link") or b["link"] not in used_binds):
        continue
    need = int(b.get("bytes") or 0)
    free, _ = free_bytes(b["host"])
    if free is not None and need and free < need:
        add("ask", "disk_bind",
            "недостаточно места на диске：каталог %s требуется примерно %s，на диске осталось %s" % (b["host"], human(need), human(free)),
            "Освободите место на диске и проверьте снова", need=need, free=free)

# ---------- уже существующего одноимённого контейнера、Compose проект、том данных ----------
rc, out = run(["docker", "ps", "-a", "--format",
               '{{.Names}}\t{{.Label "com.docker.compose.project"}}\t{{.Ports}}'])
existing = {}
for line in out.splitlines():
    parts = line.split("\t")
    if len(parts) >= 3:
        existing[parts[0]] = {"project": parts[1], "ports": parts[2]}
existing_projects = {e["project"] for e in existing.values() if e["project"]}
policy = os.environ.get("RESTORE_EXISTING", "")

for c in containers:
    if c.get("project") or c["name"] not in existing or c["name"] in replace_containers:
        continue
    if policy == "fail":
        add("stop", "existing_container", "на новом сервере уже есть контейнер с таким именем %s（RESTORE_EXISTING=fail замена запрещена）" % c["name"],
            "удалить этот контейнер，или используйте RESTORE_EXISTING=replace")
    elif policy not in ("replace", "skip"):
        add("ask", "existing_container", "на новом сервере уже есть контейнер с таким именем %s" % c["name"], container=c["name"])
for project in sorted({c["project"] for c in containers if c.get("project")}):
    if project not in existing_projects or project in replace_projects:
        continue
    if policy == "fail":
        add("stop", "existing_project", "на новом сервере уже есть одноимённый Compose проект %s（RESTORE_EXISTING=fail замена запрещена）" % project,
            "Удалить контейнеры этого проекта，или используйте RESTORE_EXISTING=replace")
    elif policy not in ("replace", "skip"):
        add("ask", "existing_project", "на новом сервере уже есть одноимённый Compose проект %s" % project, project=project)

for v in plan.get("volumes", []):
    if v["name"] not in used_volumes or v["name"] in keep_volumes:
        continue
    rc, out = run(["docker", "volume", "inspect", v["name"]])
    if rc != 0:
        continue
    try:
        cur = json.loads(out)[0]
    except (ValueError, IndexError):
        continue
    if (cur.get("Driver") or "local") != v.get("driver", "local") or (cur.get("Options") or {}) != (v.get("opts") or {}):
        add("ask", "volume_mismatch",
            "На новом сервере уже есть volume с тем же именем %s，Но способ хранения отличается от старого сервера" % v["name"], volume=v["name"])
    else:
        add("info", "volume_replace", "том данных %s уже существует，Перенесённые данные его заменят（при сбое автоматически откатывается）" % v["name"])

# ---------- сеть ----------
target_nets = {}
rc, out = run(["docker", "network", "ls", "-q"])
ids = out.split()
if ids:
    rc, out = run(["docker", "network", "inspect"] + ids)
    try:
        for n in json.loads(out) if rc == 0 else []:
            target_nets[n["Name"]] = {
                "driver": n.get("Driver", ""),
                "subnets": [c.get("Subnet") for c in (n.get("IPAM") or {}).get("Config") or [] if c.get("Subnet")],
                "ips": {(v.get("IPv4Address") or "").split("/")[0]: v.get("Name", "")
                        for v in (n.get("Containers") or {}).values()},
            }
    except ValueError:
        pass

plan_nets = {n["name"]: n for n in plan.get("networks", [])}
used_nets = {net["name"] for c in containers for net in c.get("networks", [])}
for name, net in plan_nets.items():
    if name not in used_nets or name in ("bridge", "host", "none") or net.get("compose"):
        continue
    if net.get("driver") in ("macvlan", "ipvlan"):
        add("info", "macvlan", "сеть %s использовать %s，Нужно, чтобы имя сетевой карты на новом сервере совпадало со старым" % (name, net["driver"]))
    if name in reuse_network or name in auto_subnet:
        continue
    wanted = [s for s in net.get("subnets", []) if s]
    if name in target_nets:
        have = target_nets[name]
        if sorted(have["subnets"]) != sorted(wanted) or have["driver"] != net.get("driver", "bridge"):
            add("ask", "network_mismatch",
                "На новом сервере уже есть сеть с таким именем %s，но подсеть другая（исходный сервер %s，новый сервер %s）"
                % (name, "、".join(wanted) or "авто", "、".join(have["subnets"]) or "авто"), network=name)
        continue
    for subnet in wanted:
        try:
            mine = ipaddress.ip_network(subnet, strict=False)
        except ValueError:
            continue
        clash = None
        for other, have in target_nets.items():
            for s in have["subnets"]:
                try:
                    if mine.overlaps(ipaddress.ip_network(s, strict=False)):
                        clash = (other, s)
                except (ValueError, TypeError):
                    pass
        if clash:
            add("ask", "subnet_conflict",
                "сеть %s подсеть для использования %s И сеть на новом сервере %s（%s）перекрытие" % (name, subnet, clash[0], clash[1]),
                network=name)
            break

for c in containers:
    for net in c.get("networks", []):
        ip = net.get("ip", "")
        name = net["name"]
        if not ip or name in reuse_network or name in auto_subnet or (c["name"], name) in auto_ip:
            continue
        holder = target_nets.get(name, {}).get("ips", {}).get(ip)
        if holder and holder != c["name"] and holder not in plan_names:
            add("ask", "ip_conflict", "сеть %s  в  IP %s занят контейнером %s использовать，контейнер %s он необходим" % (name, ip, holder, c["name"]),
                container=c["name"], network=name)

# ---------- порт ----------
WILD = {"", "0.0.0.0", "::", "*", "[::]"}


def parse_listeners():
    found = []
    tool = None
    for proto, flag in (("tcp", "-Hltnp"), ("udp", "-Hlunp")):
        rc, out = run(["ss", flag])
        if rc != 0:
            rc, out = run(["ss", flag.replace("p", "")])
        if rc != 0:
            continue
        tool = "ss"
        for line in out.splitlines():
            cols = line.split()
            if len(cols) < 5:
                continue
            local = cols[3]
            host, _, port = local.rpartition(":")
            host = host.strip("[]").split("%")[0]
            proc = ""
            m = re.search(r'users:\(\("([^"]+)",pid=(\d+)', line)
            if m:
                proc = "%s（процесс %s）" % (m.group(1), m.group(2))
            if port.isdigit():
                found.append((proto, host, port, proc))
    return tool, found


tool, listeners = parse_listeners()
docker_ports = {}
for cname, e in existing.items():
    for m in re.finditer(r"([0-9a-fA-F:.\[\]]*):(\d+)->\d+/(tcp|udp)", e["ports"]):
        docker_ports.setdefault((m.group(3), m.group(2)), cname)


def port_holder(proto, host_ip, port):
    owner = docker_ports.get((proto, port))
    if owner:
        return "контейнер %s" % owner, owner
    for p, host, lport, proc in listeners:
        if p == proto and lport == port and (host_ip in WILD or host in WILD or host == host_ip):
            if "docker-proxy" in proc:
                continue
            return proc or "другие программы", None
    return None, None


requested = set()
for c in containers:
    if c.get("network_mode", "") == "host" or c.get("network_mode", "").startswith("container:"):
        continue
    for p in c.get("ports", []):
        key = (c["name"], p.get("host_ip", ""), str(p["host_port"]), str(p["container_port"]), p.get("proto", "tcp"))
        port = port_map.get(key, str(p["host_port"]))
        if not port:
            continue
        requested.add((p.get("proto", "tcp"), port))
        holder, owner = port_holder(p.get("proto", "tcp"), p.get("host_ip", ""), port)
        if not holder:
            continue
        # Порт занимает одноимённый контейнер, который будет заменён：При восстановлении сначала остановит，не считается конфликтом。
        if owner and owner in plan_names:
            continue
        busy = {(pr, po) for pr, _, po, _ in listeners} | set(docker_ports.keys()) | requested
        suggest = next((str(x) for x in range(int(port) + 1, min(int(port) + 200, 65536))
                        if (p.get("proto", "tcp"), str(x)) not in busy), "")
        add("ask", "port",
            "порт %s занят %sзанятость，%sнужно использовать его" % (port, cjk_spaced(holder),
                ("Compose проект %s контейнер %s " % (c["project"], c["name"])) if c.get("project") else ("контейнер %s " % c["name"])),
            container=c["name"], project=c.get("project", ""), host_ip=p.get("host_ip", ""),
            host_port=str(p["host_port"]), current_port=port, container_port=str(p["container_port"]),
            proto=p.get("proto", "tcp"), holder=holder, suggest=suggest)
if tool is None and any(c.get("ports") for c in containers):
    add("info", "port_unchecked", "на новом сервере нет ss команда，Заранее нельзя проверить занятость порта")

need = max(base_need, bundle + docker_need)
json.dump({"issues": issues, "summary": {"containers": len(containers), "need_bytes": need}},
          sys.stdout, ensure_ascii=False)
PREFLIGHT_PY
}

# ---------- файл решений восстановления ----------

preflight_decide() {
  local file="$1" filter="$2"
  shift 2
  local tmp="${file}.tmp.$$"
  [[ -s "$file" ]] || printf '{}\n' >"$file"
  jq "$@" "$filter" "$file" >"$tmp" && mv "$tmp" "$file"
}

# Прочитать номер варианта；Enter — значение по умолчанию。В неинтерактивном режиме — значения по умолчанию。
preflight_choose() {
  local max="$1" default="$2" answer
  while :; do
    printf 'выберите [%s]：' "$default" >&2
    read -r answer </dev/tty || answer=""
    answer="${answer:-$default}"
    if [[ "$answer" =~ ^[0-9]+$ ]] && ((answer >= 1 && answer <= max)); then
      printf '%s\n' "$answer"
      return 0
    fi
    printf 'введите 1  до  %s число между。\n' "$max" >&2
  done
}

preflight_option() {
  printf '  %s) %s\n' "$1" "$2" >&2
}

# обработать один“требуется выбор пользователя”проблема。вернуться 0 означает обработано（Или выбрана повторная проверка），
# вернуться 1 Означает отмену пользователем。auto=1 Автоматически применяется рекомендуемый подход，При невозможности автообработки — вернуть 1。
preflight_resolve() {
  local issue="$1" decisions="$2" index="$3" total="$4" auto="$5"
  local kind title choice container project port new_port network volume
  kind="$(jq -r '.type' <<<"$issue")"
  title="$(jq -r '.title' <<<"$issue")"
  container="$(jq -r '.container // ""' <<<"$issue")"
  project="$(jq -r '.project // ""' <<<"$issue")"
  network="$(jq -r '.network // ""' <<<"$issue")"
  volume="$(jq -r '.volume // ""' <<<"$issue")"

  if [[ "$auto" != "1" ]]; then
    printf '\nпроблема %s/%s：' "$index" "$total" >&2
  fi
  case "$kind" in
    port)
      port="$(jq -r '.current_port' <<<"$issue")"
      new_port="$(jq -r '.suggest // ""' <<<"$issue")"
      if [[ -n "$project" ]]; then
        if [[ "$auto" == "1" ]]; then
          log_line "нельзя обработать автоматически：${title}"
          return 1
        fi
        printf '%s\n' "$(screen_color '1;33' "⚠️  порт занят，Compose проект ${project} не удалось запустить")" >&2
        printf '  %s\n' "$title" >&2
        printf '  Остановите программу, занимающую порт, самостоятельно，или изменить %s   compose После портов в файле — продолжить。\n' "$project" >&2
        preflight_option 1 "я уже обработал，проверить снова（рекомендуется）"
        preflight_option 2 "временно пропустить ${project} проект，Продолжить миграцию других контейнеров"
        preflight_option 3 "отменить восстановление"
        choice="$(preflight_choose 3 1)"
        case "$choice" in
          2) preflight_decide "$decisions" '.skip_projects = ((.skip_projects // []) + [$p] | unique) |
               .skipped_reasons = ((.skipped_reasons // []) + [{project: $p, reason: $r}])' \
            --arg p "$project" --arg r "порт ${port} занят" ;;
          3) return 1 ;;
        esac
        return 0
      fi
      if [[ "$auto" == "1" ]]; then
        [[ -n "$new_port" ]] || return 1
        choice=1
      else
        printf '%s\n' "$title" >&2
        if [[ -n "$new_port" ]]; then
          preflight_option 1 "использовать свободный порт ${new_port}（рекомендуется）"
        else
          preflight_option 1 "использовать другой порт（Рядом не найден свободный порт，требуется ввод вручную）"
        fi
        preflight_option 2 "введите другой порт"
        preflight_option 3 "Сначала остановлю программу, занимающую порт，затем проверьте снова"
        preflight_option 4 "Этот порт не открывать наружу"
        preflight_option 5 "отменить восстановление"
        choice="$(preflight_choose 5 1)"
      fi
      if [[ "$choice" == 1 && -z "$new_port" ]] || [[ "$choice" == 2 ]]; then
        while :; do
          printf 'новый порт：' >&2
          read -r new_port </dev/tty || new_port=""
          [[ "$new_port" =~ ^[0-9]+$ ]] && ((new_port >= 1 && new_port <= 65535)) && break
          printf 'введите 1  до  65535 номер порта между。\n' >&2
        done
        choice=1
      fi
      case "$choice" in
        1 | 4)
          [[ "$choice" == 1 ]] || new_port=""
          preflight_decide "$decisions" '
            .port_map = ([(.port_map // [])[] | select((.container == $c and .host_ip == $ip and
              .host_port == $hp and .container_port == $cp and .proto == $proto) | not)] +
              [{container: $c, host_ip: $ip, host_port: $hp, container_port: $cp, proto: $proto, new_port: $np}])' \
            --arg c "$container" --arg ip "$(jq -r '.host_ip' <<<"$issue")" \
            --arg hp "$(jq -r '.host_port' <<<"$issue")" --arg cp "$(jq -r '.container_port' <<<"$issue")" \
            --arg proto "$(jq -r '.proto' <<<"$issue")" --arg np "$new_port"
          ;;
        5) return 1 ;;
      esac
      ;;
    existing_container | existing_project)
      if [[ "$auto" == "1" ]]; then
        choice=1
      else
        printf '%s\n' "$title" >&2
        preflight_option 1 "заменить его（рекомендуется，При сбое миграции выполнится автоматический откат）"
        if [[ "$kind" == existing_project ]]; then
          preflight_option 2 "оставить существующее，пропустить этот проект"
        else
          preflight_option 2 "оставить существующее，пропустить этот контейнер"
        fi
        preflight_option 3 "отменить восстановление"
        choice="$(preflight_choose 3 1)"
      fi
      case "$kind:$choice" in
        existing_container:1) preflight_decide "$decisions" '.replace_containers = ((.replace_containers // []) + [$c] | unique)' --arg c "$container" ;;
        existing_container:2) preflight_decide "$decisions" '.skip_containers = ((.skip_containers // []) + [$c] | unique) |
          .skipped_reasons = ((.skipped_reasons // []) + [{container: $c, reason: "Сохранить существующие контейнеры на новом сервере"}])' --arg c "$container" ;;
        existing_project:1) preflight_decide "$decisions" '.replace_projects = ((.replace_projects // []) + [$p] | unique)' --arg p "$project" ;;
        existing_project:2) preflight_decide "$decisions" '.skip_projects = ((.skip_projects // []) + [$p] | unique) |
          .skipped_reasons = ((.skipped_reasons // []) + [{project: $p, reason: "Сохранить существующие проекты на новом сервере"}])' --arg p "$project" ;;
        *:3) return 1 ;;
      esac
      ;;
    ip_conflict | subnet_conflict | network_mismatch)
      if [[ "$auto" == "1" ]]; then
        choice=1
      else
        printf '%s\n' "$title" >&2
        case "$kind" in
          ip_conflict) preflight_option 1 "изменить на Docker автоназначение IP（рекомендуется）" ;;
          subnet_conflict) preflight_option 1 "  Docker Автовыбор подсети без конфликта，Контейнеры в сети — auto-assign IP（рекомендуется）" ;;
          network_mismatch) preflight_option 1 "Продолжить использовать уже существующую сеть на новом сервере，Контейнеру назначить автоматически IP（рекомендуется）" ;;
        esac
        preflight_option 2 "отменить восстановление"
        choice="$(preflight_choose 2 1)"
      fi
      [[ "$choice" == 1 ]] || return 1
      case "$kind" in
        ip_conflict) preflight_decide "$decisions" '.auto_ip = ((.auto_ip // []) + [{container: $c, network: $n}] | unique)' \
          --arg c "$container" --arg n "$network" ;;
        subnet_conflict) preflight_decide "$decisions" '.auto_subnet = ((.auto_subnet // []) + [$n] | unique)' --arg n "$network" ;;
        network_mismatch) preflight_decide "$decisions" '.reuse_network = ((.reuse_network // []) + [$n] | unique)' --arg n "$network" ;;
      esac
      ;;
    volume_mismatch)
      [[ "$auto" != "1" ]] || return 1
      printf '%s\n' "$title" >&2
      preflight_option 1 "отменить восстановление，Сначала обработаю этот volume（рекомендуется）"
      preflight_option 2 "Сохранить существующие volume，Не записывать перенесённые данные"
      choice="$(preflight_choose 2 1)"
      [[ "$choice" == 2 ]] || return 1
      preflight_decide "$decisions" '.keep_volumes = ((.keep_volumes // []) + [$v] | unique)' --arg v "$volume"
      ;;
    disk_base)
      [[ "$auto" != "1" ]] || return 1
      printf '%s\n' "$title" >&2
      preflight_option 1 "сначала освобожу диск，затем проверьте снова（рекомендуется）"
      preflight_option 2 "Выберите другой каталог для загрузки"
      preflight_option 3 "отменить восстановление"
      choice="$(preflight_choose 3 1)"
      case "$choice" in
        2)
          local dir
          printf 'каталог（например /data/restore）：' >&2
          read -r dir </dev/tty || dir=""
          [[ "$dir" == /* ]] && preflight_decide "$decisions" '.restore_base = $d' --arg d "$dir"
          ;;
        3) return 1 ;;
      esac
      ;;
    disk_docker | disk_bind | *)
      [[ "$auto" != "1" ]] || return 1
      printf '%s\n' "$title" >&2
      preflight_option 1 "сначала освобожу диск，затем проверьте снова（рекомендуется）"
      preflight_option 2 "отменить восстановление"
      choice="$(preflight_choose 2 1)"
      [[ "$choice" == 1 ]] || return 1
      ;;
  esac
  return 0
}

# выполнить предварительную проверку，интерактивная обработка проблем，Пока не останется проблем для обработки。
# вернуться 0 можно продолжить；вернуться 1 нельзя продолжить（причина сбоя записана）。
# PREFLIGHT_NEED_BYTES、PREFLIGHT_CONTAINERS будет установлено，для отображения в итогах этапа。
preflight_run() {
  local plan="$1" decisions="$2" base_dir="$3"
  local result asks stops i total row interactive=0 auto="${RESTORE_AUTO_RESOLVE:-0}" round=0
  local -A shown_infos=()
  [[ -s "$decisions" ]] || printf '{}\n' >"$decisions"
  if [[ -t 0 || -r /dev/tty ]] && [[ -t 2 ]]; then
    interactive=1
  fi
  while :; do
    round=$((round + 1))
    base_dir="$(jq -r --arg d "$base_dir" '.restore_base // $d' "$decisions")"
    if ! result="$(preflight_collect "$plan" "$decisions" "$base_dir" 2>>"${DM_LOG_FILE:-/dev/null}")"; then
      log_line "Сбой запуска скрипта предпроверки，пропустить префлайт"
      warn_user "префлайт не завершён，сразу начать миграцию（Проблемы обнаружатся в процессе миграции с автоматическим откатом）"
      return 0
    fi
    log_line "результат префлайта（№ ${round} раунд / цикл）：${result}"
    # Для отображения в результате этапа вызывающей стороне。
    export PREFLIGHT_NEED_BYTES PREFLIGHT_CONTAINERS
    PREFLIGHT_NEED_BYTES="$(jq -r '.summary.need_bytes // 0' <<<"$result")"
    PREFLIGHT_CONTAINERS="$(jq -r '.summary.containers // 0' <<<"$result")"
    while IFS= read -r row; do
      [[ -n "$row" && -z "${shown_infos[$row]:-}" ]] || continue
      shown_infos["$row"]=1
      warn_user "$row"
    done < <(jq -r '.issues[] | select(.level == "info") | .title' <<<"$result")

    stops="$(jq -c '[.issues[] | select(.level == "stop")]' <<<"$result")"
    if [[ "$(jq 'length' <<<"$stops")" -gt 0 ]]; then
      stage_hold
      printf '%s\n' "$(screen_color '1;31' 'Обнаружена проблема, мешающая продолжению，ещё ничего не скачано и не изменено：')" >&2
      while IFS=$'\t' read -r row hint; do
        printf '  ✗ %s\n' "$row" >&2
        [[ -z "$hint" ]] || printf '    совет：%s\n' "$hint" >&2
      done < <(jq -r '.[] | [.title, .hint] | @tsv' <<<"$stops")
      fail_reason "$(jq -r '.[0].title' <<<"$stops")" "$(jq -r '.[0].hint' <<<"$stops")"
      return 1
    fi

    asks="$(jq -c '[.issues[] | select(.level == "ask")]' <<<"$result")"
    total="$(jq 'length' <<<"$asks")"
    ((total > 0)) || return 0

    if ((interactive == 0)) && [[ "$auto" != "1" ]]; then
      stage_hold
      printf '%s\n' "$(screen_color '1;33' "обнаружено ${total} проблем, требующих решения，ещё ничего не скачано и не изменено：")" >&2
      while IFS=$'\t' read -r row hint; do
        printf '  ! %s\n' "$row" >&2
        [[ -z "$hint" ]] || printf '    совет：%s\n' "$hint" >&2
      done < <(jq -r '.[] | [.title, .hint] | @tsv' <<<"$asks")
      printf 'После обработки — просто запустите снова；можно также настроить RESTORE_AUTO_RESOLVE=1，Автоматически принять рекомендуемый вариант（Например автоматически свободный порт）。\n' >&2
      fail_reason "$(jq -r '.[0].title' <<<"$asks")" \
        "после обработки запустить снова；или задайте RESTORE_AUTO_RESOLVE=1 Автоматически рекомендуемый подход（например автосмена порта）"
      return 1
    fi

    if ((interactive == 1)) && [[ "$auto" != "1" ]]; then
      stage_hold
      printf '%s\n' "$(screen_color '1;33' "обнаружено ${total} проблем, требующих решения（ещё ничего не скачано и не изменено）")" >&2
    fi
    for ((i = 0; i < total; i++)); do
      if ! preflight_resolve "$(jq -c ".[$i]" <<<"$asks")" "$decisions" "$((i + 1))" "$total" \
        "$([[ "$auto" == "1" ]] && echo 1 || echo 0)"; then
        fail_reason "$(jq -r ".[$i].title" <<<"$asks")" \
          "$([[ "$auto" == "1" ]] && echo "Эту проблему нельзя обработать автоматически，Обработайте вручную и запустите снова" || echo "После обработки вставьте ту же ссылку снова, чтобы продолжить")"
        return 1
      fi
    done
    # Автообработка только один проход：При повторной проверке с проблемами — передать пользователю。
    if [[ "$auto" == "1" ]] && ((round >= 2)); then
      auto=0
      ((interactive == 1)) || {
        fail_reason "После автообработки проблемы остались нерешёнными" "Подробности — в логе"
        return 1
      }
    fi
    printf '\nпроверить снова……\n' >&2
  done
}

# В результате восстановления перечислить правки префлайта，Показать пользователю, что отличается от старого сервера。
print_decision_summary() {
  local decisions="${1:-}"
  [[ -n "$decisions" && -s "$decisions" ]] || return 0
  jq -r '
    ([.port_map[]? | if .new_port == "" then
        "больше не доступен снаружи：\(.container)  порт  \(.host_port)"
      else "смена порта：\(.container) \(.host_port) → \(.new_port)" end]) +
    ([.skipped_reasons[]? | if .project then "⚠️ не перенесено：Compose проект \(.project)（\(.reason)）"
      else "⚠️ не перенесено：контейнер \(.container)（\(.reason)）" end]) +
    ([.auto_ip[]? | "автоназначение IP：\(.container) в сети \(.network) "]) +
    ([.auto_subnet[]? | "автовыбор подсети：сеть \(.)"]) +
    ([.reuse_network[]? | "Использовать существующую сеть на новом сервере：\(.)"]) +
    ([.keep_volumes[]? | "сохранить существующие тома данных、данные миграции не записаны：\(.)"]) | .[]' "$decisions" 2>/dev/null
  if jq -e '(.skipped_reasons // []) | any(.project)' "$decisions" >/dev/null 2>&1; then
    printf '   после обработки，На новом сервере вставьте ту же ссылку снова — докачаете（Служба передачи на старом сервере должна ещё работать）。\n'
  fi
}

# решения восстановления：В предпроверке перед миграцией пользователь（ или  RESTORE_AUTO_RESOLVE）сделанный выбор， 
# DM_RESTORE_DECISIONS на который указывает JSON Файл передаётся скрипту восстановления и скрипту одного контейнера。
# Без этого файла все запросы возвращают пустой результат“нет особого решения”，Восстановление по исходной конфигурации。

decisions_present() {
  [[ -n "${DM_RESTORE_DECISIONS:-}" && -s "${DM_RESTORE_DECISIONS}" ]]
}

# decision_listed имя списка значение：Значение в списке, определяющем файл（например skip_projects）。
decision_listed() {
  decisions_present || return 1
  jq -e --arg k "$1" --arg v "$2" '(.[$k] // []) | index($v) != null' \
    "$DM_RESTORE_DECISIONS" >/dev/null 2>&1
}

# Менять ли auto-assign в сети контейнера IP（выбор по отдельности、При auto-подсети или использовании существующей сети — одинаково）。
decision_auto_ip() {
  local container="$1" network="$2"
  decisions_present || return 1
  jq -e --arg c "$container" --arg n "$network" '(.auto_ip // []) | any(.container == $c and .network == $n)' \
    "$DM_RESTORE_DECISIONS" >/dev/null 2>&1 ||
    decision_listed auto_subnet "$network" || decision_listed reuse_network "$network"
}

# Новый порт хоста в port mapping；Пустой вывод — больше не снаружи；при отсутствии изменений возвращает 1。
decision_port() {
  local container="$1" host_ip="$2" host_port="$3" container_port="$4" proto="$5"
  decisions_present || return 1
  jq -er --arg c "$container" --arg ip "$host_ip" --arg hp "$host_port" \
    --arg cp "$container_port" --arg proto "$proto" '
    [(.port_map // [])[] | select(.container == $c and .host_ip == $ip and .host_port == $hp and
      .container_port == $cp and .proto == $proto) | .new_port] | first // empty | tostring' \
    "$DM_RESTORE_DECISIONS" 2>/dev/null || {
    jq -e --arg c "$container" --arg ip "$host_ip" --arg hp "$host_port" \
      --arg cp "$container_port" --arg proto "$proto" '
      (.port_map // []) | any(.container == $c and .host_ip == $ip and .host_port == $hp and
        .container_port == $cp and .proto == $proto and .new_port == "")' \
      "$DM_RESTORE_DECISIONS" >/dev/null 2>&1 || return 1
    printf '\n'
  }
}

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
# Failure tracking
FAILED_VOLUMES=()
FAILED_BINDS=()
FAILED_NETWORKS=()
FAILED_PROJECTS=()
FAILED_CONTAINERS=()
declare -A SKIP_PROJECTS=()
declare -A SKIP_CONTAINERS=()
declare -A SELECTED_TRANSACTION_VOLUMES=()
declare -A PRESERVED_TRANSACTION_FILES=()
SELECTED_TRANSACTION_BINDS=()
RESTORE_TRANSACTION_DIR=""
TRANSACTION_ACTIVE=0
RESTORE_LOCK_METHOD=""
RESTORE_LOCK_FILE=""
RESTORE_LOCK_DIR=""
RESTORE_STAGE="инициализация"
RESTORE_STARTED_AT=$SECONDS
RESTORE_COMMIT_STARTED=0
RESTORE_ACTIVE_DATA_LOG=""

restore_record_result() {
  local status="$1" rollback_dir="${2:-}" result_file="${RESTORE_RESULT_FILE:-}" tmp
  [[ -n "$result_file" ]] || return 0
  tmp="${result_file}.tmp.$$"
  if jq -n --arg status "$status" --arg stage "$RESTORE_STAGE" \
    --arg rollback_dir "$rollback_dir" \
    '{status:$status,stage:$stage,rollback_dir:$rollback_dir}' >"$tmp"; then
    chmod 600 "$tmp" 2>/dev/null || true
    mv "$tmp" "$result_file"
  else
    rm -f "$tmp"
  fi
}

restore_print_final_result() {
  local status="$1" rollback_dir="${2:-}" metrics total running paused stopped missing volumes binds
  local elapsed container_line data_line
  elapsed="$(format_elapsed "$((SECONDS - RESTORE_STARTED_AT))")"
  container_line=""
  data_line=""
  if [[ "$status" == "SUCCESS" ]]; then
    metrics="$(collect_restore_result_metrics "$BUNDLE_DIR")"
    IFS=$'\t' read -r total running paused stopped missing volumes binds <<<"$metrics"
    container_line="контейнер：${total}  （работа ${running} / пауза ${paused} / остановка ${stopped}"
    ((missing == 0)) || container_line+=" / отсутствует ${missing}"
    container_line+="）"
    data_line="данные：${volumes}   volume、${binds}   bind каталог"
  fi

  printf '\n%s\n' '━━━━━━━━━━ Docker результат миграции ━━━━━━━━━━'
  case "$status" in
    SUCCESS)
      printf 'результат：✅ восстановление успешно\n%s\n%s\n' "$container_line" "$data_line"
      printf 'проверка：проверка целостности、Запуск служб и healthcheck пройдены\n'
      printf 'очистка：Каталог пакета миграции без изменений（режим ручного восстановления）\n'
      print_stage_timings
      print_warning_summary
      ;;
    FAILED_ROLLED_BACK)
      printf 'результат：❌ восстановление не удалось，выполнен безопасный откат\nэтап ошибки：%s\n' "$RESTORE_STAGE"
      printf 'новый сервер：Исходные службы и данные восстановлены\nкаталог диагностики：%s\n' "$BUNDLE_DIR"
      ;;
    INTERRUPTED_ROLLED_BACK)
      printf 'результат：⚠️ восстановление прервано，выполнен безопасный откат\nэтап прерывания：%s\n' "$RESTORE_STAGE"
      printf 'новый сервер：Исходные службы и данные восстановлены\nкаталог диагностики：%s\n' "$BUNDLE_DIR"
      ;;
    FAILED_ROLLBACK_INCOMPLETE | INTERRUPTED_ROLLBACK_INCOMPLETE)
      if [[ "$status" == INTERRUPTED_* ]]; then
        printf 'результат：⚠️ восстановление прервано，автооткат завершился не полностью\nэтап прерывания：%s\n' "$RESTORE_STAGE"
      else
        printf 'результат：⚠️ восстановление не удалось，автооткат завершился не полностью\nэтап ошибки：%s\n' "$RESTORE_STAGE"
      fi
      printf 'важно：Не запускайте связанные контейнеры напрямую，Разберите вручную по сохранённым материалам отката\n'
      [[ -z "$rollback_dir" ]] || printf 'материалы отката：%s\n' "$rollback_dir"
      printf 'каталог диагностики：%s\n' "$BUNDLE_DIR"
      ;;
    FAILED_POST_COMMIT)
      printf 'результат：⚠️ Сервисы и данные восстановлены，Но очистка после commit не завершена\n'
      printf 'этап ошибки：%s\n' "$RESTORE_STAGE"
      [[ -z "$rollback_dir" ]] || printf 'осталось очистить：%s\n' "$rollback_dir"
      ;;
    INTERRUPTED)
      printf 'результат：⚠️ восстановление прервано\nэтап прерывания：%s\nкаталог диагностики：%s\n' "$RESTORE_STAGE" "$BUNDLE_DIR"
      ;;
    *)
      printf 'результат：❌ восстановление не удалось\nэтап ошибки：%s\nкаталог диагностики：%s\n' "$RESTORE_STAGE" "$BUNDLE_DIR"
      ;;
  esac
  printf 'длительность：%s\n' "$elapsed"
  print_decision_summary "${DM_RESTORE_DECISIONS:-}"
  if [[ "$status" != "SUCCESS" ]]; then
    print_warning_summary
    print_failure_details
  fi
  printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
}

restore_finish_result() {
  local status="$1" rollback_dir="${2:-}"
  restore_record_result "$status" "$rollback_dir" || true
  [[ "$status" == "SUCCESS" ]] || stage_fail
  if [[ "${RESTORE_DEFER_FINAL_SUMMARY:-0}" != "1" ]]; then
    restore_print_final_result "$status" "$rollback_dir"
  fi
  if [[ "$status" == "SUCCESS" ]]; then
    log_finish 1
  else
    log_finish 0
  fi
}

restore_nontransaction_exit_handler() {
  local rc=$? status="FAILED" rollback_dir="${RESTORE_TRANSACTION_DIR:-}"
  trap - EXIT INT TERM
  restore_diagnostic_output
  transaction_release_lock || true
  if ((rc == 0)); then
    status="SUCCESS"
  elif ((RESTORE_COMMIT_STARTED == 1)); then
    status="FAILED_POST_COMMIT"
  elif [[ "$rc" == "129" || "$rc" == "130" || "$rc" == "143" ]]; then
    status="INTERRUPTED"
  fi
  restore_finish_result "$status" "$rollback_dir"
  exit "$rc"
}

restore_has_failures() {
  ((${#FAILED_VOLUMES[@]} > 0 || \
  ${#FAILED_BINDS[@]} > 0 || \
  ${#FAILED_NETWORKS[@]} > 0 || \
  ${#FAILED_PROJECTS[@]} > 0 || \
  ${#FAILED_CONTAINERS[@]} > 0))
}

# неудачные пункты пишутся в журнал；Если нет более конкретной причины，Сам провалившийся элемент как причина сбоя。
print_failure_summary() {
  local items=""
  restore_has_failures || return 0
  ((${#FAILED_VOLUMES[@]} == 0)) || items+="том данных ${FAILED_VOLUMES[*]}；"
  ((${#FAILED_BINDS[@]} == 0)) || items+="bind-каталог ${FAILED_BINDS[*]}；"
  ((${#FAILED_NETWORKS[@]} == 0)) || items+="сеть ${FAILED_NETWORKS[*]}；"
  ((${#FAILED_PROJECTS[@]} == 0)) || items+="Compose проект ${FAILED_PROJECTS[*]}；"
  ((${#FAILED_CONTAINERS[@]} == 0)) || items+="контейнер ${FAILED_CONTAINERS[*]}；"
  log_line "восстановить неудавшиеся проекты：${items%；}"
  fail_reason "восстановление не удалось：${items%；}" "Подробности — в последних строках лога ниже"
}
compose_run() {
  if [[ "${COMPOSE_IMPL:-}" == "plugin" ]]; then
    docker compose "$@"
  else
    docker-compose "$@"
  fi
}

compose_rollback_image_cleanup() {
  local rollback_dir="$1" image
  [[ -f "${rollback_dir}/images.list" ]] || return 0
  while IFS= read -r image; do
    [[ -n "$image" ]] || continue
    dm_quiet docker image rm "$image" || true
  done <"${rollback_dir}/images.list"
}

compose_capture_rollback_metadata() {
  local project="$1" rollback_dir="$2"
  local first_id old_wdir config_files normalized file id service state
  local -a ids=() config_args=()

  mapfile -t ids < <(docker ps -a \
    --filter "label=com.docker.compose.project=${project}" --format '{{.ID}}')
  ((${#ids[@]} > 0)) || return 2
  mkdir -p "$rollback_dir"
  first_id="${ids[0]}"
  old_wdir="$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' "$first_id" 2>/dev/null || true)"
  config_files="$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project.config_files" }}' "$first_id" 2>/dev/null || true)"
  normalized="${config_files//,/:}"
  if [[ -n "$normalized" ]]; then
    IFS=':' read -r -a old_files <<<"$normalized"
    for file in "${old_files[@]}"; do
      [[ -n "$file" ]] || continue
      [[ "$file" == /* ]] || file="${old_wdir}/${file}"
      [[ -f "$file" ]] || {
        warn " · На новом сервере уже есть проект Compose файл не найден（${file}），нельзя сначала сделать его резервную копию，остановлен"
        return 1
      }
      config_args+=(-f "$file")
    done
  fi

  if [[ -n "$old_wdir" ]]; then
    if ! (cd "$old_wdir" && compose_run -p "$project" "${config_args[@]}" config) \
      >"${rollback_dir}/config.yml" 2>/dev/null; then
      warn " · Уже есть на новом сервере Compose проект ${project} конфигурацию нельзя прочитать，чтобы не повредить его，остановлен"
      return 1
    fi
  elif ! compose_run -p "$project" "${config_args[@]}" config \
    >"${rollback_dir}/config.yml" 2>/dev/null; then
    warn " · Уже есть на новом сервере Compose проект ${project} каталог не найден，нельзя сначала сделать его резервную копию，остановлен"
    return 1
  fi

  printf '{"services":{}}\n' >"${rollback_dir}/images.yml"
  : >"${rollback_dir}/images.list"
  : >"${rollback_dir}/states.tsv"
  for id in "${ids[@]}"; do
    service="$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.service" }}' "$id" 2>/dev/null || true)"
    [[ -n "$service" ]] || {
      warn " · Контейнеры на новом сервере ${id} отсутствует Compose имя сервиса，невозможно создать резервную копию"
      compose_rollback_image_cleanup "$rollback_dir"
      return 1
    }
    if awk -F '\t' -v service="$service" '$1 == service { found=1 } END { exit found ? 0 : 1 }' \
      "${rollback_dir}/states.tsv"; then
      warn " · Compose у службы несколько реплик，Сейчас нельзя гарантировать откат по каждому контейнеру：$service"
      compose_rollback_image_cleanup "$rollback_dir"
      return 1
    fi
    state="$(docker inspect -f '{{.State.Status}}' "$id" 2>/dev/null || echo unknown)"
    printf '%s\t%s\t%s\n' "$service" "$state" "$id" >>"${rollback_dir}/states.tsv"
  done
}

compose_capture_rollback_images() {
  local rollback_dir="$1"
  local service state id image tmp
  : >"${rollback_dir}/images.list"
  printf '{"services":{}}\n' >"${rollback_dir}/images.yml"
  while IFS=$'\t' read -r service state id; do
    [[ -n "$service" && -n "$id" ]] || continue
    if ! docker container inspect "$id" >/dev/null 2>&1; then
      warn " · во время резервного копирования，на новом сервере Compose служба ${service} контейнер пропал"
      compose_rollback_image_cleanup "$rollback_dir"
      return 1
    fi
    image="docker-migrate-rollback:${id:0:12}-$$"
    if ! run_with_activity "создать Compose откат образа：$service" \
      dm_quiet docker commit "$id" "$image"; then
      warn " · Compose служба ${service} контейнер не удалось сохранить в резервной копии"
      compose_rollback_image_cleanup "$rollback_dir"
      return 1
    fi
    printf '%s\n' "$image" >>"${rollback_dir}/images.list"
    tmp="${rollback_dir}/images.yml.tmp"
    jq --arg service "$service" --arg image "$image" \
      '.services[$service].image = $image' "${rollback_dir}/images.yml" >"$tmp"
    mv "$tmp" "${rollback_dir}/images.yml"
  done <"${rollback_dir}/states.tsv"
}

compose_restore_existing_states() {
  local project="$1" rollback_dir="$2" restore_running="${3:-1}"
  local service state id rc=0
  [[ -f "${rollback_dir}/states.tsv" ]] || return 1
  while IFS=$'\t' read -r service state id; do
    [[ -n "$id" ]] || continue
    if ! docker container inspect "$id" >/dev/null 2>&1; then
      warn " · на целевой стороне старый Compose контейнер уже не существует：$service ($id)"
      rc=1
      continue
    fi
    [[ "$restore_running" == "1" ]] || continue
    case "$state" in
      running | restarting)
        dm_quiet docker start "$id" || rc=1
        ;;
      paused)
        dm_quiet docker start "$id" || {
          rc=1
          continue
        }
        dm_quiet docker pause "$id" || rc=1
        ;;
    esac
  done <"${rollback_dir}/states.tsv"
  return "$rc"
}

compose_restore_rollback() {
  local project="$1" rollback_dir="$2" restore_running="${3:-1}"
  local service state id _recorded_id
  local -a start_services=() pause_services=()
  [[ -s "${rollback_dir}/config.yml" && -s "${rollback_dir}/images.yml" ]] || return 1
  (
    cd "$rollback_dir"
    compose_run -p "$project" -f config.yml -f images.yml up --no-start >>"${DM_LOG_FILE:-/dev/null}" 2>&1
    while IFS=$'\t' read -r service state _recorded_id; do
      case "$state" in
        running | restarting) start_services+=("$service") ;;
        paused)
          start_services+=("$service")
          pause_services+=("$service")
          ;;
      esac
    done <states.tsv
    if [[ "$restore_running" == "1" ]]; then
      ((${#start_services[@]} == 0)) ||
        compose_run -p "$project" -f config.yml -f images.yml start "${start_services[@]}" \
          >>"${DM_LOG_FILE:-/dev/null}" 2>&1
      for service in "${pause_services[@]}"; do
        while IFS= read -r id; do
          [[ -n "$id" ]] || continue
          dm_quiet docker pause "$id"
        done < <(compose_run -p "$project" -f config.yml -f images.yml ps -q "$service" 2>>"${DM_LOG_FILE:-/dev/null}")
      done
    fi
  )
}

compose_source_state_records() {
  local project="$1" file file_project service running paused found=0
  for file in "${BUNDLE_DIR}"/meta/*.inspect.json; do
    [[ -f "$file" ]] || continue
    file_project="$(jq -r '.[0].Config.Labels["com.docker.compose.project"] // empty' "$file" 2>/dev/null || true)"
    [[ "$file_project" == "$project" ]] || continue
    service="$(jq -r '.[0].Config.Labels["com.docker.compose.service"] // empty' "$file")"
    [[ -n "$service" ]] || continue
    running="$(jq -r '.[0].State.Running // false' "$file")"
    paused="$(jq -r '.[0].State.Paused // false' "$file")"
    if [[ "$paused" == "true" ]]; then
      printf '%s\tpaused\n' "$service"
    elif [[ "$running" == "true" ]]; then
      printf '%s\trunning\n' "$service"
    else
      printf '%s\tstopped\n' "$service"
    fi
    found=1
  done
  ((found == 1))
}

compose_wait_services() {
  local timeout="$1"
  shift
  local deadline=$((SECONDS + timeout)) started=$SECONDS next_report=0
  local service id status all_ready service_found elapsed pending first_pending
  local -a compose_args=()
  while (($# > 0)) && [[ "$1" != -- ]]; do
    compose_args+=("$1")
    shift
  done
  (($# == 0)) || shift
  local -a services=("$@")

  while ((SECONDS < deadline)); do
    all_ready=1
    pending=0
    first_pending=""
    for service in "${services[@]}"; do
      service_found=0
      while IFS= read -r id; do
        [[ -n "$id" ]] || {
          all_ready=0
          pending=$((pending + 1))
          [[ -n "$first_pending" ]] || first_pending="$service（ещё не создано）"
          continue
        }
        service_found=1
        status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$id" 2>/dev/null || true)"
        case "$status" in
          healthy | running) ;;
          unhealthy | exited | dead)
            fail_reason "Compose служба ${service} healthcheck не прошёл（текущий ${status}）" "выполнение docker logs <имя контейнера> смотрите журнал службы"
            return 1
            ;;
          *)
            all_ready=0
            pending=$((pending + 1))
            [[ -n "$first_pending" ]] || first_pending="$service（${status:-неизвестно}）"
            ;;
        esac
      done < <(compose_run "${compose_args[@]}" ps -q "$service" 2>>"${DM_LOG_FILE:-/dev/null}")
      if ((service_found == 0)); then
        all_ready=0
        pending=$((pending + 1))
        [[ -n "$first_pending" ]] || first_pending="$service（контейнер не найден）"
      fi
    done
    if ((all_ready == 0)); then
      elapsed=$((SECONDS - started))
      if ((elapsed >= next_report)); then
        log_line "[прогресс] Compose healthcheck службы：${services[*]} · ожидание готовности ${pending}   · ${first_pending:-неизвестно} · ${elapsed}/${timeout}с"
        next_report=$((elapsed + 5))
      fi
    else
      log_line "[готово] Compose healthcheck службы：${services[*]} · $((SECONDS - started))с"
      return 0
    fi
    sleep 1
  done
  return 1
}

compose_wait_project_health() {
  local project="$1" timeout="$2"
  local deadline=$((SECONDS + timeout)) started=$SECONDS next_report=0
  local id running health all_ready found elapsed pending first_pending
  while ((SECONDS < deadline)); do
    all_ready=1
    found=0
    pending=0
    first_pending=""
    while IFS= read -r id; do
      [[ -n "$id" ]] || continue
      found=1
      running="$(docker inspect -f '{{.State.Running}}' "$id" 2>/dev/null || echo false)"
      [[ "$running" == "true" ]] || continue
      health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$id" 2>/dev/null || true)"
      case "$health" in
        healthy | none) ;;
        unhealthy)
          fail_reason "Compose проект ${project} контейнер ${id} healthcheck не прошёл" "выполнение docker logs ${id} смотрите журнал службы"
          return 1
          ;;
        *)
          all_ready=0
          pending=$((pending + 1))
          [[ -n "$first_pending" ]] || first_pending="контейнер $id（${health:-неизвестно}）"
          ;;
      esac
    done < <(docker ps -a \
      --filter "label=com.docker.compose.project=${project}" --format '{{.ID}}')
    if ((found == 0)); then
      all_ready=0
      pending=1
      first_pending="Контейнеры проекта ещё не найдены"
    fi
    if ((all_ready == 0)); then
      elapsed=$((SECONDS - started))
      if ((elapsed >= next_report)); then
        log_line "[прогресс] Compose healthcheck проекта：$project · ожидание готовности ${pending}   · ${first_pending:-неизвестно} · ${elapsed}/${timeout}с"
        next_report=$((elapsed + 5))
      fi
    else
      log_line "[готово] Compose healthcheck проекта：$project · $((SECONDS - started))с"
      return 0
    fi
    sleep 1
  done
  return 1
}

# анонимный том（имя не указано、Только volume со случайным номером）На новом сервере данные восстановлены с прежней нумерацией， но 
# Compose не распознаётся，Для нового контейнера создаст пустой anonymous volume。перенести данные в новый том，затем удалить исходный
# том, восстановленный по номеру；иначе эти данные（Например каталог БД, объявленный в образе）Уже потеряно на новом сервере。
compose_transplant_anonymous_volumes() {
  local project="$1" meta cname src dest dst
  for meta in "${BUNDLE_DIR}"/meta/*.inspect.json; do
    [[ -f "$meta" ]] || continue
    [[ "$(jq -r '.[0].Config.Labels["com.docker.compose.project"] // empty' "$meta")" == "$project" ]] || continue
    cname="$(jq -r '.[0].Name | ltrimstr("/")' "$meta")"
    while IFS=$'\t' read -r src dest; do
      [[ "$src" =~ ^[0-9a-f]{64}$ ]] || continue
      docker volume inspect "$src" >/dev/null 2>&1 || continue
      dst="$(docker inspect "$cname" 2>/dev/null | jq -r --arg d "$dest" \
        '.[0].Mounts[]? | select(.Type == "volume" and .Destination == $d) | .Name' | head -n1)"
      [[ -n "$dst" && "$dst" != "$src" ]] || continue
      log_line "анонимный том：${cname}   ${dest} Использовать перенесённые данные"
      dm_quiet docker run --rm --network none -v "${src}:/from:ro" -v "${dst}:/to" alpine:3.20 \
        sh -eu -c 'find /to -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +; cp -a /from/. /to/' || return 1
      dm_quiet docker volume rm "$src" || true
    done < <(jq -r '.[0].Mounts[]? | select(.Type == "volume") | [.Name, .Destination] | @tsv' "$meta")
  done
}
archive_members_safe() {
  # разбирать только метаданные，Не обращаться к цели символьной ссылки。проверка после полного построения таблицы，Избежать зависимости архива от порядка элементов
  # или совпадение путей，Распаковщик пишет дерево целей по symlink。gzip распаковать и просканировать один раз。
  python3 - "$1" "${2:-}" <<'ARCHIVE_PY'
import gzip
import sys
import tarfile
import zlib


def archive_path(raw):
    parts = raw.split("/")
    if raw.startswith("/") or ".." in parts or "\0" in raw:
        raise ValueError("Отклонять абсолютные или выходящие за границы пути членов архива：" + repr(raw))
    return "/".join(part for part in parts if part not in ("", "."))


try:
    prefix = archive_path(sys.argv[2])
    members = {}

    def scoped_path(raw):
        name = archive_path(raw)
        if prefix and name != prefix and not name.startswith(prefix + "/"):
            raise ValueError("Элемент архива выходит за пределы bind-пути：" + repr(raw))
        return name

    with gzip.open(sys.argv[1], "rb") as compressed:
        with tarfile.open(fileobj=compressed, mode="r:") as archive:
            for member in archive:
                name = scoped_path(member.name)
                if member.size < 0:
                    raise ValueError("Длина элемента архива не может быть отрицательной：" + repr(name))
                if member.isdir():
                    kind, target = "dir", ""
                elif member.issym():
                    # абсолютный、внешний、Висячие и даже циклические symlink сохранять как есть；без разыменования ссылки。
                    if not member.linkname or "\0" in member.linkname:
                        raise ValueError("Цель symlink пуста или содержит нулевой байт：" + repr(name))
                    kind, target = "symlink", member.linkname
                elif member.islnk():
                    kind, target = "hardlink", scoped_path(member.linkname)
                elif member.isreg() and member.sparse is None:
                    kind, target = "file", ""
                elif member.isfifo():
                    kind, target = "fifo", ""
                else:
                    raise ValueError("Неподдерживаемый тип элемента архива（устройство или разрежённый формат）：" + repr(name))
                if not name and kind != "dir":
                    raise ValueError("Корень архива должен быть каталогом")
                if name in members and not (kind == members[name][0] == "dir"):
                    raise ValueError("Отклонять дубликаты или членов архива с другим типом：" + repr(name))
                members[name] = (kind, target)
                # Оставить только данные, нужные для проверки безопасности，не кэшировать полностью повторно TarInfo объект。
                archive.members.clear()
            # tar Остановиться на конечном блоке， но  gzip контрольная сумма в конце потока；обязательно дочитать конец。
            # Одновременно отклонять случай, когда после конца блока скрыт ещё один tar или ненулевая запись，устранить неоднозначность парсера。
            compressed.seek(archive.offset)
            while True:
                padding = compressed.read(1024 * 1024)
                if not padding:
                    break
                if padding.strip(b"\0"):
                    raise ValueError("После маркера конца архива есть лишние данные")

    for name in members:
        parent = name.rpartition("/")[0]
        while parent:
            if parent in members and members[parent][0] != "dir":
                raise ValueError("Отклонять запись через symlink или не-каталог：%r（родительский путь：%r）" % (name, parent))
            parent = parent.rpartition("/")[0]

    # Жёсткая ссылка обращается к цели inode，В отличие от symlink, хранящего только целевую строку。
    # Разрешить внутренние цепочки жёстких ссылок，Но в итоге должен указывать на обычный файл внутри того же архива。
    resolved = {name for name, (kind, _) in members.items() if kind == "file"}
    for name, (kind, _) in members.items():
        if kind != "hardlink":
            continue
        current, chain = name, set()
        while current not in resolved:
            if current in chain:
                raise ValueError("отклонить циклические жёсткие ссылки：" + repr(name))
            chain.add(current)
            node = members.get(current)
            if node is None or node[0] != "hardlink":
                raise ValueError("Hard link должен указывать на обычный файл внутри архива：%r -> %r" % (name, current))
            current = node[1]
        resolved.update(chain)

    if prefix and (prefix not in members or members[prefix][0] not in ("dir", "file")):
        raise ValueError("Корень bind-пути должен быть обычным файлом или каталогом：" + repr(prefix))
except (OSError, EOFError, ValueError, tarfile.TarError, zlib.error) as error:
    print("префлайт архива не пройден：%s：%s" % (sys.argv[1], error), file=sys.stderr)
    sys.exit(1)
ARCHIVE_PY
}

archive_normalized_stream() {
  # Только для архива с завершённым структурным префлайтом。Python  и  BusyBox   PAX/GNU заголовка расширения
  # приоритет、size поля различаются；Не отдавать исходный заголовок второму парсеру。использовать один и тот же
  # tarfile Парсер формирует однозначный GNU tar поток，Затем изолированный контейнер сохранит права и владельца。
  python3 - "$1" <<'STREAM_PY'
import copy
import posixpath
import sys
import tarfile

try:
    with tarfile.open(sys.argv[1], "r:gz") as source:
        with tarfile.open(fileobj=sys.stdout.buffer, mode="w|", format=tarfile.GNU_FORMAT,
                          copybufsize=1024 * 1024) as output:
            for original in source:
                member = copy.copy(original)
                member.name = posixpath.normpath(member.name)
                member.pax_headers = {}
                if member.islnk():
                    member.linkname = posixpath.normpath(member.linkname)
                elif not member.issym():
                    # BusyBox будет включать linkname Нулевой обычный файл ошибочно принят за hard link。
                    member.linkname = ""
                if member.isreg():
                    member.type = tarfile.REGTYPE
                    with source.extractfile(original) as payload:
                        output.addfile(member, payload)
                else:
                    member.size = 0
                    output.addfile(member)
                source.members.clear()
except (OSError, EOFError, ValueError, tarfile.TarError) as error:
    print("не удалось прочитать архив：%s" % error, file=sys.stderr)
    sys.exit(1)
STREAM_PY
}
volume_clear_and_extract() {
  local volume="$1" archive_dir="$2" archive_file="$3" prechecked="${4:-0}"
  # Архив из точки восстановления уже проверен до остановки；Локальный пакет отката: сначала проверка, потом очистка volume。
  [[ "$prechecked" == "1" ]] || archive_members_safe "${archive_dir}/${archive_file}" || return 1
  printf 'Очистить и распаковать именованный volume：%s（архив：%s）\n' "$volume" "$archive_file" >&2
  if ! archive_normalized_stream "${archive_dir}/${archive_file}" |
    docker run --rm -i --read-only --network none \
      --security-opt no-new-privileges --cap-drop MKNOD \
      -v "${volume}:/to" \
      alpine:3.20 sh -eu -c '
      find /to -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
      tar -xf - -C /to
    ' sh "$archive_file"; then
    return 1
  fi
  return 0
}

restore_volume_exact() {
  local volume="$1" archive_dir="$2" archive_file="$3" rollback_dir="$4" existed="$5"
  local prechecked="${6:-0}"
  local rollback_file="rollback_${volume}.tgz"
  [[ "$prechecked" == "1" ]] || archive_members_safe "${archive_dir}/${archive_file}" || return 1
  mkdir -p "$rollback_dir"
  if ((existed == 1)); then
    printf 'Сначала резервная копия прежних volume на новом сервере：%s\n' "$volume" >&2
    if ! docker run --rm \
      -v "${volume}:/from:ro" \
      -v "${rollback_dir}:/rollback" \
      alpine:3.20 sh -eu -c 'tar -czf "/rollback/$1" -C /from .' sh "$rollback_file"; then
      return 1
    fi
  fi

  # Write-ahead：Перед очисткой volume — сохранить запись отката。даже если после этого получить TERM，EXIT trap
  # Также понятно, что volume нужно восстановить；При сбое записи лога целевые данные ещё не изменены。
  if [[ -n "${RESTORE_TRANSACTION_DIR:-}" ]]; then
    printf '%s\t%s\t%s\n' "$volume" "$existed" "${rollback_dir}/${rollback_file}" \
      >>"${RESTORE_TRANSACTION_DIR}/volumes.tsv" || return 1
  fi

  if volume_clear_and_extract "$volume" "$archive_dir" "$archive_file" 1; then
    if [[ -z "${RESTORE_TRANSACTION_DIR:-}" ]]; then
      rm -f "${rollback_dir}/${rollback_file}"
    fi
    return 0
  fi

  warn " том данных ${volume} восстановление не удалось，Восстанавливаются исходные данные"
  if [[ -n "${RESTORE_TRANSACTION_DIR:-}" ]]; then
    # Глобальная транзакция держит пакет отката；не удалять заранее，Единый откат обрабатывает в фиксированном порядке。
    return 1
  fi
  if ((existed == 1)); then
    volume_clear_and_extract "$volume" "$rollback_dir" "$rollback_file" 0 || return 1
    rm -f "${rollback_dir}/${rollback_file}"
  else
    dm_quiet docker volume rm "$volume" || true
  fi
  return 1
}

restore_data_with_diagnostics() {
  # RESTORE_ACTIVE_DATA_LOG должна быть глобальной переменной：bash 4.0/4.1 внутри функции exit сначала при
  # отменить local затем выполнить EXIT trap，trap Путь к логу будет недоступен。
  local label="$1" logfile rc
  shift
  # когда есть журнал работы，Вывод операций с данными дописывать напрямую；Причину сбоя описывает вызывающая сторона。
  if [[ -n "${DM_LOG_FILE:-}" ]]; then
    log_line "старт：${label}"
    RESTORE_ACTIVE_DATA_LOG="$DM_LOG_FILE"
    if "$@" >>"$DM_LOG_FILE" 2>&1; then
      RESTORE_ACTIVE_DATA_LOG=""
      return 0
    else
      rc=$?
    fi
    RESTORE_ACTIVE_DATA_LOG=""
    log_line "сбой：${label}（код выхода ${rc}）"
    return "$rc"
  fi
  # Лог рядом с пакетом миграции，Не смешивать с контрольным списком внутри пакета，И не удаляется вместе с точкой отката транзакции。
  # mktemp + umask 077 Чтобы не перезаписать существующие пути и не раскрыть файлы БД。
  logfile="$(mktemp "${BUNDLE_DIR}/../docker-migrate-data.XXXXXX")" || {
    warn "Не удалось создать диагностический лог восстановления，ещё не выполнено：$label"
    return 1
  }
  RESTORE_ACTIVE_DATA_LOG="$logfile"
  if "$@" >"$logfile" 2>&1; then
    RESTORE_ACTIVE_DATA_LOG=""
    rm -f "$logfile" || true
    return 0
  else
    rc=$?
  fi
  RESTORE_ACTIVE_DATA_LOG=""
  printf '\n[подробности ошибки] %s（код выхода：%s）\n' "$label" "$rc" >&2
  tail -n 20 "$logfile" >&2
  printf 'подробный журнал：%s\n' "$logfile" >&2
  return "$rc"
} 202>&1 203>&2

restore_diagnostic_output() {
  # При получении сигнала во время работы с данными，EXIT trap Всё ещё внутри перенаправления лога。вернуться к состоянию до вызова
  # вывод，Чтобы в ручном режиме восстановления тоже были видны прогресс отката и итог。
  if [[ -n "${RESTORE_ACTIVE_DATA_LOG:-}" ]]; then
    exec 1>&202 2>&203
    [[ "$RESTORE_ACTIVE_DATA_LOG" == "${DM_LOG_FILE:-}" ]] ||
      printf 'подробный журнал：%s\n' "$RESTORE_ACTIVE_DATA_LOG" >&2
  fi
}

root_exec() {
  if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    sudo -n "$@"
  else
    "$@"
  fi
}

restore_bind_exact() {
  local host="$1" archive="$2" prechecked="${3:-0}"
  local parent base stage old staged had_old=0
  [[ "$host" == /* && "$host" != "/" ]] || return 1
  [[ "$prechecked" == "1" ]] || archive_members_safe "$archive" "${host#/}" || return 1
  parent="$(dirname "$host")"
  base="$(basename "$host")"
  stage="${parent}/.${base}.docker-migrate-stage-$$"
  old="${parent}/.${base}.docker-migrate-old-$$"

  root_exec mkdir -p "$parent" || return 1
  root_exec rm -rf "$stage" "$old" || return 1
  root_exec mkdir -p "$stage" || return 1
  # Структурный префлайт: члены не должны писать через symlink；только цель staging записываемый，корень контейнера только для чтения。
  printf 'распаковать bind-каталог：%s（архив：%s）\n' "$host" "$archive" >&2
  if ! archive_normalized_stream "$archive" |
    docker run --rm -i --read-only --network none \
      --security-opt no-new-privileges --cap-drop MKNOD \
      -v "${stage}:/stage" \
      alpine:3.20 tar -C /stage -xf -; then
    root_exec rm -rf "$stage" || true
    return 1
  fi
  staged="${stage}/${host#/}"
  if ! root_exec test -e "$staged" && ! root_exec test -L "$staged"; then
    warn "В архиве нет bind-каталога：$host"
    root_exec rm -rf "$stage" || true
    return 1
  fi
  # bind если корень — ссылка，переместить из staging После этого относительная семантика изменится；Отклонить такую неоднозначную структуру。
  if root_exec test -L "$staged"; then
    warn "Отклонять symlink в качестве корня bind-каталога：$host"
    root_exec rm -rf "$stage" || true
    return 1
  fi
  if root_exec test -e "$host" || root_exec test -L "$host"; then
    had_old=1
  fi
  # Write-ahead：rename Перед старым путём запомнить его позицию。откат будет old существует ли
  # определение rename уже произошло ли，поэтому“Записано в лог, изменений пока нет”тоже безопасное состояние。
  if [[ -n "${RESTORE_TRANSACTION_DIR:-}" ]]; then
    printf '%s\t%s\t%s\n' "$host" "$had_old" "$old" \
      >>"${RESTORE_TRANSACTION_DIR}/binds.tsv" || {
      root_exec rm -rf "$stage" || true
      return 1
    }
  fi
  if ((had_old == 1)); then
    root_exec mv "$host" "$old" || {
      root_exec rm -rf "$stage" || true
      return 1
    }
  fi
  if ! root_exec mv "$staged" "$host"; then
    if ((had_old == 1)); then root_exec mv "$old" "$host" || true; fi
    root_exec rm -rf "$stage" || true
    return 1
  fi
  root_exec rm -rf "$stage" || true
  if [[ -z "${RESTORE_TRANSACTION_DIR:-}" && $had_old -eq 1 ]]; then
    root_exec rm -rf "$old" || true
  fi
}

# исходная сторона bind если это симлинк，Данные восстановлены по реальному пути；Восстановить ту же ссылку по исходному пути，
# Чтобы контейнер видел данные по прежнему mount。Новую ссылку зарегистрировать в binds.tsv，удалить при откате。
restore_bind_link() {
  local link="$1" host="$2" current
  [[ -n "$link" ]] || return 0
  if root_exec test -L "$link"; then
    current="$(root_exec readlink "$link" 2>/dev/null || true)"
    [[ "$current" != "$host" ]] || return 0
    current="$(root_exec readlink -f "$link" 2>/dev/null || true)"
    [[ -z "$current" || "$current" != "$(root_exec readlink -f "$host" 2>/dev/null || true)" ]] ||
      return 0
    warn " На новом сервере уже есть одноимённый symlink ${link}，но он указывает на ${current:-неизвестно}（должен указывать на ${host}）"
    return 1
  fi
  if root_exec test -e "$link"; then
    warn " на новом сервере ${link} Уже существует и не является символьной ссылкой，Нельзя направить на перенесённый каталог ${host}"
    return 1
  fi
  if [[ -n "${RESTORE_TRANSACTION_DIR:-}" ]]; then
    printf '%s\t0\t\n' "$link" >>"${RESTORE_TRANSACTION_DIR}/binds.tsv" || return 1
  fi
  root_exec mkdir -p "$(dirname "$link")" || return 1
  root_exec ln -s "$host" "$link"
}

# Тома и каталоги, занятые проектами или контейнерами, пропущенными по выбору на префлайте（каждая строка“volume<TAB>имя”
#  или “bind<TAB>путь”）。Общие с другими контейнерами данные восстанавливаются как обычно。
restore_skipped_mounts() {
  decisions_present || return 0
  jq -rs --slurpfile d "$DM_RESTORE_DECISIONS" '
    ($d[0].skip_projects // []) as $sp | ($d[0].skip_containers // []) as $sc |
    [.[] | .[0] | {
      skipped: ((($sp | index(.Config.Labels["com.docker.compose.project"] // "")) != null) or
        (($sc | index(.Name | ltrimstr("/"))) != null)),
      mounts: [.Mounts[]? | if .Type == "volume" then "volume\t\(.Name)"
        elif .Type == "bind" then "bind\t\(.Source)" else empty end]
    }] as $all |
    (([$all[] | select(.skipped) | .mounts[]] | unique) -
     ([$all[] | select(.skipped | not) | .mounts[]] | unique))[]
  ' meta/*.inspect.json 2>/dev/null || true
}

restore_mount_skipped() {
  [[ -n "${RESTORE_SKIPPED_MOUNTS:-}" ]] || return 1
  grep -Fxq -- "$1"$'\t'"$2" <<<"$RESTORE_SKIPPED_MOUNTS"
}
compose_networks_from_meta_all() {
  [[ -d meta ]] || return 0
  local f proj
  for f in meta/*.inspect.json; do
    [[ -f "$f" ]] || continue
    proj="$(jq -r '.[0].Config.Labels["com.docker.compose.project"] // empty' "$f" 2>/dev/null || true)"
    [[ -n "$proj" ]] || continue
    # только manifest.projects фактически по Compose Пропуск только для восстановленного проекта [E]；один контейнер
    # Compose Восстановление как отдельные контейнеры，Его пользовательская сеть по-прежнему обязательна [E] точное создание。
    jq -e --arg project "$proj" 'any(.projects[]?; .name == $project)' \
      "${BUNDLE_DIR}/manifest.json" >/dev/null 2>&1 || continue
    jq -r '.[0].NetworkSettings.Networks | keys[]?' "$f" 2>/dev/null || true
  done | awk '!/^(bridge|host|none)$/' | sort -u
}

compose_networks_from_meta_for_project() {
  local project="$1"
  [[ -d meta ]] || return 0
  local f proj
  for f in meta/*.inspect.json; do
    [[ -f "$f" ]] || continue
    proj="$(jq -r '.[0].Config.Labels["com.docker.compose.project"] // empty' "$f" 2>/dev/null || true)"
    [[ "$proj" == "$project" ]] || continue
    jq -r '.[0].NetworkSettings.Networks | keys[]?' "$f" 2>/dev/null || true
  done | awk '!/^(bridge|host|none)$/' | sort -u
}

compose_cleanup_conflicting_network() {
  local project="$1" network_name="$2"
  [[ -n "$network_name" ]] || return 0
  if ! docker network inspect "$network_name" >/dev/null 2>&1; then
    return 0
  fi
  local proj_label net_label
  proj_label="$(docker network inspect -f '{{ index .Labels "com.docker.compose.project" }}' "$network_name" 2>/dev/null || true)"
  net_label="$(docker network inspect -f '{{ index .Labels "com.docker.compose.network" }}' "$network_name" 2>/dev/null || true)"
  # Только если сеть относится к текущему проекту（ есть  project label и совпадать）удаление разрешено только когда
  # пусто proj_label означает не- compose сеть（Создать вручную или внешний общий доступ），пропустить удаление
  if [[ -n "$proj_label" && -n "$net_label" && "$proj_label" == "$project" ]]; then
    if dm_quiet docker network rm "$network_name"; then
      log_line "старая сеть очищена：$network_name"
    else
      warn " · не удаётся очистить сеть：$network_name（возможно всё ещё занято）"
    fi
  fi
}

compose_network_records() {
  local project="$1"
  shift
  local tmp_cfg=""
  if command -v mktemp >/dev/null 2>&1; then
    tmp_cfg="$(mktemp)"
  else
    tmp_cfg="/tmp/docker_migrate_compose_config_$$.json"
    : >"$tmp_cfg"
  fi

  if compose_run "$@" config --format json >"$tmp_cfg" 2>/dev/null; then
    jq -r '
      .name as $project |
      ((.networks // {"default": {}}) | to_entries[]) |
      [(.value.name // "\($project)_\(.key)"), ((.value.external // false) | tostring)] | @tsv
    ' "$tmp_cfg"
    rm -f "$tmp_cfg" 2>/dev/null || true
    return 0
  fi
  rm -f "$tmp_cfg" 2>/dev/null || true

  while IFS= read -r net; do
    [[ -n "$net" ]] || continue
    if [[ "$net" == "${project}_"* ]]; then
      printf '%s\tfalse\n' "$net"
    else
      printf '%s\tunknown\n' "$net"
    fi
  done < <(compose_networks_from_meta_for_project "$project")
}

compose_prepare_networks() {
  local project="$1"
  shift
  local seen=0 net external network_row
  while IFS=$'\t' read -r net external; do
    [[ -n "$net" ]] || continue
    seen=1
    case "$external" in
      true)
        network_row="$(jq -c --arg name "$net" '.networks[]? | select(.name == $name)' \
          "${BUNDLE_DIR}/manifest.json" | head -n1)"
        if [[ -n "$network_row" ]]; then
          if ! docker network inspect "$net" >/dev/null 2>&1; then
            warn " · Обнаружено отсутствие внешней сети，создать по записям миграции：$net"
          fi
          create_network_from_record "$network_row" || {
            warn " · Внешнюю сеть нельзя подготовить по записям миграции：$net"
            return 1
          }
        elif ! docker network inspect "$net" >/dev/null 2>&1; then
          warn " · Внешняя сеть отсутствует и в пакете нет её конфигурации，Отказ создавать сеть по умолчанию с ошибкой：$net"
          return 1
        else
          warn " · В пакете миграции нет сетей ${net} настройки，Использовать уже существующую сеть на новом сервере"
        fi
        ;;
      false)
        compose_cleanup_conflicting_network "$project" "$net"
        ;;
      *)
        if [[ "$net" == "${project}_"* ]]; then
          compose_cleanup_conflicting_network "$project" "$net"
        fi
        ;;
    esac
  done < <(compose_network_records "$project" "$@")

  if ((seen == 0)); then
    while IFS= read -r net; do
      [[ -n "$net" ]] || continue
      if [[ "$net" == "${project}_"* ]]; then
        compose_cleanup_conflicting_network "$project" "$net"
      fi
    done < <(compose_networks_from_meta_for_project "$project")
  fi
}

create_network_from_record() {
  local row="$1"
  local name driver desired_core actual_core desired_labels actual_labels cfg subnet ip_range gateway
  local ipam_driver pair
  local -a create_args option_pairs label_pairs ipam_option_pairs aux_pairs
  name="$(jq -r '.name' <<<"$row")"
  driver="$(jq -r '.driver // "bridge"' <<<"$row")"
  [[ -n "$name" && "$name" != "null" ]] || return 1
  # На префлайте выбрано использовать уже существующую на новом сервере сеть с тем же именем。
  if decision_listed reuse_network "$name" && docker network inspect "$name" >/dev/null 2>&1; then
    log_line "По выбору префлайта — использовать существующую сеть：$name"
    return 0
  fi

  desired_core="$(jq -cS '{
    driver: (.driver // "bridge"),
    internal: (.internal // false),
    attachable: (.attachable // false),
    enable_ipv6: (.enable_ipv6 // false),
    options: (.options // {}),
    ipam: {
      driver: (.ipam.driver // "default"),
      options: (.ipam.options // {}),
      config: (.ipam.config // [])
    }
  }' <<<"$row")"

  if docker network inspect "$name" >/dev/null 2>&1; then
    actual_core="$(docker network inspect "$name" | jq -cS '.[0] | {
      driver: (.Driver // "bridge"),
      internal: (.Internal // false),
      attachable: (.Attachable // false),
      enable_ipv6: (.EnableIPv6 // false),
      options: (.Options // {}),
      ipam: {
        driver: (.IPAM.Driver // "default"),
        options: (.IPAM.Options // {}),
        config: (.IPAM.Config // [])
      }
    }')"
    if [[ "$actual_core" != "$desired_core" ]]; then
      warn " Уже есть сеть с тем же именем, но другой конфигурацией：$name；Чтобы не отключить другие контейнеры，не удалять автоматически。"
      return 1
    fi
    desired_labels="$(jq -cS '.labels // {}' <<<"$row")"
    actual_labels="$(docker network inspect "$name" | jq -cS '.[0].Labels // {}')"
    if [[ "$actual_labels" != "$desired_labels" ]]; then
      warn " сеть ${name} уже существует，Отличаются только метки и старый сервер，использовать напрямую，без изменений"
    fi
    return 0
  fi

  create_args=(docker network create --driver "$driver")
  [[ "$(jq -r '.internal // false' <<<"$row")" != "true" ]] || create_args+=(--internal)
  [[ "$(jq -r '.attachable // false' <<<"$row")" != "true" ]] || create_args+=(--attachable)
  [[ "$(jq -r '.enable_ipv6 // false' <<<"$row")" != "true" ]] || create_args+=(--ipv6)
  ipam_driver="$(jq -r '.ipam.driver // "default"' <<<"$row")"
  [[ "$ipam_driver" == "default" ]] || create_args+=(--ipam-driver "$ipam_driver")

  mapfile -t option_pairs < <(jq -r '.options // {} | to_entries[]? | "\(.key)=\(.value)"' <<<"$row")
  for pair in "${option_pairs[@]}"; do create_args+=(--opt "$pair"); done
  mapfile -t label_pairs < <(jq -r '.labels // {} | to_entries[]? | "\(.key)=\(.value)"' <<<"$row")
  for pair in "${label_pairs[@]}"; do create_args+=(--label "$pair"); done
  mapfile -t ipam_option_pairs < <(jq -r '.ipam.options // {} | to_entries[]? | "\(.key)=\(.value)"' <<<"$row")
  for pair in "${ipam_option_pairs[@]}"; do create_args+=(--ipam-opt "$pair"); done

  while IFS= read -r cfg; do
    [[ -n "$cfg" ]] || continue
    # В предпроверке перед миграцией выбрано Docker автовыбор подсети。
    decision_listed auto_subnet "$name" && break
    subnet="$(jq -r '.Subnet // empty' <<<"$cfg")"
    ip_range="$(jq -r '.IPRange // empty' <<<"$cfg")"
    gateway="$(jq -r '.Gateway // empty' <<<"$cfg")"
    [[ -z "$subnet" ]] || create_args+=(--subnet "$subnet")
    [[ -z "$ip_range" ]] || create_args+=(--ip-range "$ip_range")
    [[ -z "$gateway" ]] || create_args+=(--gateway "$gateway")
    mapfile -t aux_pairs < <(jq -r '.AuxiliaryAddresses // {} | to_entries[]? | "\(.key)=\(.value)"' <<<"$cfg")
    for pair in "${aux_pairs[@]}"; do create_args+=(--aux-address "$pair"); done
  done < <(jq -c '.ipam.config[]?' <<<"$row")
  create_args+=("$name")

  dm_quiet "${create_args[@]}"
}
transaction_path_is_safe() {
  local path="$1"
  [[ "$path" == /* && "$path" != "/" ]] || return 1
  case "$path" in *'/../'* | */..) return 1 ;; esac
}

transaction_acquire_lock() {
  local rollback_base="$1" owner_host owner_pid
  RESTORE_LOCK_FILE="${rollback_base}/migration.lock"
  RESTORE_LOCK_DIR="${RESTORE_LOCK_FILE}.d"
  if command -v flock >/dev/null 2>&1; then
    RESTORE_LOCK_METHOD="flock"
    exec 201>"$RESTORE_LOCK_FILE" || return 1
    if ! flock -n 201 2>/dev/null; then
      exec 201>&-
      RESTORE_LOCK_METHOD=""
      warn "Выполняется другая задача восстановления，Дождитесь завершения и повторите。"
      return 1
    fi
    return 0
  fi

  RESTORE_LOCK_METHOD="mkdir"
  if ! mkdir "$RESTORE_LOCK_DIR" 2>/dev/null; then
    if [[ -f "${RESTORE_LOCK_DIR}/owner" ]]; then
      IFS=$'\t' read -r owner_host owner_pid <"${RESTORE_LOCK_DIR}/owner" || true
      if [[ "$owner_host" == "$(hostname)" && "$owner_pid" =~ ^[0-9]+$ ]] &&
        ! kill -0 "$owner_pid" 2>/dev/null; then
        rm -f "${RESTORE_LOCK_DIR}/owner" 2>/dev/null || true
        rmdir "$RESTORE_LOCK_DIR" 2>/dev/null || true
      fi
    fi
    if ! mkdir "$RESTORE_LOCK_DIR" 2>/dev/null; then
      RESTORE_LOCK_METHOD=""
      warn "Выполняется другая задача восстановления，Дождитесь завершения и повторите。"
      return 1
    fi
  fi
  if ! printf '%s\t%s\n' "$(hostname)" "$$" >"${RESTORE_LOCK_DIR}/owner"; then
    rm -f "${RESTORE_LOCK_DIR}/owner" 2>/dev/null || true
    rmdir "$RESTORE_LOCK_DIR" 2>/dev/null || true
    RESTORE_LOCK_METHOD=""
    return 1
  fi
}

transaction_release_lock() {
  case "${RESTORE_LOCK_METHOD:-}" in
    flock)
      flock -u 201 2>/dev/null || true
      { exec 201>&-; } 2>/dev/null || true
      ;;
    mkdir)
      rm -f "${RESTORE_LOCK_DIR}/owner" 2>/dev/null || true
      rmdir "$RESTORE_LOCK_DIR" 2>/dev/null || true
      ;;
  esac
  RESTORE_LOCK_METHOD=""
}

transaction_base64_encode() {
  printf '%s' "$1" | base64 | tr -d '\r\n'
}

transaction_base64_decode() {
  if [[ "$(uname -s)" == "Darwin" ]]; then
    printf '%s' "$1" | base64 -D
  else
    printf '%s' "$1" | base64 -d
  fi
}

transaction_preserve_file() {
  local destination="$1" encoded index backup existed=0
  transaction_path_is_safe "$destination" || return 1
  encoded="$(transaction_base64_encode "$destination")" || return 1
  if [[ -n "${PRESERVED_TRANSACTION_FILES[$encoded]:-}" ]]; then
    return 0
  fi
  PRESERVED_TRANSACTION_FILES["$encoded"]=1
  index="$(wc -l <"${RESTORE_TRANSACTION_DIR}/files.tsv" | tr -d ' ')"
  backup="${RESTORE_TRANSACTION_DIR}/file_backups/${index}"
  if root_exec test -e "$destination" || root_exec test -L "$destination"; then
    root_exec cp -a "$destination" "$backup" || return 1
    existed=1
  fi
  printf '%s\t%s\t%s\n' "$encoded" "$existed" "$backup" \
    >>"${RESTORE_TRANSACTION_DIR}/files.tsv"
}

transaction_install_file() {
  local source="$1" destination="$2"
  [[ -f "$source" ]] || return 1
  transaction_preserve_file "$destination" || return 1
  if root_exec test -e "$destination" || root_exec test -L "$destination"; then
    root_exec rm -rf "$destination" || return 1
  fi
  root_exec mkdir -p "$(dirname "$destination")" || return 1
  root_exec cp -a "$source" "$destination"
}

transaction_install_tree() {
  local source="$1" destination="$2" file rel
  [[ -d "$source" ]] || return 1
  transaction_path_is_safe "${destination}/.docker-migrate-path-check" || return 1
  while IFS= read -r -d '' file; do
    rel="${file#"${source}/"}"
    transaction_install_file "$file" "${destination}/${rel}" || return 1
  done < <(find "$source" -type f -print0)
}

transaction_restore_files() {
  local encoded existed backup destination rc=0 i
  local -a records=()
  [[ -f "${RESTORE_TRANSACTION_DIR}/files.tsv" ]] || return 0
  mapfile -t records <"${RESTORE_TRANSACTION_DIR}/files.tsv"
  for ((i = ${#records[@]} - 1; i >= 0; i--)); do
    IFS=$'\t' read -r encoded existed backup <<<"${records[$i]}"
    destination="$(transaction_base64_decode "$encoded")" || {
      rc=1
      continue
    }
    transaction_path_is_safe "$destination" || {
      rc=1
      continue
    }
    if root_exec test -e "$destination" || root_exec test -L "$destination"; then
      root_exec rm -rf "$destination" || {
        rc=1
        continue
      }
    fi
    if [[ "$existed" == "1" ]]; then
      root_exec mkdir -p "$(dirname "$destination")" || {
        rc=1
        continue
      }
      if ! root_exec cp -a "$backup" "$destination"; then
        warn " · Compose Сбой отката файла конфигурации：$destination"
        rc=1
      fi
    fi
  done
  return "$rc"
}

transaction_normalize_path() {
  local path="$1" probe component suffix="" resolved parent base component_i last_index
  [[ -n "$path" ]] || return 1
  [[ "$path" == /* ]] || path="${PWD}/${path}"
  while [[ "$path" != "/" && "$path" == */ ]]; do path="${path%/}"; done

  # macOS realpath нет GNU -m。Сначала подняться к ближайшему существующему предку，обычным способом
  # realpath/readlink/pwd -P разбор symlink，Снова дописать несуществующий хвост и нормализовать лексически。
  probe="$path"
  while [[ ! -e "$probe" && ! -L "$probe" ]]; do
    [[ "$probe" != "/" ]] || break
    component="${probe##*/}"
    suffix="${component}${suffix:+/${suffix}}"
    probe="${probe%/*}"
    [[ -n "$probe" ]] || probe="/"
  done

  resolved=""
  if command -v realpath >/dev/null 2>&1; then
    resolved="$(realpath "$probe" 2>/dev/null || true)"
  fi
  if [[ -z "$resolved" ]] && command -v readlink >/dev/null 2>&1; then
    resolved="$(readlink -f "$probe" 2>/dev/null || true)"
  fi
  if [[ -z "$resolved" ]]; then
    if [[ -d "$probe" ]]; then
      resolved="$(cd -P "$probe" 2>/dev/null && pwd -P)" || return 1
    elif [[ -e "$probe" && ! -L "$probe" ]]; then
      parent="$(dirname "$probe")"
      base="$(basename "$probe")"
      parent="$(cd -P "$parent" 2>/dev/null && pwd -P)" || return 1
      resolved="${parent}/${base}"
    else
      # нельзя надёжно разобрать broken symlink обязательно при fail closed，Нельзя откатываться к легко обходимому сравнению строк。
      return 1
    fi
  fi

  path="${resolved}${suffix:+/${suffix}}"
  local -a components=() normalized=()
  IFS='/' read -r -a components <<<"$path"
  for component in "${components[@]}"; do
    case "$component" in
      "" | .) ;;
      ..)
        if ((${#normalized[@]} > 0)); then
          last_index=$((${#normalized[@]} - 1))
          unset "normalized[$last_index]"
        fi
        ;;
      *) normalized+=("$component") ;;
    esac
  done
  if ((${#normalized[@]} == 0)); then
    printf '/\n'
  else
    printf '/%s' "${normalized[0]}"
    for ((component_i = 1; component_i < ${#normalized[@]}; component_i++)); do
      printf '/%s' "${normalized[$component_i]}"
    done
    printf '\n'
  fi
}

transaction_internal_paths_are_safe() {
  local rollback_base lock_base host normalized_host label protected normalized_protected protected_i
  rollback_base="${RESTORE_ROLLBACK_BASE:-${HOME:-${BUNDLE_DIR}}/.docker_migrate_rollback}"
  lock_base="${RESTORE_LOCK_BASE:-${HOME:-${BUNDLE_DIR}}/.docker_migrate_locks}"
  local -a protected_paths=(
    "каталог с пакетом миграции" "$BUNDLE_DIR"
    "восстановить каталог материалов" "$rollback_base"
    "каталог файлов блокировки" "$lock_base"
  )
  if [[ -n "${RESTORE_SESSION_DIR:-}" ]]; then
    protected_paths+=("каталог загрузки" "$RESTORE_SESSION_DIR")
  fi

  while IFS= read -r host; do
    [[ -n "$host" ]] || continue
    bind_path_is_system "$host" && continue
    normalized_host="$(transaction_normalize_path "$host")" || return 1
    for ((protected_i = 0; protected_i < ${#protected_paths[@]}; protected_i += 2)); do
      label="${protected_paths[$protected_i]}"
      protected="${protected_paths[$((protected_i + 1))]}"
      normalized_protected="$(transaction_normalize_path "$protected")" || return 1
      if mount_paths_overlap "$normalized_host" "$normalized_protected"; then
        warn "bind-каталог ${host}  и ${label}перекрытие，чтобы не перезаписать，Остановлено до изменения данных"
        warn "перекрывающиеся позиции：$normalized_protected"
        warn "пожалуйста, укажите RESTORE_BASE、RESTORE_ROLLBACK_BASE、RESTORE_LOCK_BASE Укажите вне этого каталога и повторите。"
        return 1
      fi
    done
  done < <(jq -r '.binds[] | .host, (.link // empty)' manifest.json)
}
transaction_container_exists() {
  docker container inspect "$1" >/dev/null 2>&1
}

transaction_restore_container_state() {
  local name="$1" state="$2"
  case "$state" in
    running | restarting)
      run_with_activity "Запустить старые контейнеры на целевой стороне：$name" dm_quiet docker start "$name" || return 1
      [[ "$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null || true)" == "true" ]]
      ;;
    paused)
      run_with_activity "Запустить старые контейнеры на целевой стороне：$name" dm_quiet docker start "$name" || return 1
      dm_quiet docker pause "$name"
      ;;
  esac
}

transaction_quiesce_containers() {
  local name state running stop_rc=0 verify_rc=0
  local -a stop_names=()
  (($# > 0)) || return 0

  for name in "$@"; do
    transaction_container_exists "$name" || return 1
    state="$(docker inspect -f '{{.State.Status}}' "$name" 2>/dev/null || true)"
    [[ "$state" != "paused" ]] || dm_quiet docker unpause "$name" || return 1
    case "$state" in
      running | restarting | paused) stop_names+=("$name") ;;
    esac
  done
  ((${#stop_names[@]} > 0)) || return 0

  run_with_activity "Массовая остановка контейнеров на целевой стороне（${#stop_names[@]}  ）" \
    dm_quiet docker stop "${stop_names[@]}" || stop_rc=$?
  for name in "${stop_names[@]}"; do
    if ! running="$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null)" ||
      [[ "$running" != "false" ]]; then
      warn " · Контейнер на целевой стороне не остановился или состояние неясно：$name"
      verify_rc=1
    fi
  done
  ((verify_rc == 0)) || return 1
  if ((stop_rc != 0)); then
    warn " · docker stop вернулась ошибка，Но подтверждена остановка всех целевых контейнеров。"
  fi
  return 0
}

transaction_quiesce_container() {
  transaction_quiesce_containers "$1"
}

transaction_build_quiesce_list() {
  local shared_file="$1" managed_file="$2" output="$3"
  local partial="${output}.partial.$$" rc=0
  rm -f -- "$partial"
  if {
    cut -f1 "$shared_file" || exit 1
    cat "$managed_file" || exit 1
  } | awk 'NF' | sort -u >"$partial"; then
    if mv "$partial" "$output"; then
      return 0
    else
      rc=$?
    fi
  else
    rc=$?
  fi
  rm -f -- "$partial"
  return "$rc"
}

transaction_discard_prepared() {
  local rollback_dir
  [[ -n "$RESTORE_TRANSACTION_DIR" ]] || return 0
  if [[ -d "${RESTORE_TRANSACTION_DIR}/compose" ]]; then
    for rollback_dir in "${RESTORE_TRANSACTION_DIR}"/compose/*; do
      [[ -d "$rollback_dir" ]] || continue
      compose_rollback_image_cleanup "$rollback_dir"
    done
  fi
  rm -rf "$RESTORE_TRANSACTION_DIR"
  RESTORE_TRANSACTION_DIR=""
  export RESTORE_TRANSACTION_DIR
  transaction_release_lock
  trap restore_nontransaction_exit_handler EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
}
transaction_remove_new_services() {
  local project had_old name state backup id rc=0
  if [[ -f "${RESTORE_TRANSACTION_DIR}/standalone.tsv" ]]; then
    while IFS=$'\t' read -r name had_old state; do
      [[ -n "$name" ]] || continue
      backup="$(awk -F '\t' -v name="$name" '$1 == name { print $2; exit }' \
        "${RESTORE_TRANSACTION_DIR}/standalone_backups.tsv")"
      if [[ -n "$backup" ]]; then
        if transaction_container_exists "$backup"; then
          if transaction_container_exists "$name"; then
            dm_quiet docker rm -f "$name" || true
            if transaction_container_exists "$name"; then
              warn " · Контейнеры, созданные в этой сессии ${name} Не удалось остановить и удалить"
              rc=1
            fi
          fi
        elif transaction_container_exists "$name"; then
          # WAL записано, но rename ещё не произошло；сейчас это по-прежнему исходный контейнер，не удалять。
          :
        else
          warn " · контейнер ${name} и его резервная копия не найдены"
          rc=1
        fi
      elif [[ "$had_old" == "0" ]]; then
        dm_quiet docker rm -f "$name" || true
        if transaction_container_exists "$name"; then
          warn " · Контейнеры, созданные в этой сессии ${name} Не удалось остановить и удалить"
          rc=1
        fi
      fi
    done <"${RESTORE_TRANSACTION_DIR}/standalone.tsv"
  fi

  if [[ -f "${RESTORE_TRANSACTION_DIR}/compose.tsv" ]]; then
    while IFS=$'\t' read -r project had_old; do
      [[ -n "$project" ]] || continue
      grep -Fxq "$project" "${RESTORE_TRANSACTION_DIR}/compose_replaced.list" || continue
      while IFS= read -r id; do
        [[ -n "$id" ]] || continue
        dm_quiet docker rm -f "$id" || rc=1
      done < <(docker ps -a --filter "label=com.docker.compose.project=${project}" --format '{{.ID}}')
      if [[ -n "$(docker ps -a --filter "label=com.docker.compose.project=${project}" \
        --format '{{.ID}}')" ]]; then
        warn " · Compose проект ${project} Ещё контейнеры не удалены，Из соображений безопасности старые данные не восстановлены"
        rc=1
      fi
    done <"${RESTORE_TRANSACTION_DIR}/compose.tsv"
  fi
  return "$rc"
}

transaction_restore_volumes() {
  local volume existed rollback_file rc=0 i
  local -a records=()
  [[ -f "${RESTORE_TRANSACTION_DIR}/volumes.tsv" ]] || return 0
  mapfile -t records <"${RESTORE_TRANSACTION_DIR}/volumes.tsv"
  for ((i = ${#records[@]} - 1; i >= 0; i--)); do
    IFS=$'\t' read -r volume existed rollback_file <<<"${records[$i]}"
    [[ -n "$volume" ]] || continue
    if [[ "$existed" == "1" ]]; then
      if ! volume_clear_and_extract "$volume" "$(dirname "$rollback_file")" \
        "$(basename "$rollback_file")" 0; then
        warn " · том данных ${volume} не удалось восстановить"
        rc=1
      fi
    elif docker volume inspect "$volume" >/dev/null 2>&1 && ! dm_quiet docker volume rm "$volume"; then
      warn " · Volume, созданные в этой сессии ${volume} не удалось удалить"
      rc=1
    fi
  done
  return "$rc"
}

transaction_restore_binds() {
  local host had_old old rc=0 i
  local -a records=()
  [[ -f "${RESTORE_TRANSACTION_DIR}/binds.tsv" ]] || return 0
  mapfile -t records <"${RESTORE_TRANSACTION_DIR}/binds.tsv"
  for ((i = ${#records[@]} - 1; i >= 0; i--)); do
    IFS=$'\t' read -r host had_old old <<<"${records[$i]}"
    [[ "$host" == /* && "$host" != "/" ]] || {
      rc=1
      continue
    }
    if [[ "$had_old" == "1" ]]; then
      if root_exec test -e "$old" || root_exec test -L "$old"; then
        if root_exec test -e "$host" || root_exec test -L "$host"; then
          root_exec rm -rf "$host" || {
            warn " · Нельзя убрать bind-путь этой восстановления：$host"
            rc=1
            continue
          }
        fi
      elif root_exec test -e "$host" || root_exec test -L "$host"; then
        # WAL возможно уже записано, но rename ещё не произошло，Или локальная обработка сбоя вернула старый путь。
        continue
      else
        warn " · каталог ${host} и его резервная копия не найдены"
        rc=1
        continue
      fi
      if ! root_exec mv "$old" "$host"; then
        warn " · Сбой отката данных bind-каталога：$host"
        rc=1
      fi
    elif root_exec test -e "$host" || root_exec test -L "$host"; then
      root_exec rm -rf "$host" || {
        warn " · Нельзя убрать новый bind-путь этой восстановления：$host"
        rc=1
      }
    fi
  done
  return "$rc"
}

transaction_restore_standalones() {
  local restore_running="$1" name had_old state backup network_file rc=0 restored_from_backup
  [[ -f "${RESTORE_TRANSACTION_DIR}/standalone.tsv" ]] || return 0
  while IFS=$'\t' read -r name had_old state; do
    [[ -n "$name" ]] || continue
    if [[ "$had_old" == "1" ]]; then
      restored_from_backup=0
      backup="$(awk -F '\t' -v name="$name" '$1 == name { print $2; exit }' \
        "${RESTORE_TRANSACTION_DIR}/standalone_backups.tsv")"
      if [[ -n "$backup" ]] && transaction_container_exists "$backup"; then
        dm_quiet docker rm -f "$name" || true
        if ! rename_container_with_retry "$backup" "$name"; then
          warn " · прежний контейнер ${name} не удалось вернуть исходное имя，теперь называется ${backup}"
          rc=1
          continue
        fi
        restored_from_backup=1
      elif ! transaction_container_exists "$name"; then
        warn " · прежний контейнер ${name} и его резервная копия не найдены"
        rc=1
        continue
      fi
      if ((restored_from_backup == 1)); then
        network_file="${RESTORE_TRANSACTION_DIR}/standalone_networks/${name}.json"
        if ! restore_container_networks "$name" "$network_file"; then
          warn " · Не удалось восстановить старую сеть одного контейнера：$name"
          rc=1
          continue
        fi
      fi
      if [[ "$restore_running" == "1" ]] && ! transaction_restore_container_state "$name" "$state"; then
        warn " · Не удалось восстановить состояние одного старого контейнера：$name ($state)"
        rc=1
      fi
    fi
  done <"${RESTORE_TRANSACTION_DIR}/standalone.tsv"
  return "$rc"
}

transaction_restore_compose() {
  local restore_running="$1" project had_old rollback_dir rc=0
  [[ -f "${RESTORE_TRANSACTION_DIR}/compose.tsv" ]] || return 0
  while IFS=$'\t' read -r project had_old; do
    [[ -n "$project" ]] || continue
    [[ "$had_old" == "1" ]] || continue
    rollback_dir="${RESTORE_TRANSACTION_DIR}/compose/${project}"
    if grep -Fxq "$project" "${RESTORE_TRANSACTION_DIR}/compose_replaced.list"; then
      if ! compose_restore_rollback "$project" "$rollback_dir" "$restore_running"; then
        warn " · Compose проект ${project} не удалось автоматически откатить，материалы отката в：${rollback_dir}"
        rc=1
      fi
    elif ! compose_restore_existing_states "$project" "$rollback_dir" "$restore_running"; then
      warn " · Compose Не удалось восстановить исходное состояние контейнера：$project"
      rc=1
    fi
  done <"${RESTORE_TRANSACTION_DIR}/compose.tsv"
  return "$rc"
}

transaction_restore_shared() {
  local name state rc=0
  [[ -f "${RESTORE_TRANSACTION_DIR}/shared.tsv" ]] || return 0
  while IFS=$'\t' read -r name state; do
    [[ -n "$name" ]] || continue
    if ! transaction_restore_container_state "$name" "$state"; then
      warn " · Не удалось восстановить состояние контейнера с общим mount：$name ($state)"
      rc=1
    fi
  done <"${RESTORE_TRANSACTION_DIR}/shared.tsv"
  return "$rc"
}

transaction_cleanup_artifacts() {
  local preserve_compose="${1:-0}"
  local name backup state project had_old rollback_dir volume existed rollback_file host old image
  local rc=0
  if [[ -f "${RESTORE_TRANSACTION_DIR}/standalone_backups.tsv" ]]; then
    while IFS=$'\t' read -r name backup state; do
      [[ -n "$backup" ]] || continue
      if ! dm_quiet docker rm -f "$backup"; then
        if ! docker info >/dev/null 2>&1 || transaction_container_exists "$backup"; then
          warn " · Старые контейнеры для отката ${backup} не удалось удалить"
          rc=1
        fi
      fi
    done <"${RESTORE_TRANSACTION_DIR}/standalone_backups.tsv"
  fi
  if [[ "$preserve_compose" != "1" && -f "${RESTORE_TRANSACTION_DIR}/compose.tsv" ]]; then
    while IFS=$'\t' read -r project had_old; do
      [[ "$had_old" == "1" ]] || continue
      rollback_dir="${RESTORE_TRANSACTION_DIR}/compose/${project}"
      [[ -f "${rollback_dir}/images.list" ]] || continue
      while IFS= read -r image; do
        [[ -n "$image" ]] || continue
        if ! dm_quiet docker image rm "$image"; then
          if ! docker info >/dev/null 2>&1 ||
            docker image inspect "$image" >/dev/null 2>&1; then
            warn " · невозможно очистить Compose откат образа：$image"
            rc=1
          fi
        fi
      done <"${rollback_dir}/images.list"
    done <"${RESTORE_TRANSACTION_DIR}/compose.tsv"
  fi
  if [[ -f "${RESTORE_TRANSACTION_DIR}/volumes.tsv" ]]; then
    while IFS=$'\t' read -r volume existed rollback_file; do
      [[ "$existed" == "1" ]] || continue
      if ! rm -f "$rollback_file"; then
        warn " · Не удалось очистить пакет отката именованного volume：$rollback_file"
        rc=1
      fi
    done <"${RESTORE_TRANSACTION_DIR}/volumes.tsv"
  fi
  if [[ -f "${RESTORE_TRANSACTION_DIR}/binds.tsv" ]]; then
    while IFS=$'\t' read -r host had_old old; do
      [[ "$had_old" == "1" ]] || continue
      if ! root_exec rm -rf "$old"; then
        warn " · Старые каталоги для отката ${old} не удалось удалить"
        rc=1
      fi
    done <"${RESTORE_TRANSACTION_DIR}/binds.tsv"
  fi
  if ! root_exec rm -rf "${RESTORE_TRANSACTION_DIR}/file_backups"; then
    warn " · Временный файл резервной копии не удалён：${RESTORE_TRANSACTION_DIR}/file_backups"
    rc=1
  fi

  # При сбое очистки сохранить все списки транзакций。после фиксации EXIT handler Этот каталог будет отмечен как
  # FAILED_POST_COMMIT материалы, ожидающие очистки，Чтобы найти ещё не удалённые точки отката。
  return "$rc"
}

transaction_rollback() {
  local name state project had_old services_quiet=1 data_ok=1 rc=0 preserve_compose=0
  ((TRANSACTION_ACTIVE == 1)) || return 0
  warn "восстановление не удалось，Восстанавливаем службы и данные к состоянию до восстановления……"

  # Если на этапе commit не удалось перезапустить общего писателя，Сначала снова заглушить уже запущенных писателей。
  if [[ -f "${RESTORE_TRANSACTION_DIR}/shared.tsv" ]]; then
    while IFS=$'\t' read -r name state; do
      [[ -n "$name" ]] || continue
      transaction_quiesce_container "$name" >/dev/null || true
    done <"${RESTORE_TRANSACTION_DIR}/shared.tsv"
  fi

  run_with_activity "автооткат：Остановить и удалить новые сервисы этой сессии" \
    transaction_remove_new_services || services_quiet=0
  if ((services_quiet == 1)); then
    # Целевой файл записывается последним、Но может находиться в уже заменённом bind внутри；Откат строго в обратном порядке изменений，
    # Сначала отменить перезапись одного файла，затем вернуть целиком bind，финальное восстановление volume。
    run_with_activity "автооткат：Восстановить заменённые файлы конфигурации" \
      transaction_restore_files || data_ok=0
    run_with_activity "автооткат：Восстановить данные bind-каталога" \
      transaction_restore_binds || data_ok=0
    run_with_activity "автооткат：восстановить данные именованного тома" \
      transaction_restore_volumes || data_ok=0
    ((data_ok == 1)) || rc=1

    say "[прогресс] автооткат：восстановить старое Compose проект"
    transaction_restore_compose "$data_ok" || rc=1
    say "[прогресс] автооткат：восстановить старый отдельный контейнер"
    transaction_restore_standalones "$data_ok" || rc=1
    if ((data_ok == 1)); then
      say "[прогресс] автооткат：Восстановить писателей общего mount"
      transaction_restore_shared || rc=1
    else
      warn "откат данных неполный，Старые службы и общие писатели остаются остановленными，Обработайте вручную по каталогу отката。"
    fi
  else
    rc=1
    data_ok=0
    warn "Не все только что запущенные контейнеры остановились，Из соображений безопасности старые данные не восстановлены，Все материалы восстановления сохранены，обработайте вручную。"
  fi

  if ((rc == 0)); then
    while IFS=$'\t' read -r project had_old; do
      if [[ "$had_old" == "1" ]] &&
        grep -Fxq "$project" "${RESTORE_TRANSACTION_DIR}/compose_replaced.list"; then
        preserve_compose=1
        break
      fi
    done <"${RESTORE_TRANSACTION_DIR}/compose.tsv"
    if ((preserve_compose == 1)); then
      # Compose Запишет в контейнер фактический путь к конфигу labels。Контейнеры после отката всё ещё ссылаются сюда
      # config.yml/images.yml，Поэтому сохраняются эти небольшие файлы，Только так следующая миграция снова создаст точку отката。
      if ! transaction_cleanup_artifacts 1; then
        warn "Часть материалов восстановления не очищена，сохранено в：$RESTORE_TRANSACTION_DIR"
      fi
      warn "Исходные службы и данные на новом сервере полностью восстановлены。"
      warn "Compose Конфигурацию отката нужно сохранить вместе со старыми контейнерами：$RESTORE_TRANSACTION_DIR"
    else
      if transaction_cleanup_artifacts; then
        rm -rf "$RESTORE_TRANSACTION_DIR" ||
          warn "Откат к состоянию до восстановления，Но временную папку удалить не удалось：$RESTORE_TRANSACTION_DIR"
      else
        warn "откат завершён，Но часть ненужных материалов отката не очищена：$RESTORE_TRANSACTION_DIR"
      fi
      warn "Исходные службы и данные на новом сервере полностью восстановлены。"
    fi
  else
    warn "автооткат завершился не полностью，каталог отката сохранён：$RESTORE_TRANSACTION_DIR"
  fi
  TRANSACTION_ACTIVE=0
  transaction_release_lock
  return "$rc"
}

transaction_exit_handler() {
  local original_rc=$? exit_rc rollback_rc=0 rollback_dir="${RESTORE_TRANSACTION_DIR:-}" status
  exit_rc=$original_rc
  trap - EXIT INT TERM
  restore_diagnostic_output

  # RESTORE_COMMIT_STARTED Единственная необратимая точка commit。После установки флага откат больше не выполняется，даже если
  # TRANSACTION_ACTIVE Не успели обнулить или пришёл сигнал во время очистки INT/TERM。
  if ((RESTORE_COMMIT_STARTED == 1)); then
    transaction_release_lock || true
    if ((original_rc == 0)); then
      status="SUCCESS"
    else
      status="FAILED_POST_COMMIT"
    fi
    restore_finish_result "$status" "$rollback_dir"
    exit "$exit_rc"
  fi

  if ((TRANSACTION_ACTIVE == 1)); then
    set +e
    transaction_rollback
    rollback_rc=$?
    set -e
    ((exit_rc != 0)) || exit_rc=1
  fi
  if [[ "$original_rc" == "129" || "$original_rc" == "130" || "$original_rc" == "143" ]]; then
    if ((rollback_rc == 0)); then
      status="INTERRUPTED_ROLLED_BACK"
    else
      status="INTERRUPTED_ROLLBACK_INCOMPLETE"
    fi
  elif ((rollback_rc == 0)); then
    status="FAILED_ROLLED_BACK"
  else
    status="FAILED_ROLLBACK_INCOMPLETE"
  fi
  restore_finish_result "$status" "$rollback_dir"
  exit "$exit_rc"
}
transaction_prepare() {
  local policy="${RESTORE_EXISTING:-replace}" has_data=0 existing_targets=0
  local project run name state had_old id inspect mount type source selected_path matched
  local rollback_dir rollback_base lock_base self_container_name="" quiesce_list_file
  local -a quiesce_names=()

  case "$policy" in replace | skip | fail) ;; *)
    warn "RESTORE_EXISTING недопустимое значение：$policy（должно быть replace、skip  или  fail）"
    return 1
    ;;
  esac

  rollback_base="${RESTORE_ROLLBACK_BASE:-${HOME:-${BUNDLE_DIR}}/.docker_migrate_rollback}"
  lock_base="${RESTORE_LOCK_BASE:-${HOME:-${BUNDLE_DIR}}/.docker_migrate_locks}"
  transaction_internal_paths_are_safe || return 1
  mkdir -p "$rollback_base"
  chmod 700 "$rollback_base" 2>/dev/null || true
  mkdir -p "$lock_base"
  chmod 700 "$lock_base" 2>/dev/null || true
  transaction_acquire_lock "$lock_base" || return 1
  trap restore_nontransaction_exit_handler EXIT

  if jq -e '(.volumes | length) > 0 or (.binds | length) > 0' manifest.json >/dev/null; then
    has_data=1
  fi
  while IFS= read -r project; do
    [[ -n "$project" ]] || continue
    if [[ -n "$(docker ps -a --filter "label=com.docker.compose.project=${project}" \
      --format '{{.ID}}')" ]]; then
      existing_targets=$((existing_targets + 1))
    fi
  done < <(jq -r '.projects[].name' manifest.json)
  while IFS= read -r run; do
    name="$(basename "${run%.sh}")"
    transaction_container_exists "$name" && existing_targets=$((existing_targets + 1))
  done < <(jq -r '.runs[]' manifest.json)

  if [[ "$policy" == "fail" && "$existing_targets" -gt 0 ]]; then
    warn "На новом сервере уже есть служба с тем же именем，RESTORE_EXISTING=fail замена запрещена，остановлен（Данные не изменялись）。"
    transaction_release_lock
    trap restore_nontransaction_exit_handler EXIT
    return 1
  fi
  if [[ "$policy" == "skip" && "$has_data" == "1" && "$existing_targets" -gt 0 ]]; then
    warn "RESTORE_EXISTING=skip Нельзя определить, чьи общие данные；В пакете миграции есть volume или каталоги，Чтобы не перезаписать существующие данные，остановлен。"
    transaction_release_lock
    trap restore_nontransaction_exit_handler EXIT
    return 1
  fi

  if jq -e '.projects | length > 0' manifest.json >/dev/null; then
    if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
      COMPOSE_IMPL="plugin"
    elif command -v docker-compose >/dev/null 2>&1; then
      COMPOSE_IMPL="legacy"
    else
      warn "на новом сервере не установлено Docker Compose，остановлен（Данные не изменялись）。"
      transaction_release_lock
      trap restore_nontransaction_exit_handler EXIT
      return 1
    fi
  fi

  RESTORE_TRANSACTION_DIR="$(mktemp -d \
    "${rollback_base}/transaction.XXXXXX")" || {
    transaction_release_lock
    trap restore_nontransaction_exit_handler EXIT
    return 1
  }
  export RESTORE_TRANSACTION_DIR
  mkdir -p "${RESTORE_TRANSACTION_DIR}/compose" \
    "${RESTORE_TRANSACTION_DIR}/file_backups" \
    "${RESTORE_TRANSACTION_DIR}/standalone_networks"
  : >"${RESTORE_TRANSACTION_DIR}/compose.tsv"
  : >"${RESTORE_TRANSACTION_DIR}/standalone.tsv"
  : >"${RESTORE_TRANSACTION_DIR}/standalone_backups.tsv"
  : >"${RESTORE_TRANSACTION_DIR}/shared.tsv"
  : >"${RESTORE_TRANSACTION_DIR}/volumes.tsv"
  : >"${RESTORE_TRANSACTION_DIR}/binds.tsv"
  : >"${RESTORE_TRANSACTION_DIR}/files.tsv"
  : >"${RESTORE_TRANSACTION_DIR}/managed_names.list"
  : >"${RESTORE_TRANSACTION_DIR}/all_target_names.list"
  : >"${RESTORE_TRANSACTION_DIR}/compose_replaced.list"

  while IFS= read -r project; do
    [[ -n "$project" ]] || continue
    decision_listed skip_projects "$project" && continue
    had_old=0
    if [[ -n "$(docker ps -a --filter "label=com.docker.compose.project=${project}" \
      --format '{{.ID}}')" ]]; then
      had_old=1
      while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        printf '%s\n' "$name" >>"${RESTORE_TRANSACTION_DIR}/all_target_names.list"
      done < <(docker ps -a --filter "label=com.docker.compose.project=${project}" --format '{{.Names}}')
      if [[ "$policy" == "skip" ]]; then
        SKIP_PROJECTS["$project"]=1
        continue
      fi
      rollback_dir="${RESTORE_TRANSACTION_DIR}/compose/${project}"
      say "Резервная копия того, что уже есть на новом сервере Compose проект：$project"
      if ! compose_capture_rollback_metadata "$project" "$rollback_dir"; then
        warn " · Нельзя сделать бэкап существующего на новом сервере Compose проект ${project}，остановлен（он всё ещё работает）"
        transaction_discard_prepared
        return 1
      fi
      docker ps -a --filter "label=com.docker.compose.project=${project}" --format '{{.Names}}' \
        >>"${RESTORE_TRANSACTION_DIR}/managed_names.list"
    fi
    printf '%s\t%s\n' "$project" "$had_old" >>"${RESTORE_TRANSACTION_DIR}/compose.tsv"
  done < <(jq -r '.projects[].name' manifest.json)

  while IFS= read -r run; do
    [[ -n "$run" ]] || continue
    name="$(basename "${run%.sh}")"
    decision_listed skip_containers "$name" && continue
    had_old=0
    state="absent"
    if transaction_container_exists "$name"; then
      had_old=1
      state="$(docker inspect -f '{{.State.Status}}' "$name" 2>/dev/null || echo unknown)"
      printf '%s\n' "$name" >>"${RESTORE_TRANSACTION_DIR}/all_target_names.list"
      if [[ "$policy" == "skip" ]]; then
        SKIP_CONTAINERS["$name"]=1
        continue
      fi
      printf '%s\n' "$name" >>"${RESTORE_TRANSACTION_DIR}/managed_names.list"
    fi
    printf '%s\t%s\t%s\n' "$name" "$had_old" "$state" \
      >>"${RESTORE_TRANSACTION_DIR}/standalone.tsv"
  done < <(jq -r '.runs[]' manifest.json)

  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    decision_listed keep_volumes "$name" && continue
    restore_mount_skipped volume "$name" && continue
    SELECTED_TRANSACTION_VOLUMES["$name"]=1
  done < <(jq -r '.volumes[].name' manifest.json)
  SELECTED_TRANSACTION_BINDS=()
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    bind_path_is_system "$name" && continue
    restore_mount_skipped bind "$name" && continue
    SELECTED_TRANSACTION_BINDS+=("$name")
  done < <(jq -r '.binds[] | .host, (.link // empty)' manifest.json)

  # restore.sh также при монтировании Docker socket В служебном контейнере инструмента；Нельзя останавливать собственный процесс выполнения。
  if docker container inspect "$(hostname)" >/dev/null 2>&1; then
    self_container_name="$(docker inspect -f '{{.Name}}' "$(hostname)" 2>/dev/null | sed 's#^/##')"
  fi

  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    name="$(docker inspect -f '{{.Name}}' "$id" 2>/dev/null | sed 's#^/##')"
    [[ -n "$name" ]] || continue
    grep -Fxq "$name" "${RESTORE_TRANSACTION_DIR}/all_target_names.list" && continue
    inspect="$(docker inspect "$id" 2>/dev/null)" || continue
    matched=0
    while IFS= read -r mount; do
      [[ -n "$mount" ]] || continue
      type="$(jq -r '.Type // empty' <<<"$mount")"
      source="$(jq -r 'if .Type == "volume" then .Name else .Source end // empty' <<<"$mount")"
      if [[ "$type" == "volume" && -n "${SELECTED_TRANSACTION_VOLUMES[$source]:-}" ]]; then
        matched=1
        break
      fi
      if [[ "$type" == "bind" ]] && ((${#SELECTED_TRANSACTION_BINDS[@]} > 0)); then
        for selected_path in "${SELECTED_TRANSACTION_BINDS[@]}"; do
          if mount_paths_overlap "$source" "$selected_path"; then
            matched=1
            break 2
          fi
        done
      fi
    done < <(jq -c '.[0].Mounts[]?' <<<"$inspect")
    if ((matched == 1)); then
      if [[ -n "$self_container_name" && "$name" == "$self_container_name" ]]; then
        warn " · Скрипт восстановления использует общие пути контейнеров，продолжать работать：$name"
        continue
      fi
      case ",${RESTORE_IGNORE_CONTAINERS:-${DOCKER_MIGRATE_IGNORE_CONTAINERS:-}}," in
        *,"$name",*)
          warn " · Контейнеры с общим mount явно пропущены：$name"
          continue
          ;;
      esac
      state="$(jq -r '.[0].State.Status // "running"' <<<"$inspect")"
      printf '%s\t%s\n' "$name" "$state" >>"${RESTORE_TRANSACTION_DIR}/shared.tsv"
    fi
  done < <(docker ps -q)

  sort -u -o "${RESTORE_TRANSACTION_DIR}/managed_names.list" \
    "${RESTORE_TRANSACTION_DIR}/managed_names.list"
  sort -u -o "${RESTORE_TRANSACTION_DIR}/shared.tsv" "${RESTORE_TRANSACTION_DIR}/shared.tsv"

  TRANSACTION_ACTIVE=1
  trap transaction_exit_handler EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  quiesce_list_file="${RESTORE_TRANSACTION_DIR}/quiesce_names.list"
  if ! transaction_build_quiesce_list \
    "${RESTORE_TRANSACTION_DIR}/shared.tsv" \
    "${RESTORE_TRANSACTION_DIR}/managed_names.list" "$quiesce_list_file"; then
    warn "Нельзя заранее сказать, какие контейнеры временно остановить，остановлен（службу не останавливали，данные также не записаны）。"
    return 1
  fi
  mapfile -t quiesce_names <"$quiesce_list_file"
  for name in "${quiesce_names[@]}"; do
    say "Временно остановить контейнеры на новом сервере：$name"
  done
  transaction_quiesce_containers "${quiesce_names[@]}" || return 1

  # Фиксировать только после остановки всех целевых служб и совместных писателей writable layer，чтобы снимок контейнера и
  # созданные затем volume/bind Точка отката данных в одном тихом окне。
  while IFS=$'\t' read -r project had_old; do
    [[ "$had_old" == "1" ]] || continue
    rollback_dir="${RESTORE_TRANSACTION_DIR}/compose/${project}"
    say "сохранить остановленный старый Compose образ контейнера：$project"
    compose_capture_rollback_images "$rollback_dir" || return 1
  done <"${RESTORE_TRANSACTION_DIR}/compose.tsv"
}

transaction_commit() {
  local name state shared_ok=1
  ((TRANSACTION_ACTIVE == 1)) || return 0
  if [[ -f "${RESTORE_TRANSACTION_DIR}/shared.tsv" ]]; then
    while IFS=$'\t' read -r name state; do
      [[ -n "$name" ]] || continue
      if ! transaction_restore_container_state "$name" "$state"; then
        warn " · новая служба проверена，Но контейнеры с общим mount восстановить нельзя：$name"
        shared_ok=0
      fi
    done <"${RESTORE_TRANSACTION_DIR}/shared.tsv"
  fi
  ((shared_ok == 1)) || return 1

  # Это необратимая точка commit：Новые сервисы и данные проверены，Общие писатели тоже восстановлены。
  # EXIT handler всегда остаётся неизменным，Различать только этим присвоением“можно откатить” и “зафиксировано”；
  # поэтому INT/TERM не попадёт в trap Гонка между переключением и двумя переменными состояния。
  RESTORE_STAGE="очистить восстановленные материалы"
  RESTORE_COMMIT_STARTED=1
  TRANSACTION_ACTIVE=0
  if ! run_with_activity "фиксация транзакции：очистка прежних контейнеров、Точка отката образа и данных" \
    transaction_cleanup_artifacts; then
    warn "Сервисы и данные восстановлены，Но часть старых материалов отката не очищена：$RESTORE_TRANSACTION_DIR"
    return 1
  fi
  if ! run_with_activity "фиксация транзакции：Удалить временный каталог транзакции" \
    rm -rf "$RESTORE_TRANSACTION_DIR"; then
    warn "Сервисы и данные восстановлены，Но временную папку удалить не удалось：$RESTORE_TRANSACTION_DIR"
    return 1
  fi
  RESTORE_TRANSACTION_DIR=""
  export RESTORE_TRANSACTION_DIR
  transaction_release_lock
  RESTORE_STAGE="готово"
  say "Все службы и данные проверены успешно。"
}
trap restore_nontransaction_exit_handler EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

RESTORE_STAGE="проверить пакет миграции"
restore_stage 1 "проверить пакет миграции"
if [[ "${RESTORE_CHECKSUM_VERIFIED:-0}" != "1" ]]; then
  if ! run_with_activity "проверка каждого файла" verify_bundle_checksums "$BUNDLE_DIR"; then
    error_user "проверка файлов пакета не прошла，отклонить восстановление" "заново создайте резервную копию на исходном сервере"
    exit 1
  fi
fi
if ! bundle_manifest_is_safe "$BUNDLE_DIR"; then
  error_user "манифест в пакете повреждён（неверный формат или небезопасные пути），восстановление отклонено" "создайте резервную копию свежей версией скрипта на исходном сервере"
  exit 1
fi
if ! transaction_internal_paths_are_safe; then
  exit 1
fi

# При ручном запуске в каталоге пакета миграции тоже выполнять префлайт（При вызове из главного скрипта префлайт уже был до загрузки）。
if [[ "${DM_PREFLIGHT_DONE:-0}" != "1" && "${RESTORE_SKIP_PREFLIGHT:-0}" != "1" && -f plan.json ]]; then
  DM_RESTORE_DECISIONS="$(mktemp "${TMPDIR:-/tmp}/docker-migrate-decisions.XXXXXX")"
  printf '{}\n' >"$DM_RESTORE_DECISIONS"
  export DM_RESTORE_DECISIONS
  if ! PREFLIGHT_SKIP_BASE_DISK=1 preflight_run plan.json "$DM_RESTORE_DECISIONS" "$BUNDLE_DIR"; then
    exit 1
  fi
fi
RESTORE_SKIPPED_MOUNTS="$(restore_skipped_mounts)"

RESTORE_STAGE="проверка файлов резервной копии данных"
if jq -e '(.volumes | length) > 0 or (.binds | length) > 0' manifest.json >/dev/null &&
  ! command -v python3 >/dev/null 2>&1; then
  error_user "отсутствует python3（Сервис ещё не остановлен и данные не изменены）" "установка python3，или использовать главный скрипт「скачать резервную копию и восстановить」автоматически установить зависимости"
  exit 1
fi
if jq -e '.volumes|length>0' manifest.json >/dev/null 2>&1; then
  while IFS= read -r row; do
    vname="$(jq -r '.name' <<<"$row")"
    file="vol_${vname}.tgz"
    if [[ ! -f "volumes/$file" ]]; then
      error_user "В пакете миграции нет volume ${vname}  файл резервной копии " "заново создайте резервную копию на исходном сервере"
      FAILED_VOLUMES+=("$vname")
    elif ! run_with_activity "проверить том ${vname}" \
      archive_members_safe "volumes/$file"; then
      error_user "том данных ${vname} Аномальная структура файла резервной копии" "заново создайте резервную копию на исходном сервере"
      FAILED_VOLUMES+=("$vname")
    fi
  done < <(jq -c '.volumes[]' manifest.json)
fi
if jq -e '.binds|length>0' manifest.json >/dev/null 2>&1; then
  while IFS= read -r row; do
    host="$(jq -r '.host' <<<"$row")"
    file="$(jq -r '.file' <<<"$row")"
    bind_prefix="${host#/}"
    if bind_path_is_system "$host"; then
      say "Пропустить системные пути хоста，восстанавливать только монтирования、не перезаписывать целевую сторону：$host"
    elif [[ ! -f "binds/$file" ]]; then
      error_user "В пакете миграции нет каталогов mount ${host}  файл резервной копии " "заново создайте резервную копию на исходном сервере"
      FAILED_BINDS+=("$host")
    elif ! run_with_activity "проверить каталог ${host}" \
      archive_members_safe "binds/$file" "$bind_prefix"; then
      error_user "bind-каталог ${host} Аномальная структура файла резервной копии" "заново создайте резервную копию на исходном сервере"
      FAILED_BINDS+=("$host")
    fi
  done < <(jq -c '.binds[]' manifest.json)
fi
if ((${#FAILED_VOLUMES[@]} > 0 || ${#FAILED_BINDS[@]} > 0)); then
  print_failure_summary
  exit 1
fi
stage_end "$(jq -r '"\(.volumes | length)  томов · \(.binds | length)  каталогов"' manifest.json)"

RESTORE_STAGE="загрузка образов"
restore_stage 2 "загрузка образов"
if [[ -f images.tar ]]; then
  images_count_file="$(mktemp "${TMPDIR:-/tmp}/docker-migrate-load.XXXXXX")"
  DM_PROGRESS_HINT="большой образ может качаться несколько минут，пожалуйста, подождите" \
    run_with_progress "загрузка образов" "count:${images_count_file}" "$(progress_file_size images.tar)" \
    restore_load_images images.tar "$images_count_file" ||
    warn_user "Часть образов не загружена，При создании контейнера попытка pull онлайн"
  rm -f "$images_count_file" "${images_count_file}.tmp"
  stage_end "$(human "$(progress_file_size images.tar)")"
else
  warn_user "В пакете миграции нет образов，При создании контейнера — загрузка образа из сети"
  stage_end
fi

RESTORE_STAGE="Резервная копия существующих служб на новом сервере"
restore_stage 3 "резервное копирование существующих служб"
if jq -e '(.volumes | length) > 0 or (.binds | length) > 0' manifest.json >/dev/null &&
  ! docker image inspect alpine:3.20 >/dev/null 2>&1; then
  DM_PROGRESS_HINT="загрузка из Docker Hub скачивание，при медленной сети может занять несколько минут" \
    run_with_activity "Загрузить образ для операций с volume alpine:3.20" dm_quiet docker pull alpine:3.20 || {
    fail_with_output "Не удалось загрузить образ для операций с volume alpine:3.20（Данные ещё не изменялись）" "$(log_tail_text 10)" \
      "Проверить доступность сервера Docker Hub，или сначала выполнить вручную docker pull alpine:3.20"
    exit 1
  }
fi
transaction_prepare
stage_end

RESTORE_STAGE="восстановление тома"
restore_stage 4 "восстановление данных"
if jq -e '.volumes|length>0' manifest.json >/dev/null 2>&1; then
  mkdir -p volumes
  while IFS= read -r row; do
    vname=$(jq -r '.name' <<<"$row")
    file="vol_${vname}.tgz"
    if [[ ! -f "volumes/$file" ]]; then
      error_user "В пакете миграции нет volume ${vname}  файл резервной копии " "заново создайте резервную копию на исходном сервере"
      FAILED_VOLUMES+=("$vname")
      break
    fi
    if decision_listed keep_volumes "$vname" || restore_mount_skipped volume "$vname"; then
      say "По выбору префлайта — не писать в volume：${vname}"
      continue
    fi
    say "восстановление тома：${vname}"
    # Использовать записанное при резервном копировании driver  и  options создать том；Если volume с таким именем уже есть — сначала
    # сверить с бэкендом，ни в коем случае не NFS/plugin Данные ошибочно записаны в совпавший по имени local том。
    v_driver=$(jq -r '.driver // "local"' <<<"$row")
    desired_volume_opts="$(jq -cS '.opts // {}' <<<"$row")"
    volume_existed=0
    if docker volume inspect "$vname" >/dev/null 2>&1; then
      volume_existed=1
      actual_volume_driver="$(docker volume inspect "$vname" | jq -r '.[0].Driver // "local"')"
      actual_volume_opts="$(docker volume inspect "$vname" | jq -cS '.[0].Options // {}')"
      if [[ "$actual_volume_driver" != "$v_driver" ||
        "$actual_volume_opts" != "$desired_volume_opts" ]]; then
        error_user "Уже есть том с тем же именем, но другим драйвером или параметрами ${vname}，отказ от перезаписи" \
          "После подтверждения, что этот volume на новом сервере можно удалить，выполнение docker volume rm ${vname} повторите снова"
        FAILED_VOLUMES+=("$vname")
        break
      fi
    else
      volume_create_args=(docker volume create --driver "$v_driver")
      mapfile -t volume_opts < <(jq -r '.opts // {} | to_entries[]? | "\(.key)=\(.value)"' <<<"$row" 2>/dev/null || true)
      for volume_opt in "${volume_opts[@]}"; do
        volume_create_args+=(--opt "$volume_opt")
      done
      volume_create_args+=("$vname")
      if ! dm_quiet "${volume_create_args[@]}"; then
        fail_with_output "том данных ${vname} создание не удалось（драйвер ${v_driver}）" "$(log_tail_text 10)" \
          "не / не- local Тома с драйвером: сначала на новом сервере установить соответствующий volume plugin"
        FAILED_VOLUMES+=("$vname")
        break
      fi
    fi
    if ! run_with_activity "том ${vname}" \
      restore_data_with_diagnostics "именованный том：$vname" \
      restore_volume_exact "$vname" "$PWD/volumes" "$file" \
      "${RESTORE_TRANSACTION_DIR}/volume_data" "$volume_existed" 1; then
      fail_with_output "восстановление тома ${vname} сбой" "$(log_tail_text 20)"
      FAILED_VOLUMES+=("$vname")
      break
    fi
  done < <(jq -c '.volumes[]' manifest.json)
fi

# Не перезаписывать последующие bind-каталоги，также не позволять RESTORE_STAGE Скрывает настоящий сбой этапа volume。
if ((${#FAILED_VOLUMES[@]} > 0)); then
  print_failure_summary
  exit 1
fi

RESTORE_STAGE="восстановление bind-каталога"
if jq -e '.binds|length>0' manifest.json >/dev/null 2>&1; then
  mkdir -p binds
  while IFS= read -r row; do
    host=$(jq -r '.host' <<<"$row")
    file=$(jq -r '.file' <<<"$row")
    bind_link=$(jq -r '.link // empty' <<<"$row")
    bind_path_is_system "$host" && continue
    if restore_mount_skipped bind "$host" || { [[ -n "$bind_link" ]] && restore_mount_skipped bind "$bind_link"; }; then
      say "По выбору префлайта — не писать в каталог：${host}"
      continue
    fi
    if [[ ! -f "binds/$file" ]]; then
      error_user "В пакете миграции нет каталогов mount ${host}  файл резервной копии " "заново создайте резервную копию на исходном сервере"
      FAILED_BINDS+=("$host")
      break
    fi
    say "восстановление bind-каталога：${host}"
    if ! run_with_activity "каталог ${host}" \
      restore_data_with_diagnostics "привязанный каталог：$host" \
      restore_bind_exact "$host" "$PWD/binds/${file}" 1; then
      fail_with_output "восстановление bind-каталога ${host} сбой" "$(log_tail_text 20)"
      FAILED_BINDS+=("$host")
      break
    fi
    if ! restore_bind_link "$bind_link" "$host"; then
      error_user "Не удалось восстановить символьную ссылку по исходному пути：${bind_link} -> ${host}" \
        "подтвердите ${bind_link} На новом сервере путь не занят другими файлами или каталогами"
      FAILED_BINDS+=("$bind_link")
      break
    fi
  done < <(jq -c '.binds[]' manifest.json)
fi

# При сбое восстановления данных запрещено дальше запускать контейнеры，чтобы избежать Docker автоматически создать пустой том/пустой каталог。
if ((${#FAILED_VOLUMES[@]} > 0 || ${#FAILED_BINDS[@]} > 0)); then
  print_failure_summary
  exit 1
fi
stage_end

#  в  run_with_activity запустить один в Compose проект：Вывод команды в лог，на экране только прогресс。
compose_start_project() {
  local compose_dir="$1" name="$2" compose_impl="$3"
  local compose_log="${DM_LOG_FILE:-/dev/null}"
  (
    cd "$compose_dir"
    COMPOSE_IMPL="$compose_impl"
    compose_run "${COMPOSE_FILE_ARGS[@]}" config >/dev/null 2>>"$compose_log" || exit 1
    compose_prepare_networks "$name" "${COMPOSE_FILE_ARGS[@]}" >>"$compose_log" 2>&1 || exit 1
    declare -a source_state_records=() start_services=() pause_services=() project_ids=()
    mapfile -t source_state_records < <(compose_source_state_records "$name" || true)
    say "Compose проект ${name}：прочитано до ${#source_state_records[@]} записей состояния служб на исходной стороне"
    if ((${#source_state_records[@]} == 0)); then
      error_user "в пакете миграции отсутствует Compose проект ${name} запись состояния службы" "создайте резервную копию свежей версией скрипта на исходном сервере"
      exit 1
    fi
    log_line "\$ compose up --no-start（${name}）"
    compose_run "${COMPOSE_FILE_ARGS[@]}" up --no-start >>"$compose_log" 2>&1 || exit 1
    compose_transplant_anonymous_volumes "$name" >>"$compose_log" 2>&1 || {
      fail_reason "Compose проект ${name} Данные anonymous volume не попали в новый контейнер" "выполнение df -h проверьте место на диске и повторите"
      exit 1
    }
    for state_record in "${source_state_records[@]}"; do
      service="${state_record%%$'\t'*}"
      state="${state_record#*$'\t'}"
      case "$state" in
        running) start_services+=("$service") ;;
        paused)
          start_services+=("$service")
          pause_services+=("$service")
          ;;
      esac
    done
    mapfile -t project_ids < <(docker ps -aq --filter "label=com.docker.compose.project=${name}")
    health_timeout="$(health_wait_seconds "${RESTORE_HEALTH_TIMEOUT:-60}" \
      "${project_ids[@]+"${project_ids[@]}"}")"
    if ((${#start_services[@]} > 0)); then
      log_line "\$ compose start ${start_services[*]}（${name}）"
      compose_run "${COMPOSE_FILE_ARGS[@]}" start "${start_services[@]}" >>"$compose_log" 2>&1 || exit 1
      compose_wait_services "$health_timeout" \
        "${COMPOSE_FILE_ARGS[@]}" -- "${start_services[@]}" || exit 1
    fi
    compose_wait_project_health "$name" "$health_timeout" || exit 1
    for service in "${pause_services[@]}"; do
      while IFS= read -r id; do
        [[ -n "$id" ]] || continue
        dm_quiet docker pause "$id" || exit 1
      done < <(compose_run "${COMPOSE_FILE_ARGS[@]}" ps -q "$service" 2>>"$compose_log")
    done
  )
}

restore_stage 5 "запуск служб"

# Сначала создать независимую сеть по записям миграции，затем запустить Compose проект：Compose при автоназначении подсети
# Будет занят первый свободный сетевой сегмент，Возможно, это подсеть независимой сети на источнике。
RESTORE_STAGE="создание сети"
say "создать пользовательскую сеть"
declare -A COMPOSE_NETS=()
while IFS= read -r n; do
  [[ -n "$n" ]] || continue
  COMPOSE_NETS["$n"]=1
done < <(compose_networks_from_meta_all)

if jq -e '.networks|length>0' manifest.json >/dev/null 2>&1; then
  while IFS= read -r network_row; do
    n="$(jq -r '.name // empty' <<<"$network_row")"
    case "$n" in bridge | host | none | "") continue ;; esac
    if [[ -n "${COMPOSE_NETS[$n]:-}" ]]; then
      continue
    fi
    if ! create_network_from_record "$network_row"; then
      [[ -n "$(fail_reason_read || true)" ]] ||
        fail_with_output "сеть ${n} создание не удалось" "$(log_tail_text 10)" "Проверить конфликт подсети с уже существующими сетями на новом сервере"
      FAILED_NETWORKS+=("$n")
    fi
  done < <(jq -c '.networks[]' manifest.json)
fi

if ((${#FAILED_NETWORKS[@]} > 0)); then
  print_failure_summary
  exit 1
fi

RESTORE_STAGE="восстановление Compose проект"
if jq -e '.projects|length>0' manifest.json >/dev/null 2>&1; then
  COMPOSE_RESTORE_ROOT="${RESTORE_TRANSACTION_DIR}/incoming_compose"
  mkdir -p "$COMPOSE_RESTORE_ROOT"
  while IFS= read -r row; do
    USE_WDIR=0
    name=$(jq -r '.name' <<<"$row")
    wdir=$(jq -r '.working_dir // ""' <<<"$row")
    say "восстановление Compose проект：${name}"
    mkdir -p "${COMPOSE_RESTORE_ROOT}/${name}"

    if decision_listed skip_projects "$name"; then
      say "Пропустить согласно выбору в предпроверке Compose проект：${name}"
      continue
    fi
    if [[ -n "${SKIP_PROJECTS[$name]:-}" ]]; then
      warn_user "Compose проект ${name} уже существует，по RESTORE_EXISTING=skip без изменений"
      continue
    fi

    if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
      compose_impl="plugin"
    elif command -v docker-compose >/dev/null 2>&1; then
      compose_impl="legacy"
    else
      error_user "на новом сервере не установлено docker compose" "установка docker-compose-plugin затем повторите"
      FAILED_PROJECTS+=("$name")
      continue
    fi
    COMPOSE_IMPL="$compose_impl"

    if [[ -d "compose/${name}" ]]; then
      cp -a "compose/${name}/." "${COMPOSE_RESTORE_ROOT}/${name}/"
    fi

    # Записать до того, как на целевой стороне изменят первый файл или службу WAL；Откат по этому признаку решает, нужен ли он
    # удалить текущий Compose Контейнеры и из тихого снимка восстановить старый проект。
    printf '%s\n' "$name" >>"${RESTORE_TRANSACTION_DIR}/compose_replaced.list"

    if [[ -n "$wdir" ]]; then
      say "восстановление Compose конфигурацию по исходному пути：$wdir"
      transaction_install_tree "compose/${name}" "$wdir"
      # если wdir существует и compose файл восстановлен в wdir，тогда из wdir выполнение compose up
      # это гарантирует 1Panel / BT Panel и подобные используют относительные пути bind mount   compose Проект корректно разбирает пути
      USE_WDIR=1
    fi

    # Восстановление с исходными абсолютными путями env_file（Обычные относительные пути сохранены рекурсивным копированием）。
    if [[ -f "compose/${name}/.env_file_map.jsonl" ]]; then
      while IFS= read -r env_map; do
        env_source="$(jq -r '.source' <<<"$env_map")"
        env_stored="$(jq -r '.stored' <<<"$env_map")"
        [[ -n "$env_source" && -f "compose/${name}/${env_stored}" ]] || continue
        transaction_install_file "compose/${name}/${env_stored}" "$env_source"
      done <"compose/${name}/.env_file_map.jsonl"
    fi

    # собрать многофайловый -f параметр： из  manifest   config_files извлечь basename
    # если нет config_files，compose Автоматически сканировать по именам файлов по умолчанию
    declare -a COMPOSE_FILE_ARGS=()
    if jq -e '.config_files|length>0' <<<"$row" >/dev/null 2>&1; then
      while IFS= read -r cf; do
        [[ -n "$cf" ]] || continue
        local_fn="${COMPOSE_RESTORE_ROOT}/${name}/$(basename "$cf")"
        if [[ -f "$local_fn" ]]; then
          COMPOSE_FILE_ARGS+=(-f "$(basename "$cf")")
        fi
      done < <(jq -r '.config_files[]?' <<<"$row")
    fi
    # Имя проекта нужно указать явно：на источнике обычно -p、COMPOSE_PROJECT_NAME Или пользовательское имя проекта в панели，
    # Отличается от имени каталога；если не указано Compose По имени каталога создастся другой проект。
    COMPOSE_FILE_ARGS=(-p "$name" "${COMPOSE_FILE_ARGS[@]+"${COMPOSE_FILE_ARGS[@]}"}")

    if [[ "$USE_WDIR" == "1" ]]; then
      compose_dir="$wdir"
    else
      compose_dir="${COMPOSE_RESTORE_ROOT}/${name}"
    fi
    compose_rc=0
    DM_PROGRESS_HINT="Ожидание запуска служб и healthcheck" \
      run_with_activity "Compose проект ${name}" \
      compose_start_project "$compose_dir" "$name" "$compose_impl" || compose_rc=$?

    if ((compose_rc != 0)); then
      fail_with_output "Compose проект ${name} сбой запуска" "$(log_tail_text 30)" \
        "выполнение docker compose -p ${name} logs смотрите журнал службы"
      FAILED_PROJECTS+=("$name")
      print_failure_summary
      exit 1
    fi
  done < <(jq -c '.projects[]' manifest.json)
fi

# --network/--pid/--ipc container:X требование X сначала должно существовать。Восстановление независимых контейнеров по зависимостям
# порядок；если зависимый Compose контейнер，уже в [D] запуск，не является блокировкой。При циклических зависимостях — в исходном порядке。
restore_runs_in_dependency_order() {
  local run name f id cname mode ref dep blocked progressed
  local -a pending=() next=()
  local -A name_of_id=() run_names=() done_names=()
  for f in meta/*.inspect.json; do
    [[ -f "$f" ]] || continue
    id="$(jq -r '.[0].Id' "$f")"
    cname="$(jq -r '.[0].Name | ltrimstr("/")' "$f")"
    name_of_id["$id"]="$cname"
    name_of_id["${id:0:12}"]="$cname"
  done
  mapfile -t pending < <(jq -r '.runs[]' manifest.json)
  for run in "${pending[@]}"; do
    name="${run#runs/}"
    run_names["${name%.sh}"]=1
  done
  while ((${#pending[@]} > 0)); do
    next=()
    progressed=0
    for run in "${pending[@]}"; do
      name="${run#runs/}"
      name="${name%.sh}"
      blocked=0
      while IFS= read -r mode; do
        [[ "$mode" == container:* ]] || continue
        ref="${mode#container:}"
        dep="${name_of_id[$ref]:-${name_of_id[${ref:0:12}]:-$ref}}"
        if [[ "$dep" != "$name" && -n "${run_names[$dep]:-}" && -z "${done_names[$dep]:-}" ]]; then
          blocked=1
        fi
      done < <(jq -r '.[0].HostConfig | .NetworkMode, .PidMode, .IpcMode | values' \
        "meta/${name}.inspect.json" 2>/dev/null || true)
      if ((blocked == 1)); then
        next+=("$run")
      else
        printf '%s\n' "$run"
        done_names["$name"]=1
        progressed=1
      fi
    done
    if ((progressed == 0)); then
      printf '%s\n' "${next[@]}"
      break
    fi
    pending=("${next[@]+"${next[@]}"}")
  done
}

RESTORE_STAGE="запуск контейнера"
if jq -e '.runs|length>0' manifest.json >/dev/null 2>&1; then
  while IFS= read -r r; do
    [[ -n "$r" ]] || continue
    cname_from_script="${r#runs/}"
    cname_from_script="${cname_from_script%.sh}"
    if decision_listed skip_containers "$cname_from_script"; then
      say "По выбору префлайта — сохранить существующие контейнеры：${cname_from_script}"
      continue
    fi
    if [[ -n "${SKIP_CONTAINERS[$cname_from_script]:-}" ]]; then
      warn_user "контейнер ${cname_from_script} уже существует，по RESTORE_EXISTING=skip без изменений"
      continue
    fi
    say "восстановить контейнеры：${cname_from_script}"
    if ! RESTORE_TRANSACTION_DIR="$RESTORE_TRANSACTION_DIR" bash "$r"; then
      [[ -n "$(fail_reason_read || true)" ]] ||
        error_user "контейнер ${cname_from_script} восстановление не удалось" "Подробности — в последних строках лога ниже"
      FAILED_CONTAINERS+=("$cname_from_script")
      print_failure_summary
      exit 1
    fi
  done < <(restore_runs_in_dependency_order)
fi

if restore_has_failures; then
  print_failure_summary
  exit 1
fi

transaction_commit
stage_end "$(jq -r '"\(.runs | length)  контейнеров · \(.projects | length)   Compose проект"' manifest.json)"
REST_SH
  chmod +x "$out"
}

#####################################
# режим восстановления
#####################################
RESTORE_CLIENT_SESSION_BASE=""
RESTORE_CLIENT_SESSION_DIR=""
RESTORE_CLIENT_PHASE="idle"

restore_client_session_path_is_safe() {
  local base="${1:-}" session="${2:-}" prefix suffix
  [[ -n "$base" && -n "$session" && "$session" != "/" ]] || return 1
  if [[ "$base" == "/" ]]; then
    prefix="/restore."
  else
    prefix="${base%/}/restore."
  fi
  [[ "$session" == "$prefix"* ]] || return 1
  suffix="${session#"$prefix"}"
  [[ "$suffix" =~ ^[A-Za-z0-9]+$ ]]
}

restore_client_remove_session() {
  local base="${RESTORE_CLIENT_SESSION_BASE:-}"
  local session="${RESTORE_CLIENT_SESSION_DIR:-}"
  if ! restore_client_session_path_is_safe "$base" "$session"; then
    log_line "Отклонять небезопасный временный каталог восстановления：${session:-<пусто>}"
    return 1
  fi
  [[ -e "$session" || -L "$session" ]] || return 0
  rm -rf -- "$session"
}

restore_client_exit_handler() {
  local rc="${1:-$?}"
  trap - EXIT
  # Первое прерывание уже зафиксировало исход；Во время очистки игнорировать последующие сигналы，избегать повторных нажатий Ctrl+C
  # снова rm прервать，Иначе останутся недоочищенные полуфабрикаты。
  trap '' INT TERM HUP
  set +e
  case "${RESTORE_CLIENT_PHASE:-idle}" in
    preparing | cleanup)
      if restore_client_remove_session; then
        if ((rc != 0)); then
          case "$rc" in
            129 | 130 | 143) printf 'очищены файлы незавершённого скачивания и временные каталоги。\n' >&2 ;;
            *) printf 'Очищены незавершённые загрузки и временные файлы。\n' >&2 ;;
          esac
        fi
      else
        printf 'автоочистка не удалась，проверьте：%s\n' "${RESTORE_CLIENT_SESSION_DIR:-неизвестный каталог}" >&2
      fi
      ;;
  esac
  if ((rc != 0)); then
    stage_fail
    [[ -z "${DM_LOG_FILE:-}" ]] || printf 'журнал：%s（при обращении в поддержку приложите этот файл）\n' "$DM_LOG_FILE" >&2
  else
    log_finish 1
  fi
  RESTORE_CLIENT_PHASE="finished"
  # Ошибка очистки не должна перекрывать исходный сигнал или код выхода；Диагностика уже явно указана выше。
  exit "$rc"
}

restore_client_arm_session_cleanup() {
  local base="$1" session="$2"
  if ! restore_client_session_path_is_safe "$base" "$session"; then
    error_user "Рабочий каталог восстановления небезопасен：$session" "настройка RESTORE_BASE Укажите обычный каталог и повторите"
    return 1
  fi
  RESTORE_CLIENT_SESSION_BASE="$base"
  RESTORE_CLIENT_SESSION_DIR="$session"
  RESTORE_CLIENT_PHASE="preparing"
  trap 'restore_client_exit_handler $?' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
}

restore_client_begin_restore() {
  RESTORE_CLIENT_PHASE="restoring"
  # внутри пакета restore.sh Собственная обработка отката по сигналу。внешний уровень сохраняется EXIT handler，
  # Но на этапе restore оставить только каталог диагностики，Нельзя досрочно выйти или удалить материалы отката。
  trap - INT TERM HUP
}

restore_client_begin_cleanup() {
  RESTORE_CLIENT_PHASE="cleanup"
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
}

restore_client_preserve_session() {
  RESTORE_CLIENT_PHASE="preserve"
  trap - EXIT INT TERM HUP
}

restore_client_finish_session() {
  RESTORE_CLIENT_PHASE="finished"
  RESTORE_CLIENT_SESSION_BASE=""
  RESTORE_CLIENT_SESSION_DIR=""
  trap - EXIT INT TERM HUP
}

restore_prompt_url() {
  local restore_url="${1:-}"
  if [[ -z "$restore_url" ]]; then
    read -rp "Введите ссылку на one-click пакет со старого сервера： " restore_url
  fi
  if ! [[ "$restore_url" =~ ^https?://[^[:space:]]+\.tar\.gz\.enc($|[?#]) ]]; then
    error_user "неверный формат ссылки" "Скопируйте целиком вывод старого сервера http(s)://….tar.gz.enc#… ссылка"
    exit 1
  fi
  echo "$restore_url"
}

restore_find_bundle_dir() {
  local outdir="$1" rid="$2"
  if [[ -d "${outdir}/${rid}" && -f "${outdir}/${rid}/restore.sh" ]]; then
    echo "${outdir}/${rid}"
    return 0
  fi
  local first
  first="$(find "$outdir" -maxdepth 2 -type f -name restore.sh -print | head -n1 || true)"
  [[ -n "$first" ]] && dirname "$first"
}

restore_ensure_deps() {
  local pair bin pkg
  local -a required_pairs=("curl curl" "tar tar" "find findutils" "jq jq" "docker docker"
    "python3 python3" "openssl openssl")
  PKGMGR="$(pm_detect)"
  for pair in "${required_pairs[@]}"; do
    bin="${pair%% *}"
    pkg="${pair##* }"
    command -v "$bin" >/dev/null 2>&1 && continue
    if [[ "$PKGMGR" == "none" ]]; then
      error_user "нет команды ${bin}，и нет доступного менеджера пакетов" "установите вручную ${bin} затем повторите"
      exit 1
    fi
    if [[ "$bin" == "docker" ]]; then
      case "$PKGMGR" in
        apt) install_package docker docker.io || true ;;
        *) install_package docker docker || true ;;
      esac
      if ! docker compose version >/dev/null 2>&1 && ! command -v docker-compose >/dev/null 2>&1; then
        case "$PKGMGR" in
          apt) install_package "docker compose" docker-compose-plugin ||
            install_package docker-compose docker-compose || true ;;
          *) install_package docker-compose docker-compose || true ;;
        esac
      fi
      command -v docker >/dev/null 2>&1 || {
        error_user "Docker автоустановка не удалась" "следуйте https://docs.docker.com/engine/install/ установите вручную и повторите"
        exit 1
      }
    else
      need_bin "$bin" "$pkg"
    fi
  done
  ensure_docker_running
}

# скачивание пакета миграции：запись заголовков ответа header_file，Для отображения прогресса — чтение общего размера；curl сообщение об ошибке
# запись в журнал，При сбое — указать причину по этому。
restore_download() {
  local url="$1" output="$2" header_file="$3"
  curl -fL --globoff -sS --retry 5 --retry-delay 10 --retry-max-time 300 \
    --connect-timeout 30 -D "$header_file" --output "$output" --url "$url" \
    2>>"${DM_LOG_FILE:-/dev/null}"
}

# распаковать пакет миграции，Параллельно считать объём прочитанных сжатых данных для отображения прогресса。
restore_extract() {
  local archive="$1" outdir="$2" count_file="$3"
  progress_meter "$count_file" <"$archive" | tar -xzf - -C "$outdir"
}

# Сначала одна пробная связь со старым сервером：При недоступности сразу объяснить причину，А не ждать несколько минут повторов загрузки
# ошибка только при。Достаточно любой проблемы на старом сервере HTTP ответ（Включая случай без плана миграции в старой версии 404）
# даже при наличии связи；Редкие прочие ошибки отдаются следующему шагу загрузки。
restore_probe_source() {
  local url="$1" rc=0 host port
  host="${url#*://}"
  host="${host%%/*}"
  if [[ "$host" =~ ^\[([^]]+)\](:([0-9]+))?$ ]]; then
    port="${BASH_REMATCH[3]}"
    host="${BASH_REMATCH[1]}"
  elif [[ "$host" == *:* ]]; then
    port="${host##*:}"
    host="${host%:*}"
  fi
  [[ -n "${port:-}" ]] || port=80
  curl -sS --globoff -o /dev/null --connect-timeout "${RESTORE_CONNECT_TIMEOUT:-10}" \
    --max-time $((${RESTORE_CONNECT_TIMEOUT:-10} + 10)) --url "$url" \
    2>>"${DM_LOG_FILE:-/dev/null}" || rc=$?
  case "$rc" in
    6)
      error_user "исходный сервер не найден ${host}" "Проверить, скопирована ли ссылка полностью，И может ли новый сервер нормально резолвить DNS"
      return 1
      ;;
    7)
      error_user "исходный сервер ${host}  порт  ${port} соединение отклонено" \
        "Убедиться, что скрипт на старом сервере ещё работает（не завершено нажатием Enter）；если ещё работает，На старом сервере откройте этот порт：ufw allow ${port}/tcp， или  firewall-cmd --add-port=${port}/tcp"
      return 1
      ;;
    28)
      error_user "подключение к исходному серверу ${host}  порт  ${port} таймаут" \
        "Обычно порт не открыт：В security group в консоли облачного провайдера（firewall）разрешить в TCP ${port}，И выполнить на старом сервере ufw allow ${port}/tcp， или  firewall-cmd --add-port=${port}/tcp"
      return 1
      ;;
  esac
  return 0
}

# префлайт миграции：Адрес плана миграции вычисляется из той же ссылки，скачивание、После проверки — контроль нового сервера。
# Если на старом источнике нет плана миграции — тихо пропустить。вернуться 1 Обнаружена проблема, из‑за которой нельзя продолжить。
restore_preflight() {
  local download_url="$1" encryption_key="$2" mac_key="$3" iv="$4" decisions="$5"
  local plan_url work rc=0 summary
  plan_url="$(plan_url_from_bundle_url "$download_url")" || return 0
  work="$(mktemp -d "${TMPDIR:-/tmp}/docker-migrate-plan.XXXXXX")" || return 0
  log_line "адрес плана миграции：${plan_url}"
  if ! curl -fsS --globoff --max-time 30 --retry 2 -o "${work}/plan.enc" --url "$plan_url" \
    2>>"${DM_LOG_FILE:-/dev/null}"; then
    log_line "План миграции не получен（Старый сервер может быть на старой версии），пропустить префлайт миграции"
    rm -rf "$work"
    stage_end "Старый сервер не предоставил план миграции，пропущено"
    return 0
  fi
  plan_decrypt "${work}/plan.enc" "${work}/plan.json" "$encryption_key" "$mac_key" "$iv" || rc=$?
  if ((rc != 0)); then
    rm -rf "$work"
    if ((rc == 2)); then
      error_user "Ошибка проверки подписи плана миграции，Ссылка могла быть скопирована не полностью" "Скопируйте ссылку со старого сервера целиком заново"
      return 1
    fi
    log_line "План миграции не разобрать，пропустить префлайт миграции"
    stage_end "пропущено"
    return 0
  fi
  if ! preflight_run "${work}/plan.json" "$decisions" "$RESTORE_BASE_DIR"; then
    rm -rf "$work"
    return 1
  fi
  RESTORE_BASE_DIR="$(jq -r --arg d "$RESTORE_BASE_DIR" '.restore_base // $d' "$decisions")"
  summary="${PREFLIGHT_CONTAINERS:-0}  контейнеров · требуется примерно $(human "${PREFLIGHT_NEED_BYTES:-0}")"
  if [[ "$(jq '[.port_map, .skip_projects, .skip_containers, .auto_ip, .auto_subnet, .reuse_network, .keep_volumes] |
    map(length? // 0) | add' "$decisions" 2>/dev/null || echo 0)" != "0" ]]; then
    summary+=" · Скорректировано по вашему выбору"
  fi
  rm -rf "$work"
  stage_end "$summary"
}


restore_preflight_local_plan() {
  local plan_path="$1" encryption_key="$2" mac_key="$3" iv="$4" decisions="$5"
  local work rc=0 summary
  [[ -n "$plan_path" && -f "$plan_path" ]] || {
    stage_end "локальный план отсутствует，префлайт пропущен"
    return 0
  }
  work="$(mktemp -d "${TMPDIR:-/tmp}/docker-migrate-plan.XXXXXX")" || return 0
  cp -f "$plan_path" "${work}/plan.enc" || {
    rm -rf "$work"
    stage_end "Не удалось прочитать локальный план，префлайт пропущен"
    return 0
  }
  plan_decrypt "${work}/plan.enc" "${work}/plan.json" "$encryption_key" "$mac_key" "$iv" || rc=$?
  if ((rc != 0)); then
    rm -rf "$work"
    if ((rc == 2)); then
      error_user "Подпись плана миграции не совпадает" "соседний .meta/.plan Возможно повреждён или подменён"
      return 1
    fi
    stage_end "план нельзя разобрать，префлайт пропущен"
    return 0
  fi
  if ! preflight_run "${work}/plan.json" "$decisions" "$RESTORE_BASE_DIR"; then
    rm -rf "$work"
    return 1
  fi
  RESTORE_BASE_DIR="$(jq -r --arg d "$RESTORE_BASE_DIR" '.restore_base // $d' "$decisions")"
  summary="${PREFLIGHT_CONTAINERS:-0}  контейнеров · ≈ $(human "${PREFLIGHT_NEED_BYTES:-0}")"
  rm -rf "$work"
  stage_end "$summary"
}

restore_offline_main() {
  local input="${1:-}"
  if [[ -z "$input" ]]; then
    read -rp "введите архив（.tar.gz.enc） или  .meta путь к файлу: " input || true
  fi
  [[ -n "$input" ]] || {
    error_user "путь к архиву не указан"
    exit 1
  }
  if ! dm_load_package_meta "$input"; then
    error_user "Не удалось загрузить пакет или метаданные" \
      "нужно .enc Файл и соседние с ключами .meta（генерировать при резервном копировании）"
    exit 1
  fi
  restore_main "$(dm_synthetic_file_url "$DM_PKG_ARCHIVE" "$DM_PKG_FRAGMENT")"
}

# Выход до создания рабочего каталога восстановления：При сбое сообщить, где лог，при успехе удалить журнал。
restore_early_exit() {
  local rc="$1"
  trap - EXIT
  if ((rc == 0)); then
    log_finish 1
  else
    stage_fail
    [[ -z "${DM_LOG_FILE:-}" ]] || printf 'журнал：%s（при обращении в поддержку приложите этот файл）\n' "$DM_LOG_FILE" >&2
  fi
  exit "$rc"
}

restore_main() {
  local URL DOWNLOAD_URL EXPECTED_SHA256 ENCRYPTION_SCHEME ENCRYPTION_SECRET
  local ENCRYPTION_IV ENCRYPTION_MAC ENCRYPTION_KEY MAC_KEY tgz_bytes free_bytes
  local restore_started=$SECONDS decisions OFFLINE_MODE=0 LOCAL_ARCHIVE="" LOCAL_PLAN=""
  if [[ "${1:-}" == file://* ]]; then
    URL="$1"
    OFFLINE_MODE=1
    LOCAL_ARCHIVE="$(bundle_download_url "$URL")"
    LOCAL_ARCHIVE="${LOCAL_ARCHIVE#file://}"
    LOCAL_PLAN="$(dm_plan_path_for_archive "$LOCAL_ARCHIVE" 2>/dev/null || true)"
    [[ -f "$LOCAL_PLAN" ]] || LOCAL_PLAN=""
  else
    URL="$(restore_prompt_url "${1:-}")"
  fi
  log_init restore
  trap 'restore_early_exit $?' EXIT
  stage_begin 1 9 "проверка окружения"
  DOWNLOAD_URL="$(bundle_download_url "$URL")"
  EXPECTED_SHA256="$(bundle_expected_sha256 "$URL")"
  ENCRYPTION_SCHEME="$(bundle_encryption_scheme "$URL")"
  ENCRYPTION_SECRET="$(bundle_encryption_secret "$URL")"
  ENCRYPTION_IV="$(bundle_encryption_iv "$URL")"
  ENCRYPTION_MAC="$(bundle_encryption_mac "$URL")"
  # Принимаются только зашифрованные ссылки этого инструмента：сводка по источнику、параметры шифрования и HMAC должно быть полным。
  # Пакет миграции доступен для загрузки только пока работает скрипт на источнике，Не поддерживать ранние ссылки без шифрования и без digest。
  if [[ "$ENCRYPTION_SCHEME" != "$BUNDLE_ENCRYPTION_SCHEME" ]] ||
    ! valid_sha256 "$EXPECTED_SHA256" ||
    ! valid_hex_length "$ENCRYPTION_SECRET" 128 ||
    ! valid_hex_length "$ENCRYPTION_IV" 32 ||
    ! valid_hex_length "$ENCRYPTION_MAC" 64; then
    error_user "ссылка неполная，Не хватает частей для расшифровки и проверки" \
      "Скопируйте ссылку со старого сервера целиком；Если на старом сервере старая версия скрипта，Пересоздайте в актуальной версии"
    exit 1
  fi
  restore_ensure_deps
  stage_end "Docker $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo '?')"

  stage_begin 2 9 "префлайт миграции"
  RESTORE_BASE_DIR="${RESTORE_BASE:-$HOME/docker_migrate_restore}"
  decisions="$(mktemp "${TMPDIR:-/tmp}/docker-migrate-decisions.XXXXXX")"
  printf '{}\n' >"$decisions"
  if ((OFFLINE_MODE == 0)); then
    if ! restore_probe_source "$DOWNLOAD_URL"; then
      rm -f "$decisions"
      exit 1
    fi
  fi
  if [[ "${RESTORE_SKIP_PREFLIGHT:-0}" == "1" ]]; then
    stage_end "согласно RESTORE_SKIP_PREFLIGHT=1 пропустить"
  elif ((OFFLINE_MODE == 1)); then
    if ! restore_preflight_local_plan "$LOCAL_PLAN" "$(bundle_secret_encryption_key "$ENCRYPTION_SECRET")" \
      "$(bundle_secret_mac_key "$ENCRYPTION_SECRET")" "$ENCRYPTION_IV" "$decisions"; then
      rm -f "$decisions"
      exit 1
    fi
  elif ! restore_preflight "$DOWNLOAD_URL" "$(bundle_secret_encryption_key "$ENCRYPTION_SECRET")" \
    "$(bundle_secret_mac_key "$ENCRYPTION_SECRET")" "$ENCRYPTION_IV" "$decisions"; then
    rm -f "$decisions"
    exit 1
  fi
  if [[ "${RESTORE_CHECK_ONLY:-0}" == "1" ]]; then
    printf '\nпредпроверка пройдена，Ничего не загружено и не изменено。убрать --check Повторный запуск — и миграция начнётся。\n'
    print_decision_summary "$decisions"
    rm -f "$decisions"
    exit 0
  fi

  local BASE="$RESTORE_BASE_DIR"
  mkdir -p "$BASE"
  BASE="$(cd "$BASE" && pwd -P)" || {
    error_user "Нет доступа к каталогу восстановления：$BASE" "настройка RESTORE_BASE Укажите на доступный для записи каталог и повторите"
    exit 1
  }
  local SESSION_DIR
  SESSION_DIR="$(mktemp -d "${BASE}/restore.XXXXXX")" || {
    error_user "Не удалось создать рабочий каталог восстановления：$BASE" "выполнение df -h проверка места на диске，или задайте RESTORE_BASE указывает на другой каталог"
    exit 1
  }
  if ! restore_client_arm_session_cleanup "$BASE" "$SESSION_DIR"; then
    rmdir "$SESSION_DIR" 2>/dev/null || true
    exit 1
  fi
  mv "$decisions" "${SESSION_DIR}/decisions.json"
  decisions="${SESSION_DIR}/decisions.json"
  DM_RESTORE_DECISIONS="$decisions"
  local RID
  RID="$(basename "$DOWNLOAD_URL" | sed 's/\.tar\.gz.*$//' | tr -dc 'A-Za-z0-9_-')"
  [[ -n "$RID" ]] || RID="$(date +%s)"
  local TGZ="${SESSION_DIR}/bundle.tar.gz"
  local ENCRYPTED_BUNDLE="${SESSION_DIR}/bundle.tar.gz.enc"
  local DOWNLOAD_FILE="$ENCRYPTED_BUNDLE"
  local DOWNLOAD_PARTIAL="${DOWNLOAD_FILE}.partial"
  local HEADER_FILE="${SESSION_DIR}/download.headers"
  local OUTDIR="${SESSION_DIR}/unpacked"

  stage_begin 3 9 "скачивание пакета миграции"
  if ((OFFLINE_MODE == 1)); then
    log_line "офлайн-архив：${LOCAL_ARCHIVE}"
    if [[ ! -f "$LOCAL_ARCHIVE" ]]; then
      error_user "локальный архив не найден：$LOCAL_ARCHIVE"
      exit 1
    fi
    if ! cp -f "$LOCAL_ARCHIVE" "$DOWNLOAD_FILE"; then
      error_user "Не удалось скопировать локальный пакет миграции" "выполнение df -h проверьте место на диске и повторите"
      exit 1
    fi
    stage_end "$(human "$(progress_file_size "$DOWNLOAD_FILE")")"
  else
    log_line "адрес скачивания：${DOWNLOAD_URL}"
    if ! DM_PROGRESS_HINT="При длительном отсутствии прогресса，Проверьте firewall старого сервера и security group облачного провайдера" \
      run_with_progress "скачивание" "$DOWNLOAD_PARTIAL" "header:${HEADER_FILE}" \
      restore_download "$DOWNLOAD_URL" "$DOWNLOAD_PARTIAL" "$HEADER_FILE"; then
      fail_with_output "не удалось скачать пакет миграции" "$(log_tail_text 10)" \
        "Убедиться, что скрипт на старом сервере всё ещё работает，И проверить, открыт ли в firewall и security group порт загрузки"
      exit 1
    fi
    if ! mv "$DOWNLOAD_PARTIAL" "$DOWNLOAD_FILE"; then
      error_user "Не удалось сохранить скачанный пакет миграции" "выполнение df -h проверьте место на диске и повторите"
      exit 1
    fi
    stage_end "$(human "$(progress_file_size "$DOWNLOAD_FILE")")"
  fi

  stage_begin 4 9 "проверка и расшифровка"
  ENCRYPTION_KEY="$(bundle_secret_encryption_key "$ENCRYPTION_SECRET")"
  MAC_KEY="$(bundle_secret_mac_key "$ENCRYPTION_SECRET")"
  if ! run_with_activity "проверка дайджеста и подписи" verify_bundle_digests \
    "$ENCRYPTED_BUNDLE" "$MAC_KEY" "$ENCRYPTION_IV" \
    "$EXPECTED_SHA256" "$ENCRYPTION_MAC"; then
    error_user "Ошибка проверки digest или подписи пакета миграции，Файл мог быть изменён или ссылка неполная" \
      "После полного копирования ссылки — восстановить снова；Если снова неудача — перезапустите резервное копирование на старом сервере"
    exit 1
  fi
  if ! ensure_free_space "$SESSION_DIR" "$(progress_file_size "$ENCRYPTED_BUNDLE")" "расшифровать пакет миграции"; then
    exit 1
  fi
  if ! run_with_progress "расшифровка" "${TGZ}.partial.$$" \
    "$(progress_file_size "$ENCRYPTED_BUNDLE")" bundle_decrypt_file \
    "$ENCRYPTED_BUNDLE" "$TGZ" "$ENCRYPTION_KEY" "$ENCRYPTION_IV"; then
    rm -f "$TGZ"
    fail_with_output "не удалось расшифровать пакет миграции" "$(log_tail_text 10)" "выполнение df -h проверьте место на диске и повторите"
    exit 1
  fi
  ENCRYPTION_SECRET=""
  ENCRYPTION_KEY=""
  MAC_KEY=""
  # Шифротекст проверен и расшифрован，далее используется только открытый пакет；Как можно раньше освободить место полного пакета。
  [[ "${RESTORE_KEEP:-0}" == "1" ]] || rm -f "$ENCRYPTED_BUNDLE"
  if ! run_with_activity "проверить структуру архива" archive_layout_is_safe "$TGZ"; then
    error_user "Структура пакета миграции небезопасна или повреждена，отказ от распаковки" "заново создайте резервную копию на исходном сервере"
    exit 1
  fi
  mkdir -p "$OUTDIR"
  # размер после распаковки неизвестен；Образы в архиве обычно слабо сжимаются，по 1.5 завышенная оценка лишь для напоминания。
  tgz_bytes="$(progress_file_size "$TGZ")"
  free_bytes="$(free_disk_bytes "$SESSION_DIR")"
  if [[ "$free_bytes" =~ ^[0-9]+$ ]] && ((free_bytes < tgz_bytes * 3 / 2)); then
    warn_user "Свободного места на диске может не хватить для распаковки пакета миграции（требуется около $(human "$((tgz_bytes * 3 / 2))")）"
  fi
  if ! run_with_progress "распаковка" "count:${TGZ}.count" "$tgz_bytes" \
    restore_extract "$TGZ" "$OUTDIR" "${TGZ}.count"; then
    rm -f "${TGZ}.count"
    fail_with_output "не удалось распаковать пакет миграции" "$(log_tail_text 10)" "выполнение df -h проверьте место на диске и повторите"
    exit 1
  fi
  rm -f "${TGZ}.count"
  [[ "${RESTORE_KEEP:-0}" == "1" ]] || rm -f "$TGZ"

  local BUNDLE_DIR
  BUNDLE_DIR="$(restore_find_bundle_dir "$OUTDIR" "$RID" || true)"
  if [[ -z "$BUNDLE_DIR" || ! -f "${BUNDLE_DIR}/restore.sh" ]]; then
    error_user "Содержимое пакета миграции неполное：не найдено restore.sh" "заново создайте резервную копию на исходном сервере"
    exit 1
  fi
  if ! run_with_activity "проверка каждого файла" \
    verify_bundle_checksums "$BUNDLE_DIR"; then
    error_user "проверка файлов пакета не прошла，отклонить восстановление" "заново создайте резервную копию на исходном сервере"
    exit 1
  fi
  if ! bundle_manifest_is_safe "$BUNDLE_DIR"; then
    error_user "манифест в пакете повреждён（неверный формат или небезопасные пути），восстановление отклонено" "создайте резервную копию свежей версией скрипта на исходном сервере"
    exit 1
  fi
  stage_end "$(human "$tgz_bytes")"

  # Использовать встроенную в текущий скрипт исправленную версию restore.sh перезаписать старое в пакете restore.sh。
  write_bundle_restore_script "${BUNDLE_DIR}/restore.sh"

  local rc result_file="${SESSION_DIR}/restore-result.json" result_status result_stage rollback_dir
  local metrics total running paused stopped missing volumes binds
  local container_line="" data_line="" cleanup_line="" diagnostic_dir="" elapsed
  restore_client_begin_restore
  set +e
  DM_SUMMARY_ARMED=1
  RESTORE_CHECKSUM_VERIFIED=1 RESTORE_SESSION_DIR="$SESSION_DIR" \
    RESTORE_RESULT_FILE="$result_file" RESTORE_DEFER_FINAL_SUMMARY=1 \
    DM_STAGE_OFFSET=4 DM_STAGE_TOTAL=9 DM_SUMMARY_ARMED=1 \
    DM_PREFLIGHT_DONE=1 DM_RESTORE_DECISIONS="$decisions" \
    bash "${BUNDLE_DIR}/restore.sh"
  rc=$?
  set -e

  result_status=""
  result_stage="запуск скрипта восстановления"
  rollback_dir=""
  if [[ -s "$result_file" ]]; then
    result_status="$(jq -r '.status // empty' "$result_file" 2>/dev/null || true)"
    result_stage="$(jq -r '.stage // "запуск скрипта восстановления"' "$result_file" 2>/dev/null || true)"
    rollback_dir="$(jq -r '.rollback_dir // empty' "$result_file" 2>/dev/null || true)"
  fi
  if [[ -z "$result_status" ]]; then
    if ((rc == 0)); then
      result_status="SUCCESS"
    elif [[ "$rc" == "129" || "$rc" == "130" || "$rc" == "143" ]]; then
      result_status="INTERRUPTED"
    else
      result_status="FAILED"
    fi
  fi

  if [[ "$result_status" == "SUCCESS" ]]; then
    if [[ "${RESTORE_KEEP:-0}" == "1" ]]; then
      restore_client_preserve_session
    else
      restore_client_begin_cleanup
    fi
  elif [[ "${RESTORE_CLEAN_ALL:-0}" == "1" ]]; then
    restore_client_begin_cleanup
  else
    restore_client_preserve_session
  fi

  if [[ "$result_status" == "SUCCESS" ]]; then
    metrics="$(collect_restore_result_metrics "$BUNDLE_DIR")"
    IFS=$'\t' read -r total running paused stopped missing volumes binds <<<"$metrics"
    container_line="контейнер：${total}  （работа ${running} / пауза ${paused} / остановка ${stopped}"
    ((missing == 0)) || container_line+=" / отсутствует ${missing}"
    container_line+="）"
    data_line="данные：${volumes}   volume、${binds}   bind каталог"
    if [[ "${RESTORE_KEEP:-0}" == "1" ]]; then
      cleanup_line="файлы восстановления по RESTORE_KEEP=1 сохранить：$SESSION_DIR"
    else
      if run_with_activity "очистка временных файлов восстановления" restore_client_remove_session; then
        cleanup_line="скачанные файлы и временный каталог удалены"
        restore_client_finish_session
      else
        cleanup_line="восстановление успешно，Но часть загруженных файлов или временных каталогов не удалена，проверьте вручную"
        diagnostic_dir="$SESSION_DIR"
        restore_client_preserve_session
      fi
    fi
  else
    if [[ "${RESTORE_CLEAN_ALL:-0}" == "1" ]]; then
      if run_with_activity "очистка временных файлов восстановления" restore_client_remove_session; then
        cleanup_line="согласно RESTORE_CLEAN_ALL=1 Удалить загруженные файлы и временные каталоги"
        restore_client_finish_session
      else
        cleanup_line="RESTORE_CLEAN_ALL=1 очистка не завершена，проверьте вручную"
        diagnostic_dir="$SESSION_DIR"
        restore_client_preserve_session
      fi
    else
      cleanup_line="файлы восстановления сохранены，для удобства диагностики"
      diagnostic_dir="$SESSION_DIR"
    fi
  fi

  elapsed="$(format_elapsed "$((SECONDS - restore_started))")"
  print_restore_result_summary "$result_status" "$result_stage" "$container_line" "$data_line" \
    "$cleanup_line" "$diagnostic_dir" "$rollback_dir" "$elapsed"
  restore_client_finish_session
  if [[ "$result_status" == "SUCCESS" ]]; then
    log_finish 1
  else
    log_finish 0
  fi
  exit "$rc"
}

# --diagnose：Сбор информации для диагностики，Сформировать то, что можно сразу приложить к issue файлы внутри。
# читать только сведения，Не изменять контейнеры и данные；Перед записью скрыть ключи и пароли。

diagnose_section() {
  printf '\n===== %s =====\n' "$1"
}

run_diagnose() {
  local out log_dir restore_dir file
  out="${PWD}/docker_migrate_diagnose-$(date +%Y%m%d-%H%M%S).txt"
  log_dir="${DOCKER_MIGRATE_LOG_DIR:-${HOME:-/tmp}/docker_migrate_logs}"
  restore_dir="${RESTORE_BASE:-${HOME:-/tmp}/docker_migrate_restore}"
  printf 'Сбор диагностической информации……\n' >&2
  {
    # При сборе отдельные команды завершились с ошибкой（каталог не существует、утилита не установлена）это нормально，Нельзя прерывать весь отчёт。
    set +e +o pipefail
    log_environment diagnose
    diagnose_section "Docker информация"
    docker info 2>&1 | head -n 80
    diagnose_section "контейнер"
    docker ps -a --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}' 2>&1
    diagnose_section "сеть"
    docker network ls 2>&1
    diagnose_section "том данных"
    docker volume ls 2>&1
    diagnose_section "диск"
    df -h 2>&1
    diagnose_section "порт прослушивания"
    { ss -lntp 2>/dev/null || netstat -lntp 2>/dev/null || echo "ss / netstat все недоступны"; } | head -n 60
    diagnose_section "firewall"
    if command -v ufw >/dev/null 2>&1; then ufw status 2>&1; fi
    if command -v firewall-cmd >/dev/null 2>&1; then
      firewall-cmd --state 2>&1
      firewall-cmd --list-ports 2>&1
    fi
    diagnose_section "Недавние логи запуска（не более 3 экземпляр / копия，в конце каждой копии 300 стр.）"
    if [[ -d "$log_dir" ]]; then
      while IFS= read -r file; do
        [[ -n "$file" ]] || continue
        printf -- '--- %s\n' "$file"
        tail -n 300 "$file" 2>&1
      done < <(ls -1t "$log_dir"/*.log 2>/dev/null | head -n 3)
    else
      echo "Каталог логов не найден：$log_dir"
    fi
    diagnose_section "восстановить рабочий каталог"
    ls -la "$restore_dir" 2>&1 | head -n 30
    while IFS= read -r file; do
      [[ -n "$file" ]] || continue
      printf -- '--- %s\n' "$file"
      cat "$file" 2>&1
    done < <(find "$restore_dir" -maxdepth 2 -name 'restore-result.json' 2>/dev/null | head -n 5)
    diagnose_section "каталог материалов отката"
    ls -la "${RESTORE_ROLLBACK_BASE:-${HOME:-/tmp}/.docker_migrate_rollback}" 2>&1 | head -n 30
  } 2>&1 | log_redact >"$out"
  chmod 600 "$out" 2>/dev/null || true
  printf 'Диагностический файл создан：%s\n' "$out" >&2
  printf 'фиксация issue приложите этот файл。ключи и пароли скрыты，Перед отправкой тоже стоит перепроверить。\n' >&2
}

if [[ "${DOCKER_MIGRATE_LIB_ONLY:-0}" == "1" ]]; then
  return 0 2>/dev/null || exit 0
fi

#####################################
# Выбор режима
#####################################
REQUESTED_MODE=""
RESTORE_URL=""
RESTORE_OFFLINE_PATH=""
SERVE_INPUT=""
EXPORT_INPUT=""
EXPORT_DEST=""
declare -a ORIGINAL_ARGS=("$@")
for ((arg_i = 0; arg_i < ${#ORIGINAL_ARGS[@]}; arg_i++)); do
  case "${ORIGINAL_ARGS[$arg_i]}" in
    -h | --help)
      show_help
      exit 0
      ;;
    --backup) REQUESTED_MODE=1 ;;
    --serve | --serve-start)
      REQUESTED_MODE=2
      if ((arg_i + 1 < ${#ORIGINAL_ARGS[@]})) &&
        [[ "${ORIGINAL_ARGS[$((arg_i + 1))]}" != --* ]]; then
        SERVE_INPUT="${ORIGINAL_ARGS[$((arg_i + 1))]}"
      fi
      ;;
    --serve-stop) REQUESTED_MODE=3 ;;
    --diagnose) REQUESTED_MODE=diagnose ;;
    --export-package | --export)
      REQUESTED_MODE=7
      if ((arg_i + 1 < ${#ORIGINAL_ARGS[@]})) &&
        [[ "${ORIGINAL_ARGS[$((arg_i + 1))]}" != --* ]]; then
        EXPORT_INPUT="${ORIGINAL_ARGS[$((arg_i + 1))]}"
      fi
      if ((arg_i + 2 < ${#ORIGINAL_ARGS[@]})) &&
        [[ -n "${EXPORT_INPUT:-}" && "${ORIGINAL_ARGS[$((arg_i + 2))]}" != --* ]]; then
        EXPORT_DEST="${ORIGINAL_ARGS[$((arg_i + 2))]}"
      fi
      ;;
    --cleanup | --clean) REQUESTED_MODE=8 ;;
    --verbose | -v) DOCKER_MIGRATE_VERBOSE=1 ;;
    --check=*)
      REQUESTED_MODE=4
      export RESTORE_CHECK_ONLY=1
      RESTORE_URL="${ORIGINAL_ARGS[$arg_i]#*=}"
      ;;
    --restore=*)
      REQUESTED_MODE=4
      RESTORE_URL="${ORIGINAL_ARGS[$arg_i]#*=}"
      ;;
    --restore)
      REQUESTED_MODE=4
      if ((arg_i + 1 < ${#ORIGINAL_ARGS[@]})) &&
        [[ "${ORIGINAL_ARGS[$((arg_i + 1))]}" != --* ]]; then
        RESTORE_URL="${ORIGINAL_ARGS[$((arg_i + 1))]}"
      fi
      ;;
    --restore-offline=*)
      REQUESTED_MODE=5
      RESTORE_OFFLINE_PATH="${ORIGINAL_ARGS[$arg_i]#*=}"
      ;;
    --restore-offline)
      REQUESTED_MODE=5
      if ((arg_i + 1 < ${#ORIGINAL_ARGS[@]})) &&
        [[ "${ORIGINAL_ARGS[$((arg_i + 1))]}" != --* ]]; then
        RESTORE_OFFLINE_PATH="${ORIGINAL_ARGS[$((arg_i + 1))]}"
      fi
      ;;
  esac
done

export DOCKER_MIGRATE_VERBOSE="${DOCKER_MIGRATE_VERBOSE:-0}"

if [[ -n "$REQUESTED_MODE" ]]; then
  MODE_PICK="$REQUESTED_MODE"
elif [[ -t 0 ]]; then
  show_banner
  echo "Выберите действие:"
  echo "  1) Создать резервную копию контейнеров"
  echo "  2) Запустить сервер раздачи"
  echo "  3) Остановить сервер раздачи"
  echo "  4) Восстановление через сеть"
  echo "  5) Восстановление из архива (офлайн)"
  echo "  6) Диагностика"
  echo "  7) Упаковать пакет (.enc + .meta + .plan)"
  echo "  8) Очистить данные скрипта"
  read -rp "Номер пункта [Enter=1]: " MODE_PICK || true
  MODE_PICK="${MODE_PICK:-1}"
else
  MODE_PICK=1
fi

case "$MODE_PICK" in
  1) : ;;
  2)
    serve_start_main "$SERVE_INPUT"
    exit 0
    ;;
  3)
    serve_stop_main
    exit 0
    ;;
  4)
    restore_main "$RESTORE_URL"
    exit 0
    ;;
  5)
    restore_offline_main "$RESTORE_OFFLINE_PATH"
    exit 0
    ;;
  6 | diagnose)
    run_diagnose
    exit 0
    ;;
  7)
    package_export_main "$EXPORT_INPUT" "$EXPORT_DEST"
    exit 0
    ;;
  8)
    package_cleanup_main
    exit 0
    ;;
  *)
    RED "[ERR] Неверный выбор: ${MODE_PICK}"
    exit 1
    ;;
esac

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

#####################################
# выбор контейнера（поддержка compose группировка）
#####################################
stage_begin 2 7 "выбор контейнеров"
if [[ -n "$INCLUDE_LIST" ]]; then
  declare -A INCLUDE_ID_BY_NAME=()
  include_container_count=0
  while IFS=$'\t' read -r id n; do
    [[ -n "$id" && -n "$n" ]] || continue
    INCLUDE_ID_BY_NAME["$n"]="$id"
    include_container_count=$((include_container_count + 1))
  done < <(docker ps -a --format '{{.ID}}\t{{.Names}}')
  ((include_container_count > 0)) || {
    error_user "На этой машине нет контейнеров（Работает или остановлен）"
    exit 1
  }
  IFS=',' read -r -a NAMES <<<"$INCLUDE_LIST"
  for n in "${NAMES[@]}"; do
    n="$(echo "$n" | xargs)"
    [[ -z "$n" ]] && continue
    # однократно установить точное name -> ID индекс，избегать для каждого --include имена пересканировать заново Docker。
    id="${INCLUDE_ID_BY_NAME[$n]:-}"
    if [[ -n "$id" ]]; then
      IDS+=("$id")
    else
      warn_user "контейнер не найден：$n"
    fi
  done
  ((${#IDS[@]})) || {
    error_user "--include Ни один контейнер не найден" "выполнение docker ps -a подтвердить имя контейнера"
    exit 1
  }
else
  mapfile -t PS_LINES < <(docker ps -a --format '{{.ID}} {{.Names}}')
  ((${#PS_LINES[@]})) || {
    error_user "На этой машине нет контейнеров（Работает или остановлен）"
    exit 1
  }

  declare -a STANDALONE_IDS=()
  declare -a STANDALONE_NAMES=()
  declare -A NAME_OF_ID=()
  declare -A GROUP_IDS=()
  declare -A GROUP_LABELS=()
  declare -A GROUP_SEEN=()
  declare -a GROUP_KEYS=()
  declare -a PANEL_CONTAINERS=()
  declare -A PANEL_WARN_OF=()

  scan_total=${#PS_LINES[@]}
  scan_index=0
  detail "определить контейнер и Compose группировка（всего ${scan_total}  ）"
  for line in "${PS_LINES[@]}"; do
    scan_index=$((scan_index + 1))
    id="${line%% *}"
    cname="${line#* }"
    [[ -z "$cname" || "$cname" == "$id" ]] && cname="$id"
    progress_count "идентификация контейнера" "$scan_index" "$scan_total" "$cname"
    NAME_OF_ID["$id"]="$cname"

    j="$(docker inspect "$id")"
    proj=$(jq -r '.[0].Config.Labels["com.docker.compose.project"] // empty' <<<"$j")
    wdir=$(jq -r '.[0].Config.Labels["com.docker.compose.project.working_dir"] // empty' <<<"$j")

    # Обнаружение управляющего контейнера панели：btpanel/baota/1Panel собственный — пометить предупреждением
    panel_warn=""
    img_name="$(jq -r '.[0].Config.Image // ""' <<<"$j")"
    case "$img_name" in
      *btpanel* | *baota* | *1panel* | *1Panel*)
        PANEL_CONTAINERS+=("$id")
        panel_warn=" [⚡ контейнеры в панели，Миграция может нарушить работу панели управления]"
        ;;
    esac
    # Найти контейнеры, монтирующие критичные пути панели
    mounts_json="$(jq -r '.[0].Mounts[]?.Source // empty' <<<"$j" 2>/dev/null || true)"
    case "$mounts_json" in
      *"/www/server/panel/"* | *"/opt/1panel/"*)
        if [[ -z "$panel_warn" ]]; then
          PANEL_CONTAINERS+=("$id")
          panel_warn=" [⚡ Смонтированы критичные пути панели，Подтвердите, что это управляющий контейнер]"
        fi
        ;;
    esac
    PANEL_WARN_OF["$id"]="$panel_warn"
    # совместимость docker-compose v1（ нет  working_dir label）：  v1   project контейнер также относится к compose группа。
    # v1 отсутствует working_dir  время ，использовать compose config_files Родительский каталог первого файла как wdir。
    if [[ -z "$wdir" && -n "$proj" ]]; then
      cfgs_raw=$(jq -r '.[0].Config.Labels["com.docker.compose.project.config_files"] // empty' <<<"$j")
      if [[ -n "$cfgs_raw" ]]; then
        mapfile -t cfgs_arr < <(compose_config_files_split "$cfgs_raw")
        for cfg in "${cfgs_arr[@]}"; do
          cfg="${cfg#./}"
          if [[ -n "$cfg" ]]; then
            d="$(dirname "$cfg")"
            if [[ "$cfg" == /* ]]; then wdir="$d"; else wdir="${PWD}/${d}"; fi
            break
          fi
        done
      fi
    fi
    if [[ -n "$proj" && -n "$wdir" ]]; then
      key="${proj}|${wdir}"
      if [[ -z "${GROUP_SEEN[$key]:-}" ]]; then
        GROUP_SEEN["$key"]=1
        GROUP_IDS["$key"]="$id"
        GROUP_LABELS["$key"]="$cname"
        GROUP_KEYS+=("$key")
      else
        GROUP_IDS["$key"]="${GROUP_IDS[$key]} $id"
        GROUP_LABELS["$key"]="${GROUP_LABELS[$key]} $cname"
      fi
    else
      STANDALONE_IDS+=("$id")
      STANDALONE_NAMES+=("$cname")
    fi
  done

  # критическое исправление：только один контейнер compose проект классифицируется как“отдельный контейнер”。
  # таким образом danmu_api Такие одноконтейнерные проекты пойдут по docker run путь восстановления， из  inspect восстановление -p порт。
  if ((${#GROUP_KEYS[@]})); then
    declare -a TRUE_GROUP_KEYS=()
    for key in "${GROUP_KEYS[@]}"; do
      cnt=0
      for cid in ${GROUP_IDS[$key]}; do cnt=$((cnt + 1)); done
      if ((cnt > 1)); then
        TRUE_GROUP_KEYS+=("$key")
      else
        for cid in ${GROUP_IDS[$key]}; do
          STANDALONE_IDS+=("$cid")
          STANDALONE_NAMES+=("${NAME_OF_ID[$cid]}")
        done
      fi
    done
    GROUP_KEYS=("${TRUE_GROUP_KEYS[@]}")
  fi

  declare -a MENU_KIND=()
  declare -a MENU_VAL=()
  idx=0
  stage_hold
  if ((${#STANDALONE_IDS[@]})); then
    BLUE "независимый docker контейнер："
    for i in "${!STANDALONE_IDS[@]}"; do
      idx=$((idx + 1))
      id="${STANDALONE_IDS[$i]}"
      name="${STANDALONE_NAMES[$i]}"
      pw="${PANEL_WARN_OF[$id]:-}"
      printf " %2d) %s%s\n" "$idx" "$name" "$pw"
      MENU_KIND[$idx]="single"
      MENU_VAL[$idx]="$id"
    done
    echo ""
  fi

  if ((${#PANEL_CONTAINERS[@]})); then
    YEL " ⚡ подсказка：Обнаружен управляющий контейнер панели（btpanel/1Panel/baota），Миграция может нарушить интерфейс панели。"
    YEL "    Рекомендуется мигрировать только рабочие контейнеры，Исключить управляющий контейнер панели。"
    echo ""
  fi

  if ((${#GROUP_KEYS[@]})); then
    BLUE "docker compose группа контейнеров："
    for key in "${GROUP_KEYS[@]}"; do
      idx=$((idx + 1))
      label_display=""
      for cname in ${GROUP_LABELS[$key]}; do label_display+="〖${cname}〗"; done
      printf " %2d) %s\n" "$idx" "$label_display"
      MENU_KIND[$idx]="compose"
      MENU_VAL[$idx]="$key"
    done
    echo ""
  fi

  if ((idx == 0)); then
    error_user "Нет контейнеров для миграции"
    exit 1
  fi

  if [[ ! -t 0 ]]; then
    error_user "В неинтерактивном режиме нельзя выбрать контейнеры" "  --include=имя контейнера1,имя контейнера2 Указать контейнеры для миграции"
    exit 1
  fi
  read -rp "Введите номера контейнеров для миграции [Enter=всё / разделение запятыми，например 1,3]： " PICK
  if [[ -z "$PICK" ]]; then
    IDS=("${STANDALONE_IDS[@]}")
    for key in "${GROUP_KEYS[@]}"; do
      for cid in ${GROUP_IDS[$key]}; do IDS+=("$cid"); done
    done
  else
    IFS=',' read -r -a INDEX_LIST <<<"$PICK"
    declare -A SEEN_ID=()
    for t in "${INDEX_LIST[@]}"; do
      t="$(echo "$t" | xargs)"
      [[ -z "$t" ]] && continue
      if ! [[ "$t" =~ ^[0-9]+$ ]]; then
        warn_user "игнорировать недопустимый номер：$t"
        continue
      fi
      num="$t"
      if ((num < 1 || num > idx)); then
        warn_user "Игнорировать номера вне диапазона：$t"
        continue
      fi
      kind="${MENU_KIND[$num]}"
      val="${MENU_VAL[$num]}"
      if [[ "$kind" == "single" ]]; then
        cid="$val"
        if [[ -z "${SEEN_ID[$cid]:-}" ]]; then
          SEEN_ID["$cid"]=1
          IDS+=("$cid")
        fi
      elif [[ "$kind" == "compose" ]]; then
        for cid in ${GROUP_IDS[$val]}; do
          if [[ -z "${SEEN_ID[$cid]:-}" ]]; then
            SEEN_ID["$cid"]=1
            IDS+=("$cid")
          fi
        done
      fi
    done
    ((${#IDS[@]})) || {
      error_user "Не выбран ни один контейнер"
      exit 1
    }
  fi
fi

#####################################
# Автоматически включить зависимые контейнеры
#####################################
# --network/--pid/--ipc container:X контейнер покидает X не удалось запустить，автоматически X мигрировать вместе。
dependency_added=1
while ((dependency_added == 1)); do
  dependency_added=0
  for id in "${IDS[@]}"; do
    while IFS= read -r dep_mode; do
      [[ "$dep_mode" == container:* ]] || continue
      dep_ref="${dep_mode#container:}"
      dep_id="$(docker inspect -f '{{.Id}}' "$dep_ref" 2>/dev/null || true)"
      if [[ -z "$dep_id" ]]; then
        BACKUP_FAILURES+=("контейнер ${id} зависимый контейнер ${dep_ref:0:12} не существует")
        continue
      fi
      dep_selected=0
      for existing in "${IDS[@]}"; do
        [[ "$dep_id" != "$existing"* ]] || dep_selected=1
      done
      ((dep_selected == 0)) || continue
      dep_name="$(docker inspect -f '{{.Name}}' "$dep_id" 2>/dev/null | sed 's#^/##')"
      warn_user "Автоматически добавить зависимые контейнеры ${dep_name:-${dep_id:0:12}}（Выбранные контейнеры используют её сеть，нужно мигрировать вместе）"
      IDS+=("${dep_id:0:12}")
      dependency_added=1
    done < <(docker inspect -f '{{.HostConfig.NetworkMode}}
{{.HostConfig.PidMode}}
{{.HostConfig.IpcMode}}' "$id" 2>/dev/null || true)
    ((dependency_added == 0)) || break
  done
done

# shellcheck disable=SC2154
stage_end "${#IDS[@]}  контейнеров"

#####################################
# сбор метаданных
#####################################
stage_begin 3 7 "чтение конфигурации"
declare -A IMGSET=()
declare -A NETWORKS=()
declare -A CONTAINER_NAME=()
declare -A CONTAINER_IS_COMPOSE=()
declare -A COMPOSE_GROUP=()
declare -A COMPOSE_CFGS=()
declare -A SELECTED_COMPOSE_COUNT=()
declare -A COMPOSE_SERVICE_COUNT=()
declare -A SELECTED_INSPECT_JSON=()

# критическое исправление：Пересчитать статистику по финально выбранным контейнерам compose число групп，Чтобы этап меню не классифицировался как один контейнер，Этап метаданных снова отнесён к категории compose。
metadata_total=${#IDS[@]}
metadata_index=0
for id in "${IDS[@]}"; do
  metadata_index=$((metadata_index + 1))
  jtmp="$(docker inspect "$id")"
  progress_count "анализ контейнеров" "$metadata_index" "$metadata_total" "$(jq -r '.[0].Name | ltrimstr("/")' <<<"$jtmp")"
  SELECTED_INSPECT_JSON["$id"]="$jtmp"
  projtmp=$(jq -r '.[0].Config.Labels["com.docker.compose.project"] // empty' <<<"$jtmp")
  wdirtmp=$(jq -r '.[0].Config.Labels["com.docker.compose.project.working_dir"] // empty' <<<"$jtmp")
  # совместимость v1：отсутствует working_dir при извлечении из config_files вывести
  if [[ -z "$wdirtmp" && -n "$projtmp" ]]; then
    cfgstmp=$(jq -r '.[0].Config.Labels["com.docker.compose.project.config_files"] // empty' <<<"$jtmp")
    if [[ -n "$cfgstmp" ]]; then
      mapfile -t cfgs_tmp < <(compose_config_files_split "$cfgstmp")
      for ct in "${cfgs_tmp[@]}"; do
        ct="${ct#./}"
        if [[ -n "$ct" ]]; then
          if [[ "$ct" == /* ]]; then wdirtmp="$(dirname "$ct")"; else wdirtmp="${PWD}/$(dirname "$ct")"; fi
          break
        fi
      done
    fi
  fi
  if [[ -n "$projtmp" && -n "$wdirtmp" ]]; then
    keytmp="${projtmp}|${wdirtmp}"
    SELECTED_COMPOSE_COUNT["$keytmp"]=$((${SELECTED_COMPOSE_COUNT["$keytmp"]:-0} + 1))
  fi
done

metadata_index=0
for id in "${IDS[@]}"; do
  metadata_index=$((metadata_index + 1))
  j="${SELECTED_INSPECT_JSON[$id]}"
  name=$(jq -r '.[0].Name | ltrimstr("/")' <<<"$j")
  progress_count "читать конфигурацию контейнера" "$metadata_index" "$metadata_total" "$name"
  img=$(jq -r '.[0].Config.Image' <<<"$j")
  CONTAINER_NAME["$id"]="$name"
  IMGSET["$img"]=1

  proj=$(jq -r '.[0].Config.Labels["com.docker.compose.project"] // empty' <<<"$j")
  wdir=$(jq -r '.[0].Config.Labels["com.docker.compose.project.working_dir"] // empty' <<<"$j")
  cfgs=$(jq -r '.[0].Config.Labels["com.docker.compose.project.config_files"] // empty' <<<"$j")
  # совместимость v1：отсутствует working_dir при извлечении из config_files вывести
  if [[ -z "$wdir" && -n "$proj" ]]; then
    if [[ -n "$cfgs" ]]; then
      mapfile -t cfgs_arr < <(compose_config_files_split "$cfgs")
      for cg in "${cfgs_arr[@]}"; do
        cg="${cg#./}"
        if [[ -n "$cg" ]]; then
          if [[ "$cg" == /* ]]; then wdir="$(dirname "$cg")"; else wdir="${PWD}/$(dirname "$cg")"; fi
          break
        fi
      done
    fi
  fi
  key=""
  if [[ -n "$proj" && -n "$wdir" ]]; then
    key="${proj}|${wdir}"
  fi

  if [[ -n "$key" && "${SELECTED_COMPOSE_COUNT[$key]:-0}" -gt 1 ]]; then
    COMPOSE_GROUP["$key"]=1
    [[ -n "$cfgs" ]] && COMPOSE_CFGS["$key"]="$cfgs"
    CONTAINER_IS_COMPOSE["$id"]=1
    compose_service="$(jq -r '.[0].Config.Labels["com.docker.compose.service"] // empty' <<<"$j")"
    if [[ -n "$compose_service" ]]; then
      service_key="${key}|${compose_service}"
      COMPOSE_SERVICE_COUNT["$service_key"]=$((${COMPOSE_SERVICE_COUNT["$service_key"]:-0} + 1))
    else
      BACKUP_FAILURES+=("Compose в контейнере отсутствует service метка：$name")
    fi
  else
    CONTAINER_IS_COMPOSE["$id"]=0
  fi

  # Сохранить все не встроенные сети выбранных контейнеров。несколько сервисов Compose   external сеть
  # Также зависит от полноты здесь driver/IPAM/options，Нельзя собирать только сети отдельных контейнеров。
  mapfile -t nets < <(jq -r '.[0].NetworkSettings.Networks | keys[]?' <<<"$j" || true)
  for n in "${nets[@]}"; do
    case "$n" in bridge | host | none) : ;; *) NETWORKS["$n"]=1 ;; esac
  done

  echo "$j" >"${BUNDLE}/meta/${name}.inspect.json"
done

# Сохранить определения пользовательских сетей выбранных контейнеров，А не только имя сети。
for network_name in "${!NETWORKS[@]}"; do
  network_id="$(printf '%s' "$network_name" | cksum | awk '{print $1}')"
  if ! docker network inspect "$network_name" | jq '.[0] | {
      name: .Name,
      driver: (.Driver // "bridge"),
      internal: (.Internal // false),
      attachable: (.Attachable // false),
      enable_ipv6: (.EnableIPv6 // false),
      options: (.Options // {}),
      labels: (.Labels // {}),
      ipam: {
        driver: (.IPAM.Driver // "default"),
        options: (.IPAM.Options // {}),
        config: (.IPAM.Config // [])
      }
    }' >"${BUNDLE}/networks/${network_id}.json"; then
    BACKUP_FAILURES+=("Не удалось собрать метаданные сети：$network_name")
  fi
done

#####################################
# упаковка Compose конфигурация（абсолютный/относительный путь）
#####################################
if ((${#COMPOSE_GROUP[@]})); then
  detail "упаковка Docker Compose конфигурация проекта"
  compose_total=${#COMPOSE_GROUP[@]}
  compose_index=0
  for key in "${!COMPOSE_GROUP[@]}"; do
    compose_index=$((compose_index + 1))
    proj="${key%%|*}"
    wdir="${key#*|}"
    progress_count "сбор Compose конфигурация" "$compose_index" "$compose_total" "$proj"
    dest="${BUNDLE}/compose/${proj}"
    mkdir -p "$dest"
    cfgs="${COMPOSE_CFGS[$key]:-}"
    declare -a CFG_SOURCE_ARGS=()

    # Labels Docker часто хранят путь панели (1Panel: /data/compose/…), а файлы уже в другом каталоге.
    resolved_line=""
    if ! resolved_line="$(compose_resolve_project_files "$proj" "$wdir" "$cfgs")"; then
      BACKUP_FAILURES+=("Compose отсутствует файл конфигурации：${cfgs:-$wdir}")
      continue
    fi
    wdir="${resolved_line%%$'\t'*}"
    cfgs="${resolved_line#*$'\t'}"
    COMPOSE_CFGS["$key"]="$cfgs"

    if [[ -n "$cfgs" ]]; then
      mapfile -t CFG_ARR < <(compose_config_files_split "$cfgs")
      for cfg in "${CFG_ARR[@]}"; do
        cfg="${cfg#./}"
        [[ -z "$cfg" ]] && continue
        src=""
        if [[ "$cfg" == /* ]]; then
          src="$cfg"
        elif [[ -n "$wdir" ]]; then
          src="${wdir}/${cfg}"
        else
          src="$cfg"
        fi
        if [[ -f "$src" ]]; then
          cp -a "$src" "$dest/"
          CFG_SOURCE_ARGS+=(-f "$src")
        else
          BACKUP_FAILURES+=("Compose отсутствует файл конфигурации：$src")
        fi
      done
    fi

    for f in docker-compose.yml docker-compose.yaml compose.yml compose.yaml .env docker-compose.override.yml compose.override.yaml; do
      if [[ -n "$wdir" && -f "${wdir}/${f}" ]]; then
        cp -a "${wdir}/${f}" "$dest/" 2>/dev/null || true
      fi
    done

    # использовать всё -f Файл формирует нормативную конфигурацию，Объединить файлы override и разобрать env_file。
    if ((${#CFG_SOURCE_ARGS[@]} > 0)); then
      resolved_tmp="${dest}/.resolved_config.yml.tmp"
      detail "разбор Compose конфигурация：$proj"
      compose_log="${DM_LOG_FILE:-/dev/null}"
      if docker compose version >/dev/null 2>&1 &&
        { docker compose -p "$proj" --project-directory "$wdir" "${CFG_SOURCE_ARGS[@]}" config --no-path-resolution >"$resolved_tmp" 2>>"$compose_log" ||
          docker compose -p "$proj" --project-directory "$wdir" "${CFG_SOURCE_ARGS[@]}" config >"$resolved_tmp" 2>>"$compose_log"; }; then
        mv "$resolved_tmp" "${dest}/_resolved_config.yml"
      elif command -v docker-compose >/dev/null 2>&1 &&
        (cd "$wdir" && docker-compose -p "$proj" "${CFG_SOURCE_ARGS[@]}" config) >"$resolved_tmp" 2>>"$compose_log"; then
        mv "$resolved_tmp" "${dest}/_resolved_config.yml"
      else
        rm -f "$resolved_tmp"
        warn_user "Compose проект ${proj} Не удалось сформировать разобранную конфигурацию，Будет использован исходный файл конфигурации"
      fi
    fi

    # откат к исходной конфигурации：собрать типичные env_file Сохранить синтаксис и относительную структуру каталогов。
    for cfg in "$dest"/*.yml "$dest"/*.yaml; do
      [[ -f "$cfg" ]] || continue
      while IFS= read -r ef; do
        ef="${ef#./}"
        [[ -z "$ef" ]] && continue
        if [[ "$ef" == /* ]]; then
          if [[ -f "$ef" ]]; then
            env_id="$(printf '%s' "$ef" | cksum | awk '{print $1}')"
            stored="_env_files/${env_id}_$(basename "$ef")"
            mkdir -p "${dest}/$(dirname "$stored")"
            cp -a "$ef" "${dest}/${stored}"
            jq -cn --arg source "$ef" --arg stored "$stored" \
              '{source:$source,stored:$stored}' >>"${dest}/.env_file_map.jsonl"
          fi
        elif [[ -n "$wdir" && -f "${wdir}/${ef}" ]]; then
          mkdir -p "${dest}/$(dirname "$ef")"
          cp -a "${wdir}/${ef}" "${dest}/${ef}"
        fi
      done < <(compose_env_file_refs "$cfg" || true)
    done
  done
fi

# Проблемы конфигурации при чтении сообщать до остановки，Не останавливать старый сервер впустую из‑за одной ошибки конфигурации。
for service_key in "${!COMPOSE_SERVICE_COUNT[@]}"; do
  if ((${COMPOSE_SERVICE_COUNT[$service_key]} > 1)); then
    BACKUP_FAILURES+=("Compose у службы несколько реплик，Нельзя сохранить writable layer по каждому контейнеру：${service_key##*|}")
  fi
done
if ((${#BACKUP_FAILURES[@]} > 0)); then
  case "${BACKUP_FAILURES[0]}" in
    "Compose у службы несколько реплик"*) failure_hint="Мигрируйте только с одной репликой Compose служба，Или сначала уменьшить число реплик до 1" ;;
    "Compose отсутствует файл конфигурации"*) failure_hint="Укажите каталог с актуальным compose.yml (скрипт спросит интерактивно) или задайте DOCKER_MIGRATE_COMPOSE_PATHS=имя_проекта:/путь. Либо пересоздайте стек из нового каталога: cd /путь && docker compose up -d" ;;
    *"зависимый контейнер"*) failure_hint="Сначала запустите контейнеры, от которых зависит，Или мигрировать оба контейнера вместе" ;;
    *) failure_hint="работа --diagnose Собрать диагностический пакет и сообщить о проблеме" ;;
  esac
  error_user "${BACKUP_FAILURES[0]}" "$failure_hint"
  exit 1
fi

#####################################
# Заранее загрузить образ для операций с volume，Не включать время загрузки в окно остановки для снимка
#####################################
if docker image inspect alpine:3.20 >/dev/null 2>&1; then
  detail "образ для операций с томами alpine:3.20 уже существует"
else
  DM_PROGRESS_HINT="загрузка из Docker Hub скачивание，при медленной сети может занять несколько минут" \
    run_with_activity "Загрузить образ для операций с volume alpine:3.20" dm_quiet docker pull alpine:3.20 ||
    warn_user "не удаётся загрузить alpine:3.20，Сбой возможен при упаковке volume"
fi

#####################################
# Проверить, пишут ли невыбранные контейнеры в общие mount
#####################################
declare -a SHARED_MOUNT_ROWS=()
mapfile -t SHARED_MOUNT_ROWS < <(
  run_with_activity "Проверить данные, общие с другими контейнерами" \
    collect_shared_running_containers "${IDS[@]}"
)
if ((${#SHARED_MOUNT_ROWS[@]} > 0)); then
  stage_hold
  for shared_row in "${SHARED_MOUNT_ROWS[@]}"; do
    IFS=$'\t' read -r _ shared_name shared_reason <<<"$shared_row"
    warn_user "невыбранные контейнеры ${shared_name} Используются одни и те же данные（${shared_reason}）"
  done

  if ((NO_STOP == 1)); then
    error_user "--no-stop Нельзя гарантировать согласованность общих данных，резервное копирование отменено" \
      "остановить эти контейнеры，или убрать --no-stop Скрипт временно остановит и сам восстановит их"
    exit 1
  fi

  stop_shared=0
  if [[ -t 0 ]]; then
    read -rp "Временно остановить эти контейнеры?？После резервного копирования — автоматическое восстановление。[Y/n] " STOP_SHARED
    STOP_SHARED=${STOP_SHARED:-Y}
    [[ "$STOP_SHARED" =~ ^[Yy]$ ]] && stop_shared=1
  elif [[ "${STOP_SHARED_MOUNTS:-0}" == "1" ]]; then
    stop_shared=1
  fi
  if ((stop_shared == 0)); then
    error_user "Контейнеры с общими данными, остановку которых не разрешили，Резервное копирование отменено, чтобы не получить несогласованные данные" \
      "В неинтерактивном режиме можно задать STOP_SHARED_MOUNTS=1 Разрешить временную остановку"
    exit 1
  fi

  declare -a SHARED_STOP_NAMES=()
  for shared_row in "${SHARED_MOUNT_ROWS[@]}"; do
    IFS=$'\t' read -r _ shared_name _ <<<"$shared_row"
    shared_state="$(docker inspect -f '{{.State.Status}}' "$shared_name" 2>/dev/null || echo running)"
    detail "Временно остановить контейнеры с общими данными：${shared_name}"
    # Write-ahead： в  unpause/stop зарегистрировать исходное состояние до；Сигнал можно безопасно обработать после любой команды。
    STOPPED_ON_BACKUP+=("${shared_name}"$'\t'"${shared_state}")
    [[ "$shared_state" != "paused" ]] || dm_quiet docker unpause "$shared_name" || true
    SHARED_STOP_NAMES+=("$shared_name")
  done
  if ! docker_stop_batch_verified \
    "Остановить контейнеры с общими данными（${#SHARED_STOP_NAMES[@]}  ）" "${SHARED_STOP_NAMES[@]}"; then
    error_user "Не все контейнеры с общими данными остановлены，резервное копирование отменено" "выполнение docker ps Проверить состояние этих контейнеров"
    exit 1
  fi
fi
stage_end "${#IDS[@]}  контейнеров"

#####################################
# окно простоя（необязательно）
#####################################
stage_begin 4 7 "остановка и упаковка данных"
DOWNTIME_STARTED=$SECONDS
if ((NO_STOP == 1)); then
  warn_user "использовать --no-stop резервное копирование без остановки，Данные stateful-служб (БД и т. п.) могут быть несогласованными"
else
  # неинтерактивный запуск（задача по расписанию、nohup、конвейер） время  stdin возможно уже закрыто；read прочитано EOF
  # нельзя запустить set -e прервать，Продолжить остановку по умолчанию для согласованного бэкапа。
  STOPNOW=""
  if [[ -t 0 ]]; then
    stage_hold
    read -rp "Временно ли останавливать выбранные контейнеры ради согласованности данных？Сразу после упаковки — восстановление。[Y/n] " STOPNOW || true
  fi
  STOPNOW=${STOPNOW:-Y}
  if [[ "$STOPNOW" =~ ^[Yy]$ ]]; then
    total_count=${#IDS[@]}
    idx=0
    declare -a SOURCE_STOP_NAMES=()
    for id in "${IDS[@]}"; do
      idx=$((idx + 1))
      n="${CONTAINER_NAME[$id]}"
      source_state_row="$(docker inspect -f '{{.State.Running}} {{.State.Status}}' \
        "$id" 2>/dev/null || echo 'false missing')"
      read -r was_running source_state <<<"$source_state_row"
      if [[ "$was_running" != "true" ]]; then
        detail "простой ${idx}/${total_count}：${n} изначально уже остановлен"
        continue
      fi
      detail "простой ${idx}/${total_count}：${n}"
      # Write-ahead：Сначала зарегистрировать, потом менять состояние исходного контейнера，чтобы избежать TERM попадает в stop между добавлением в массив。
      STOPPED_ON_BACKUP+=("${n}"$'\t'"${source_state}")
      [[ "$source_state" != "paused" ]] || dm_quiet docker unpause "$n" || true
      SOURCE_STOP_NAMES+=("$n")
    done
    DOWNTIME_STARTED=$SECONDS
    if ! docker_stop_batch_verified \
      "остановить выбранные контейнеры（${#SOURCE_STOP_NAMES[@]}  ）" "${SOURCE_STOP_NAMES[@]}"; then
      error_user "Не все выбранные контейнеры остановлены，Резервное копирование отменено, чтобы не получить несогласованные данные" "выполнение docker ps проверить состояние контейнера"
      exit 1
    fi
  else
    warn_user "Выбрано резервное копирование без остановки，Данные stateful-служб (БД и т. п.) могут быть несогласованными"
  fi
fi

#####################################
# захват контейнера writable layer
#####################################
detail "проверка RW-слоя контейнера"

# Дальше достаточно сохранить временные snapshot-образы；его родительский слой образа будет docker image save автоматически включать。
IMGSET=()
snapshot_total=${#IDS[@]}
snapshot_index=0
for id in "${IDS[@]}"; do
  snapshot_index=$((snapshot_index + 1))
  n="${CONTAINER_NAME[$id]}"
  snapshot_image="$(snapshot_image_ref "$RID" "$id")"
  snapshot_reason="$(container_snapshot_reason "$id" "${BUNDLE}/meta/${n}.inspect.json")"
  if [[ -z "$snapshot_reason" ]]; then
    original_image="$(jq -r '.[0].Config.Image' "${BUNDLE}/meta/${n}.inspect.json")"
    detail "записываемый слой ${snapshot_index}/${snapshot_total}：${n} нет изменений，используется исходный образ ${original_image}"
    IMGSET["$original_image"]=1
    continue
  fi
  detail "записываемый слой ${snapshot_index}/${snapshot_total}：${n} создание снимка（${snapshot_reason}）"
  if ! run_with_activity "снимок ${n}" \
    snapshot_container_image "$id" "${BUNDLE}/meta/${n}.inspect.json" "$snapshot_image"; then
    BACKUP_FAILURES+=("Снимок writable layer контейнера не удался：$n")
    continue
  fi
  IMGSET["$snapshot_image"]=1

  if [[ "${CONTAINER_IS_COMPOSE[$id]}" == "1" ]]; then
    j="$(cat "${BUNDLE}/meta/${n}.inspect.json")"
    proj="$(jq -r '.[0].Config.Labels["com.docker.compose.project"] // empty' <<<"$j")"
    compose_service="$(jq -r '.[0].Config.Labels["com.docker.compose.service"] // empty' <<<"$j")"
    if ! write_compose_snapshot_override \
      "${BUNDLE}/compose/${proj}/_migration_images.yml" "$compose_service" "$snapshot_image"; then
      BACKUP_FAILURES+=("Compose Не удалось сформировать конфигурацию со снимком：$n")
      continue
    fi
  fi
done
if ((${#BACKUP_FAILURES[@]} > 0)); then
  fail_with_output "${BACKUP_FAILURES[0]}" "$(log_tail_text)"
  exit 1
fi

#####################################
# Резервная копия volume и bind-каталогов
#####################################
detail "Упаковка volume и каталогов mount"
declare -a MAN_VOL=()
declare -a MAN_BIND=()
declare -A BACKED_VOLUMES=()
declare -A BACKED_BINDS=()
vol_count=0
bind_count=0
for id in "${IDS[@]}"; do
  n="${CONTAINER_NAME[$id]}"
  j="$(cat "${BUNDLE}/meta/${n}.inspect.json")"
  vc=$(jq -r '.[0].Mounts[]? | select(.Type=="volume") | 1' <<<"$j" | wc -l || echo 0)
  bc=$(jq -r '.[0].Mounts[]? | select(.Type=="bind") | 1' <<<"$j" | wc -l || echo 0)
  vol_count=$((vol_count + vc))
  bind_count=$((bind_count + bc))
done

v_idx=0
b_idx=0
for id in "${IDS[@]}"; do
  n="${CONTAINER_NAME[$id]}"
  j="$(cat "${BUNDLE}/meta/${n}.inspect.json")"
  while IFS= read -r m; do
    [[ -z "$m" ]] && continue
    t=$(jq -r '.Type' <<<"$m")
    dest=$(jq -r '.Destination' <<<"$m")
    case "$t" in
      volume)
        v_idx=$((v_idx + 1))
        vname=$(jq -r '.Name' <<<"$m")
        [[ -z "${BACKED_VOLUMES[$vname]:-}" ]] || continue
        BACKED_VOLUMES["$vname"]=1
        # захват тома driver  и  options，Для точного восстановления при restore
        if v_inspect="$(docker volume inspect "$vname" 2>/dev/null)"; then
          v_driver="$(jq -r '.[0].Driver // "local"' <<<"$v_inspect")"
          v_opts_json="$(jq -c '.[0].Options // {}' <<<"$v_inspect")"
        else
          v_driver="local"
          v_opts_json='{}'
        fi
        detail "том данных ${v_idx}/${vol_count}：${n}   ${vname} -> ${dest}"
        mkdir -p "${BUNDLE}/volumes"
        out="${BUNDLE}/volumes/vol_${vname}.tgz"
        if ! run_with_progress "том ${vname}" "count:${out}.count" "$(volume_size_bytes "$vname")" \
          archive_volume_to_gzip "$vname" "$out" "${out}.count"; then
          rm -f "${out}.count"
          BACKUP_FAILURES+=("том данных ${vname} сбой упаковки")
          continue
        fi
        item_bytes="$(progress_current "count:${out}.count")"
        PACKED_BYTES=$((${PACKED_BYTES:-0} + item_bytes))
        rm -f "${out}.count"
        MAN_VOL+=("$(jq -cn --arg name "$vname" --arg dest "$dest" --arg driver "$v_driver" \
          --argjson opts "$v_opts_json" --argjson bytes "$item_bytes" \
          '{name:$name,dest:$dest,driver:$driver,opts:$opts,bytes:$bytes}')")
        ;;
      bind)
        src=$(jq -r '.Source' <<<"$m")
        # фильтр Docker socket  и т.д. Unix socket файл，Чтобы при restore не перезаписать целевой сервер daemon
        case "$src" in
          */docker.sock | */podman.sock | */containerd.sock)
            detail "пропустить Docker socket монтирование：$src（На новом сервере будут свои mount Docker）"
            continue
            ;;
        esac
        b_idx=$((b_idx + 1))
        if bind_path_is_system "$src"; then
          detail "Системные пути хоста только пересоздать mount на новом сервере、не переносить содержимое：$src"
          continue
        fi
        # симлинк bind Обязательно бэкапить реальные данные по symlink；Упаковать только symlink — потеряете данные，
        # На стороне восстановления тоже отклонять symlink как корень bind。При восстановлении пересоздать тот же symlink по прежнему пути。
        bind_link=""
        real_src="$(bind_resolve_source "$src")"
        if [[ "$real_src" != "$src" ]]; then
          if bind_path_is_system "$real_src"; then
            detail "Symlink указывает на системный путь хоста，Воссоздавать mount только на новом сервере：$src -> $real_src"
            continue
          fi
          bind_link="$src"
          src="$real_src"
          detail "Путь mount — символьная ссылка，Резервная копия реального каталога, на который указывает ссылка：${bind_link} -> ${src}"
        fi
        [[ -z "${BACKED_BINDS[$src]:-}" ]] || continue
        BACKED_BINDS["$src"]=1
        esc="$(basename "$src" | tr -c 'A-Za-z0-9_.-' '_')"
        src_id="$(printf '%s' "$src" | cksum | awk '{print $1}')"
        out="${BUNDLE}/binds/bind_${esc}_${src_id}.tgz"
        detail "bind-каталог ${b_idx}/${bind_count}：${n}   ${src} -> ${dest}"
        mkdir -p "${BUNDLE}/binds"
        if ! run_with_progress "каталог ${src}" "count:${out}.count" "$(path_size_bytes "$src")" \
          archive_bind_to_gzip "$src" "$out" "${out}.count"; then
          rm -f "${out}.count"
          BACKUP_FAILURES+=("bind-каталог ${src} сбой упаковки")
          continue
        fi
        item_bytes="$(progress_current "count:${out}.count")"
        PACKED_BYTES=$((${PACKED_BYTES:-0} + item_bytes))
        rm -f "${out}.count"
        MAN_BIND+=("$(jq -cn --arg host "$src" --arg link "$bind_link" --arg dest "$dest" \
          --arg file "$(basename "$out")" --argjson bytes "$item_bytes" \
          '{host:$host,dest:$dest,file:$file,bytes:$bytes} + (if $link == "" then {} else {link:$link} end)')")
        ;;
      *)
        detail "Пропускать типы mount, не требующие миграции：$t（$dest）"
        ;;
    esac
  done < <(jq -c '.[0].Mounts[]?' <<<"$j")
done

if ((${#BACKUP_FAILURES[@]} > 0)); then
  fail_with_output "${BACKUP_FAILURES[0]}" "$(log_tail_text)"
  exit 1
fi

# RW-слой контейнера、volume  и  bind Данные уже реально заархивированы в один снимок при остановке；последующий
# сохранение образа、сжатие、Для шифрования и загрузки больше не нужна остановка бизнеса，Сразу восстановить состояние на источнике。
SOURCE_RESTORE_EXPECTED=${#STOPPED_ON_BACKUP[@]}
if ((SOURCE_RESTORE_EXPECTED > 0)); then
  detail "снимок данных готов，Немедленно восстановить состояние контейнеров на источнике"
  if ! run_with_activity "восстановить работу исходного контейнера" restart_source_containers; then
    exit 1
  fi
fi
packed_summary="${#MAN_VOL[@]}  томов · ${#MAN_BIND[@]}  каталогов · $(human "${PACKED_BYTES:-0}")"
if ((SOURCE_RESTORE_EXPECTED > 0)); then
  packed_summary+=" · простой $(format_elapsed "$((SECONDS - DOWNTIME_STARTED))")"
fi
stage_end "$packed_summary"

#####################################
# создать отдельный контейнер run скрипт
#####################################
stage_begin 5 7 "сохранение образов"
if ((${#IDS[@]})); then
  detail "генерация скрипта восстановления одного контейнера"
  for id in "${IDS[@]}"; do
    if [[ "${CONTAINER_IS_COMPOSE[$id]}" == "1" ]]; then
      continue
    fi
    n="${CONTAINER_NAME[$id]}"
    run_file="${BUNDLE}/runs/${n}.sh"
    write_run_script "$n" "$run_file"
    RUNS+=("runs/$(basename "$run_file")")
  done
fi

#####################################
# сохранение образов images.tar
#####################################
mapfile -t IMAGES < <(printf "%s\n" "${!IMGSET[@]}" | awk 'NF' | sort -u)
if ((${#IMAGES[@]})); then
  OUT_IMG="${BUNDLE}/images.tar"
  IMAGES_TOTAL_BYTES="$(images_total_bytes "${IMAGES[@]}")"
  if progress_docker_save "${OUT_IMG}" "$IMAGES_TOTAL_BYTES" \
    docker image save "${IMAGES[@]}"; then
    detail "images.tar сгенерировано：$(human "$(progress_file_size "$OUT_IMG")")"
    if ! cleanup_snapshot_images; then
      detail "Часть временных snapshot-образов пока не удалена，При выходе и очистке — автоматический повтор"
    fi
  else
    rm -f "${OUT_IMG}" 2>/dev/null || true
    fail_with_output "не удалось сохранить образ" "$(log_tail_text)" "выполнение df -h проверка места на диске，и подтвердить Docker работает нормально"
    exit 1
  fi
else
  warn_user "Не найдено образов для сохранения，Новый сервер попытается pull онлайн"
fi
stage_end "${#IMAGES[@]} образ(ов) · $(human "$(progress_file_size "${OUT_IMG:-/dev/null}")")"

#####################################
# генерация manifest.json  и  restore.sh
#####################################
generate_manifest_and_restore() {
  declare -a MAN_PROJECTS=()
  local key
  for key in "${!COMPOSE_GROUP[@]}"; do
    local proj="${key%%|*}"
    local wdir="${key#*|}"
    local files_json="[]"
    local cfgs_json="[]"
    if [[ -d "${BUNDLE}/compose/${proj}" ]]; then
      mapfile -t FLS < <(find "${BUNDLE}/compose/${proj}" -maxdepth 1 -type f -exec basename {} \; 2>/dev/null | sort || true)
      if ((${#FLS[@]})); then
        files_json="$(json_array_from_lines "${FLS[@]}")"
      fi
    fi
    # Приоритет у разобранного однофайлового конфига；иначе оставить исходное config_files порядок。
    local cfs="${COMPOSE_CFGS[$key]:-}"
    if [[ -f "${BUNDLE}/compose/${proj}/_resolved_config.yml" ]]; then
      if [[ -f "${BUNDLE}/compose/${proj}/_migration_images.yml" ]]; then
        cfgs_json='["_resolved_config.yml","_migration_images.yml"]'
      else
        cfgs_json='["_resolved_config.yml"]'
      fi
    elif [[ -n "$cfs" ]]; then
      mapfile -t CFS_ARR < <(compose_config_files_split "$cfs")
      declare -a cfgs_abs
      cfgs_abs=()
      for c in "${CFS_ARR[@]}"; do
        c="${c#./}"
        [[ -z "$c" ]] && continue
        if [[ "$c" == /* ]]; then cfgs_abs+=("$c"); elif [[ -n "$wdir" ]]; then cfgs_abs+=("${wdir}/${c}"); else cfgs_abs+=("$c"); fi
      done
      if ((${#cfgs_abs[@]})); then
        if [[ -f "${BUNDLE}/compose/${proj}/_migration_images.yml" ]]; then
          cfgs_abs+=("_migration_images.yml")
        fi
        cfgs_json="$(json_array_from_lines "${cfgs_abs[@]}")"
      fi
    fi
    MAN_PROJECTS+=("$(jq -cn --arg name "$proj" --arg working_dir "$wdir" --argjson files "$files_json" --argjson config_files "$cfgs_json" '{name:$name,working_dir:$working_dir,files:$files,config_files:$config_files}')")
  done

  local images_json nets_json projects_json vols_json binds_json runs_json
  # использовать правильный bash синтаксис раскрытия массива，Избегать пустых аргументов из пустого массива
  images_json="$(json_array_from_lines ${IMAGES[@]+"${IMAGES[@]}"})"
  runs_json="$(json_array_from_lines ${RUNS[@]+"${RUNS[@]}"})"
  mapfile -t NETWORK_FILES < <(find "${BUNDLE}/networks" -maxdepth 1 -type f -name '*.json' -print 2>/dev/null | sort || true)
  if ((${#NETWORK_FILES[@]})); then
    nets_json="$(jq -s . "${NETWORK_FILES[@]}")"
  else
    nets_json='[]'
  fi

  if ((${#MAN_PROJECTS[@]})); then
    projects_json="$(printf '%s\n' "${MAN_PROJECTS[@]}" | jq -cs .)"
  else
    projects_json='[]'
  fi
  if ((${#MAN_VOL[@]})); then
    vols_json="$(printf '%s\n' "${MAN_VOL[@]}" | jq -cs .)"
  else
    vols_json='[]'
  fi
  if ((${#MAN_BIND[@]})); then
    binds_json="$(printf '%s\n' "${MAN_BIND[@]}" | jq -cs .)"
  else
    binds_json='[]'
  fi

  jq -n \
    --arg created_at "$STAMP" \
    --arg script_version "$SCRIPT_VERSION" \
    --argjson images "$images_json" \
    --argjson networks "$nets_json" \
    --argjson projects "$projects_json" \
    --argjson volumes "$vols_json" \
    --argjson binds "$binds_json" \
    --argjson runs "$runs_json" \
    '{created_at:$created_at,script_version:$script_version,images:$images,networks:$networks,projects:$projects,volumes:$volumes,binds:$binds,runs:$runs}' \
    >"${BUNDLE}/manifest.json"

  write_bundle_restore_script "${BUNDLE}/restore.sh"

  cat >"${BUNDLE}/README.txt" <<README
Docker пакет миграции
время создания：${STAMP}

способ восстановления：
1. На новом сервере та же копия docker_migrate_perfect.sh，выбор 2，Затем вставьте ссылку для загрузки； или 
2. после ручной распаковки этого пакета，выполнять в каталоге пакета：bash restore.sh
README
}

stage_begin 6 7 "зашифрованная упаковка"
generate_manifest_and_restore
# план миграции：На новом сервере префлайт перед загрузкой по этому（порт、диск、CPU тип и т.д.）。
if ! plan_build "$BUNDLE" "${IMAGES_TOTAL_BYTES:-0}" >"${BUNDLE}/plan.json"; then
  rm -f "${BUNDLE}/plan.json"
  warn_user "Не удалось сформировать план миграции，Новый сервер пропустит префлайт миграции"
fi
run_with_activity "вычислить контрольную сумму файла" generate_bundle_checksums "$BUNDLE"

#####################################
# Потоковое сжатие и шифрование в один файл
#####################################
BUNDLE_BASENAME="docker_migrate_${STAMP}_${RID}"
SINGLE_TAR_PATH="${BUNDLE_ROOT}/${BUNDLE_BASENAME}.tar.gz"
BUNDLE_SECRET="$(openssl rand -hex 64)" || {
  error_user "Не удалось сгенерировать ключ шифрования пакета миграции" "подтвердите openssl может работать нормально"
  exit 1
}
BUNDLE_IV="$(openssl rand -hex 16)" || {
  error_user "Не удалось зашифровать пакет миграции IV" "подтвердите openssl может работать нормально"
  exit 1
}
valid_hex_length "$BUNDLE_SECRET" 128 && valid_hex_length "$BUNDLE_IV" 32 || {
  error_user "OpenSSL Возвращён недействительный случайный ключ" "подтвердите openssl может работать нормально"
  exit 1
}
BUNDLE_ENCRYPTION_KEY="$(bundle_secret_encryption_key "$BUNDLE_SECRET")"
BUNDLE_MAC_KEY="$(bundle_secret_mac_key "$BUNDLE_SECRET")"
ENCRYPTED_TAR_PATH="${SINGLE_TAR_PATH}.enc"
ENCRYPTED_PARTIAL_PATH="${ENCRYPTED_TAR_PATH}.partial.$$"
# Максимальный размер шифрованного пакета примерно равен размеру открытого каталога（Слои образа обычно уже сжаты）。
bundle_plain_bytes="$(du -sk "$BUNDLE" 2>/dev/null | awk '{ printf "%.0f\n", $1 * 1024 }')"
# Итоговый .enc пишется на BUNDLE_ROOT; исходные данные для tar лежат в WORKDIR/${RID}.
if ! ensure_free_space "$BUNDLE_ROOT" "${bundle_plain_bytes:-0}" "создать зашифрованный пакет миграции"; then
  exit 1
fi
mkdir -p "$BUNDLE_ROOT" || exit 1
PACK_COUNT_FILE="${ENCRYPTED_PARTIAL_PATH}.count"
if ! BUNDLE_DIGESTS="$(DM_PROGRESS_HINT="идёт сжатие，При большом объёме данных — несколько минут" \
  run_with_progress "сжать и зашифровать" "count:${PACK_COUNT_FILE}" "${bundle_plain_bytes:-0}" \
  bundle_pack_encrypt_directory \
  "$WORKDIR" "$RID" "$ENCRYPTED_PARTIAL_PATH" \
  "$BUNDLE_ENCRYPTION_KEY" "$BUNDLE_MAC_KEY" "$BUNDLE_IV" "$PACK_COUNT_FILE")"; then
  rm -f "$PACK_COUNT_FILE"
  fail_with_output "Сбой сжатия или шифрования пакета миграции" "$(log_tail_text)" "выполнение df -h проверьте место на диске и повторите"
  exit 1
fi
rm -f "$PACK_COUNT_FILE"
IFS=$'\t' read -r BUNDLE_SHA256 BUNDLE_HMAC BUNDLE_DIGEST_EXTRA <<<"$BUNDLE_DIGESTS"
if [[ -n "$BUNDLE_DIGEST_EXTRA" ]] || ! valid_sha256 "$BUNDLE_SHA256" ||
  ! valid_sha256 "$BUNDLE_HMAC"; then
  error_user "Не удалось сформировать digest зашифрованного пакета миграции"
  exit 1
fi
if ! mv "$ENCRYPTED_PARTIAL_PATH" "$ENCRYPTED_TAR_PATH"; then
  error_user "Не удалось сохранить зашифрованный пакет миграции" "выполнение df -h проверьте место на диске и повторите"
  exit 1
fi
# План миграции шифруется отдельно，В том же случайном каталоге, что и пакет миграции，Новый сервер вычисляет адрес из той же ссылки。
PLAN_NAME="${BUNDLE_BASENAME}.plan"
PLAN_PATH="${BUNDLE_ROOT}/${PLAN_NAME}"
if [[ -f "${BUNDLE}/plan.json" ]] && ! plan_encrypt "${BUNDLE}/plan.json" "$PLAN_PATH" \
  "$BUNDLE_ENCRYPTION_KEY" "$BUNDLE_MAC_KEY" "$BUNDLE_IV"; then
  rm -f "$PLAN_PATH"
  warn_user "Сбой шифрования плана миграции，Новый сервер пропустит префлайт миграции"
fi
[[ -f "$PLAN_PATH" ]] || PLAN_PATH=""
# Весь открытый каталог уже в шифрованном пакете：удалить немедленно，Освободить диск и меньше держать данные в открытом виде。
rm -rf "$BUNDLE" 2>/dev/null || detail "Каталог миграции в открытом виде пока не удалён，При выходе — повторная очистка：$BUNDLE"
TRANSFER_NAME="${BUNDLE_BASENAME}.tar.gz.enc"
TRANSFER_PATH="$ENCRYPTED_TAR_PATH"
TRANSFER_FRAGMENT="#sha256=${BUNDLE_SHA256}&enc=${BUNDLE_ENCRYPTION_SCHEME}&secret=${BUNDLE_SECRET}&iv=${BUNDLE_IV}&mac=${BUNDLE_HMAC}"
BUNDLE_ENCRYPTION_KEY=""
BUNDLE_MAC_KEY=""
BUNDLE_SECRET=""
SOURCE_PACKAGE_READY=1
# Сразу помечаем сохранение .enc: при сбое записи .meta нельзя удалять уже готовый пакет.
PRESERVE_PACKAGE=1
stage_end "$(human "$(progress_file_size "$TRANSFER_PATH")")"

#####################################
# Завершение: сохранить ключи и путь, HTTP не запускать
#####################################
META_PATH="$(dm_write_package_meta "$TRANSFER_PATH" "${PLAN_PATH:-}" "$TRANSFER_FRAGMENT")" || {
  error_user "Не удалось сохранить метаданные пакета (ключи расшифровки)" \
    "Архив сохранён: ${TRANSFER_PATH}. Проверьте квоту/права на $(dirname "$TRANSFER_PATH") и на ${DOCKER_MIGRATE_STATE_DIR:-$HOME/.docker_migrate}. Запуск от root лучше из /root: cd /root && bash /tmp/docker_migrate_perfect.sh"
  exit 1
}
chmod 600 "$TRANSFER_PATH" "${META_PATH}" 2>/dev/null || true
[[ -z "${PLAN_PATH:-}" || ! -f "${PLAN_PATH}" ]] || chmod 600 "$PLAN_PATH" 2>/dev/null || true

PRESERVE_PACKAGE=1
SOURCE_PACKAGE_READY=1
SOURCE_TRANSFER_PUBLISHED=0

dm_print_package_ready "$TRANSFER_PATH" "$META_PATH" "${PLAN_PATH:-}"

# Успешный выход: graceful_exit восстановит контейнеры и удалит plaintext,
# сохранив .enc/.meta/.plan (PRESERVE_PACKAGE=1).
graceful_exit 0
