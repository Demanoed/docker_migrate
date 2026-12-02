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
