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
