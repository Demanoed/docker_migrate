# Экспорт пакета (.enc/.meta/.plan) и очистка только артефактов docker_migrate.

dm_path_abs() {
  local p="$1"
  [[ -n "$p" ]] || return 1
  if [[ -d "$p" ]]; then
    (cd "$p" && pwd -P) 2>/dev/null && return 0
  fi
  if [[ -e "$p" ]]; then
    local dir base
    dir="$(cd "$(dirname "$p")" && pwd -P)" || return 1
    base="$(basename "$p")"
    printf '%s/%s\n' "$dir" "$base"
    return 0
  fi
  if [[ "$p" == /* ]]; then
    printf '%s\n' "$p"
  else
    printf '%s/%s\n' "$(pwd -P)" "$p"
  fi
}

# Каталоги, которые создаёт/использует этот скрипт (выбор назначения и очистка).
dm_owned_directories() {
  local -a raw=()
  local p meta root hint st
  raw+=("$(dm_state_dir)")
  raw+=("${DOCKER_MIGRATE_LOG_DIR:-${HOME:-/tmp}/docker_migrate_logs}")
  raw+=("${DOCKER_MIGRATE_LOCK_BASE:-${HOME:-$(pwd)}/.docker_migrate_locks}")
  raw+=("${RESTORE_ROLLBACK_BASE:-${HOME:-/tmp}/.docker_migrate_rollback}")
  [[ -z "${DOCKER_MIGRATE_BUNDLE_ROOT:-}" ]] || raw+=("$DOCKER_MIGRATE_BUNDLE_ROOT")
  if [[ -n "${DOCKER_MIGRATE_WORKDIR:-}" ]]; then
    raw+=("$DOCKER_MIGRATE_WORKDIR" "${DOCKER_MIGRATE_WORKDIR}/bundle")
  fi
  # Типичные пути backup от root (в т.ч. когда HOME=/home/... при EUID=0).
  raw+=(/root/docker_migrate_work /root/docker_migrate_work/bundle)
  raw+=(/root/docker_migrate_bundle)
  raw+=(/root/.docker_migrate)
  if [[ -d "$(pwd)/bundle" ]]; then
    raw+=("$(pwd)/bundle")
  fi
  hint="${HOME:-}/docker_migrate_work"
  raw+=("$hint" "${hint}/bundle")
  while IFS= read -r st || [[ -n "$st" ]]; do
    [[ -n "$st" ]] || continue
    raw+=("$st")
    meta="$(cat "${st}/last_package.path" 2>/dev/null || true)"
    meta="${meta//$'\r'/}"
    meta="${meta#"${meta%%[![:space:]]*}"}"
    meta="${meta%"${meta##*[![:space:]]}"}"
    if [[ -n "$meta" && -e "$meta" ]]; then
      raw+=("$(dirname "$meta")")
    fi
  done < <(dm_state_dir_candidates 2>/dev/null || true)
  meta="$(cat "$(dm_last_package_pointer)" 2>/dev/null || true)"
  meta="${meta//$'\r'/}"
  if [[ -n "$meta" && -e "$meta" ]]; then
    raw+=("$(dirname "$meta")")
  fi
  root="$(serve_state_get root 2>/dev/null || true)"
  [[ -z "$root" ]] || raw+=("$root")

  local -A seen=()
  for p in "${raw[@]}"; do
    [[ -n "$p" ]] || continue
    # Не требуем -d заранее: путь может появиться после mkdir у вызывающего.
    if [[ -d "$p" ]]; then
      p="$(dm_path_abs "$p" 2>/dev/null || printf '%s' "$p")"
    fi
    [[ -n "$p" ]] || continue
    [[ -z "${seen[$p]:-}" ]] || continue
    seen[$p]=1
    printf '%s\n' "$p"
  done
}

dm_is_package_enc_name() {
  [[ "$(basename "$1")" == docker_migrate_*.tar.gz.enc ]]
}

dm_register_package_enc() {
  # stdin unused; args: enc path → печатает абсолютный путь, если рядом есть .meta
  local enc="$1" meta
  [[ -f "$enc" ]] || return 1
  dm_is_package_enc_name "$enc" || return 1
  meta="$(dm_meta_path_for_archive "$enc" 2>/dev/null || true)"
  [[ -n "$meta" && -f "$meta" ]] || return 1
  dm_path_abs "$enc" 2>/dev/null || printf '%s\n' "$enc"
}

dm_enc_from_meta_pointer() {
  local pointer="$1" enc name
  [[ -f "$pointer" ]] || return 1
  if [[ "$pointer" == *.tar.gz.enc ]]; then
    printf '%s\n' "$pointer"
    return 0
  fi
  [[ "$pointer" == *.meta ]] || return 1
  enc="$(dm_meta_get "$pointer" archive_path 2>/dev/null || true)"
  if [[ -n "$enc" && -f "$enc" ]]; then
    printf '%s\n' "$enc"
    return 0
  fi
  name="$(dm_meta_get "$pointer" archive 2>/dev/null || true)"
  if [[ -n "$name" && -f "$(dirname "$pointer")/${name}" ]]; then
    printf '%s\n' "$(dirname "$pointer")/${name}"
    return 0
  fi
  # docker_migrate_X.meta → docker_migrate_X.tar.gz.enc
  enc="${pointer%.meta}.tar.gz.enc"
  [[ -f "$enc" ]] || return 1
  printf '%s\n' "$enc"
}

# Сканирует один каталог (и на 1 уровень ниже) на .enc+.meta.
dm_discover_packages_in_dir() {
  local dir="$1" enc
  [[ -d "$dir" ]] || return 1
  for enc in "$dir"/docker_migrate_*.tar.gz.enc; do
    [[ -f "$enc" ]] || continue
    dm_register_package_enc "$enc" 2>/dev/null || true
  done
  while IFS= read -r enc || [[ -n "$enc" ]]; do
    [[ -f "$enc" ]] || continue
    dm_register_package_enc "$enc" 2>/dev/null || true
  done < <(find "$dir" -maxdepth 2 -type f -name 'docker_migrate_*.tar.gz.enc' 2>/dev/null || true)
}

# Печатает абсолютные пути к .enc с существующим .meta.
dm_discover_packages() {
  local dir enc pointer
  local -A seen=()

  _dm_emit_enc() {
    local e="$1"
    e="$(dm_register_package_enc "$e" 2>/dev/null || true)"
    [[ -n "$e" ]] || return 0
    [[ -z "${seen[$e]:-}" ]] || return 0
    seen[$e]=1
    printf '%s\n' "$e"
  }

  # 1) Указатели last_package из всех известных state-dir.
  while IFS= read -r dir || [[ -n "$dir" ]]; do
    [[ -n "$dir" ]] || continue
    pointer="$(cat "${dir}/last_package.path" 2>/dev/null || true)"
    pointer="${pointer//$'\r'/}"
    pointer="${pointer#"${pointer%%[![:space:]]*}"}"
    pointer="${pointer%"${pointer##*[![:space:]]}"}"
    [[ -n "$pointer" ]] || continue
    enc="$(dm_enc_from_meta_pointer "$pointer" 2>/dev/null || true)"
    [[ -n "$enc" ]] || continue
    _dm_emit_enc "$enc"
  done < <(dm_state_dir_candidates 2>/dev/null || true)

  # 2) Обход каталогов скрипта (включая /root/docker_migrate_work/bundle).
  while IFS= read -r dir || [[ -n "$dir" ]]; do
    [[ -d "$dir" ]] || continue
    while IFS= read -r enc || [[ -n "$enc" ]]; do
      [[ -n "$enc" ]] || continue
      [[ -z "${seen[$enc]:-}" ]] || continue
      seen[$enc]=1
      printf '%s\n' "$enc"
    done < <(dm_discover_packages_in_dir "$dir")
  done < <(dm_owned_directories)

  unset -f _dm_emit_enc
}

# Принимает путь к .enc/.meta или к каталогу с bundle; печатает путь к .enc (или список).
# Если каталог с несколькими пакетами — возвращает код 2 и печатает все .enc в stdout.
dm_resolve_package_input() {
  local input="$1" enc
  local -a found=()
  [[ -n "$input" ]] || return 1
  if [[ -d "$input" ]]; then
    while IFS= read -r enc || [[ -n "$enc" ]]; do
      [[ -n "$enc" ]] || continue
      found+=("$enc")
    done < <(dm_discover_packages_in_dir "$input" | awk 'NF && !seen[$0]++')
    if ((${#found[@]} == 0)); then
      return 1
    fi
    if ((${#found[@]} == 1)); then
      printf '%s\n' "${found[0]}"
      return 0
    fi
    printf '%s\n' "${found[@]}"
    return 2
  fi
  if [[ -f "$input" ]]; then
    if [[ "$input" == *.meta ]]; then
      enc="$(dm_enc_from_meta_pointer "$input")" || return 1
      dm_register_package_enc "$enc" || return 1
      return 0
    fi
    dm_register_package_enc "$input" || return 1
    return 0
  fi
  return 1
}

# Выбор из аргументов-пунктов; ввод — с /dev/tty, чтобы не конфликтовать с пайпами.
dm_pick_from_list() {
  local prompt="$1"
  shift
  local -a items=("$@")
  local i pick tty
  ((${#items[@]} > 0)) || return 1
  for i in "${!items[@]}"; do
    printf '  %d) %s\n' "$((i + 1))" "${items[$i]}"
  done
  if [[ ! -t 0 && ! -r /dev/tty ]]; then
    printf '%s\n' "${items[0]}"
    return 0
  fi
  tty="/dev/tty"
  [[ -r "$tty" ]] || tty="/dev/stdin"
  read -rp "$prompt" pick <"$tty" || true
  [[ -n "${pick:-}" ]] || pick=1
  [[ "$pick" =~ ^[0-9]+$ ]] || return 1
  ((pick >= 1 && pick <= ${#items[@]})) || return 1
  printf '%s\n' "${items[$((pick - 1))]}"
}

dm_read_tty() {
  local prompt="$1" silent="${2:-0}" value="" tty="/dev/tty"
  [[ -r "$tty" ]] || tty="/dev/stdin"
  if [[ "$silent" == "1" ]]; then
    read -rsp "$prompt" value <"$tty" || true
    printf '\n' >"$tty" 2>/dev/null || printf '\n'
  else
    read -rp "$prompt" value <"$tty" || true
  fi
  printf '%s' "$value"
}

dm_export_resolve_out_path() {
  local dest="$1" stamp passworded="${2:-1}" out dir
  stamp="$(date +%Y%m%d-%H%M%S)"
  if [[ -z "$dest" ]]; then
    return 1
  fi
  # Каталог (существует или путь оканчивается на /) → имя файла внутри.
  if [[ -d "$dest" || "$dest" == */ ]]; then
    mkdir -p "$dest" || return 1
    dest="$(dm_path_abs "$dest")" || return 1
    if [[ "$passworded" == "1" ]]; then
      out="${dest}/docker_migrate_export_${stamp}.tar.gz.aes"
    else
      out="${dest}/docker_migrate_export_${stamp}.tar.gz"
    fi
  else
    dir="$(dirname "$dest")"
    mkdir -p "$dir" || return 1
    if [[ "$dest" != /* ]]; then
      dest="$(pwd -P)/$dest"
    fi
    out="$dest"
    # Если указали каталог-имя без слэша, но после mkdir это каталог — кладём файл внутрь.
    if [[ -d "$out" ]]; then
      if [[ "$passworded" == "1" ]]; then
        out="${out}/docker_migrate_export_${stamp}.tar.gz.aes"
      else
        out="${out}/docker_migrate_export_${stamp}.tar.gz"
      fi
    elif [[ "$passworded" == "1" ]]; then
      case "$out" in
        *.tar.gz.aes | *.aes | *.AES) ;;
        *.tar.gz) out="${out}.aes" ;;
        *) out="${out}.tar.gz.aes" ;;
      esac
    fi
  fi
  if [[ -e "$out" ]]; then
    if [[ "$passworded" == "1" ]]; then
      out="$(dirname "$out")/docker_migrate_export_${stamp}_$$.tar.gz.aes"
    else
      out="$(dirname "$out")/docker_migrate_export_${stamp}_$$.tar.gz"
    fi
  fi
  printf '%s\n' "$out"
}

# Внутренний пайплайн упаковки (для run_with_progress).
# args: archive_dir count_file out pass_file_or_empty member...
dm_export_run_pack() {
  local archive_dir="$1" count_file="$2" out="$3" pass_file="$4"
  shift 4
  if [[ -n "$pass_file" ]]; then
    tar -C "$archive_dir" -cf - "$@" |
      progress_meter "$count_file" |
      gzip -c |
      openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt \
        -pass "file:${pass_file}" -out "$out"
  else
    tar -C "$archive_dir" -cf - "$@" |
      progress_meter "$count_file" |
      gzip -c >"$out"
  fi
}

# archive dest [password] — password непустой → AES-256-CBC+PBKDF2 (openssl).
# Путь к готовому файлу печатает в stdout; прогресс — в stderr (как backup).
dm_export_package_to_dir() {
  local archive="$1" dest="$2" password="${3:-}" meta plan out
  local -a members=()
  local pass_file="" archive_dir total=0 m sz count_file
  archive="$(dm_resolve_existing_path "$archive")" || return 1
  dm_is_package_enc_name "$archive" || return 1
  meta="$(dm_meta_path_for_archive "$archive")" || return 1
  [[ -f "$meta" ]] || return 1
  plan="$(dm_plan_path_for_archive "$archive" 2>/dev/null || true)"
  [[ -n "$plan" && -f "$plan" ]] || plan=""

  if [[ -n "$password" ]]; then
    out="$(dm_export_resolve_out_path "$dest" 1)" || return 1
  else
    out="$(dm_export_resolve_out_path "$dest" 0)" || return 1
  fi

  members+=("$(basename "$archive")")
  members+=("$(basename "$meta")")
  [[ -z "$plan" ]] || members+=("$(basename "$plan")")
  archive_dir="$(dirname "$archive")"
  for m in "${members[@]}"; do
    sz="$(progress_file_size "${archive_dir}/${m}")"
    [[ "$sz" =~ ^[0-9]+$ ]] || sz=0
    total=$((total + sz))
  done

  count_file="${out}.count.$$"
  : >"$count_file"
  pass_file=""
  if [[ -n "$password" ]]; then
    command -v openssl >/dev/null 2>&1 || {
      rm -f -- "$count_file"
      return 127
    }
    pass_file="$(mktemp "${TMPDIR:-/tmp}/dm_export_pass.XXXXXX")" || {
      rm -f -- "$count_file"
      return 1
    }
    umask 077
    if ! printf '%s' "$password" >"$pass_file"; then
      rm -f -- "$out" "$pass_file" "$count_file"
      return 1
    fi
  fi

  printf 'Упаковка %s → %s\n' "$(human "$total")" "$out" >&2
  if ! DM_PROGRESS_HINT="идёт упаковка экспорта，для больших .enc может заняться несколько минут" \
    run_with_progress "упаковка экспорта" "count:${count_file}" "$total" \
    dm_export_run_pack "$archive_dir" "$count_file" "$out" "$pass_file" "${members[@]}"; then
    rm -f -- "$out" "$pass_file" "$count_file"
    return 1
  fi
  rm -f -- "$pass_file" "$count_file"
  chmod 600 "$out" 2>/dev/null || true
  printf '%s\n' "$out"
}

package_export_main() {
  local input="${1:-}" dest="${2:-}" enc meta plan out resolved_rc
  local password="" password2="" default_dest="" line manual_path=""
  local -a pkg_list=() dir_list=() resolved_list=()
  show_banner
  printf 'Упаковка файлов пакета (.enc + .meta + .plan) в один архив с паролем.\n'
  printf 'Внимание: архив содержит ключи расшифровки — храните пароль отдельно.\n\n'

  if [[ -z "$input" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      [[ -n "$line" ]] || continue
      pkg_list+=("$line")
    done < <(dm_discover_packages)

    printf 'Можно указать каталог с bundle (где лежат .enc/.meta/.plan) или файл .enc/.meta.\n'
    if ((${#pkg_list[@]} > 0)); then
      printf '\nНайденные пакеты:\n'
      local i
      for i in "${!pkg_list[@]}"; do
        printf '  %d) %s\n' "$((i + 1))" "${pkg_list[$i]}"
      done
      printf '  0) Указать путь к каталогу bundle или к файлу вручную\n'
      line="$(dm_read_tty "Номер пакета или 0 [Enter=1]: ")"
      line="${line:-1}"
      if [[ "$line" == "0" ]]; then
        input=""
      elif [[ "$line" =~ ^[0-9]+$ ]] && ((line >= 1 && line <= ${#pkg_list[@]})); then
        input="${pkg_list[$((line - 1))]}"
      else
        # Пользователь сразу ввёл путь вместо номера
        if [[ -e "$line" || "$line" == /* ]]; then
          input="$line"
        else
          error_user "Неверный выбор: $line"
          exit 1
        fi
      fi
    fi

    if [[ -z "$input" ]]; then
      printf '\nПримеры каталогов:\n'
      printf '  /root/docker_migrate_work/bundle\n'
      printf '  /root/docker_migrate_bundle\n'
      printf '  %s\n' "${DOCKER_MIGRATE_BUNDLE_ROOT:-/path/to/bundle}"
      dm_print_disk_menu 2>/dev/null || true
      manual_path="$(dm_read_tty "Путь к каталогу bundle или к .enc/.meta: ")"
      [[ -n "$manual_path" ]] || {
        error_user "Путь не указан"
        exit 1
      }
      # Номер диска из меню → каталог bundle на этом диске
      if [[ "$manual_path" =~ ^[0-9]+$ ]]; then
        local -a mounts=()
        local m a f s disk_idx disk_base
        disk_idx="$manual_path"
        while IFS=$'\t' read -r m a f s || [[ -n "$m" ]]; do
          [[ -n "$m" ]] || continue
          mounts+=("$m")
        done < <(dm_list_writable_mounts 2>/dev/null || true)
        if ((disk_idx >= 1 && disk_idx <= ${#mounts[@]})); then
          disk_base="${mounts[$((disk_idx - 1))]}"
          manual_path="$(dm_read_tty "Каталог на ${disk_base} [Enter=${disk_base}/docker_migrate_bundle]: ")"
          manual_path="${manual_path:-${disk_base}/docker_migrate_bundle}"
        fi
      fi
      input="$manual_path"
    fi
  fi

  [[ -n "$input" ]] || {
    error_user "Путь к пакету не указан"
    exit 1
  }

  # Каталог или файл → .enc (rc из process-substitution в bash теряется — пишем во временный файл).
  local resolve_out
  resolve_out="$(mktemp "${TMPDIR:-/tmp}/dm_resolve_pkg.XXXXXX")" || exit 1
  set +e
  dm_resolve_package_input "$input" >"$resolve_out"
  resolved_rc=$?
  set -e
  mapfile -t resolved_list <"$resolve_out"
  rm -f "$resolve_out"
  if ((resolved_rc == 1)) || ((${#resolved_list[@]} == 0)); then
    error_user "В «${input}» нет пакета docker_migrate (нужны .enc и рядом .meta)" \
      "Укажите каталог bundle или файл .meta/.enc"
    exit 1
  fi
  if ((${#resolved_list[@]} > 1)); then
    printf '\nВ каталоге несколько пакетов:\n'
    if ! input="$(dm_pick_from_list "Номер пакета [Enter=1]: " "${resolved_list[@]}")"; then
      error_user "Пакет не выбран"
      exit 1
    fi
  else
    input="${resolved_list[0]}"
  fi

  if ! dm_load_package_meta "$input"; then
    error_user "Не удалось загрузить пакет" "Нужны .enc и рядом одноимённый .meta"
    exit 1
  fi
  enc="$DM_PKG_ARCHIVE"
  meta="$DM_PKG_META"
  plan="${DM_PKG_PLAN:-}"

  printf '\nФайлы для упаковки:\n'
  printf '  · %s\n' "$enc"
  printf '  · %s\n' "$meta"
  if [[ -n "$plan" && -f "$plan" ]]; then
    printf '  · %s\n' "$plan"
  else
    printf '  · план: отсутствует (необязателен)\n'
  fi

  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -n "$line" ]] || continue
    if [[ -d "$line" ]] || mkdir -p "$line" 2>/dev/null; then
      [[ -w "$line" ]] || continue
      dir_list+=("$line")
    fi
  done < <(dm_owned_directories)
  if ((${#dir_list[@]} > 0)); then
    default_dest="${dir_list[0]}"
    printf '\nКаталоги скрипта (можно указать любой из них или свой путь):\n'
    local i
    for i in "${!dir_list[@]}"; do
      printf '  %d) %s\n' "$((i + 1))" "${dir_list[$i]}"
    done
  fi

  if [[ -z "$dest" ]]; then
    dest="$(dm_read_tty "Куда сохранить итоговый архив (файл или каталог)${default_dest:+ [Enter=${default_dest}]}: ")"
    dest="${dest:-$default_dest}"
    # Если ввели номер из списка подсказок — подставить путь.
    if [[ "$dest" =~ ^[0-9]+$ ]] && ((dest >= 1 && dest <= ${#dir_list[@]})); then
      dest="${dir_list[$((dest - 1))]}"
    fi
  fi
  [[ -n "$dest" ]] || {
    error_user "Путь для итогового архива не указан"
    exit 1
  }

  if [[ -n "${DOCKER_MIGRATE_EXPORT_PASSWORD:-}" ]]; then
    password="$DOCKER_MIGRATE_EXPORT_PASSWORD"
  else
    password="$(dm_read_tty "Пароль для архива: " 1)"
    printf '\n'
    [[ -n "$password" ]] || {
      error_user "Пароль не может быть пустым"
      exit 1
    }
    password2="$(dm_read_tty "Повтор пароля: " 1)"
    printf '\n'
    [[ "$password" == "$password2" ]] || {
      error_user "Пароли не совпадают"
      exit 1
    }
  fi
  [[ -n "$password" ]] || {
    error_user "Пароль не может быть пустым"
    exit 1
  }

  printf '\n'
  # Не глотать stderr — там прогресс-бар; stdout только путь к файлу.
  if ! out="$(dm_export_package_to_dir "$enc" "$dest" "$password")"; then
    error_user "Не удалось создать архив пакета" "Проверьте путь «${dest}», место на диске и openssl"
    exit 1
  fi
  password=""
  password2=""
  printf '\n'
  OK "Зашифрованный архив для переноса создан:"
  printf '  %s\n' "$out"
  printf 'Размер: %s\n' "$(human "$(progress_file_size "$out")")"
  if [[ -n "$plan" && -f "$plan" ]]; then
    printf 'Состав: .enc + .meta + .plan (AES-256-CBC, PBKDF2)\n'
  else
    printf 'Состав: .enc + .meta (AES-256-CBC, PBKDF2)\n'
  fi
  printf '\nРасшифровка на другой машине:\n'
  printf '  openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -in %s -out docker_migrate_export.tar.gz\n' "$(basename "$out")"
  printf '  tar -tzf docker_migrate_export.tar.gz\n'
  exit 0
}

dm_log_dir_path() {
  dm_path_abs "${DOCKER_MIGRATE_LOG_DIR:-${HOME:-/tmp}/docker_migrate_logs}" 2>/dev/null ||
    printf '%s\n' "${DOCKER_MIGRATE_LOG_DIR:-${HOME:-/tmp}/docker_migrate_logs}"
}

dm_is_utility_log_dir() {
  local dir="$1" configured base
  configured="$(dm_log_dir_path)"
  base="$(basename "$dir")"
  [[ "$dir" == "$configured" || "$base" == "docker_migrate_logs" ]]
}

# Все журналы и sidecar-файлы утилиты в каталоге логов (и одноимённые шаблоны в других наших dirs).
dm_collect_log_targets_in_dir() {
  local dir="$1" f
  local -A seen=()
  [[ -d "$dir" ]] || return 0
  # Полная очистка выделенного каталога журналов — это исключительно файлы утилиты.
  if dm_is_utility_log_dir "$dir"; then
    for f in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
      [[ -e "$f" ]] || continue
      [[ "$(basename "$f")" == "." || "$(basename "$f")" == ".." ]] && continue
      f="$(dm_path_abs "$f" 2>/dev/null || printf '%s' "$f")"
      [[ -z "${seen[$f]:-}" ]] || continue
      seen[$f]=1
      printf '%s\n' "$f"
    done
    return 0
  fi
  # В прочих каталогах — только узнаваемые имена логов утилиты.
  for f in "$dir"/backup-*.log "$dir"/restore-*.log "$dir"/restore-manual-*.log \
    "$dir"/diagnose-*.log "$dir"/http_server_*.log \
    "$dir"/docker_migrate_diagnose-*.txt \
    "$dir"/*.reason "$dir"/*.warnings "$dir"/*.timings; do
    [[ -e "$f" ]] || continue
    f="$(dm_path_abs "$f" 2>/dev/null || printf '%s' "$f")"
    [[ -z "${seen[$f]:-}" ]] || continue
    seen[$f]=1
    printf '%s\n' "$f"
  done
}

dm_collect_cleanup_targets() {
  local dir f base log_dir
  local -A seen=()
  local -a scan_dirs=()
  log_dir="$(dm_log_dir_path)"

  while IFS= read -r dir || [[ -n "$dir" ]]; do
    [[ -n "$dir" ]] || continue
    scan_dirs+=("$dir")
  done < <({
    dm_owned_directories
    printf '%s\n' "$log_dir"
    # Диагностические отчёты часто пишутся в текущий каталог.
    printf '%s\n' "$(pwd -P 2>/dev/null || pwd)"
  } | awk 'NF && !seen[$0]++')

  for dir in "${scan_dirs[@]}"; do
    [[ -d "$dir" ]] || continue
    for f in "$dir"/docker_migrate_*.tar.gz.enc \
      "$dir"/docker_migrate_*.meta \
      "$dir"/docker_migrate_*.plan \
      "$dir"/docker_migrate_export_*.tar.gz \
      "$dir"/docker_migrate_export_*.tar.gz.aes \
      "$dir"/docker_migrate_export_*.aes \
      "$dir"/http_server_*.log \
      "$dir"/nc_http_response.http \
      "$dir"/docker_migrate_diagnose-*.txt; do
      [[ -e "$f" ]] || continue
      f="$(dm_path_abs "$f" 2>/dev/null || printf '%s' "$f")"
      [[ -z "${seen[$f]:-}" ]] || continue
      seen[$f]=1
      printf '%s\n' "$f"
    done
    if [[ -d "${dir}/_bb_http_serve" ]]; then
      f="$(dm_path_abs "${dir}/_bb_http_serve" 2>/dev/null || printf '%s' "${dir}/_bb_http_serve")"
      if [[ -z "${seen[$f]:-}" ]]; then
        seen[$f]=1
        printf '%s\n' "$f"
      fi
    fi
    # Журналы утилиты: весь каталог логов + шаблоны в bundle/cwd.
    while IFS= read -r f || [[ -n "$f" ]]; do
      [[ -n "$f" ]] || continue
      [[ -z "${seen[$f]:-}" ]] || continue
      seen[$f]=1
      printf '%s\n' "$f"
    done < <(dm_collect_log_targets_in_dir "$dir")

    base="$(basename "$dir")"
    if [[ "$base" == ".docker_migrate" ]]; then
      for f in "$dir"/last_package.path "$dir"/serve.state "$dir"/*.meta; do
        [[ -e "$f" ]] || continue
        f="$(dm_path_abs "$f" 2>/dev/null || printf '%s' "$f")"
        [[ -z "${seen[$f]:-}" ]] || continue
        seen[$f]=1
        printf '%s\n' "$f"
      done
    fi
    if [[ "$base" == ".docker_migrate_locks" || "$base" == ".docker_migrate_rollback" ]]; then
      for f in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
        [[ -e "$f" ]] || continue
        f="$(dm_path_abs "$f" 2>/dev/null || printf '%s' "$f")"
        [[ -z "${seen[$f]:-}" ]] || continue
        seen[$f]=1
        printf '%s\n' "$f"
      done
    fi
  done
}

dm_cleanup_orphan_snapshots() {
  local images img
  images="$(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep '^docker-migrate-snapshot:' || true)"
  [[ -n "$images" ]] || return 0
  while IFS= read -r img || [[ -n "$img" ]]; do
    [[ -n "$img" ]] || continue
    docker image rm -f "$img" >/dev/null 2>&1 || true
  done <<<"$images"
}

dm_stop_serve_quiet() {
  local pid file
  file="$(dm_serve_state_path)"
  [[ -f "$file" ]] || return 0
  pid="$(serve_state_get pid || true)"
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null && serve_pid_is_ours "$pid"; then
    kill -TERM "$pid" 2>/dev/null || true
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.3
    done
    kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null || true
  fi
  rm -rf "$(serve_state_get root 2>/dev/null)/_bb_http_serve" 2>/dev/null || true
  rm -f "$file"
}

package_cleanup_main() {
  local confirm t count=0 bytes=0 sz serve_was=0 failed=0 d
  local -a targets=()
  show_banner
  printf 'Очистка данных docker_migrate: удаляются только артефакты этого скрипта\n'
  printf '(.enc/.meta/.plan/export, журналы утилиты ~/docker_migrate_logs,\n'
  printf ' диагностические отчёты, состояние раздачи, locks, откаты).\n'
  printf 'Контейнеры, тома и ваши данные Docker не затрагиваются.\n\n'

  if serve_is_running; then
    serve_was=1
    printf 'Обнаружен запущенный сервер раздачи (PID %s) — будет остановлен.\n\n' \
      "$(serve_state_get pid 2>/dev/null || echo '?')"
  fi

  while IFS= read -r t || [[ -n "$t" ]]; do
    [[ -n "$t" ]] || continue
    targets+=("$t")
  done < <(dm_collect_cleanup_targets)

  if ((${#targets[@]} == 0)) && ((serve_was == 0)); then
    if ! docker images --format '{{.Repository}}' 2>/dev/null | grep -qx 'docker-migrate-snapshot'; then
      YEL "Нечего удалять — артефакты скрипта не найдены."
      exit 0
    fi
  fi

  if ((${#targets[@]} > 0)); then
    printf 'Будут удалены:\n'
    for t in "${targets[@]}"; do
      count=$((count + 1))
      if [[ -f "$t" ]]; then
        sz="$(progress_file_size "$t")"
        bytes=$((bytes + sz))
        printf '  · %s (%s)\n' "$t" "$(human "$sz")"
      else
        printf '  · %s/\n' "$t"
      fi
    done
    printf '\nВсего объектов: %d' "$count"
    ((bytes > 0)) && printf ' · файлы ≈ %s' "$(human "$bytes")"
    printf '\n'
  fi
  if docker images --format '{{.Repository}}' 2>/dev/null | grep -qx 'docker-migrate-snapshot'; then
    printf '  · образы Docker docker-migrate-snapshot:* (временные снимки)\n'
  fi

  if [[ -t 0 || -r /dev/tty ]]; then
    read -rp "Удалить перечисленное? [y/N]: " confirm </dev/tty || true
    case "${confirm:-}" in
      y | Y | yes | YES | да | Да) ;;
      *)
        YEL "Отменено."
        exit 0
        ;;
    esac
  else
    error_user "Очистка требует интерактивного подтверждения"
    exit 1
  fi

  ((serve_was == 0)) || dm_stop_serve_quiet

  for t in "${targets[@]}"; do
    if [[ -d "$t" ]]; then
      rm -rf "$t" 2>/dev/null || failed=1
    else
      rm -f "$t" 2>/dev/null || failed=1
    fi
  done

  dm_cleanup_orphan_snapshots

  while IFS= read -r d || [[ -n "$d" ]]; do
    [[ -d "$d" ]] || continue
    case "$(basename "$d")" in
      bundle | docker_migrate_work | docker_migrate_logs | .docker_migrate | .docker_migrate_locks | .docker_migrate_rollback)
        rmdir "$d" 2>/dev/null || true
        ;;
    esac
  done < <(dm_owned_directories)

  if ((failed == 0)); then
    OK "Очистка завершена: удалены только артефакты docker_migrate."
  else
    warn_user "Очистка завершена с ошибками — часть путей не удалилась (права/занятость)."
    exit 1
  fi
  exit 0
}
