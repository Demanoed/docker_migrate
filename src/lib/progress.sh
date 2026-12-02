# Отображение прогресса и форматирование времени：общий для главного скрипта и сгенерированного restore。
#
# Длительные операции единообразно через run_with_progress выполнение，фон watcher в секунду（не в терминале каждый 10 с）
# обновлять одну строку：
#   когда известен общий объём：[5/7] сохранение образов ██████░░░░ 58% · 1.2GB/2.1GB · 45MB/s · осталось около 20 с
#   когда объём неизвестен：[4/7] остановка и упаковка данных · том mysql_data ⠹ обработано 1.2GB · 45MB/s · 1 мин 3 с
#   нет числа байт：[7/8] запуск служб · nginx ⠹ 1 мин 3 с
# При долгом простое — дополнительное пояснение（DM_PROGRESS_HINT），Показать, что программа ещё работает、чего ожидать。

format_elapsed() {
  local seconds="${1:-0}"
  ((seconds < 0)) && seconds=0
  if ((seconds >= 3600)); then
    printf '%d ч %d мин %d с\n' "$((seconds / 3600))" "$(((seconds % 3600) / 60))" "$((seconds % 60))"
  elif ((seconds >= 60)); then
    printf '%d мин %d с\n' "$((seconds / 60))" "$((seconds % 60))"
  else
    printf '%d с\n' "$seconds"
  fi
}

# 1536 → 1.5KB；После двух цифр в целой части дробную не показывать。
human() {
  local b="${1:-0}"
  [[ "$b" =~ ^[0-9]+$ ]] || b=0
  awk -v b="$b" 'BEGIN {
    split("B KB MB GB TB PB", u, " ")
    i = 1
    while (b >= 1024 && i < 6) { b /= 1024; i++ }
    if (i == 1 || b >= 10) printf "%d%s\n", b, u[i]
    else {
      s = sprintf("%.1f", b)
      sub(/\.0$/, "", s)
      printf "%s%s\n", s, u[i]
    }
  }'
}

progress_file_size() {
  local file="$1"
  stat -c %s "$file" 2>/dev/null || stat -f%z "$file" 2>/dev/null || echo 0
}

# Текущее число обработанных байт。spec Если пусто — без счётчика байт；"count:путь" читать файл счётчика
# （  progress_meter запись）；Иначе считать выходной файл растущим。
progress_current() {
  local spec="${1:-}" value
  case "$spec" in
    "") echo 0 ;;
    count:*)
      value="$(cat "${spec#count:}" 2>/dev/null || true)"
      [[ "$value" =~ ^[0-9]+$ ]] || value=0
      echo "$value"
      ;;
    *) progress_file_size "$spec" ;;
  esac
}

# общее число байт。может быть числом，может также быть "header:путь"： из  curl -D в записанных заголовках ответа
# чтение Content-Length（неизвестно до начала скачивания，можно определить только после старта）。
progress_total() {
  local spec="${1:-0}" value
  case "$spec" in
    header:*)
      value="$(tr -d '\r' <"${spec#header:}" 2>/dev/null |
        awk 'tolower($1) == "content-length:" { v = $2 } END { print v + 0 }')"
      ;;
    *) value="$spec" ;;
  esac
  [[ "$value" =~ ^[0-9]+$ ]] || value=0
  echo "$value"
}

# подсчёт в конвейере：Пробросить stdin в stdout без изменений，И записать накопленные байты в файл счётчика。
# нет python3 при этом деградирует до cat（Просто не показывать байты）。
progress_meter() {
  local count_file="${1:-}"
  if [[ -z "$count_file" || "$count_file" == /dev/null ]] || ! command -v python3 >/dev/null 2>&1; then
    cat
    return
  fi
  python3 -c '
import os, sys, time
path = sys.argv[1]
src, dst = sys.stdin.buffer, sys.stdout.buffer
total, last = 0, 0.0
def flush():
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(str(total))
    os.replace(tmp, path)
while True:
    chunk = src.read(1024 * 1024)
    if not chunk:
        break
    dst.write(chunk)
    total += len(chunk)
    now = time.monotonic()
    if now - last >= 0.5:
        flush()
        last = now
dst.flush()
flush()
' "$count_file"
}

progress_bar() {
  local percent="$1" width=20 filled bar empty
  filled=$((percent * width / 100))
  printf -v bar '%*s' "$filled" ''
  printf -v empty '%*s' "$((width - filled))" ''
  printf '%s%s' "${bar// /█}" "${empty// /░}"
}

