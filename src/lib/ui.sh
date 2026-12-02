# Вывод в терминал: цвета, итоги, справка.

result_rule() {
  printf '%s\n' '━━━━━━━━━━ Результат миграции Docker ━━━━━━━━━━'
}

result_end_rule() {
  printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
}

print_restore_result_summary() {
  local status="$1" stage="$2" container_line="$3" data_line="$4"
  local cleanup_line="$5" diagnostic_dir="$6" rollback_dir="$7" elapsed="$8"

  printf '\n'
  result_rule
  case "$status" in
    SUCCESS)
      printf 'Результат: ✅ восстановление успешно\n'
      [[ -z "$container_line" ]] || printf '%s\n' "$container_line"
      [[ -z "$data_line" ]] || printf '%s\n' "$data_line"
      printf 'Проверки: целостность, запуск служб и healthcheck пройдены\n'
      print_stage_timings
      print_warning_summary
      ;;
    FAILED_ROLLED_BACK)
      printf 'Результат: ❌ восстановление не удалось, выполнен безопасный откат\n'
      printf 'Этап ошибки: %s\n' "${stage:-неизвестно}"
      printf 'Новый сервер: прежние службы и данные восстановлены\n'
      ;;
    INTERRUPTED_ROLLED_BACK)
      printf 'Результат: ⚠️ восстановление прервано, выполнен безопасный откат\n'
      printf 'Этап прерывания: %s\n' "${stage:-неизвестно}"
      printf 'Новый сервер: прежние службы и данные восстановлены\n'
      ;;
    FAILED_ROLLBACK_INCOMPLETE | INTERRUPTED_ROLLBACK_INCOMPLETE)
      if [[ "$status" == INTERRUPTED_* ]]; then
        printf 'Результат: ⚠️ восстановление прервано, автооткат завершён не полностью\n'
        printf 'Этап прерывания: %s\n' "${stage:-неизвестно}"
      else
        printf 'Результат: ⚠️ восстановление не удалось, автооткат завершён не полностью\n'
        printf 'Этап ошибки: %s\n' "${stage:-неизвестно}"
      fi
      printf 'Важно: не запускайте связанные контейнеры — разберите по сохранённым материалам отката\n'
      [[ -z "$rollback_dir" ]] || printf 'Материалы отката: %s\n' "$rollback_dir"
      ;;
    FAILED_POST_COMMIT)
      printf 'Результат: ⚠️ службы и данные восстановлены, но финальная очистка не завершена\n'
      printf 'Этап ошибки: %s\n' "${stage:-финальная очистка}"
      [[ -z "$rollback_dir" ]] || printf 'Осталось очистить: %s\n' "$rollback_dir"
      ;;
    INTERRUPTED)
      printf 'Результат: ⚠️ восстановление прервано\n'
      printf 'Этап прерывания: %s\n' "${stage:-неизвестно}"
      ;;
    *)
      printf 'Результат: ❌ восстановление не удалось\n'
      printf 'Этап ошибки: %s\n' "${stage:-неизвестно}"
      ;;
  esac
  [[ -z "$cleanup_line" ]] || printf 'Очистка: %s\n' "$cleanup_line"
  [[ -z "$diagnostic_dir" ]] || printf 'Каталог диагностики: %s\n' "$diagnostic_dir"
  [[ -z "$elapsed" ]] || printf 'Время: %s\n' "$elapsed"
  print_decision_summary "${DM_RESTORE_DECISIONS:-}"
  if [[ "$status" != "SUCCESS" ]]; then
    print_warning_summary
    print_failure_details
  fi
  result_end_rule
}

print_source_result_summary() {
  local status="$1" package_line="$2" http_line="$3" source_line="$4"
  local cleanup_line="$5" elapsed="$6"

  printf '\n'
  result_rule
  case "$status" in
    SUCCESS)
      printf 'Результат: ✅ задача на исходном сервере завершена безопасно\n'
      [[ -z "$package_line" ]] || printf 'Пакет: %s\n' "$package_line"
      [[ -z "$source_line" ]] || printf 'Исходные контейнеры: %s\n' "$source_line"
      [[ -z "$cleanup_line" ]] || printf 'Очистка: %s\n' "$cleanup_line"
      [[ -z "$elapsed" ]] || printf 'Время: %s\n' "$elapsed"
      print_stage_timings
      print_warning_summary
      result_end_rule
      return 0
      ;;
    INTERRUPTED) printf 'Результат: ⚠️ задача на исходном сервере прервана, очистка выполнена\n' ;;
    *) printf 'Результат: ❌ задача на исходном сервере не удалась, очистка выполнена\n' ;;
  esac
  [[ -z "$package_line" ]] || printf 'Пакет: %s\n' "$package_line"
  [[ -z "$http_line" ]] || printf 'HTTP-раздача: %s\n' "$http_line"
  [[ -z "$source_line" ]] || printf 'Исходные контейнеры: %s\n' "$source_line"
  [[ -z "$cleanup_line" ]] || printf 'Очистка: %s\n' "$cleanup_line"
  [[ -z "$elapsed" ]] || printf 'Время: %s\n' "$elapsed"
  print_warning_summary
  print_failure_details
  result_end_rule
}

print_firewall_hint() {
  local port="$1"
  [[ "$port" =~ ^[0-9]+$ ]] || return 0
  printf 'Если скачивание с нового сервера не удаётся, откройте TCP %s на исходном (firewall / security group)' "$port"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
    printf ' (обнаружен ufw: ufw allow %s/tcp)' "$port"
  elif command -v firewall-cmd >/dev/null 2>&1 &&
    [[ "$(firewall-cmd --state 2>/dev/null || true)" == "running" ]]; then
    printf ' (обнаружен firewalld: firewall-cmd --add-port=%s/tcp)' "$port"
  fi
  printf '.\n'
}

