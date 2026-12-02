# вывод на экран：Поэтапный показ общего прогресса。общий для главного скрипта и сгенерированного restore。
#
# Каждый этап — одна строка на экране：Во время работы прогресс обновляет эту строку на месте，после завершения
# заменить на“✓ результат · длительность”。Предупреждения отдельной строкой и в итоговом результате；детали только в журнал。
# Информация этапа передаётся дочерним скриптам через переменные окружения，Чтобы строки прогресса имели общий префикс этапа。

screen_is_tty() {
  [[ -t 2 ]]
}

screen_clear_line() {
  screen_is_tty || return 0
  printf '\r\033[K' >&2
}

screen_color() {
  local code="$1"
  shift
  if screen_is_tty; then
    printf '\033[%sm%s\033[0m' "$code" "$*"
  else
    printf '%s' "$*"
  fi
}

# префикс текущего этапа，например“[5/7] сохранение образов”；Пусто, если не внутри какого-либо этапа。
stage_prefix() {
  [[ -n "${DM_STAGE_TITLE:-}" ]] || return 0
  printf '[%s/%s] %s' "${DM_STAGE_NUM:-?}" "${DM_STAGE_TOTAL:-?}" "$DM_STAGE_TITLE"
}

# начало строки прогресса：Префикс этапа плюс обрабатываемый объект。
stage_label() {
  local label="${1:-}" prefix
  prefix="$(stage_prefix)"
  # Если подшаг совпадает с этапом — не дублировать название。
  [[ "$label" != "${DM_STAGE_TITLE:-}" ]] || label=""
  if [[ -n "$prefix" && -n "$label" ]]; then
    printf '%s · %s' "$prefix" "$label"
  else
    printf '%s' "${prefix}${label}"
  fi
}

stage_begin() {
  DM_STAGE_NUM="$1"
  DM_STAGE_TOTAL="$2"
  DM_STAGE_TITLE="$3"
  DM_STAGE_STARTED=$SECONDS
  export DM_STAGE_NUM DM_STAGE_TOTAL DM_STAGE_TITLE
  log_line "===== [${DM_STAGE_NUM}/${DM_STAGE_TOTAL}] ${DM_STAGE_TITLE} ====="
  if screen_is_tty; then
    printf '\r%s\033[K' "$(stage_prefix) …" >&2
  else
    printf '%s\n' "$(stage_prefix)" >&2
  fi
}

# Внутри этапа — вопросы или меню，Сначала зафиксировать заголовок этапа целиком в строке。
stage_hold() {
  screen_is_tty || return 0
  [[ -n "${DM_STAGE_TITLE:-}" ]] || return 0
  printf '\r%s\033[K\n' "$(stage_prefix)" >&2
}

stage_record_timing() {
  local elapsed="$1"
  [[ -n "${DM_TIMING_FILE:-}" && -n "${DM_STAGE_TITLE:-}" ]] || return 0
  printf '%s\t%s\n' "$DM_STAGE_TITLE" "$elapsed" >>"$DM_TIMING_FILE" 2>/dev/null || true
}

stage_end() {
  local summary="${1:-}" elapsed
  [[ -n "${DM_STAGE_TITLE:-}" ]] || return 0
  elapsed=$((SECONDS - ${DM_STAGE_STARTED:-$SECONDS}))
  stage_record_timing "$elapsed"
  log_line "готово：$(stage_prefix)${summary:+ · ${summary}} · $(format_elapsed "$elapsed")"
  screen_clear_line
  printf '%s %s %s%s\n' "$(stage_prefix)" "$(screen_color '1;32' '✓')" \
    "${summary:+${summary} · }" "$(format_elapsed "$elapsed")" >&2
  DM_STAGE_TITLE=""
  export DM_STAGE_TITLE
}

stage_fail() {
  local elapsed
  [[ -n "${DM_STAGE_TITLE:-}" ]] || return 0
  elapsed=$((SECONDS - ${DM_STAGE_STARTED:-$SECONDS}))
  stage_record_timing "$elapsed"
  log_line "сбой：$(stage_prefix)"
  screen_clear_line
  printf '%s %s\n' "$(stage_prefix)" "$(screen_color '1;31' '✗')" >&2
  DM_FAILED_STAGE="$(stage_prefix)"
  export DM_FAILED_STAGE
  DM_STAGE_TITLE=""
  export DM_STAGE_TITLE
}

# предупреждение：отдельная строка на экране，запись в журнал，И сводка в итоговом результате。
warn_user() {
  log_line "предупреждение：$*"
  screen_clear_line
  printf '    %s %s\n' "$(screen_color '1;33' '!')" "$*" >&2
  if [[ -n "${DM_WARN_FILE:-}" ]]; then
    printf '%s\n' "$*" >>"$DM_WARN_FILE" 2>/dev/null || true
  fi
}

# ошибка：Записать в лог и зафиксировать как причину сбоя；Полный текст на экране даёт итоговый результат。
error_user() {
  local reason="$1" hint="${2:-}"
  fail_reason "$reason" "$hint"
  if [[ "${DM_SUMMARY_ARMED:-0}" != "1" ]]; then
    screen_clear_line
    printf '%s %s\n' "$(screen_color '1;31' '✗')" "$reason" >&2
    [[ -z "$hint" ]] || printf '  совет：%s\n' "$hint" >&2
  fi
}

# в итоговом результате“время этапов” и “предупреждение”часть。
print_stage_timings() {
  local title seconds line=""
  [[ -n "${DM_TIMING_FILE:-}" && -s "$DM_TIMING_FILE" ]] || return 0
  while IFS=$'\t' read -r title seconds; do
    [[ -n "$title" ]] || continue
    line+="${line:+ · }${title} $(format_elapsed "$seconds")"
  done <"$DM_TIMING_FILE"
  [[ -z "$line" ]] || printf 'время этапов：%s\n' "$line"
}

print_warning_summary() {
  local warning count
  [[ -n "${DM_WARN_FILE:-}" && -s "$DM_WARN_FILE" ]] || return 0
  count="$(awk 'NF' "$DM_WARN_FILE" | wc -l | tr -d ' ')"
  printf 'предупреждение：%s шт.\n' "$count"
  while IFS= read -r warning; do
    [[ -n "$warning" ]] || continue
    printf '  · %s\n' "$warning"
  done < <(awk 'NF && !seen[$0]++' "$DM_WARN_FILE" | head -n 10)
}

# пояснение при сбое：причина、совет、Расположение лога и последнее содержимое。
print_failure_details() {
  local reason hint row
  if row="$(fail_reason_read)"; then
    IFS=$'\t' read -r reason hint <<<"$row"
    [[ -z "$reason" ]] || printf 'причина：%s\n' "$reason"
    [[ -z "$hint" ]] || printf 'совет：%s\n' "$hint"
  fi
  if [[ -n "${DM_LOG_FILE:-}" && -f "$DM_LOG_FILE" ]]; then
    printf 'журнал：%s\n' "$DM_LOG_FILE"
    printf '      при обращении в поддержку приложите этот файл（ключи и пароли скрыты），или выполнить --diagnose создать диагностический пакет。\n'
    printf 'последние записи журнала：\n'
    tail -n 15 "$DM_LOG_FILE" | sed 's/^/  /'
  fi
}
