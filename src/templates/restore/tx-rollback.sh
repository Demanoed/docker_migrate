transaction_remove_new_services() {
  local project had_old name state backup id rc=0
  if [[ -f "${RESTORE_TRANSACTION_DIR}/standalone.tsv" ]]; then
    while IFS=$'\t' read -r name had_old state; do
      [[ -n "$name" ]] || continue
      backup="$(awk -F '\t' -v name="$name" '$1 == name { print $2; exit }' \
        "${RESTORE_TRANSACTION_DIR}/standalone_backups.tsv")"
      if [[ -n "$backup" ]]; then
        if transaction_container_exists "$backup"; then
          if transaction_container_exists "$name"; then
            dm_quiet docker rm -f "$name" || true
            if transaction_container_exists "$name"; then
              warn " · Контейнеры, созданные в этой сессии ${name} Не удалось остановить и удалить"
              rc=1
            fi
          fi
        elif transaction_container_exists "$name"; then
          # WAL записано, но rename ещё не произошло；сейчас это по-прежнему исходный контейнер，не удалять。
          :
        else
          warn " · контейнер ${name} и его резервная копия не найдены"
          rc=1
        fi
      elif [[ "$had_old" == "0" ]]; then
        dm_quiet docker rm -f "$name" || true
        if transaction_container_exists "$name"; then
          warn " · Контейнеры, созданные в этой сессии ${name} Не удалось остановить и удалить"
          rc=1
        fi
      fi
    done <"${RESTORE_TRANSACTION_DIR}/standalone.tsv"
  fi

  if [[ -f "${RESTORE_TRANSACTION_DIR}/compose.tsv" ]]; then
    while IFS=$'\t' read -r project had_old; do
      [[ -n "$project" ]] || continue
      grep -Fxq "$project" "${RESTORE_TRANSACTION_DIR}/compose_replaced.list" || continue
      while IFS= read -r id; do
        [[ -n "$id" ]] || continue
        dm_quiet docker rm -f "$id" || rc=1
      done < <(docker ps -a --filter "label=com.docker.compose.project=${project}" --format '{{.ID}}')
      if [[ -n "$(docker ps -a --filter "label=com.docker.compose.project=${project}" \
        --format '{{.ID}}')" ]]; then
        warn " · Compose проект ${project} Ещё контейнеры не удалены，Из соображений безопасности старые данные не восстановлены"
        rc=1
      fi
    done <"${RESTORE_TRANSACTION_DIR}/compose.tsv"
  fi
  return "$rc"
}

