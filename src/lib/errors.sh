# Разбор типичных ошибок Docker/curl → «причина + рекомендация».

explain_error() {
  local text="$1" port
  shopt -s nocasematch
  case "$text" in
    *"port is already allocated"* | *"address already in use"* | *"failed to bind host port"* | *"Bind for "*" failed"*)
      port="$(grep -oE '(Bind for [^ ]*:|host port |0\.0\.0\.0:|\]:)[0-9]+' <<<"$text" | grep -oE '[0-9]+$' | head -n1 || true)"
      printf 'порт хоста%s уже занят другим процессом\tвыполните ss -lntp%s и остановите процесс или смените порт\n' \
        "${port:+ ${port} }" "${port:+ | grep \":${port} \"}"
      ;;
    *"no space left on device"*)
      printf 'недостаточно места на диске\tсмотрите df -h; при необходимости docker system prune\n'
      ;;
    *"permission denied while trying to connect to the docker"*)
      printf 'нет доступа к Docker от текущего пользователя\tзапустите от root или через sudo\n'
      ;;
    *"cannot connect to the docker daemon"* | *"is the docker daemon running"*)
      printf 'служба Docker не запущена\tвыполните systemctl start docker и повторите\n'
      ;;
    *"exec format error"* | *"does not match the detected host platform"* | *"no matching manifest for"*)
      printf 'архитектура CPU образа не совпадает с этой машиной\tмигрируйте между серверами с одной архитектурой (x86_64 или arm64)\n'
      ;;
    *"pull access denied"* | *"repository does not exist"* | *"manifest unknown"* | *"not found: manifest"*)
      printf 'образ не найден в реестре или нужна авторизация\tпроверьте имя образа; для частных — docker login\n'
      ;;
    *"tls handshake timeout"* | *"i/o timeout"* | *"client.timeout exceeded"* | *"request canceled while waiting"*)
      printf 'таймаут соединения с реестром образов\tпроверьте сеть или зеркала Docker\n'
      ;;
    *"is already in use by container"*)
      printf 'имя контейнера уже занято\tудалите/переименуйте или задайте RESTORE_EXISTING=replace\n'
      ;;
    *"bind source path does not exist"* | *"invalid mount config"*)
      printf 'путь bind-монтирования на хосте не существует\tсоздайте путь и повторите\n'
      ;;
    *"could not resolve host"*)
      printf 'не удалось разрешить имя хоста в ссылке\tпроверьте полноту ссылки и DNS\n'
      ;;
    *"failed to connect"* | *"connection refused"* | *"couldn't connect to server"*)
      printf 'нет соединения с сервером раздачи на исходном хосте\tубедитесь, что раздача запущена и порт открыт в firewall/security group\n'
      ;;
    *"unhealthy"* | *"did not become healthy"* | *"healthcheck timed out"*)
      printf 'контейнер не прошёл healthcheck после запуска\tсмотрите docker logs <имя>; для медленных служб увеличьте RESTORE_HEALTH_TIMEOUT\n'
      ;;
    *"timed out"* | *"connection reset"*)
      printf 'таймаут или обрыв связи с исходным сервером\tпроверьте сеть и firewall/security group, затем повторите\n'
      ;;
    *"returned error: 404"* | *"404 not found"*)
      printf 'адрес скачивания не найден\tраздача могла быть остановлена или ссылка скопирована неполностью; перезапустите раздачу\n'
      ;;
    *"did not remain running"*)
      printf 'контейнер сразу завершился после запуска\tсмотрите docker logs <имя>\n'
      ;;
    *"operation not permitted"* | *"permission denied"*)
      printf 'недостаточно прав\tперезапустите свежим скриптом (bind читается через Docker); если снова ошибка — войдите как root: curl … -o /tmp/dm.sh && bash /tmp/dm.sh\n'
      ;;
    *)
      shopt -u nocasematch
      return 1
      ;;
  esac
  shopt -u nocasematch
}

fail_with_output() {
  local fallback="$1" output="${2:-}" row reason hint
  if [[ -n "$output" ]] && row="$(explain_error "$output")"; then
    IFS=$'\t' read -r reason hint <<<"$row"
    error_user "${fallback}: ${reason}" "$hint"
  else
    error_user "$fallback" "${3:-смотрите последние строки журнала ниже}"
  fi
}

log_tail_text() {
  [[ -n "${DM_LOG_FILE:-}" && -f "$DM_LOG_FILE" ]] || return 0
  tail -n "${1:-30}" "$DM_LOG_FILE" 2>/dev/null || true
}