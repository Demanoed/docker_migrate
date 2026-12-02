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
