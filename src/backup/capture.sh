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
