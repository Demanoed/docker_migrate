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
