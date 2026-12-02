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
