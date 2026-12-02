# --diagnose：Сбор информации для диагностики，Сформировать то, что можно сразу приложить к issue файлы внутри。
# читать только сведения，Не изменять контейнеры и данные；Перед записью скрыть ключи и пароли。

diagnose_section() {
  printf '\n===== %s =====\n' "$1"
}

run_diagnose() {
  local out log_dir restore_dir file
  out="${PWD}/docker_migrate_diagnose-$(date +%Y%m%d-%H%M%S).txt"
  log_dir="${DOCKER_MIGRATE_LOG_DIR:-${HOME:-/tmp}/docker_migrate_logs}"
  restore_dir="${RESTORE_BASE:-${HOME:-/tmp}/docker_migrate_restore}"
  printf 'Сбор диагностической информации……\n' >&2
  {
    # При сборе отдельные команды завершились с ошибкой（каталог не существует、утилита не установлена）это нормально，Нельзя прерывать весь отчёт。
    set +e +o pipefail
    log_environment diagnose
    diagnose_section "Docker информация"
    docker info 2>&1 | head -n 80
    diagnose_section "контейнер"
    docker ps -a --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}' 2>&1
    diagnose_section "сеть"
    docker network ls 2>&1
    diagnose_section "том данных"
    docker volume ls 2>&1
    diagnose_section "диск"
    df -h 2>&1
    diagnose_section "порт прослушивания"
    { ss -lntp 2>/dev/null || netstat -lntp 2>/dev/null || echo "ss / netstat все недоступны"; } | head -n 60
    diagnose_section "firewall"
    if command -v ufw >/dev/null 2>&1; then ufw status 2>&1; fi
    if command -v firewall-cmd >/dev/null 2>&1; then
      firewall-cmd --state 2>&1
      firewall-cmd --list-ports 2>&1
    fi
    diagnose_section "Недавние логи запуска（не более 3 экземпляр / копия，в конце каждой копии 300 стр.）"
    if [[ -d "$log_dir" ]]; then
      while IFS= read -r file; do
        [[ -n "$file" ]] || continue
        printf -- '--- %s\n' "$file"
        tail -n 300 "$file" 2>&1
      done < <(ls -1t "$log_dir"/*.log 2>/dev/null | head -n 3)
    else
      echo "Каталог логов не найден：$log_dir"
    fi
    diagnose_section "восстановить рабочий каталог"
    ls -la "$restore_dir" 2>&1 | head -n 30
    while IFS= read -r file; do
      [[ -n "$file" ]] || continue
      printf -- '--- %s\n' "$file"
      cat "$file" 2>&1
    done < <(find "$restore_dir" -maxdepth 2 -name 'restore-result.json' 2>/dev/null | head -n 5)
    diagnose_section "каталог материалов отката"
    ls -la "${RESTORE_ROLLBACK_BASE:-${HOME:-/tmp}/.docker_migrate_rollback}" 2>&1 | head -n 30
  } 2>&1 | log_redact >"$out"
  chmod 600 "$out" 2>/dev/null || true
  printf 'Диагностический файл создан：%s\n' "$out" >&2
  printf 'фиксация issue приложите этот файл。ключи и пароли скрыты，Перед отправкой тоже стоит перепроверить。\n' >&2
}