# Сформировать строку прогресса（без переводов строк）。сохранять чистую функцию，удобно для модульных тестов。
#   label current total elapsed [rate байт/с] [spinner] [hint]
# Проценты только когда известен полный объём，избегать использования“ложный индикатор прогресса”вводит пользователя в заблуждение。
progress_render() {
  local label="$1" current="${2:-0}" total="${3:-0}" elapsed="${4:-0}"
  local rate="${5:-0}" spinner="${6:-}" hint="${7:-}"
  local percent line remaining
  [[ "$current" =~ ^[0-9]+$ ]] || current=0
  [[ "$total" =~ ^[0-9]+$ ]] || total=0
  [[ "$elapsed" =~ ^[0-9]+$ ]] || elapsed=0
  [[ "$rate" =~ ^[0-9]+$ ]] || rate=0
  if ((total > 0)); then
    ((current <= total)) || current=$total
    percent=$((current * 100 / total))
    # когда общий объём — оценка，Не показывать до реального завершения команды 100%。
    ((percent < 100)) || percent=99
    line="${label} $(progress_bar "$percent") ${percent}% · $(human "$current")/$(human "$total")"
    ((rate == 0)) || line+=" · $(human "$rate")/s"
    if ((rate > 0 && total > current)); then
      remaining=$(((total - current) / rate))
      if ((remaining > 0)); then
        line+=" · осталось около $(format_elapsed "$remaining")"
      else
        line+=" · скоро завершится"
      fi
    else
      line+=" · $(format_elapsed "$elapsed")"
    fi
  elif ((current > 0)); then
    line="${label}${spinner:+ ${spinner}} обработано $(human "$current")"
    ((rate == 0)) || line+=" · $(human "$rate")/s"
    line+=" · $(format_elapsed "$elapsed")"
  else
    line="${label}${spinner:+ ${spinner}} $(format_elapsed "$elapsed")"
  fi
  [[ -z "$hint" ]] || line+=" · ${hint}"
  printf '%s' "$line"
}

progress_tty_draw() {
  # Одной записью перезаписать старое содержимое，И убрать остатки справа от нового содержимого；Не выводить сначала целую строку пробелов，
  # иначе SSH Медленный терминал может показывать промежуточные пустые кадры как мерцание。
  printf '\r%s\033[K' "$1" >&2
}

progress_tty_clear() {
  printf '\r\033[K' >&2
}

# При сбое команды — только в лог：Причину сбоя единообразно описывают этап и итоговый результат，Избежать повторных ошибок на экране。
progress_finish() {
  local label="$1" rc="$2" elapsed="$3" current="${4:-0}"
  ((rc != 0)) || return 0
  [[ "$current" =~ ^[0-9]+$ ]] || current=0
  log_line "сбой：${label}（код выхода ${rc}，длительность $(format_elapsed "$elapsed")$( ((current == 0)) || printf '，обработано %s' "$(human "$current")")）"
}

# при поочерёдной обработке объектов（например сканирование контейнеров）показывать в строке этапа“какой по счёту/всего сколько”。
progress_count() {
  local label="$1" current="$2" total="$3" item="${4:-}"
  local line
  printf -v line '%s %d/%d%s' "$label" "$current" "$total" "${item:+（${item}）}"
  if [[ -t 2 ]]; then
    progress_tty_draw "$(stage_label "$line")"
  elif ((current == total || current % 20 == 0)); then
    printf '[прогресс] %s\n' "$(stage_label "$line")" >&2
  fi
}

# не в / отсутствует run_with_progress цикл ожидания в（например healthcheck）им обновлять строку этапа。
# в не-терминале каждые 10 не чаще одной строки в секунду，избегать засорения экрана。
progress_note() {
  local text="$1" now=$SECONDS
  if [[ -t 2 ]]; then
    progress_tty_draw "$(stage_label "$text")"
  elif ((now - ${DM_LAST_NOTE_AT:--100} >= 10)); then
    DM_LAST_NOTE_AT=$now
    printf '[прогресс] %s\n' "$(stage_label "$text")" >&2
  fi
}

