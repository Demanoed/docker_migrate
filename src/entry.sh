if [[ "${DOCKER_MIGRATE_LIB_ONLY:-0}" == "1" ]]; then
  return 0 2>/dev/null || exit 0
fi

#####################################
# Выбор режима
#####################################
REQUESTED_MODE=""
RESTORE_URL=""
RESTORE_OFFLINE_PATH=""
SERVE_INPUT=""
EXPORT_INPUT=""
EXPORT_DEST=""
declare -a ORIGINAL_ARGS=("$@")
for ((arg_i = 0; arg_i < ${#ORIGINAL_ARGS[@]}; arg_i++)); do
  case "${ORIGINAL_ARGS[$arg_i]}" in
    -h | --help)
      show_help
      exit 0
      ;;
    --backup) REQUESTED_MODE=1 ;;
    --serve | --serve-start)
      REQUESTED_MODE=2
      if ((arg_i + 1 < ${#ORIGINAL_ARGS[@]})) &&
        [[ "${ORIGINAL_ARGS[$((arg_i + 1))]}" != --* ]]; then
        SERVE_INPUT="${ORIGINAL_ARGS[$((arg_i + 1))]}"
      fi
      ;;
    --serve-stop) REQUESTED_MODE=3 ;;
    --diagnose) REQUESTED_MODE=diagnose ;;
    --export-package | --export)
      REQUESTED_MODE=7
      if ((arg_i + 1 < ${#ORIGINAL_ARGS[@]})) &&
        [[ "${ORIGINAL_ARGS[$((arg_i + 1))]}" != --* ]]; then
        EXPORT_INPUT="${ORIGINAL_ARGS[$((arg_i + 1))]}"
      fi
      if ((arg_i + 2 < ${#ORIGINAL_ARGS[@]})) &&
        [[ -n "${EXPORT_INPUT:-}" && "${ORIGINAL_ARGS[$((arg_i + 2))]}" != --* ]]; then
        EXPORT_DEST="${ORIGINAL_ARGS[$((arg_i + 2))]}"
      fi
      ;;
    --cleanup | --clean) REQUESTED_MODE=8 ;;
    --verbose | -v) DOCKER_MIGRATE_VERBOSE=1 ;;
    --check=*)
      REQUESTED_MODE=4
      export RESTORE_CHECK_ONLY=1
      RESTORE_URL="${ORIGINAL_ARGS[$arg_i]#*=}"
      ;;
    --restore=*)
      REQUESTED_MODE=4
      RESTORE_URL="${ORIGINAL_ARGS[$arg_i]#*=}"
      ;;
    --restore)
      REQUESTED_MODE=4
      if ((arg_i + 1 < ${#ORIGINAL_ARGS[@]})) &&
        [[ "${ORIGINAL_ARGS[$((arg_i + 1))]}" != --* ]]; then
        RESTORE_URL="${ORIGINAL_ARGS[$((arg_i + 1))]}"
      fi
      ;;
    --restore-offline=*)
      REQUESTED_MODE=5
      RESTORE_OFFLINE_PATH="${ORIGINAL_ARGS[$arg_i]#*=}"
      ;;
    --restore-offline)
      REQUESTED_MODE=5
      if ((arg_i + 1 < ${#ORIGINAL_ARGS[@]})) &&
        [[ "${ORIGINAL_ARGS[$((arg_i + 1))]}" != --* ]]; then
        RESTORE_OFFLINE_PATH="${ORIGINAL_ARGS[$((arg_i + 1))]}"
      fi
      ;;
  esac
done

export DOCKER_MIGRATE_VERBOSE="${DOCKER_MIGRATE_VERBOSE:-0}"

if [[ -n "$REQUESTED_MODE" ]]; then
  MODE_PICK="$REQUESTED_MODE"
elif [[ -t 0 ]]; then
  show_banner
  echo "Выберите действие:"
  echo "  1) Создать резервную копию контейнеров"
  echo "  2) Запустить сервер раздачи"
  echo "  3) Остановить сервер раздачи"
  echo "  4) Восстановление через сеть"
  echo "  5) Восстановление из архива (офлайн)"
  echo "  6) Диагностика"
  echo "  7) Упаковать пакет (.enc + .meta + .plan)"
  echo "  8) Очистить данные скрипта"
  read -rp "Номер пункта [Enter=1]: " MODE_PICK || true
  MODE_PICK="${MODE_PICK:-1}"
else
  MODE_PICK=1
fi

case "$MODE_PICK" in
  1) : ;;
  2)
    serve_start_main "$SERVE_INPUT"
    exit 0
    ;;
  3)
    serve_stop_main
    exit 0
    ;;
  4)
    restore_main "$RESTORE_URL"
    exit 0
    ;;
  5)
    restore_offline_main "$RESTORE_OFFLINE_PATH"
    exit 0
    ;;
  6 | diagnose)
    run_diagnose
    exit 0
    ;;
  7)
    package_export_main "$EXPORT_INPUT" "$EXPORT_DEST"
    exit 0
    ;;
  8)
    package_cleanup_main
    exit 0
    ;;
  *)
    RED "[ERR] Неверный выбор: ${MODE_PICK}"
    exit 1
    ;;
esac