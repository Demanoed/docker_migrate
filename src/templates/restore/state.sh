# Failure tracking
FAILED_VOLUMES=()
FAILED_BINDS=()
FAILED_NETWORKS=()
FAILED_PROJECTS=()
FAILED_CONTAINERS=()
declare -A SKIP_PROJECTS=()
declare -A SKIP_CONTAINERS=()
declare -A SELECTED_TRANSACTION_VOLUMES=()
declare -A PRESERVED_TRANSACTION_FILES=()
SELECTED_TRANSACTION_BINDS=()
RESTORE_TRANSACTION_DIR=""
TRANSACTION_ACTIVE=0
RESTORE_LOCK_METHOD=""
RESTORE_LOCK_FILE=""
RESTORE_LOCK_DIR=""
RESTORE_STAGE="инициализация"
RESTORE_STARTED_AT=$SECONDS
RESTORE_COMMIT_STARTED=0
RESTORE_ACTIVE_DATA_LOG=""

restore_record_result() {
  local status="$1" rollback_dir="${2:-}" result_file="${RESTORE_RESULT_FILE:-}" tmp
  [[ -n "$result_file" ]] || return 0
  tmp="${result_file}.tmp.$$"
  if jq -n --arg status "$status" --arg stage "$RESTORE_STAGE" \
    --arg rollback_dir "$rollback_dir" \
    '{status:$status,stage:$stage,rollback_dir:$rollback_dir}' >"$tmp"; then
    chmod 600 "$tmp" 2>/dev/null || true
    mv "$tmp" "$result_file"
  else
    rm -f "$tmp"
  fi
}

restore_print_final_result() {
  local status="$1" rollback_dir="${2:-}" metrics total running paused stopped missing volumes binds
  local elapsed container_line data_line
  elapsed="$(format_elapsed "$((SECONDS - RESTORE_STARTED_AT))")"
  container_line=""
  data_line=""
  if [[ "$status" == "SUCCESS" ]]; then
    metrics="$(collect_restore_result_metrics "$BUNDLE_DIR")"
    IFS=$'\t' read -r total running paused stopped missing volumes binds <<<"$metrics"
    container_line="контейнер：${total}  （работа ${running} / пауза ${paused} / остановка ${stopped}"
    ((missing == 0)) || container_line+=" / отсутствует ${missing}"
    container_line+="）"
    data_line="данные：${volumes}   volume、${binds}   bind каталог"
  fi

  printf '\n%s\n' '━━━━━━━━━━ Docker результат миграции ━━━━━━━━━━'
  case "$status" in
    SUCCESS)
      printf 'результат：✅ восстановление успешно\n%s\n%s\n' "$container_line" "$data_line"
      printf 'проверка：проверка целостности、Запуск служб и healthcheck пройдены\n'
      printf 'очистка：Каталог пакета миграции без изменений（режим ручного восстановления）\n'
      print_stage_timings
      print_warning_summary
      ;;
    FAILED_ROLLED_BACK)
      printf 'результат：❌ восстановление не удалось，выполнен безопасный откат\nэтап ошибки：%s\n' "$RESTORE_STAGE"
      printf 'новый сервер：Исходные службы и данные восстановлены\nкаталог диагностики：%s\n' "$BUNDLE_DIR"
      ;;
    INTERRUPTED_ROLLED_BACK)
      printf 'результат：⚠️ восстановление прервано，выполнен безопасный откат\nэтап прерывания：%s\n' "$RESTORE_STAGE"
      printf 'новый сервер：Исходные службы и данные восстановлены\nкаталог диагностики：%s\n' "$BUNDLE_DIR"
      ;;
    FAILED_ROLLBACK_INCOMPLETE | INTERRUPTED_ROLLBACK_INCOMPLETE)
      if [[ "$status" == INTERRUPTED_* ]]; then
        printf 'результат：⚠️ восстановление прервано，автооткат завершился не полностью\nэтап прерывания：%s\n' "$RESTORE_STAGE"
      else
        printf 'результат：⚠️ восстановление не удалось，автооткат завершился не полностью\nэтап ошибки：%s\n' "$RESTORE_STAGE"
      fi
      printf 'важно：Не запускайте связанные контейнеры напрямую，Разберите вручную по сохранённым материалам отката\n'
      [[ -z "$rollback_dir" ]] || printf 'материалы отката：%s\n' "$rollback_dir"
      printf 'каталог диагностики：%s\n' "$BUNDLE_DIR"
      ;;
    FAILED_POST_COMMIT)
      printf 'результат：⚠️ Сервисы и данные восстановлены，Но очистка после commit не завершена\n'
      printf 'этап ошибки：%s\n' "$RESTORE_STAGE"
      [[ -z "$rollback_dir" ]] || printf 'осталось очистить：%s\n' "$rollback_dir"
      ;;
    INTERRUPTED)
      printf 'результат：⚠️ восстановление прервано\nэтап прерывания：%s\nкаталог диагностики：%s\n' "$RESTORE_STAGE" "$BUNDLE_DIR"
      ;;
    *)
      printf 'результат：❌ восстановление не удалось\nэтап ошибки：%s\nкаталог диагностики：%s\n' "$RESTORE_STAGE" "$BUNDLE_DIR"
      ;;
  esac
  printf 'длительность：%s\n' "$elapsed"
  print_decision_summary "${DM_RESTORE_DECISIONS:-}"
  if [[ "$status" != "SUCCESS" ]]; then
    print_warning_summary
    print_failure_details
  fi
  printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
}

