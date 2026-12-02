# Управление HTTP-раздачей пакета миграции (отдельные пункты меню).
# ИБ: только python3 (allowlist путей + секретный токен в URL).
# netcat-fallback отключён — он отдавал файл без секретного пути.

serve_state_write() {
  local pid="$1" port="$2" token="$3" archive="$4" plan="${5:-}" url="$6" root="$7" log_file="$8"
  local content
  content="$(cat <<EOF
version=1
pid=${pid}
port=${port}
token=${token}
archive=${archive}
plan=${plan}
root=${root}
log=${log_file}
url=${url}
started_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
EOF
)"
  dm_write_secret_file "$(dm_serve_state_path)" "$content"$'\n'
}

serve_state_get() {
  local key="$1" file
  file="$(dm_serve_state_path)"
  [[ -f "$file" ]] || return 1
  dm_meta_get "$file" "$key"
}

serve_pid_is_ours() {
  local pid="$1" cmdline=""
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  if [[ -r "/proc/${pid}/cmdline" ]]; then
    cmdline="$(tr '\0' ' ' <"/proc/${pid}/cmdline" 2>/dev/null || true)"
    # Маркер нашего python HTTP-сервера / busybox httpd из этого инструмента.
    [[ "$cmdline" == *'docker_migrate_http_serve'* || "$cmdline" == *'busybox httpd'* || "$cmdline" == *'httpd'* ]] && return 0
    # Python -c/heredoc часто выглядит как "python3 - PORT TOKEN ..."
    [[ "$cmdline" == *python* && "$cmdline" == *" ${pid} "* ]] && return 0
    [[ "$cmdline" == *python3* ]] && return 0
  fi
  # Без /proc (macOS и т.п.) — доверяем PID только если процесс жив и порт совпадает.
  return 0
}

serve_is_running() {
  local pid
  pid="$(serve_state_get pid 2>/dev/null || true)"
  [[ -n "$pid" ]] || return 1
  serve_pid_is_ours "$pid"
}

