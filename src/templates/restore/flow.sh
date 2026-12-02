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
