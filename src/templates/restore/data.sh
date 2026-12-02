volume_clear_and_extract() {
  local volume="$1" archive_dir="$2" archive_file="$3" prechecked="${4:-0}"
  # Архив из точки восстановления уже проверен до остановки；Локальный пакет отката: сначала проверка, потом очистка volume。
  [[ "$prechecked" == "1" ]] || archive_members_safe "${archive_dir}/${archive_file}" || return 1
  printf 'Очистить и распаковать именованный volume：%s（архив：%s）\n' "$volume" "$archive_file" >&2
  if ! archive_normalized_stream "${archive_dir}/${archive_file}" |
    docker run --rm -i --read-only --network none \
      --security-opt no-new-privileges --cap-drop MKNOD \
      -v "${volume}:/to" \
      alpine:3.20 sh -eu -c '
      find /to -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
      tar -xf - -C /to
    ' sh "$archive_file"; then
    return 1
  fi
  return 0
}

restore_volume_exact() {
  local volume="$1" archive_dir="$2" archive_file="$3" rollback_dir="$4" existed="$5"
  local prechecked="${6:-0}"
  local rollback_file="rollback_${volume}.tgz"
  [[ "$prechecked" == "1" ]] || archive_members_safe "${archive_dir}/${archive_file}" || return 1
  mkdir -p "$rollback_dir"
  if ((existed == 1)); then
    printf 'Сначала резервная копия прежних volume на новом сервере：%s\n' "$volume" >&2
    if ! docker run --rm \
      -v "${volume}:/from:ro" \
      -v "${rollback_dir}:/rollback" \
      alpine:3.20 sh -eu -c 'tar -czf "/rollback/$1" -C /from .' sh "$rollback_file"; then
      return 1
    fi
  fi

  # Write-ahead：Перед очисткой volume — сохранить запись отката。даже если после этого получить TERM，EXIT trap
  # Также понятно, что volume нужно восстановить；При сбое записи лога целевые данные ещё не изменены。
  if [[ -n "${RESTORE_TRANSACTION_DIR:-}" ]]; then
    printf '%s\t%s\t%s\n' "$volume" "$existed" "${rollback_dir}/${rollback_file}" \
      >>"${RESTORE_TRANSACTION_DIR}/volumes.tsv" || return 1
  fi

  if volume_clear_and_extract "$volume" "$archive_dir" "$archive_file" 1; then
    if [[ -z "${RESTORE_TRANSACTION_DIR:-}" ]]; then
      rm -f "${rollback_dir}/${rollback_file}"
    fi
    return 0
  fi

  warn " том данных ${volume} восстановление не удалось，Восстанавливаются исходные данные"
  if [[ -n "${RESTORE_TRANSACTION_DIR:-}" ]]; then
    # Глобальная транзакция держит пакет отката；не удалять заранее，Единый откат обрабатывает в фиксированном порядке。
    return 1
  fi
  if ((existed == 1)); then
    volume_clear_and_extract "$volume" "$rollback_dir" "$rollback_file" 0 || return 1
    rm -f "${rollback_dir}/${rollback_file}"
  else
    dm_quiet docker volume rm "$volume" || true
  fi
  return 1
}