transaction_restore_volumes() {
  local volume existed rollback_file rc=0 i
  local -a records=()
  [[ -f "${RESTORE_TRANSACTION_DIR}/volumes.tsv" ]] || return 0
  mapfile -t records <"${RESTORE_TRANSACTION_DIR}/volumes.tsv"
  for ((i = ${#records[@]} - 1; i >= 0; i--)); do
    IFS=$'\t' read -r volume existed rollback_file <<<"${records[$i]}"
    [[ -n "$volume" ]] || continue
    if [[ "$existed" == "1" ]]; then
      if ! volume_clear_and_extract "$volume" "$(dirname "$rollback_file")" \
        "$(basename "$rollback_file")" 0; then
        warn " · том данных ${volume} не удалось восстановить"
        rc=1
      fi
    elif docker volume inspect "$volume" >/dev/null 2>&1 && ! dm_quiet docker volume rm "$volume"; then
      warn " · Volume, созданные в этой сессии ${volume} не удалось удалить"
      rc=1
    fi
  done
  return "$rc"
}

transaction_restore_binds() {
  local host had_old old rc=0 i
  local -a records=()
  [[ -f "${RESTORE_TRANSACTION_DIR}/binds.tsv" ]] || return 0
  mapfile -t records <"${RESTORE_TRANSACTION_DIR}/binds.tsv"
  for ((i = ${#records[@]} - 1; i >= 0; i--)); do
    IFS=$'\t' read -r host had_old old <<<"${records[$i]}"
    [[ "$host" == /* && "$host" != "/" ]] || {
      rc=1
      continue
    }
    if [[ "$had_old" == "1" ]]; then
      if root_exec test -e "$old" || root_exec test -L "$old"; then
        if root_exec test -e "$host" || root_exec test -L "$host"; then
          root_exec rm -rf "$host" || {
            warn " · Нельзя убрать bind-путь этой восстановления：$host"
            rc=1
            continue
          }
        fi
      elif root_exec test -e "$host" || root_exec test -L "$host"; then
        # WAL возможно уже записано, но rename ещё не произошло，Или локальная обработка сбоя вернула старый путь。
        continue
      else
        warn " · каталог ${host} и его резервная копия не найдены"
        rc=1
        continue
      fi
      if ! root_exec mv "$old" "$host"; then
        warn " · Сбой отката данных bind-каталога：$host"
        rc=1
      fi
    elif root_exec test -e "$host" || root_exec test -L "$host"; then
      root_exec rm -rf "$host" || {
        warn " · Нельзя убрать новый bind-путь этой восстановления：$host"
        rc=1
      }
    fi
  done
  return "$rc"
}

transaction_restore_standalones() {
  local restore_running="$1" name had_old state backup network_file rc=0 restored_from_backup
  [[ -f "${RESTORE_TRANSACTION_DIR}/standalone.tsv" ]] || return 0
  while IFS=$'\t' read -r name had_old state; do
    [[ -n "$name" ]] || continue
    if [[ "$had_old" == "1" ]]; then
      restored_from_backup=0
      backup="$(awk -F '\t' -v name="$name" '$1 == name { print $2; exit }' \
        "${RESTORE_TRANSACTION_DIR}/standalone_backups.tsv")"
      if [[ -n "$backup" ]] && transaction_container_exists "$backup"; then
        dm_quiet docker rm -f "$name" || true
        if ! rename_container_with_retry "$backup" "$name"; then
          warn " · прежний контейнер ${name} не удалось вернуть исходное имя，теперь называется ${backup}"
          rc=1
          continue
        fi
        restored_from_backup=1
      elif ! transaction_container_exists "$name"; then
        warn " · прежний контейнер ${name} и его резервная копия не найдены"
        rc=1
        continue
      fi
      if ((restored_from_backup == 1)); then
        network_file="${RESTORE_TRANSACTION_DIR}/standalone_networks/${name}.json"
        if ! restore_container_networks "$name" "$network_file"; then
          warn " · Не удалось восстановить старую сеть одного контейнера：$name"
          rc=1
          continue
        fi
      fi
      if [[ "$restore_running" == "1" ]] && ! transaction_restore_container_state "$name" "$state"; then
        warn " · Не удалось восстановить состояние одного старого контейнера：$name ($state)"
        rc=1
      fi
    fi
  done <"${RESTORE_TRANSACTION_DIR}/standalone.tsv"
  return "$rc"
}

transaction_restore_compose() {
  local restore_running="$1" project had_old rollback_dir rc=0
  [[ -f "${RESTORE_TRANSACTION_DIR}/compose.tsv" ]] || return 0
  while IFS=$'\t' read -r project had_old; do
    [[ -n "$project" ]] || continue
    [[ "$had_old" == "1" ]] || continue
    rollback_dir="${RESTORE_TRANSACTION_DIR}/compose/${project}"
    if grep -Fxq "$project" "${RESTORE_TRANSACTION_DIR}/compose_replaced.list"; then
      if ! compose_restore_rollback "$project" "$rollback_dir" "$restore_running"; then
        warn " · Compose проект ${project} не удалось автоматически откатить，материалы отката в：${rollback_dir}"
        rc=1
      fi
    elif ! compose_restore_existing_states "$project" "$rollback_dir" "$restore_running"; then
      warn " · Compose Не удалось восстановить исходное состояние контейнера：$project"
      rc=1
    fi
  done <"${RESTORE_TRANSACTION_DIR}/compose.tsv"
  return "$rc"
}

transaction_restore_shared() {
  local name state rc=0
  [[ -f "${RESTORE_TRANSACTION_DIR}/shared.tsv" ]] || return 0
  while IFS=$'\t' read -r name state; do
    [[ -n "$name" ]] || continue
    if ! transaction_restore_container_state "$name" "$state"; then
      warn " · Не удалось восстановить состояние контейнера с общим mount：$name ($state)"
      rc=1
    fi
  done <"${RESTORE_TRANSACTION_DIR}/shared.tsv"
  return "$rc"
}

transaction_cleanup_artifacts() {
  local preserve_compose="${1:-0}"
  local name backup state project had_old rollback_dir volume existed rollback_file host old image
  local rc=0
  if [[ -f "${RESTORE_TRANSACTION_DIR}/standalone_backups.tsv" ]]; then
    while IFS=$'\t' read -r name backup state; do
      [[ -n "$backup" ]] || continue
      if ! dm_quiet docker rm -f "$backup"; then
        if ! docker info >/dev/null 2>&1 || transaction_container_exists "$backup"; then
          warn " · Старые контейнеры для отката ${backup} не удалось удалить"
          rc=1
        fi
      fi
    done <"${RESTORE_TRANSACTION_DIR}/standalone_backups.tsv"
  fi
  if [[ "$preserve_compose" != "1" && -f "${RESTORE_TRANSACTION_DIR}/compose.tsv" ]]; then
    while IFS=$'\t' read -r project had_old; do
      [[ "$had_old" == "1" ]] || continue
      rollback_dir="${RESTORE_TRANSACTION_DIR}/compose/${project}"
      [[ -f "${rollback_dir}/images.list" ]] || continue
      while IFS= read -r image; do
        [[ -n "$image" ]] || continue
        if ! dm_quiet docker image rm "$image"; then
          if ! docker info >/dev/null 2>&1 ||
            docker image inspect "$image" >/dev/null 2>&1; then
            warn " · невозможно очистить Compose откат образа：$image"
            rc=1
          fi
        fi
      done <"${rollback_dir}/images.list"
    done <"${RESTORE_TRANSACTION_DIR}/compose.tsv"
  fi
  if [[ -f "${RESTORE_TRANSACTION_DIR}/volumes.tsv" ]]; then
    while IFS=$'\t' read -r volume existed rollback_file; do
      [[ "$existed" == "1" ]] || continue
      if ! rm -f "$rollback_file"; then
        warn " · Не удалось очистить пакет отката именованного volume：$rollback_file"
        rc=1
      fi
    done <"${RESTORE_TRANSACTION_DIR}/volumes.tsv"
  fi
  if [[ -f "${RESTORE_TRANSACTION_DIR}/binds.tsv" ]]; then
    while IFS=$'\t' read -r host had_old old; do
      [[ "$had_old" == "1" ]] || continue
      if ! root_exec rm -rf "$old"; then
        warn " · Старые каталоги для отката ${old} не удалось удалить"
        rc=1
      fi
    done <"${RESTORE_TRANSACTION_DIR}/binds.tsv"
  fi
  if ! root_exec rm -rf "${RESTORE_TRANSACTION_DIR}/file_backups"; then
    warn " · Временный файл резервной копии не удалён：${RESTORE_TRANSACTION_DIR}/file_backups"
    rc=1
  fi

  # При сбое очистки сохранить все списки транзакций。после фиксации EXIT handler Этот каталог будет отмечен как
  # FAILED_POST_COMMIT материалы, ожидающие очистки，Чтобы найти ещё не удалённые точки отката。
  return "$rc"
}

transaction_rollback() {
  local name state project had_old services_quiet=1 data_ok=1 rc=0 preserve_compose=0
  ((TRANSACTION_ACTIVE == 1)) || return 0
  warn "восстановление не удалось，Восстанавливаем службы и данные к состоянию до восстановления……"

  # Если на этапе commit не удалось перезапустить общего писателя，Сначала снова заглушить уже запущенных писателей。
  if [[ -f "${RESTORE_TRANSACTION_DIR}/shared.tsv" ]]; then
    while IFS=$'\t' read -r name state; do
      [[ -n "$name" ]] || continue
      transaction_quiesce_container "$name" >/dev/null || true
    done <"${RESTORE_TRANSACTION_DIR}/shared.tsv"
  fi

  run_with_activity "автооткат：Остановить и удалить новые сервисы этой сессии" \
    transaction_remove_new_services || services_quiet=0
  if ((services_quiet == 1)); then
    # Целевой файл записывается последним、Но может находиться в уже заменённом bind внутри；Откат строго в обратном порядке изменений，
    # Сначала отменить перезапись одного файла，затем вернуть целиком bind，финальное восстановление volume。
    run_with_activity "автооткат：Восстановить заменённые файлы конфигурации" \
      transaction_restore_files || data_ok=0
    run_with_activity "автооткат：Восстановить данные bind-каталога" \
      transaction_restore_binds || data_ok=0
    run_with_activity "автооткат：восстановить данные именованного тома" \
      transaction_restore_volumes || data_ok=0
    ((data_ok == 1)) || rc=1

    say "[прогресс] автооткат：восстановить старое Compose проект"
    transaction_restore_compose "$data_ok" || rc=1
    say "[прогресс] автооткат：восстановить старый отдельный контейнер"
    transaction_restore_standalones "$data_ok" || rc=1
    if ((data_ok == 1)); then
      say "[прогресс] автооткат：Восстановить писателей общего mount"
      transaction_restore_shared || rc=1
    else
      warn "откат данных неполный，Старые службы и общие писатели остаются остановленными，Обработайте вручную по каталогу отката。"
    fi
  else
    rc=1
    data_ok=0
    warn "Не все только что запущенные контейнеры остановились，Из соображений безопасности старые данные не восстановлены，Все материалы восстановления сохранены，обработайте вручную。"
  fi

  if ((rc == 0)); then
    while IFS=$'\t' read -r project had_old; do
      if [[ "$had_old" == "1" ]] &&
        grep -Fxq "$project" "${RESTORE_TRANSACTION_DIR}/compose_replaced.list"; then
        preserve_compose=1
        break
      fi
    done <"${RESTORE_TRANSACTION_DIR}/compose.tsv"
    if ((preserve_compose == 1)); then
      # Compose Запишет в контейнер фактический путь к конфигу labels。Контейнеры после отката всё ещё ссылаются сюда
      # config.yml/images.yml，Поэтому сохраняются эти небольшие файлы，Только так следующая миграция снова создаст точку отката。
      if ! transaction_cleanup_artifacts 1; then
        warn "Часть материалов восстановления не очищена，сохранено в：$RESTORE_TRANSACTION_DIR"
      fi
      warn "Исходные службы и данные на новом сервере полностью восстановлены。"
      warn "Compose Конфигурацию отката нужно сохранить вместе со старыми контейнерами：$RESTORE_TRANSACTION_DIR"
    else
      if transaction_cleanup_artifacts; then
        rm -rf "$RESTORE_TRANSACTION_DIR" ||
          warn "Откат к состоянию до восстановления，Но временную папку удалить не удалось：$RESTORE_TRANSACTION_DIR"
      else
        warn "откат завершён，Но часть ненужных материалов отката не очищена：$RESTORE_TRANSACTION_DIR"
      fi
      warn "Исходные службы и данные на новом сервере полностью восстановлены。"
    fi
  else
    warn "автооткат завершился не полностью，каталог отката сохранён：$RESTORE_TRANSACTION_DIR"
  fi
  TRANSACTION_ACTIVE=0
  transaction_release_lock
  return "$rc"
}

transaction_exit_handler() {
  local original_rc=$? exit_rc rollback_rc=0 rollback_dir="${RESTORE_TRANSACTION_DIR:-}" status
  exit_rc=$original_rc
  trap - EXIT INT TERM
  restore_diagnostic_output

  # RESTORE_COMMIT_STARTED Единственная необратимая точка commit。После установки флага откат больше не выполняется，даже если
  # TRANSACTION_ACTIVE Не успели обнулить или пришёл сигнал во время очистки INT/TERM。
  if ((RESTORE_COMMIT_STARTED == 1)); then
    transaction_release_lock || true
    if ((original_rc == 0)); then
      status="SUCCESS"
    else
      status="FAILED_POST_COMMIT"
    fi
    restore_finish_result "$status" "$rollback_dir"
    exit "$exit_rc"
  fi

  if ((TRANSACTION_ACTIVE == 1)); then
    set +e
    transaction_rollback
    rollback_rc=$?
    set -e
    ((exit_rc != 0)) || exit_rc=1
  fi
  if [[ "$original_rc" == "129" || "$original_rc" == "130" || "$original_rc" == "143" ]]; then
    if ((rollback_rc == 0)); then
      status="INTERRUPTED_ROLLED_BACK"
    else
      status="INTERRUPTED_ROLLBACK_INCOMPLETE"
    fi
  elif ((rollback_rc == 0)); then
    status="FAILED_ROLLED_BACK"
  else
    status="FAILED_ROLLBACK_INCOMPLETE"
  fi
  restore_finish_result "$status" "$rollback_dir"
  exit "$exit_rc"
}