progress_watch() {
  local label="$1" spec="$2" total_spec="$3" started="$4" owner_pid="$5"
  local mode="${DOCKER_MIGRATE_PROGRESS_MODE:-auto}" interval current total elapsed line timer_pid=""
  local last_bytes=0 last_time=$SECONDS rate=0 sample changed_at=$SECONDS hint="" tick=0
  local stall="${DM_PROGRESS_STALL:-30}" spinner
  local -a frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
  [[ "$mode" != "plain" && "$mode" != "off" ]] || return 0
  if [[ -n "${DOCKER_MIGRATE_PROGRESS_INTERVAL:-}" ]]; then
    interval="$DOCKER_MIGRATE_PROGRESS_INTERVAL"
  elif [[ -t 2 ]]; then
    interval=1
  else
    interval=10
  fi
  [[ "$interval" =~ ^[1-9][0-9]*$ ]] || interval=10
  [[ "$stall" =~ ^[1-9][0-9]*$ ]] || stall=30
  # watcher при остановке основным процессом，Немедленно завершить и его sleep дочерний процесс。иначе sleep будет продолжаться
  # удерживать подстановку команды/конвейер с подстановкой процесса，Дождаться уже завершённых шагов interval истечение срока。
  trap '
    if [[ -n "${timer_pid:-}" ]]; then
      kill "$timer_pid" 2>/dev/null || true
      wait "$timer_pid" 2>/dev/null || true
    fi
    exit 0
  ' TERM INT HUP
  while kill -0 "$owner_pid" 2>/dev/null; do
    # timer Стандартные потоки не нужны；Явное закрытие не даёт продлить жизнь pipe вызывающей стороны。
    # stdin Перенаправление закрывает унаследованный pipe，не предназначен для sleep чтение。
    # shellcheck disable=SC2217
    sleep "$interval" </dev/null >/dev/null 2>&1 &
    timer_pid=$!
    wait "$timer_pid" 2>/dev/null || true
    timer_pid=""
    kill -0 "$owner_pid" 2>/dev/null || break
    current="$(progress_current "$spec")"
    total="$(progress_total "$total_spec")"
    elapsed=$((SECONDS - started))
    # скорость по экспоненциальному сглаживанию，Чтобы при дёргании сети цифры не прыгали слишком сильно。
    if ((SECONDS > last_time)); then
      sample=$(((current - last_bytes) / (SECONDS - last_time)))
      ((sample >= 0)) || sample=0
      if ((rate == 0)); then rate=$sample; else rate=$(((rate * 7 + sample * 3) / 10)); fi
    fi
    ((current == last_bytes)) || changed_at=$SECONDS
    last_bytes=$current
    last_time=$SECONDS
    hint=""
    if ((SECONDS - changed_at >= stall)); then
      hint="${DM_PROGRESS_HINT:-ещё выполняется，пожалуйста, подождите}"
    fi
    spinner="${frames[$((tick % 10))]}"
    tick=$((tick + 1))
    if [[ -t 2 ]]; then
      line="$(progress_render "$(stage_label "$label")" "$current" "$total" "$elapsed" "$rate" "$spinner" "$hint")"
      progress_tty_draw "$line"
    else
      printf '[прогресс] %s\n' "$(progress_render "$(stage_label "$label")" "$current" "$total" "$elapsed" "$rate" "" "$hint")" >&2
    fi
  done
  trap - TERM INT HUP
}

# Выполнить команду и показать прогресс。spec/total значение см. progress_current / progress_total。
run_with_progress() {
  local label="$1" spec="$2" total="$3"
  shift 3
  local started=$SECONDS watcher_pid rc current=0 restore_errexit=0
  log_line "старт：${label}"
  case $- in *e*) restore_errexit=1 ;; esac
  progress_watch "$label" "$spec" "$total" "$started" "$$" &
  watcher_pid=$!
  set +e
  "$@"
  rc=$?
  ((restore_errexit == 0)) || set -e
  kill "$watcher_pid" 2>/dev/null || true
  wait "$watcher_pid" 2>/dev/null || true
  if [[ -t 2 ]]; then
    # вернуться к строке этапа，Не оставлять текст прогресса завершённых подшагов。
    if [[ -n "${DM_STAGE_TITLE:-}" ]]; then
      progress_tty_draw "$(stage_prefix) …"
    else
      progress_tty_clear
    fi
  fi
  current="$(progress_current "$spec")"
  progress_finish "$label" "$rc" "$((SECONDS - started))" "$current"
  ((rc != 0)) || log_line "готово：${label} · $(format_elapsed "$((SECONDS - started))")$( ((current == 0)) || printf ' · %s' "$(human "$current")")"
  return "$rc"
}

run_with_activity() {
  local label="$1"
  shift
  run_with_progress "$label" "" 0 "$@"
}

run_with_file_progress() {
  local label="$1" file="$2" total="${3:-0}"
  shift 3
  run_with_progress "$label" "$file" "$total" "$@"
}

progress_capture_stdout() {
  local outfile="$1"
  shift
  "$@" >"$outfile"
}
