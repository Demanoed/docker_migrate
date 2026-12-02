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