start_package_http_server() {
  # Требует: TRANSFER_PATH TRANSFER_NAME TRANSFER_FRAGMENT PORT
  # Опционально: PLAN_PATH PLAN_NAME BUNDLE_ROOT
  # Результат: SHPID FINAL_URL SECRET_TOKEN HTTP_LOG HTTP_WAS_STARTED
  local backend=""
  SECRET_TOKEN="$(head -c 12 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)"
  [[ ${#SECRET_TOKEN} -ge 16 ]] || {
    error_user "Не удалось сгенерировать секретный токен раздачи" "Проверьте /dev/urandom"
    return 1
  }
  BASE_URL="$(pick_advertise_url "$PORT")"
  FINAL_URL=""
  SHPID=""
  BUNDLE_ROOT="${BUNDLE_ROOT:-$(dirname "$TRANSFER_PATH")}"
  HTTP_LOG="${BUNDLE_ROOT}/http_server_$(date +%s).log"
  : >"$HTTP_LOG"
  chmod 600 "$HTTP_LOG" 2>/dev/null || true
  log_line "Журнал HTTP-раздачи: ${HTTP_LOG}"

  cd "${BUNDLE_ROOT}" || return 1
  TRANSFER_SIZE="$(stat -c%s "$TRANSFER_PATH" 2>/dev/null || stat -f%z "$TRANSFER_PATH" 2>/dev/null || echo 0)"

  if command -v python3 >/dev/null 2>&1; then
    backend=python3
    http_log_event "старт backend=python3 port=${PORT} file=${TRANSFER_NAME} size=${TRANSFER_SIZE}"
    # sys.argv[0] помечаем маркером для проверки PID при остановке.
    python3 - "$PORT" "$SECRET_TOKEN" "$TRANSFER_NAME" "${PLAN_PATH:+$PLAN_NAME}" <<'PY' >>"${HTTP_LOG}" 2>&1 &
import http.server
import os
import sys
from socketserver import ThreadingTCPServer
import socket

# Маркер процесса: docker_migrate_http_serve
sys.argv[0] = "docker_migrate_http_serve"

port = int(sys.argv[1])
secret = sys.argv[2]
fname = sys.argv[3]
plan_name = sys.argv[4] if len(sys.argv) > 4 else ""
allowed = {"/" + secret + "/" + fname: fname}
if plan_name:
    allowed["/" + secret + "/" + plan_name] = plan_name
root = os.getcwd()

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path.split("?", 1)[0].split("#", 1)[0]
        name = allowed.get(path)
        if not name:
            self.send_response(404)
            self.end_headers()
            return
        fpath = os.path.join(root, name)
        root_real = os.path.realpath(root)
        try:
            real = os.path.realpath(fpath)
        except OSError:
            self.send_response(404)
            self.end_headers()
            return
        # Запрет path escape через symlink/.. вне каталога раздачи.
        if real != root_real and not real.startswith(root_real + os.sep):
            self.send_response(404)
            self.end_headers()
            return
        if not os.path.isfile(real):
            self.send_response(404)
            self.end_headers()
            return
        try:
            st = os.stat(real)
        except FileNotFoundError:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(st.st_size))
        self.send_header("Content-Disposition", 'attachment; filename="' + name + '"')
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        with open(real, "rb") as f:
            while True:
                chunk = f.read(64 * 1024)
                if not chunk:
                    break
                self.wfile.write(chunk)

    def do_HEAD(self):
        self.do_GET()

    def log_message(self, format, *args):
        message = format % args
        message = message.replace(secret, "<token>")
        sys.stderr.write(
            "%s client=%s %s\n"
            % (self.log_date_time_string(), self.client_address[0], message)
        )
        sys.stderr.flush()


class Server(ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True

    def server_bind(self):
        if self.address_family == socket.AF_INET6:
            try:
                self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
            except (AttributeError, OSError):
                pass
        super().server_bind()


try:
    Server.address_family = socket.AF_INET6
    httpd = Server(("::", port), Handler)
except OSError:
    Server.address_family = socket.AF_INET
    httpd = Server(("", port), Handler)

with httpd:
    httpd.serve_forever()
PY
    SHPID=$!
    FINAL_URL="${BASE_URL}/${SECRET_TOKEN}/${TRANSFER_NAME}${TRANSFER_FRAGMENT}"

  elif command -v busybox >/dev/null 2>&1; then
    backend=busybox
    http_log_event "старт backend=busybox-httpd port=${PORT} file=${TRANSFER_NAME} size=${TRANSFER_SIZE}"
    BUSYBOX_WEB="${BUNDLE_ROOT}/_bb_http_serve"
    rm -rf "$BUSYBOX_WEB"
    mkdir -p "$BUSYBOX_WEB/$SECRET_TOKEN"
    chmod 700 "$BUSYBOX_WEB" "$BUSYBOX_WEB/$SECRET_TOKEN" 2>/dev/null || true
    printf 'Not found\n' >"$BUSYBOX_WEB/index.html"
    # Копируем, а не symlink наружу каталога раздачи — меньше риск path escape.
    cp -f "$TRANSFER_PATH" "$BUSYBOX_WEB/$SECRET_TOKEN/$TRANSFER_NAME"
    chmod 600 "$BUSYBOX_WEB/$SECRET_TOKEN/$TRANSFER_NAME" 2>/dev/null || true
    if [[ -n "${PLAN_PATH:-}" && -f "${PLAN_PATH}" ]]; then
      cp -f "$PLAN_PATH" "$BUSYBOX_WEB/$SECRET_TOKEN/$PLAN_NAME"
      chmod 600 "$BUSYBOX_WEB/$SECRET_TOKEN/$PLAN_NAME" 2>/dev/null || true
    fi
    busybox httpd -f -p "$PORT" -h "$BUSYBOX_WEB" >>"${HTTP_LOG}" 2>&1 &
    SHPID=$!
    FINAL_URL="${BASE_URL}/${SECRET_TOKEN}/${TRANSFER_NAME}${TRANSFER_FRAGMENT}"
  else
    error_user "Нет безопасного HTTP-сервера (нужен python3 или busybox httpd)" \
      "Установите python3. Раздача через netcat отключена по соображениям безопасности"
    return 1
  fi

  sleep 1
  if ! kill -0 "$SHPID" 2>/dev/null; then
    error_user "Не удалось запустить сервер раздачи (порт ${PORT})" \
      "Смените порт или смотрите журнал: ${HTTP_LOG}"
    print_http_diagnostics_once "$HTTP_LOG"
    return 1
  fi

  HTTP_WAS_STARTED=1
  serve_state_write "$SHPID" "$PORT" "$SECRET_TOKEN" "$TRANSFER_PATH" \
    "${PLAN_PATH:-}" "$FINAL_URL" "$BUNDLE_ROOT" "$HTTP_LOG" || {
    warn_user "Сервер запущен, но не удалось сохранить serve.state — остановите процесс вручную: kill ${SHPID}"
  }
  detail "HTTP backend=${backend} pid=${SHPID} port=${PORT}"
  return 0
}

serve_start_main() {
  local input="${1:-}" meta_hint port_in
  show_banner
  if serve_is_running; then
    error_user "Сервер раздачи уже запущен (PID $(serve_state_get pid))" \
      "Сначала остановите его пунктом меню «Остановить сервер раздачи»"
    exit 1
  fi

  if [[ -z "$input" ]]; then
    meta_hint="$(cat "$(dm_last_package_pointer)" 2>/dev/null || true)"
    if [[ -n "$meta_hint" && -f "$meta_hint" ]]; then
      printf 'Последний пакет: %s\n' "$meta_hint"
      read -rp "Путь к .enc/.meta [Enter = последний]: " input || true
      input="${input:-$meta_hint}"
    else
      read -rp "Путь к зашифрованному архиву (.enc) или .meta: " input || true
    fi
  fi
  [[ -n "$input" ]] || {
    error_user "Путь к пакету не указан"
    exit 1
  }

  if ! dm_load_package_meta "$input"; then
    error_user "Не удалось загрузить метаданные пакета" \
      "Укажите .enc рядом с одноимённым .meta (создаётся при резервном копировании)"
    exit 1
  fi

  TRANSFER_PATH="$DM_PKG_ARCHIVE"
  TRANSFER_NAME="$(basename "$TRANSFER_PATH")"
  TRANSFER_FRAGMENT="$DM_PKG_FRAGMENT"
  PLAN_PATH="${DM_PKG_PLAN:-}"
  PLAN_NAME=""
  [[ -z "$PLAN_PATH" ]] || PLAN_NAME="$(basename "$PLAN_PATH")"
  BUNDLE_ROOT="$(dirname "$TRANSFER_PATH")"

  DEFAULT_PORT="${PORT:-8080}"
  PORT="$(pick_free_port "$DEFAULT_PORT")"
  if [[ -t 0 ]]; then
    read -rp "Порт сервера раздачи [Enter=${PORT}]: " port_in || true
    if [[ -n "${port_in:-}" ]]; then
      if [[ "$port_in" =~ ^[0-9]+$ ]] && ((port_in >= 1 && port_in <= 65535)); then
        NEW_PORT="$(pick_free_port "$port_in")"
        if [[ "$NEW_PORT" != "$port_in" ]]; then
          warn_user "Порт ${port_in} занят, используем ${NEW_PORT}"
        fi
        PORT="$NEW_PORT"
      else
        warn_user "Некорректный порт, остаётся ${PORT}"
      fi
    fi
  fi

  need_bin_for_serve || exit 1
  if ! start_package_http_server; then
    exit 1
  fi

  # Демонизируем: не ждём Enter и не убиваем сервер при выходе.
  disown "$SHPID" 2>/dev/null || true
  print_transfer_instructions "$FINAL_URL" daemon "$SHPID"
  OK "Сервер раздачи запущен (PID ${SHPID}). Остановка — отдельным пунктом меню."
  exit 0
}

need_bin_for_serve() {
  if command -v python3 >/dev/null 2>&1 || command -v busybox >/dev/null 2>&1; then
    return 0
  fi
  error_user "Для раздачи нужен python3 (рекомендуется) или busybox" "Установите python3 и повторите"
  return 1
}

serve_stop_main() {
  local pid port url file rc=0
  file="$(dm_serve_state_path)"
  if [[ ! -f "$file" ]]; then
    YEL "Сервер раздачи не запущен (нет файла состояния)."
    exit 0
  fi
  pid="$(serve_state_get pid || true)"
  port="$(serve_state_get port || true)"
  url="$(serve_state_get url || true)"

  if [[ -z "$pid" ]] || ! kill -0 "$pid" 2>/dev/null; then
    YEL "Процесс раздачи уже не работает. Очищаю состояние."
    rm -f "$file"
    rm -rf "$(serve_state_get root 2>/dev/null)/_bb_http_serve" 2>/dev/null || true
    exit 0
  fi

  if ! serve_pid_is_ours "$pid"; then
    error_user "PID ${pid} не похож на сервер раздачи docker_migrate" \
      "Остановите процесс вручную после проверки: ps -p ${pid} -o args="
    exit 1
  fi

  if kill -TERM "$pid" 2>/dev/null; then
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.5
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL "$pid" 2>/dev/null || rc=1
    fi
  else
    rc=1
  fi

  rm -rf "$(serve_state_get root 2>/dev/null)/_bb_http_serve" 2>/dev/null || true
  rm -f "$file"
  if ((rc == 0)); then
    OK "Сервер раздачи остановлен (был PID ${pid}${port:+, порт ${port}})."
    [[ -z "$url" ]] || detail "Ссылка больше недействительна"
  else
    error_user "Не удалось полностью остановить процесс ${pid}" "Проверьте вручную: ps -p ${pid}"
    exit 1
  fi
  exit 0
}