restore_data_with_diagnostics() {
  # RESTORE_ACTIVE_DATA_LOG должна быть глобальной переменной：bash 4.0/4.1 внутри функции exit сначала при
  # отменить local затем выполнить EXIT trap，trap Путь к логу будет недоступен。
  local label="$1" logfile rc
  shift
  # когда есть журнал работы，Вывод операций с данными дописывать напрямую；Причину сбоя описывает вызывающая сторона。
  if [[ -n "${DM_LOG_FILE:-}" ]]; then
    log_line "старт：${label}"
    RESTORE_ACTIVE_DATA_LOG="$DM_LOG_FILE"
    if "$@" >>"$DM_LOG_FILE" 2>&1; then
      RESTORE_ACTIVE_DATA_LOG=""
      return 0
    else
      rc=$?
    fi
    RESTORE_ACTIVE_DATA_LOG=""
    log_line "сбой：${label}（код выхода ${rc}）"
    return "$rc"
  fi
  # Лог рядом с пакетом миграции，Не смешивать с контрольным списком внутри пакета，И не удаляется вместе с точкой отката транзакции。
  # mktemp + umask 077 Чтобы не перезаписать существующие пути и не раскрыть файлы БД。
  logfile="$(mktemp "${BUNDLE_DIR}/../docker-migrate-data.XXXXXX")" || {
    warn "Не удалось создать диагностический лог восстановления，ещё не выполнено：$label"
    return 1
  }
  RESTORE_ACTIVE_DATA_LOG="$logfile"
  if "$@" >"$logfile" 2>&1; then
    RESTORE_ACTIVE_DATA_LOG=""
    rm -f "$logfile" || true
    return 0
  else
    rc=$?
  fi
  RESTORE_ACTIVE_DATA_LOG=""
  printf '\n[подробности ошибки] %s（код выхода：%s）\n' "$label" "$rc" >&2
  tail -n 20 "$logfile" >&2
  printf 'подробный журнал：%s\n' "$logfile" >&2
  return "$rc"
} 202>&1 203>&2

restore_diagnostic_output() {
  # При получении сигнала во время работы с данными，EXIT trap Всё ещё внутри перенаправления лога。вернуться к состоянию до вызова
  # вывод，Чтобы в ручном режиме восстановления тоже были видны прогресс отката и итог。
  if [[ -n "${RESTORE_ACTIVE_DATA_LOG:-}" ]]; then
    exec 1>&202 2>&203
    [[ "$RESTORE_ACTIVE_DATA_LOG" == "${DM_LOG_FILE:-}" ]] ||
      printf 'подробный журнал：%s\n' "$RESTORE_ACTIVE_DATA_LOG" >&2
  fi
}

root_exec() {
  if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    sudo -n "$@"
  else
    "$@"
  fi
}

