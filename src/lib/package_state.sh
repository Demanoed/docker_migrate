# Безопасное хранение метаданных зашифрованного пакета и состояния HTTP-раздачи.
# Секреты (secret/iv/mac) пишутся только в файлы с правами 0600 внутри каталога 0700.

dm_state_dir() {
  # Root с HOME=/home/user (su без «-», sudo) часто не может нормально писать в чужой home —
  # держим состояние в /root/.docker_migrate, как и docker_migrate_work.
  local dir="${DOCKER_MIGRATE_STATE_DIR:-}"
  if [[ -z "$dir" ]]; then
    if [[ "${EUID:-$(id -u)}" -eq 0 && "${HOME:-}" == /home/* ]]; then
      dir="/root/.docker_migrate"
    else
      dir="${HOME:-/tmp}/.docker_migrate"
    fi
  fi
  mkdir -p "$dir" 2>/dev/null || true
  chmod 700 "$dir" 2>/dev/null || true
  printf '%s\n' "$dir"
}

dm_last_package_pointer() {
  printf '%s/last_package.path\n' "$(dm_state_dir)"
}

# Все возможные каталоги состояния (для поиска last_package после смены HOME/пользователя).
dm_state_dir_candidates() {
  local -A seen=()
  local d resolved
  for d in \
    "${DOCKER_MIGRATE_STATE_DIR:-}" \
    "$(dm_state_dir)" \
    "${HOME:-}/.docker_migrate" \
    /root/.docker_migrate \
    /home/*/.docker_migrate; do
    [[ -n "$d" && -d "$d" ]] || continue
    resolved="$(cd "$d" 2>/dev/null && pwd -P)" || resolved="$d"
    [[ -z "${seen[$resolved]:-}" ]] || continue
    seen[$resolved]=1
    printf '%s\n' "$resolved"
  done
}

dm_serve_state_path() {
  printf '%s/serve.state\n' "$(dm_state_dir)"
}

# Нормализует путь и отклоняет пустые/опасные значения.
# Важно: нельзя использовать *$'\0'* в [[ ]] / case — в bash NUL обрезает шаблон до «*»,
# и проверка начинает совпадать с любым путём (ложный «архив не найден»).
dm_resolve_existing_path() {
  local raw="$1" resolved=""
  [[ -n "$raw" ]] || return 1
  # BusyBox realpath не знает -e и трактует его как имя файла; GNU realpath без флагов достаточен.
  if command -v readlink >/dev/null 2>&1; then
    resolved="$(readlink -f "$raw" 2>/dev/null || true)"
  fi
  if [[ -z "$resolved" ]] && command -v realpath >/dev/null 2>&1; then
    resolved="$(realpath "$raw" 2>/dev/null || true)"
  fi
  if [[ -z "$resolved" && -e "$raw" ]]; then
    if [[ "$raw" == /* ]]; then
      resolved="$raw"
    else
      resolved="$(pwd -P)/$raw"
    fi
  fi
  [[ -n "$resolved" && "$resolved" == /* && -e "$resolved" ]] || return 1
  case "$resolved" in
    *'..'*) return 1 ;;
  esac
  printf '%s\n' "$resolved"
}

dm_is_regular_file() {
  local path="$1"
  [[ -f "$path" && ! -L "$path" ]] || {
    # Разрешаем symlink только если конечная цель — обычный файл в безопасном пути.
    [[ -L "$path" && -f "$path" ]] || return 1
  }
  return 0
}

dm_meta_path_for_archive() {
  local archive="$1" base
  [[ "$archive" == *.tar.gz.enc ]] || return 1
  base="${archive%.tar.gz.enc}"
  printf '%s.meta\n' "$base"
}

dm_plan_path_for_archive() {
  local archive="$1"
  [[ "$archive" == *.tar.gz.enc ]] || return 1
  printf '%s.plan\n' "${archive%.tar.gz.enc}"
}

# Атомарная запись секретных данных: tmp рядом с целью → rename → chmod 600.
dm_write_secret_file() {
  local target="$1" content="$2" dir tmp
  dir="$(dirname "$target")"
  if ! mkdir -p "$dir" 2>/dev/null; then
    log_line "dm_write_secret_file: нельзя создать каталог $dir"
    return 1
  fi
  chmod u+rwx "$dir" 2>/dev/null || true
  tmp="${target}.tmp.$$"
  umask 077
  if ! printf '%s' "$content" >"$tmp" 2>/dev/null; then
    log_line "dm_write_secret_file: нельзя записать $tmp (квота/права/диск?)"
    rm -f "$tmp"
    return 1
  fi
  chmod 600 "$tmp" 2>/dev/null || true
  if ! mv -f "$tmp" "$target" 2>/dev/null; then
    log_line "dm_write_secret_file: нельзя переместить $tmp → $target"
    rm -f "$tmp"
    return 1
  fi
  chmod 600 "$target" 2>/dev/null || true
  return 0
}

dm_package_meta_content() {
  local archive_path="$1" plan_name="$2" fragment="$3"
  cat <<EOF
# docker-migrate package meta v1 — содержит ключи расшифровки; права должны быть 0600
version=1
created_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
archive=$(basename "$archive_path")
archive_path=${archive_path}
plan=${plan_name}
fragment=${fragment}
EOF
}

dm_write_package_meta() {
  local archive_path="$1" plan_path="${2:-}" fragment="$3" meta_path content archive_name plan_name fallback
  archive_path="$(dm_resolve_existing_path "$archive_path")" || {
    log_line "dm_write_package_meta: архив не найден/не резолвится: $1"
    return 1
  }
  dm_is_regular_file "$archive_path" || {
    log_line "dm_write_package_meta: архив не обычный файл: $archive_path"
    return 1
  }
  [[ "$archive_path" == *.tar.gz.enc ]] || {
    log_line "dm_write_package_meta: ожидался *.tar.gz.enc: $archive_path"
    return 1
  }
  [[ "$fragment" == \#sha256=* ]] || {
    log_line "dm_write_package_meta: некорректный fragment"
    return 1
  }

  meta_path="$(dm_meta_path_for_archive "$archive_path")" || return 1
  archive_name="$(basename "$archive_path")"
  plan_name=""
  if [[ -n "$plan_path" && -f "$plan_path" ]]; then
    plan_path="$(dm_resolve_existing_path "$plan_path")" || plan_path=""
    [[ -z "$plan_path" ]] || plan_name="$(basename "$plan_path")"
  fi

  content="$(dm_package_meta_content "$archive_path" "$plan_name" "$fragment")"$'\n'
  if ! dm_write_secret_file "$meta_path" "$content"; then
    # Частый случай: root пишет в /home/user/bundle при квоте пользователя или root_squash.
    fallback="$(dm_state_dir)/$(basename "$meta_path")"
    log_line "dm_write_package_meta: запись рядом с архивом не удалась, пробуем $fallback"
    if ! dm_write_secret_file "$fallback" "$content"; then
      log_line "dm_write_package_meta: запасной путь тоже недоступен"
      return 1
    fi
    meta_path="$fallback"
    warn_user "Метаданные записаны в ${meta_path} (рядом с архивом записать не удалось — часто квота на /home). Храните .meta вместе с .enc!"
  fi

  # Указатель на последний пакет — только путь, без секретов.
  dm_write_secret_file "$(dm_last_package_pointer)" "${meta_path}"$'\n' || true
  printf '%s\n' "$meta_path"
}

dm_meta_get() {
  local meta_file="$1" key="$2" line
  [[ -f "$meta_file" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" == \#* || -z "$line" ]] && continue
    if [[ "${line%%=*}" == "$key" && "$line" == *=* ]]; then
      printf '%s\n' "${line#*=}"
      return 0
    fi
  done <"$meta_file"
  return 1
}

dm_load_package_meta() {
  # Экспортирует в переменные вызывающего: DM_PKG_ARCHIVE DM_PKG_PLAN DM_PKG_FRAGMENT DM_PKG_META
  local input="$1" meta archive_dir archive_name plan_name fragment archive_path plan_path
  input="$(dm_resolve_existing_path "$input")" || return 1

  if [[ "$input" == *.meta ]]; then
    meta="$input"
  elif [[ "$input" == *.tar.gz.enc ]]; then
    meta="$(dm_meta_path_for_archive "$input")"
    [[ -f "$meta" ]] || return 2
  else
    return 1
  fi

  [[ -f "$meta" ]] || return 1
  # Метафайл должен быть недоступен «миру»; предупреждаем, если права слабее 0600.
  if command -v stat >/dev/null 2>&1; then
    local mode
    mode="$(stat -c '%a' "$meta" 2>/dev/null || stat -f '%OLp' "$meta" 2>/dev/null || echo '')"
    if [[ "$mode" =~ ^[0-9]+$ ]] && ((mode % 100 > 0 || mode % 10 > 0)); then
      warn_user "Файл метаданных ${meta} доступен другим пользователям (режим ${mode}). Исправьте: chmod 600 \"${meta}\""
    fi
  fi

  archive_name="$(dm_meta_get "$meta" archive)" || return 1
  plan_name="$(dm_meta_get "$meta" plan || true)"
  fragment="$(dm_meta_get "$meta" fragment)" || return 1
  [[ "$fragment" == \#sha256=* ]] || return 1
  [[ "$archive_name" == *.tar.gz.enc ]] || return 1
  case "$archive_name" in
    */* | *..*) return 1 ;;
  esac
  if [[ -n "$plan_name" ]]; then
    case "$plan_name" in
      */* | *..*) return 1 ;;
    esac
  fi

  archive_dir="$(dirname "$meta")"
  archive_path="$(dm_meta_get "$meta" archive_path || true)"
  if [[ -n "$archive_path" && -f "$archive_path" ]]; then
    :
  else
    archive_path="${archive_dir}/${archive_name}"
  fi
  [[ -f "$archive_path" ]] || return 1
  plan_path=""
  if [[ -n "$plan_name" ]]; then
    if [[ -f "${archive_dir}/${plan_name}" ]]; then
      plan_path="${archive_dir}/${plan_name}"
    elif [[ -f "$(dirname "$archive_path")/${plan_name}" ]]; then
      plan_path="$(dirname "$archive_path")/${plan_name}"
    fi
  fi

  DM_PKG_META="$meta"
  DM_PKG_ARCHIVE="$archive_path"
  DM_PKG_PLAN="$plan_path"
  DM_PKG_FRAGMENT="$fragment"
  return 0
}

dm_synthetic_file_url() {
  local archive_path="$1" fragment="$2"
  # file:// URL для локального восстановления; фрагмент несёт параметры AEAD/HMAC.
  printf 'file://%s%s\n' "$archive_path" "$fragment"
}

dm_print_package_ready() {
  local archive_path="$1" meta_path="$2" plan_path="${3:-}"
  printf '\n'
  printf '%s\n' '━━━━━━━━━━ Пакет миграции готов ━━━━━━━━━━'
  printf 'Зашифрованный архив:\n  %s\n' "$archive_path"
  printf 'Метаданные (ключи, храните так же секретно):\n  %s\n' "$meta_path"
  if [[ -n "$plan_path" && -f "$plan_path" ]]; then
    printf 'План миграции (для префлайта):\n  %s\n' "$plan_path"
  fi
  printf '\nСервер раздачи НЕ запущен.\n'
  printf 'Чтобы раздать пакет по сети: запустите скрипт снова → пункт «Запустить сервер раздачи».\n'
  printf 'Офлайн-восстановление: пункт «Восстановление из архива (офлайн)» и укажите путь к .enc или .meta.\n'
  printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
}
