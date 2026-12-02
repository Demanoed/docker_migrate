#####################################
# HTTP сервер раздачи
#####################################
stage_begin 7 7 "запустить сервер раздачи"
if [[ -t 0 ]]; then
  stage_hold
  read -rp "порт сервера раздачи [Enter=${PORT}]： " IN_PORT || true
  if [[ -n "${IN_PORT:-}" ]]; then
    if [[ "$IN_PORT" =~ ^[0-9]+$ ]] && ((IN_PORT >= 1 && IN_PORT <= 65535)); then
      NEW_PORT="$(pick_free_port "$IN_PORT")"
      if [[ "$NEW_PORT" != "$IN_PORT" ]]; then
        warn_user "порт ${IN_PORT} уже занят，переключиться на ${NEW_PORT}"
      fi
      PORT="$NEW_PORT"
    else
      warn_user "указанный порт недействителен，продолжить использование ${PORT}"
    fi
  fi
fi

SECRET_TOKEN="$(head -c 12 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 16)"
BASE_URL="$(pick_advertise_url "$PORT")"
FINAL_URL="" # will be set below by the chosen HTTP server

SHPID=""

HTTP_LOG="${BUNDLE_ROOT}/http_server_${RID}.log"
: >"$HTTP_LOG"
log_line "журнал сервера раздачи：${HTTP_LOG}"
cd "${BUNDLE_ROOT}" || exit 1

# start_http_server: multi-fallback — python3 > busybox httpd > netcat
TRANSFER_SIZE="$(stat -c%s "$TRANSFER_PATH" 2>/dev/null || stat -f%z "$TRANSFER_PATH" 2>/dev/null || echo 0)"

if command -v python3 >/dev/null 2>&1; then
  # --- Fallback 1: Python3 HTTP server (best — supports secret token + proper headers) ---
  http_log_event "запуск backend=python3 port=${PORT} file=${TRANSFER_NAME} size=${TRANSFER_SIZE}"
  python3 - "$PORT" "$SECRET_TOKEN" "$TRANSFER_NAME" "${PLAN_PATH:+$PLAN_NAME}" >>"${HTTP_LOG}" 2>&1 <<'PY' &
import http.server
import os
from socketserver import ThreadingTCPServer
import sys

port = int(sys.argv[1])
secret = sys.argv[2]
fname = sys.argv[3]
plan_name = sys.argv[4] if len(sys.argv) > 4 else ""
# В одном случайном каталоге только два файла：Пакет миграции и план миграции。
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
        try:
            st = os.stat(fpath)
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
        with open(fpath, "rb") as f:
            while True:
                chunk = f.read(64 * 1024)
                if not chunk:
                    break
                self.wfile.write(chunk)

    def log_message(self, format, *args):
        message = format % args
        message = message.replace(secret, "<token>")
        sys.stderr.write(
            "%s client=%s %s\n"
            % (self.log_date_time_string(), self.client_address[0], message)
        )
        sys.stderr.flush()

import socket


class Server(ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True

    def server_bind(self):
        # одновременно прослушивать IPv4  и  IPv6，чистый IPv6 Сервер тоже может отдать загрузку。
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
  # --- Fallback 2: Busybox httpd (widespread on minimal/embedded systems) ---
  # изоляция через подкаталог：Создать символьную ссылку，только открыть tar.gz Файл, не раскрывая целиком bundle_root
  http_log_event "запуск backend=busybox-httpd port=${PORT} file=${TRANSFER_NAME} size=${TRANSFER_SIZE}"
  BUSYBOX_WEB="${BUNDLE_ROOT}/_bb_http_serve"
  mkdir -p "$BUSYBOX_WEB/$SECRET_TOKEN"
  printf 'Not found\n' >"$BUSYBOX_WEB/index.html"
  ln -sf "$TRANSFER_PATH" "$BUSYBOX_WEB/$SECRET_TOKEN/$TRANSFER_NAME"
  [[ -z "${PLAN_PATH:-}" ]] || ln -sf "$PLAN_PATH" "$BUSYBOX_WEB/$SECRET_TOKEN/$PLAN_NAME"
  busybox httpd -f -p "$PORT" -h "$BUSYBOX_WEB" >>"${HTTP_LOG}" 2>&1 &
  SHPID=$!
  FINAL_URL="${BASE_URL}/${SECRET_TOKEN}/${TRANSFER_NAME}${TRANSFER_FRAGMENT}"

elif command -v nc >/dev/null 2>&1; then
  # --- Fallback 3: Netcat one-shot HTTP (virtually universal) ---
  http_log_event "запуск backend=netcat port=${PORT} file=${TRANSFER_NAME} size=${TRANSFER_SIZE}"
  # Build a raw HTTP response; serve the same file for any path
  cat >"${BUNDLE_ROOT}/nc_http_response.http" <<NCEOF
HTTP/1.1 200 OK
Content-Type: application/octet-stream
Content-Length: ${TRANSFER_SIZE}
Content-Disposition: attachment; filename="${TRANSFER_NAME}"
Cache-Control: no-store
X-Content-Type-Options: nosniff
Connection: close

NCEOF
  # совместимость с типичными nc/ncat/BSD параметр；Если ничего не поддерживается — обязательный выход，Чтобы проверка при старте сообщила о сбое，
  # Нельзя оставлять фоновый процесс, который крутится впустую и никогда ничего не скачает。
  netcat_http_serve "$PORT" "${BUNDLE_ROOT}/nc_http_response.http" \
    "$TRANSFER_PATH" >>"${HTTP_LOG}" 2>&1 &
  SHPID=$!
  # nc fallback: no secret token — URL is just http://host:port/<file>
  FINAL_URL="${BASE_URL}/${TRANSFER_NAME}${TRANSFER_FRAGMENT}"

else
  error_user "Нет доступной программы службы загрузки（python3、busybox httpd  или  nc）" "установка python3 затем повторите"
  exit 1
fi
HTTP_WAS_STARTED=1

cd "$WORKDIR"
sleep 1

if ! kill -0 "$SHPID" 2>/dev/null; then
  HTTP_EXIT_UNEXPECTED=1
  error_user "Не удалось запустить службу загрузки（порт ${PORT}）" "повторите с другим портом，Или смотрите лог службы загрузки ниже"
  print_http_diagnostics_once "$HTTP_LOG"
  graceful_exit 1
fi
SOURCE_TRANSFER_PUBLISHED=1
stage_end "порт ${PORT}"

if [[ -t 0 ]]; then
  print_transfer_instructions "$FINAL_URL" interactive
  while kill -0 "$SHPID" 2>/dev/null; do
    if read -r -t 1 _; then
      graceful_exit 0
    fi
  done
  http_wait_rc=0
  wait "$SHPID" || http_wait_rc=$?
  HTTP_EXIT_UNEXPECTED=1
  SHPID=""
  error_user "Служба загрузки неожиданно остановилась（код выхода ${http_wait_rc}）" "Смотрите лог службы загрузки ниже，Затем снова запустите резервное копирование"
  print_http_diagnostics_once "$HTTP_LOG"
  graceful_exit 1
else
  print_transfer_instructions "$FINAL_URL" noninteractive "$$"
  http_wait_rc=0
  wait "$SHPID" || http_wait_rc=$?
  HTTP_EXIT_UNEXPECTED=1
  SHPID=""
  error_user "Служба загрузки неожиданно остановилась（код выхода ${http_wait_rc}）" "Смотрите лог службы загрузки ниже，Затем снова запустите резервное копирование"
  print_http_diagnostics_once "$HTTP_LOG"
  graceful_exit 1
fi