print_transfer_instructions() {
  local url="$1" mode="${2:-daemon}" source_pid="${3:-}" port
  port="${url#*://}"
  port="${port%%/*}"
  port="${port##*:}"
  printf '\n%s\n' '━━━━━━━━━━ Раздача пакета активна ━━━━━━━━━━'
  printf 'Ссылка для скачивания (скопируйте целиком):\n%s\n\n' "$url"
  printf 'На новом сервере: тот же скрипт → «Восстановление через сеть» → вставьте ссылку.\n'
  print_firewall_hint "$port"
  case "$mode" in
    interactive)
      printf 'После успешного восстановления нажмите Enter в этом окне, чтобы остановить раздачу.\n'
      ;;
    daemon)
      printf 'Сервер раздачи работает в фоне (PID %s).\n' "${source_pid:-?}"
      printf 'Остановка: тот же скрипт → «Остановить сервер раздачи» (или --serve-stop).\n'
      ;;
    *)
      printf 'Раздача работает, пока жив процесс %s; остановка: --serve-stop.\n' "${source_pid:-?}"
      ;;
  esac
  printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
}

show_banner() {
  echo -e "\033[1;36m"
  cat <<'BANNER'
  ____             _               __  __ _                 _
 |  _ \  ___   ___| | _____ _ __  |  \/  (_) __ _ _ __ __ _| |_ ___
 | | | |/ _ \ / __| |/ / _ \ '__| | |\/| | |/ _` | '__/ _` | __/ _ \
 | |_| | (_) | (__|   <  __/ |    | |  | | | (_| | | | (_| | ||  __/
 |____/ \___/ \___|_|\_\___|_|    |_|  |_|_|\__, |_|  \__,_|\__\___|
                                            |___/
 ---------------------------------------------------------------
   Резервная копия · безопасная передача · полное восстановление
                    Миграция Docker-контейнеров
 ---------------------------------------------------------------
BANNER
  echo -e "\033[0m"
}

show_help() {
  cat <<'HLP'
Использование:
  bash docker_migrate_perfect.sh [--backup] [--no-stop] [--include=name1,name2] [--verbose]
  bash docker_migrate_perfect.sh --backup --workdir=/mnt/big/tmp --output=/mnt/backup/bundle
  bash docker_migrate_perfect.sh --serve [путь_к_.enc|.meta]
  bash docker_migrate_perfect.sh --serve-stop
  bash docker_migrate_perfect.sh --restore[=URL] [--verbose]
  bash docker_migrate_perfect.sh --restore-offline[=PATH] [--verbose]
  bash docker_migrate_perfect.sh --export-package [путь_к_.enc|.meta] [путь_архива]
  bash docker_migrate_perfect.sh --cleanup
  bash docker_migrate_perfect.sh --diagnose

  --verbose                 подробный вывод на экран (иначе детали только в журнале)
  --backup                  создать зашифрованный пакет (без автозапуска HTTP)
  --workdir=PATH            временный каталог (тома/образы/сжатие); можно другой диск
  --output=PATH             каталог итогового .enc/.meta/.plan (синоним --bundle-root)
  --serve / --serve-start   запустить сервер раздачи пакета
  --serve-stop              остановить сервер раздачи
  --restore[=URL]           восстановление через сеть по ссылке
  --restore-offline[=PATH]  офлайн-восстановление из .enc (+ соседний .meta)
  --export-package          упаковать .enc+.meta+.plan в .tar.gz.aes с паролем
                            (путь: каталог bundle или .enc/.meta;
                            пароль: запрос или DOCKER_MIGRATE_EXPORT_PASSWORD)
  --cleanup                 удалить артефакты скрипта и его журналы
  --diagnose                собрать диагностику для issue (секреты маскируются)
  --check=URL               только префлайт, без скачивания и изменений

Переменные окружения:
  PORT=8080                 порт HTTP (при занятости берётся следующий)
  ADVERTISE_HOST=IP         хост/IP в ссылке скачивания
  RESTORE_EXISTING=replace  политика одноимённых контейнеров: replace|skip|fail
  RESTORE_KEEP=1            сохранить файлы после восстановления
  RESTORE_CLEAN_ALL=1       удалять файлы даже при ошибке восстановления
  RESTORE_BASE=/path        каталог восстановления
  DOCKER_MIGRATE_STATE_DIR  каталог состояния (~/.docker_migrate): last_package, serve.state
  DOCKER_MIGRATE_SNAPSHOT=auto
                            снимок RW-слоя: auto|always|never
  STOP_SHARED_MOUNTS=1      в неинтерактиве разрешить кратко останавливать контейнеры с общим mount
  DOCKER_MIGRATE_LOG_DIR    каталог журналов (по умолчанию ~/docker_migrate_logs)
  DOCKER_MIGRATE_KEEP_LOG=1 сохранять журнал даже при успехе
  DOCKER_MIGRATE_COMPOSE_PATHS
                            если compose-файлы не там, куда указывают метки Docker
                            (часто после 1Panel): project:/path,project2:/other
                            пример: DOCKER_MIGRATE_COMPOSE_PATHS=n8n:/n8n
  DOCKER_MIGRATE_WORKDIR    временный каталог (при backup в TTY спросит, если не задан)
  DOCKER_MIGRATE_BUNDLE_ROOT каталог итогового .enc (можно другой диск, чем WORKDIR)
  RESTORE_AUTO_RESOLVE=1    автовыбор рекомендованных решений префлайта
  RESTORE_SKIP_PREFLIGHT=1  пропустить префлайт

Системные пути хоста (/etc/localtime, /proc, /sys, /dev) пересоздаются как mount, содержимое не переносится.
Без аргументов показывается интерактивное меню.
HLP
}