restore_bind_exact() {
  local host="$1" archive="$2" prechecked="${3:-0}"
  local parent base stage old staged had_old=0
  [[ "$host" == /* && "$host" != "/" ]] || return 1
  [[ "$prechecked" == "1" ]] || archive_members_safe "$archive" "${host#/}" || return 1
  parent="$(dirname "$host")"
  base="$(basename "$host")"
  stage="${parent}/.${base}.docker-migrate-stage-$$"
  old="${parent}/.${base}.docker-migrate-old-$$"

  root_exec mkdir -p "$parent" || return 1
  root_exec rm -rf "$stage" "$old" || return 1
  root_exec mkdir -p "$stage" || return 1
  # Структурный префлайт: члены не должны писать через symlink；только цель staging записываемый，корень контейнера только для чтения。
  printf 'распаковать bind-каталог：%s（архив：%s）\n' "$host" "$archive" >&2
  if ! archive_normalized_stream "$archive" |
    docker run --rm -i --read-only --network none \
      --security-opt no-new-privileges --cap-drop MKNOD \
      -v "${stage}:/stage" \
      alpine:3.20 tar -C /stage -xf -; then
    root_exec rm -rf "$stage" || true
    return 1
  fi
  staged="${stage}/${host#/}"
  if ! root_exec test -e "$staged" && ! root_exec test -L "$staged"; then
    warn "В архиве нет bind-каталога：$host"
    root_exec rm -rf "$stage" || true
    return 1
  fi
  # bind если корень — ссылка，переместить из staging После этого относительная семантика изменится；Отклонить такую неоднозначную структуру。
  if root_exec test -L "$staged"; then
    warn "Отклонять symlink в качестве корня bind-каталога：$host"
    root_exec rm -rf "$stage" || true
    return 1
  fi
  if root_exec test -e "$host" || root_exec test -L "$host"; then
    had_old=1
  fi
  # Write-ahead：rename Перед старым путём запомнить его позицию。откат будет old существует ли
  # определение rename уже произошло ли，поэтому“Записано в лог, изменений пока нет”тоже безопасное состояние。
  if [[ -n "${RESTORE_TRANSACTION_DIR:-}" ]]; then
    printf '%s\t%s\t%s\n' "$host" "$had_old" "$old" \
      >>"${RESTORE_TRANSACTION_DIR}/binds.tsv" || {
      root_exec rm -rf "$stage" || true
      return 1
    }
  fi
  if ((had_old == 1)); then
    root_exec mv "$host" "$old" || {
      root_exec rm -rf "$stage" || true
      return 1
    }
  fi
  if ! root_exec mv "$staged" "$host"; then
    if ((had_old == 1)); then root_exec mv "$old" "$host" || true; fi
    root_exec rm -rf "$stage" || true
    return 1
  fi
  root_exec rm -rf "$stage" || true
  if [[ -z "${RESTORE_TRANSACTION_DIR:-}" && $had_old -eq 1 ]]; then
    root_exec rm -rf "$old" || true
  fi
}

# исходная сторона bind если это симлинк，Данные восстановлены по реальному пути；Восстановить ту же ссылку по исходному пути，
# Чтобы контейнер видел данные по прежнему mount。Новую ссылку зарегистрировать в binds.tsv，удалить при откате。
restore_bind_link() {
  local link="$1" host="$2" current
  [[ -n "$link" ]] || return 0
  if root_exec test -L "$link"; then
    current="$(root_exec readlink "$link" 2>/dev/null || true)"
    [[ "$current" != "$host" ]] || return 0
    current="$(root_exec readlink -f "$link" 2>/dev/null || true)"
    [[ -z "$current" || "$current" != "$(root_exec readlink -f "$host" 2>/dev/null || true)" ]] ||
      return 0
    warn " На новом сервере уже есть одноимённый symlink ${link}，но он указывает на ${current:-неизвестно}（должен указывать на ${host}）"
    return 1
  fi
  if root_exec test -e "$link"; then
    warn " на новом сервере ${link} Уже существует и не является символьной ссылкой，Нельзя направить на перенесённый каталог ${host}"
    return 1
  fi
  if [[ -n "${RESTORE_TRANSACTION_DIR:-}" ]]; then
    printf '%s\t0\t\n' "$link" >>"${RESTORE_TRANSACTION_DIR}/binds.tsv" || return 1
  fi
  root_exec mkdir -p "$(dirname "$link")" || return 1
  root_exec ln -s "$host" "$link"
}

# Тома и каталоги, занятые проектами или контейнерами, пропущенными по выбору на префлайте（каждая строка“volume<TAB>имя”
#  или “bind<TAB>путь”）。Общие с другими контейнерами данные восстанавливаются как обычно。
restore_skipped_mounts() {
  decisions_present || return 0
  jq -rs --slurpfile d "$DM_RESTORE_DECISIONS" '
    ($d[0].skip_projects // []) as $sp | ($d[0].skip_containers // []) as $sc |
    [.[] | .[0] | {
      skipped: ((($sp | index(.Config.Labels["com.docker.compose.project"] // "")) != null) or
        (($sc | index(.Name | ltrimstr("/"))) != null)),
      mounts: [.Mounts[]? | if .Type == "volume" then "volume\t\(.Name)"
        elif .Type == "bind" then "bind\t\(.Source)" else empty end]
    }] as $all |
    (([$all[] | select(.skipped) | .mounts[]] | unique) -
     ([$all[] | select(.skipped | not) | .mounts[]] | unique))[]
  ' meta/*.inspect.json 2>/dev/null || true
}

restore_mount_skipped() {
  [[ -n "${RESTORE_SKIPPED_MOUNTS:-}" ]] || return 1
  grep -Fxq -- "$1"$'\t'"$2" <<<"$RESTORE_SKIPPED_MOUNTS"
}
