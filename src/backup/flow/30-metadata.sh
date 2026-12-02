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
