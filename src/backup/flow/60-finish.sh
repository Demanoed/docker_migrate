#####################################
# Завершение: сохранить ключи и путь, HTTP не запускать
#####################################
META_PATH="$(dm_write_package_meta "$TRANSFER_PATH" "${PLAN_PATH:-}" "$TRANSFER_FRAGMENT")" || {
  error_user "Не удалось сохранить метаданные пакета (ключи расшифровки)" \
    "Архив сохранён: ${TRANSFER_PATH}. Проверьте квоту/права на $(dirname "$TRANSFER_PATH") и на ${DOCKER_MIGRATE_STATE_DIR:-$HOME/.docker_migrate}. Запуск от root лучше из /root: cd /root && bash /tmp/docker_migrate_perfect.sh"
  exit 1
}
chmod 600 "$TRANSFER_PATH" "${META_PATH}" 2>/dev/null || true
[[ -z "${PLAN_PATH:-}" || ! -f "${PLAN_PATH}" ]] || chmod 600 "$PLAN_PATH" 2>/dev/null || true

PRESERVE_PACKAGE=1
SOURCE_PACKAGE_READY=1
SOURCE_TRANSFER_PUBLISHED=0

dm_print_package_ready "$TRANSFER_PATH" "$META_PATH" "${PLAN_PATH:-}"

# Успешный выход: graceful_exit восстановит контейнеры и удалит plaintext,
# сохранив .enc/.meta/.plan (PRESERVE_PACKAGE=1).
graceful_exit 0