restore_finish_result() {
  local status="$1" rollback_dir="${2:-}"
  restore_record_result "$status" "$rollback_dir" || true
  [[ "$status" == "SUCCESS" ]] || stage_fail
  if [[ "${RESTORE_DEFER_FINAL_SUMMARY:-0}" != "1" ]]; then
    restore_print_final_result "$status" "$rollback_dir"
  fi
  if [[ "$status" == "SUCCESS" ]]; then
    log_finish 1
  else
    log_finish 0
  fi
}

restore_nontransaction_exit_handler() {
  local rc=$? status="FAILED" rollback_dir="${RESTORE_TRANSACTION_DIR:-}"
  trap - EXIT INT TERM
  restore_diagnostic_output
  transaction_release_lock || true
  if ((rc == 0)); then
    status="SUCCESS"
  elif ((RESTORE_COMMIT_STARTED == 1)); then
    status="FAILED_POST_COMMIT"
  elif [[ "$rc" == "129" || "$rc" == "130" || "$rc" == "143" ]]; then
    status="INTERRUPTED"
  fi
  restore_finish_result "$status" "$rollback_dir"
  exit "$rc"
}

restore_has_failures() {
  ((${#FAILED_VOLUMES[@]} > 0 || \
  ${#FAILED_BINDS[@]} > 0 || \
  ${#FAILED_NETWORKS[@]} > 0 || \
  ${#FAILED_PROJECTS[@]} > 0 || \
  ${#FAILED_CONTAINERS[@]} > 0))
}

# неудачные пункты пишутся в журнал；Если нет более конкретной причины，Сам провалившийся элемент как причина сбоя。
print_failure_summary() {
  local items=""
  restore_has_failures || return 0
  ((${#FAILED_VOLUMES[@]} == 0)) || items+="том данных ${FAILED_VOLUMES[*]}；"
  ((${#FAILED_BINDS[@]} == 0)) || items+="bind-каталог ${FAILED_BINDS[*]}；"
  ((${#FAILED_NETWORKS[@]} == 0)) || items+="сеть ${FAILED_NETWORKS[*]}；"
  ((${#FAILED_PROJECTS[@]} == 0)) || items+="Compose проект ${FAILED_PROJECTS[*]}；"
  ((${#FAILED_CONTAINERS[@]} == 0)) || items+="контейнер ${FAILED_CONTAINERS[*]}；"
  log_line "восстановить неудавшиеся проекты：${items%；}"
  fail_reason "восстановление не удалось：${items%；}" "Подробности — в последних строках лога ниже"
}
