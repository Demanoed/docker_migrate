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
