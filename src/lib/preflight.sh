# префлайт миграции：при скачивании пакета миграции、До изменений на новом сервере，По плану миграции найти проблемы, из‑за которых миграция провалится。
#
# проблемы трёх уровней：
#   info  только уведомление，без остановки（например Docker версия устарела）
#   ask   Миграция провалится, но это можно обработать，Остановиться, чтобы пользователь выбрал целенаправленно（если порт занят）
#   stop  невозможно продолжить（например CPU архитектура отличается）
# выбор пользователя записывается в“решения восстановления”файл（JSON），Restore-скрипт выполняет по нему：сменить порт、пропустить проект、
# переключить на автоназначение IP  и т.д.。для логики проверки python3 реализация（На новом сервере при восстановлении это и так нужно）。

# вывести результат проверки JSON：{"issues": [...], "summary": {...}}。
preflight_collect() {
  local plan="$1" decisions="$2" base_dir="$3"
  python3 - "$plan" "$decisions" "$base_dir" <<'PREFLIGHT_PY'
import ipaddress
import json
import os
import re
import shutil
import subprocess
import sys

plan_path, decisions_path, base_dir = sys.argv[1:4]
plan = json.load(open(plan_path))
try:
    decisions = json.load(open(decisions_path))
except (OSError, ValueError):
    decisions = {}
issues = []


def run(cmd):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=30)
        return p.returncode, p.stdout.decode("utf-8", "replace")
    except (OSError, subprocess.TimeoutExpired):
        return 127, ""


def human(n):
    n = float(n or 0)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            if unit == "B" or n >= 10:
                return "%d%s" % (n, unit)
            return ("%.1f" % n).rstrip("0").rstrip(".") + unit
        n /= 1024


def cjk_spaced(text):
    """китайская вёрстка текста：Пробел рядом с латиницей или цифрами，Рядом с китайским или полноширинными символами — без пробела。"""
    if not text:
        return text
    left = " " if ord(text[0]) < 128 and text[0].isalnum() else ""
    right = " " if ord(text[-1]) < 128 and text[-1].isalnum() else ""
    return left + text + right


def add(level, kind, title, hint="", **data):
    item = {"level": level, "type": kind, "title": title, "hint": hint}
    item.update(data)
    issues.append(item)


def free_bytes(path):
    path = os.path.abspath(path or "/")
    while not os.path.exists(path) and path != "/":
        path = os.path.dirname(path)
    try:
        st = os.statvfs(path)
        return st.f_bavail * st.f_frsize, os.stat(path).st_dev
    except OSError:
        return None, None


skip_projects = set(decisions.get("skip_projects", []))
skip_containers = set(decisions.get("skip_containers", []))
replace_containers = set(decisions.get("replace_containers", []))
replace_projects = set(decisions.get("replace_projects", []))
keep_volumes = set(decisions.get("keep_volumes", []))
auto_subnet = set(decisions.get("auto_subnet", []))
reuse_network = set(decisions.get("reuse_network", []))
auto_ip = {(x.get("container"), x.get("network")) for x in decisions.get("auto_ip", [])}
port_map = {}
for item in decisions.get("port_map", []):
    key = (item.get("container"), item.get("host_ip", ""), str(item.get("host_port")),
           str(item.get("container_port")), item.get("proto", "tcp"))
    port_map[key] = str(item.get("new_port", ""))

containers = [c for c in plan.get("containers", [])
              if c.get("project", "") not in skip_projects and c["name"] not in skip_containers]
plan_names = {c["name"] for c in containers}
used_volumes = {v for c in containers for v in c.get("volumes", [])}
used_binds = {b for c in containers for b in c.get("binds", [])}

# ---------- Docker окружение ----------
rc, out = run(["docker", "info", "--format", "{{json .}}"])
try:
    info = json.loads(out) if rc == 0 else {}
except ValueError:
    info = {}

arch_alias = {"x86_64": "amd64", "amd64": "amd64", "aarch64": "arm64", "arm64": "arm64",
              "armv7l": "arm", "armhf": "arm", "arm": "arm"}
src_arch = plan.get("source", {}).get("arch", "")
dst_arch = info.get("Architecture", "") or os.uname().machine
if src_arch and dst_arch and arch_alias.get(src_arch, src_arch) != arch_alias.get(dst_arch, dst_arch):
    add("stop", "arch",
        "двух серверов CPU разный тип：исходный сервер — %s，новый сервер — %s" % (src_arch, dst_arch),
        "Образ контейнера можно запускать только на CPU сервере того же типа，Используйте новый сервер того же типа, что и старый")


def version_tuple(v):
    nums = re.findall(r"\d+", v or "")
    return tuple(int(x) for x in nums[:2]) if len(nums) >= 2 else None


src_ver = plan.get("source", {}).get("docker", "")
dst_ver = info.get("ServerVersion", "")
if version_tuple(src_ver) and version_tuple(dst_ver) and version_tuple(dst_ver) < version_tuple(src_ver):
    add("info", "docker_version",
        "нового сервера Docker（%s）чем на исходном сервере（%s）старый，обычно не влияет на миграцию" % (dst_ver, src_ver))

if any(c.get("project") for c in containers):
    has_plugin = run(["docker", "compose", "version"])[0] == 0
    if not has_plugin and not shutil.which("docker-compose"):
        add("stop", "compose",
            "для миграции Compose проект，Но на новом сервере не установлено Docker Compose",
            "сначала установить Docker Compose（например apt install docker-compose-plugin）повторите снова")

runtimes = set((info.get("Runtimes") or {}).keys())
for c in containers:
    rt = c.get("runtime", "")
    if rt and rt != "runc" and runtimes and rt not in runtimes:
        add("stop", "runtime", "контейнер %s нужно %s runtime，на новом сервере не установлено" % (c["name"], rt),
            "Сначала установите на новом сервере（например NVIDIA для GPU нужна установка NVIDIA Container Toolkit）повторите снова")
    for dev in c.get("devices", []):
        if dev and not os.path.exists(dev):
            add("stop", "device", "контейнер %s требуется устройство %s，на новом сервере нет" % (c["name"], dev),
                "Убедиться, что на новом сервере есть это железо и установлен драйвер")

volume_plugins = set((info.get("Plugins") or {}).get("Volume") or [])
for v in plan.get("volumes", []):
    if v["name"] not in used_volumes:
        continue
    driver = v.get("driver", "local")
    if driver != "local" and volume_plugins and driver not in volume_plugins:
        add("stop", "volume_plugin", "том данных %s использовать %s хранилище плагинов，На новом сервере не установлен этот plugin" % (v["name"], driver),
            "Сначала установите на новом сервере %s повторите после плагина томов" % driver)

mem_total = info.get("MemTotal") or 0
mem_need = sum(int(c.get("memory") or 0) for c in containers)
if mem_total and mem_need > mem_total:
    add("info", "memory", "Суммарный лимит памяти контейнеров %s，Превышает объём памяти нового сервера %s，При нехватке памяти контейнер может быть убит системой"
        % (human(mem_need), human(mem_total)))

# ---------- место на диске ----------
sizes = plan.get("sizes", {})
bundle = int(sizes.get("bundle") or 0)
kept_volume_bytes = sum(int(v.get("bytes") or 0) for v in plan.get("volumes", [])
                        if v["name"] in keep_volumes or v["name"] not in used_volumes)
docker_need = int(sizes.get("images") or 0) + int(sizes.get("volumes") or 0) - kept_volume_bytes
# При ручном восстановлении в уже распакованном пакете，Место уже занято загрузкой и распаковкой，больше не вычислять。
skip_base = os.environ.get("PREFLIGHT_SKIP_BASE_DISK") == "1"
if skip_base:
    bundle = 0
base_need = 2 * bundle
base_free, base_dev = free_bytes(base_dir)
root_free, root_dev = free_bytes(info.get("DockerRootDir") or "/var/lib/docker")
if base_free is not None and root_free is not None and base_dev == root_dev:
    # тот же диск：Распакованный пакет и загруженные образы、Volume будут существовать одновременно。
    total = max(base_need, bundle + docker_need)
    if base_free < total:
        add("ask", "disk_base",
            "недостаточно места на диске：для миграции нужно примерно %s，%s на диске осталось %s" % (human(total), base_dir, human(base_free)),
            "освободите диск и проверьте снова，или укажите другой каталог с большим свободным местом для скачивания",
            need=total, free=base_free)
    elif base_free < total * 1.2:
        add("info", "disk_tight", "мало места на диске：для миграции нужно примерно %s，остаток %s" % (human(total), human(base_free)))
else:
    if base_free is not None and base_free < base_need:
        add("ask", "disk_base",
            "недостаточно места на диске：Загрузка и распаковка займут около %s，%s на диске осталось %s" % (human(base_need), base_dir, human(base_free)),
            "освободите диск и проверьте снова，или укажите другой каталог с большим свободным местом для скачивания",
            need=base_need, free=base_free)
    root = info.get("DockerRootDir") or "/var/lib/docker"
    if root_free is not None and root_free < docker_need:
        add("ask", "disk_docker",
            "недостаточно места на диске：Docker Для образов и volume нужно около %s，%s на диске осталось %s" % (human(docker_need), root, human(root_free)),
            "освободите диск и проверьте снова（docker system prune Можно очистить неиспользуемые образы и контейнеры）",
            need=docker_need, free=root_free)

for b in plan.get("binds", []):
    if b["host"] not in used_binds and (not b.get("link") or b["link"] not in used_binds):
        continue
    need = int(b.get("bytes") or 0)
    free, _ = free_bytes(b["host"])
    if free is not None and need and free < need:
        add("ask", "disk_bind",
            "недостаточно места на диске：каталог %s требуется примерно %s，на диске осталось %s" % (b["host"], human(need), human(free)),
            "Освободите место на диске и проверьте снова", need=need, free=free)

# ---------- уже существующего одноимённого контейнера、Compose проект、том данных ----------
rc, out = run(["docker", "ps", "-a", "--format",
               '{{.Names}}\t{{.Label "com.docker.compose.project"}}\t{{.Ports}}'])
existing = {}
for line in out.splitlines():
    parts = line.split("\t")
    if len(parts) >= 3:
        existing[parts[0]] = {"project": parts[1], "ports": parts[2]}
existing_projects = {e["project"] for e in existing.values() if e["project"]}
policy = os.environ.get("RESTORE_EXISTING", "")

for c in containers:
    if c.get("project") or c["name"] not in existing or c["name"] in replace_containers:
        continue
    if policy == "fail":
        add("stop", "existing_container", "на новом сервере уже есть контейнер с таким именем %s（RESTORE_EXISTING=fail замена запрещена）" % c["name"],
            "удалить этот контейнер，или используйте RESTORE_EXISTING=replace")
    elif policy not in ("replace", "skip"):
        add("ask", "existing_container", "на новом сервере уже есть контейнер с таким именем %s" % c["name"], container=c["name"])
for project in sorted({c["project"] for c in containers if c.get("project")}):
    if project not in existing_projects or project in replace_projects:
        continue
    if policy == "fail":
        add("stop", "existing_project", "на новом сервере уже есть одноимённый Compose проект %s（RESTORE_EXISTING=fail замена запрещена）" % project,
            "Удалить контейнеры этого проекта，или используйте RESTORE_EXISTING=replace")
    elif policy not in ("replace", "skip"):
        add("ask", "existing_project", "на новом сервере уже есть одноимённый Compose проект %s" % project, project=project)

for v in plan.get("volumes", []):
    if v["name"] not in used_volumes or v["name"] in keep_volumes:
        continue
    rc, out = run(["docker", "volume", "inspect", v["name"]])
    if rc != 0:
        continue
    try:
        cur = json.loads(out)[0]
    except (ValueError, IndexError):
        continue
    if (cur.get("Driver") or "local") != v.get("driver", "local") or (cur.get("Options") or {}) != (v.get("opts") or {}):
        add("ask", "volume_mismatch",
            "На новом сервере уже есть volume с тем же именем %s，Но способ хранения отличается от старого сервера" % v["name"], volume=v["name"])
    else:
        add("info", "volume_replace", "том данных %s уже существует，Перенесённые данные его заменят（при сбое автоматически откатывается）" % v["name"])

# ---------- сеть ----------
target_nets = {}
rc, out = run(["docker", "network", "ls", "-q"])
ids = out.split()
if ids:
    rc, out = run(["docker", "network", "inspect"] + ids)
    try:
        for n in json.loads(out) if rc == 0 else []:
            target_nets[n["Name"]] = {
                "driver": n.get("Driver", ""),
                "subnets": [c.get("Subnet") for c in (n.get("IPAM") or {}).get("Config") or [] if c.get("Subnet")],
                "ips": {(v.get("IPv4Address") or "").split("/")[0]: v.get("Name", "")
                        for v in (n.get("Containers") or {}).values()},
            }
    except ValueError:
        pass

plan_nets = {n["name"]: n for n in plan.get("networks", [])}
used_nets = {net["name"] for c in containers for net in c.get("networks", [])}
for name, net in plan_nets.items():
    if name not in used_nets or name in ("bridge", "host", "none") or net.get("compose"):
        continue
    if net.get("driver") in ("macvlan", "ipvlan"):
        add("info", "macvlan", "сеть %s использовать %s，Нужно, чтобы имя сетевой карты на новом сервере совпадало со старым" % (name, net["driver"]))
    if name in reuse_network or name in auto_subnet:
        continue
    wanted = [s for s in net.get("subnets", []) if s]
    if name in target_nets:
        have = target_nets[name]
        if sorted(have["subnets"]) != sorted(wanted) or have["driver"] != net.get("driver", "bridge"):
            add("ask", "network_mismatch",
                "На новом сервере уже есть сеть с таким именем %s，но подсеть другая（исходный сервер %s，новый сервер %s）"
                % (name, "、".join(wanted) or "авто", "、".join(have["subnets"]) or "авто"), network=name)
        continue
    for subnet in wanted:
        try:
            mine = ipaddress.ip_network(subnet, strict=False)
        except ValueError:
            continue
        clash = None
        for other, have in target_nets.items():
            for s in have["subnets"]:
                try:
                    if mine.overlaps(ipaddress.ip_network(s, strict=False)):
                        clash = (other, s)
                except (ValueError, TypeError):
                    pass
        if clash:
            add("ask", "subnet_conflict",
                "сеть %s подсеть для использования %s И сеть на новом сервере %s（%s）перекрытие" % (name, subnet, clash[0], clash[1]),
                network=name)
            break

for c in containers:
    for net in c.get("networks", []):
        ip = net.get("ip", "")
        name = net["name"]
        if not ip or name in reuse_network or name in auto_subnet or (c["name"], name) in auto_ip:
            continue
        holder = target_nets.get(name, {}).get("ips", {}).get(ip)
        if holder and holder != c["name"] and holder not in plan_names:
            add("ask", "ip_conflict", "сеть %s  в  IP %s занят контейнером %s использовать，контейнер %s он необходим" % (name, ip, holder, c["name"]),
                container=c["name"], network=name)

# ---------- порт ----------
WILD = {"", "0.0.0.0", "::", "*", "[::]"}


def parse_listeners():
    found = []
    tool = None
    for proto, flag in (("tcp", "-Hltnp"), ("udp", "-Hlunp")):
        rc, out = run(["ss", flag])
        if rc != 0:
            rc, out = run(["ss", flag.replace("p", "")])
        if rc != 0:
            continue
        tool = "ss"
        for line in out.splitlines():
            cols = line.split()
            if len(cols) < 5:
                continue
            local = cols[3]
            host, _, port = local.rpartition(":")
            host = host.strip("[]").split("%")[0]
            proc = ""
            m = re.search(r'users:\(\("([^"]+)",pid=(\d+)', line)
            if m:
                proc = "%s（процесс %s）" % (m.group(1), m.group(2))
            if port.isdigit():
                found.append((proto, host, port, proc))
    return tool, found


tool, listeners = parse_listeners()
docker_ports = {}
for cname, e in existing.items():
    for m in re.finditer(r"([0-9a-fA-F:.\[\]]*):(\d+)->\d+/(tcp|udp)", e["ports"]):
        docker_ports.setdefault((m.group(3), m.group(2)), cname)


def port_holder(proto, host_ip, port):
    owner = docker_ports.get((proto, port))
    if owner:
        return "контейнер %s" % owner, owner
    for p, host, lport, proc in listeners:
        if p == proto and lport == port and (host_ip in WILD or host in WILD or host == host_ip):
            if "docker-proxy" in proc:
                continue
            return proc or "другие программы", None
    return None, None


requested = set()
for c in containers:
    if c.get("network_mode", "") == "host" or c.get("network_mode", "").startswith("container:"):
        continue
    for p in c.get("ports", []):
        key = (c["name"], p.get("host_ip", ""), str(p["host_port"]), str(p["container_port"]), p.get("proto", "tcp"))
        port = port_map.get(key, str(p["host_port"]))
        if not port:
            continue
        requested.add((p.get("proto", "tcp"), port))
        holder, owner = port_holder(p.get("proto", "tcp"), p.get("host_ip", ""), port)
        if not holder:
            continue
        # Порт занимает одноимённый контейнер, который будет заменён：При восстановлении сначала остановит，не считается конфликтом。
        if owner and owner in plan_names:
            continue
        busy = {(pr, po) for pr, _, po, _ in listeners} | set(docker_ports.keys()) | requested
        suggest = next((str(x) for x in range(int(port) + 1, min(int(port) + 200, 65536))
                        if (p.get("proto", "tcp"), str(x)) not in busy), "")
        add("ask", "port",
            "порт %s занят %sзанятость，%sнужно использовать его" % (port, cjk_spaced(holder),
                ("Compose проект %s контейнер %s " % (c["project"], c["name"])) if c.get("project") else ("контейнер %s " % c["name"])),
            container=c["name"], project=c.get("project", ""), host_ip=p.get("host_ip", ""),
            host_port=str(p["host_port"]), current_port=port, container_port=str(p["container_port"]),
            proto=p.get("proto", "tcp"), holder=holder, suggest=suggest)
if tool is None and any(c.get("ports") for c in containers):
    add("info", "port_unchecked", "на новом сервере нет ss команда，Заранее нельзя проверить занятость порта")

need = max(base_need, bundle + docker_need)
json.dump({"issues": issues, "summary": {"containers": len(containers), "need_bytes": need}},
          sys.stdout, ensure_ascii=False)
PREFLIGHT_PY
}

# ---------- файл решений восстановления ----------

preflight_decide() {
  local file="$1" filter="$2"
  shift 2
  local tmp="${file}.tmp.$$"
  [[ -s "$file" ]] || printf '{}\n' >"$file"
  jq "$@" "$filter" "$file" >"$tmp" && mv "$tmp" "$file"
}

# Прочитать номер варианта；Enter — значение по умолчанию。В неинтерактивном режиме — значения по умолчанию。
preflight_choose() {
  local max="$1" default="$2" answer
  while :; do
    printf 'выберите [%s]：' "$default" >&2
    read -r answer </dev/tty || answer=""
    answer="${answer:-$default}"
    if [[ "$answer" =~ ^[0-9]+$ ]] && ((answer >= 1 && answer <= max)); then
      printf '%s\n' "$answer"
      return 0
    fi
    printf 'введите 1  до  %s число между。\n' "$max" >&2
  done
}

preflight_option() {
  printf '  %s) %s\n' "$1" "$2" >&2
}

# обработать один“требуется выбор пользователя”проблема。вернуться 0 означает обработано（Или выбрана повторная проверка），
# вернуться 1 Означает отмену пользователем。auto=1 Автоматически применяется рекомендуемый подход，При невозможности автообработки — вернуть 1。
preflight_resolve() {
  local issue="$1" decisions="$2" index="$3" total="$4" auto="$5"
  local kind title choice container project port new_port network volume
  kind="$(jq -r '.type' <<<"$issue")"
  title="$(jq -r '.title' <<<"$issue")"
  container="$(jq -r '.container // ""' <<<"$issue")"
  project="$(jq -r '.project // ""' <<<"$issue")"
  network="$(jq -r '.network // ""' <<<"$issue")"
  volume="$(jq -r '.volume // ""' <<<"$issue")"

  if [[ "$auto" != "1" ]]; then
    printf '\nпроблема %s/%s：' "$index" "$total" >&2
  fi
  case "$kind" in
    port)
      port="$(jq -r '.current_port' <<<"$issue")"
      new_port="$(jq -r '.suggest // ""' <<<"$issue")"
      if [[ -n "$project" ]]; then
        if [[ "$auto" == "1" ]]; then
          log_line "нельзя обработать автоматически：${title}"
          return 1
        fi
        printf '%s\n' "$(screen_color '1;33' "⚠️  порт занят，Compose проект ${project} не удалось запустить")" >&2
        printf '  %s\n' "$title" >&2
        printf '  Остановите программу, занимающую порт, самостоятельно，или изменить %s   compose После портов в файле — продолжить。\n' "$project" >&2
        preflight_option 1 "я уже обработал，проверить снова（рекомендуется）"
        preflight_option 2 "временно пропустить ${project} проект，Продолжить миграцию других контейнеров"
        preflight_option 3 "отменить восстановление"
        choice="$(preflight_choose 3 1)"
        case "$choice" in
          2) preflight_decide "$decisions" '.skip_projects = ((.skip_projects // []) + [$p] | unique) |
               .skipped_reasons = ((.skipped_reasons // []) + [{project: $p, reason: $r}])' \
            --arg p "$project" --arg r "порт ${port} занят" ;;
          3) return 1 ;;
        esac
        return 0
      fi
      if [[ "$auto" == "1" ]]; then
        [[ -n "$new_port" ]] || return 1
        choice=1
      else
        printf '%s\n' "$title" >&2
        if [[ -n "$new_port" ]]; then
          preflight_option 1 "использовать свободный порт ${new_port}（рекомендуется）"
        else
          preflight_option 1 "использовать другой порт（Рядом не найден свободный порт，требуется ввод вручную）"
        fi
        preflight_option 2 "введите другой порт"
        preflight_option 3 "Сначала остановлю программу, занимающую порт，затем проверьте снова"
        preflight_option 4 "Этот порт не открывать наружу"
        preflight_option 5 "отменить восстановление"
        choice="$(preflight_choose 5 1)"
      fi
      if [[ "$choice" == 1 && -z "$new_port" ]] || [[ "$choice" == 2 ]]; then
        while :; do
          printf 'новый порт：' >&2
          read -r new_port </dev/tty || new_port=""
          [[ "$new_port" =~ ^[0-9]+$ ]] && ((new_port >= 1 && new_port <= 65535)) && break
          printf 'введите 1  до  65535 номер порта между。\n' >&2
        done
        choice=1
      fi
      case "$choice" in
        1 | 4)
          [[ "$choice" == 1 ]] || new_port=""
          preflight_decide "$decisions" '
            .port_map = ([(.port_map // [])[] | select((.container == $c and .host_ip == $ip and
              .host_port == $hp and .container_port == $cp and .proto == $proto) | not)] +
              [{container: $c, host_ip: $ip, host_port: $hp, container_port: $cp, proto: $proto, new_port: $np}])' \
            --arg c "$container" --arg ip "$(jq -r '.host_ip' <<<"$issue")" \
            --arg hp "$(jq -r '.host_port' <<<"$issue")" --arg cp "$(jq -r '.container_port' <<<"$issue")" \
            --arg proto "$(jq -r '.proto' <<<"$issue")" --arg np "$new_port"
          ;;
        5) return 1 ;;
      esac
      ;;
    existing_container | existing_project)
      if [[ "$auto" == "1" ]]; then
        choice=1
      else
        printf '%s\n' "$title" >&2
        preflight_option 1 "заменить его（рекомендуется，При сбое миграции выполнится автоматический откат）"
        if [[ "$kind" == existing_project ]]; then
          preflight_option 2 "оставить существующее，пропустить этот проект"
        else
          preflight_option 2 "оставить существующее，пропустить этот контейнер"
        fi
        preflight_option 3 "отменить восстановление"
        choice="$(preflight_choose 3 1)"
      fi
      case "$kind:$choice" in
        existing_container:1) preflight_decide "$decisions" '.replace_containers = ((.replace_containers // []) + [$c] | unique)' --arg c "$container" ;;
        existing_container:2) preflight_decide "$decisions" '.skip_containers = ((.skip_containers // []) + [$c] | unique) |
          .skipped_reasons = ((.skipped_reasons // []) + [{container: $c, reason: "Сохранить существующие контейнеры на новом сервере"}])' --arg c "$container" ;;
        existing_project:1) preflight_decide "$decisions" '.replace_projects = ((.replace_projects // []) + [$p] | unique)' --arg p "$project" ;;
        existing_project:2) preflight_decide "$decisions" '.skip_projects = ((.skip_projects // []) + [$p] | unique) |
          .skipped_reasons = ((.skipped_reasons // []) + [{project: $p, reason: "Сохранить существующие проекты на новом сервере"}])' --arg p "$project" ;;
        *:3) return 1 ;;
      esac
      ;;
    ip_conflict | subnet_conflict | network_mismatch)
      if [[ "$auto" == "1" ]]; then
        choice=1
      else
        printf '%s\n' "$title" >&2
        case "$kind" in
          ip_conflict) preflight_option 1 "изменить на Docker автоназначение IP（рекомендуется）" ;;
          subnet_conflict) preflight_option 1 "  Docker Автовыбор подсети без конфликта，Контейнеры в сети — auto-assign IP（рекомендуется）" ;;
          network_mismatch) preflight_option 1 "Продолжить использовать уже существующую сеть на новом сервере，Контейнеру назначить автоматически IP（рекомендуется）" ;;
        esac
        preflight_option 2 "отменить восстановление"
        choice="$(preflight_choose 2 1)"
      fi
      [[ "$choice" == 1 ]] || return 1
      case "$kind" in
        ip_conflict) preflight_decide "$decisions" '.auto_ip = ((.auto_ip // []) + [{container: $c, network: $n}] | unique)' \
          --arg c "$container" --arg n "$network" ;;
        subnet_conflict) preflight_decide "$decisions" '.auto_subnet = ((.auto_subnet // []) + [$n] | unique)' --arg n "$network" ;;
        network_mismatch) preflight_decide "$decisions" '.reuse_network = ((.reuse_network // []) + [$n] | unique)' --arg n "$network" ;;
      esac
      ;;
    volume_mismatch)
      [[ "$auto" != "1" ]] || return 1
      printf '%s\n' "$title" >&2
      preflight_option 1 "отменить восстановление，Сначала обработаю этот volume（рекомендуется）"
      preflight_option 2 "Сохранить существующие volume，Не записывать перенесённые данные"
      choice="$(preflight_choose 2 1)"
      [[ "$choice" == 2 ]] || return 1
      preflight_decide "$decisions" '.keep_volumes = ((.keep_volumes // []) + [$v] | unique)' --arg v "$volume"
      ;;
    disk_base)
      [[ "$auto" != "1" ]] || return 1
      printf '%s\n' "$title" >&2
      preflight_option 1 "сначала освобожу диск，затем проверьте снова（рекомендуется）"
      preflight_option 2 "Выберите другой каталог для загрузки"
      preflight_option 3 "отменить восстановление"
      choice="$(preflight_choose 3 1)"
      case "$choice" in
        2)
          local dir
          printf 'каталог（например /data/restore）：' >&2
          read -r dir </dev/tty || dir=""
          [[ "$dir" == /* ]] && preflight_decide "$decisions" '.restore_base = $d' --arg d "$dir"
          ;;
        3) return 1 ;;
      esac
      ;;
    disk_docker | disk_bind | *)
      [[ "$auto" != "1" ]] || return 1
      printf '%s\n' "$title" >&2
      preflight_option 1 "сначала освобожу диск，затем проверьте снова（рекомендуется）"
      preflight_option 2 "отменить восстановление"
      choice="$(preflight_choose 2 1)"
      [[ "$choice" == 1 ]] || return 1
      ;;
  esac
  return 0
}

# выполнить предварительную проверку，интерактивная обработка проблем，Пока не останется проблем для обработки。
# вернуться 0 можно продолжить；вернуться 1 нельзя продолжить（причина сбоя записана）。
# PREFLIGHT_NEED_BYTES、PREFLIGHT_CONTAINERS будет установлено，для отображения в итогах этапа。
preflight_run() {
  local plan="$1" decisions="$2" base_dir="$3"
  local result asks stops i total row interactive=0 auto="${RESTORE_AUTO_RESOLVE:-0}" round=0
  local -A shown_infos=()
  [[ -s "$decisions" ]] || printf '{}\n' >"$decisions"
  if [[ -t 0 || -r /dev/tty ]] && [[ -t 2 ]]; then
    interactive=1
  fi
  while :; do
    round=$((round + 1))
    base_dir="$(jq -r --arg d "$base_dir" '.restore_base // $d' "$decisions")"
    if ! result="$(preflight_collect "$plan" "$decisions" "$base_dir" 2>>"${DM_LOG_FILE:-/dev/null}")"; then
      log_line "Сбой запуска скрипта предпроверки，пропустить префлайт"
      warn_user "префлайт не завершён，сразу начать миграцию（Проблемы обнаружатся в процессе миграции с автоматическим откатом）"
      return 0
    fi
    log_line "результат префлайта（№ ${round} раунд / цикл）：${result}"
    # Для отображения в результате этапа вызывающей стороне。
    export PREFLIGHT_NEED_BYTES PREFLIGHT_CONTAINERS
    PREFLIGHT_NEED_BYTES="$(jq -r '.summary.need_bytes // 0' <<<"$result")"
    PREFLIGHT_CONTAINERS="$(jq -r '.summary.containers // 0' <<<"$result")"
    while IFS= read -r row; do
      [[ -n "$row" && -z "${shown_infos[$row]:-}" ]] || continue
      shown_infos["$row"]=1
      warn_user "$row"
    done < <(jq -r '.issues[] | select(.level == "info") | .title' <<<"$result")

    stops="$(jq -c '[.issues[] | select(.level == "stop")]' <<<"$result")"
    if [[ "$(jq 'length' <<<"$stops")" -gt 0 ]]; then
      stage_hold
      printf '%s\n' "$(screen_color '1;31' 'Обнаружена проблема, мешающая продолжению，ещё ничего не скачано и не изменено：')" >&2
      while IFS=$'\t' read -r row hint; do
        printf '  ✗ %s\n' "$row" >&2
        [[ -z "$hint" ]] || printf '    совет：%s\n' "$hint" >&2
      done < <(jq -r '.[] | [.title, .hint] | @tsv' <<<"$stops")
      fail_reason "$(jq -r '.[0].title' <<<"$stops")" "$(jq -r '.[0].hint' <<<"$stops")"
      return 1
    fi

    asks="$(jq -c '[.issues[] | select(.level == "ask")]' <<<"$result")"
    total="$(jq 'length' <<<"$asks")"
    ((total > 0)) || return 0

    if ((interactive == 0)) && [[ "$auto" != "1" ]]; then
      stage_hold
      printf '%s\n' "$(screen_color '1;33' "обнаружено ${total} проблем, требующих решения，ещё ничего не скачано и не изменено：")" >&2
      while IFS=$'\t' read -r row hint; do
        printf '  ! %s\n' "$row" >&2
        [[ -z "$hint" ]] || printf '    совет：%s\n' "$hint" >&2
      done < <(jq -r '.[] | [.title, .hint] | @tsv' <<<"$asks")
      printf 'После обработки — просто запустите снова；можно также настроить RESTORE_AUTO_RESOLVE=1，Автоматически принять рекомендуемый вариант（Например автоматически свободный порт）。\n' >&2
      fail_reason "$(jq -r '.[0].title' <<<"$asks")" \
        "после обработки запустить снова；или задайте RESTORE_AUTO_RESOLVE=1 Автоматически рекомендуемый подход（например автосмена порта）"
      return 1
    fi

    if ((interactive == 1)) && [[ "$auto" != "1" ]]; then
      stage_hold
      printf '%s\n' "$(screen_color '1;33' "обнаружено ${total} проблем, требующих решения（ещё ничего не скачано и не изменено）")" >&2
    fi
    for ((i = 0; i < total; i++)); do
      if ! preflight_resolve "$(jq -c ".[$i]" <<<"$asks")" "$decisions" "$((i + 1))" "$total" \
        "$([[ "$auto" == "1" ]] && echo 1 || echo 0)"; then
        fail_reason "$(jq -r ".[$i].title" <<<"$asks")" \
          "$([[ "$auto" == "1" ]] && echo "Эту проблему нельзя обработать автоматически，Обработайте вручную и запустите снова" || echo "После обработки вставьте ту же ссылку снова, чтобы продолжить")"
        return 1
      fi
    done
    # Автообработка только один проход：При повторной проверке с проблемами — передать пользователю。
    if [[ "$auto" == "1" ]] && ((round >= 2)); then
      auto=0
      ((interactive == 1)) || {
        fail_reason "После автообработки проблемы остались нерешёнными" "Подробности — в логе"
        return 1
      }
    fi
    printf '\nпроверить снова……\n' >&2
  done
}

# В результате восстановления перечислить правки префлайта，Показать пользователю, что отличается от старого сервера。
print_decision_summary() {
  local decisions="${1:-}"
  [[ -n "$decisions" && -s "$decisions" ]] || return 0
  jq -r '
    ([.port_map[]? | if .new_port == "" then
        "больше не доступен снаружи：\(.container)  порт  \(.host_port)"
      else "смена порта：\(.container) \(.host_port) → \(.new_port)" end]) +
    ([.skipped_reasons[]? | if .project then "⚠️ не перенесено：Compose проект \(.project)（\(.reason)）"
      else "⚠️ не перенесено：контейнер \(.container)（\(.reason)）" end]) +
    ([.auto_ip[]? | "автоназначение IP：\(.container) в сети \(.network) "]) +
    ([.auto_subnet[]? | "автовыбор подсети：сеть \(.)"]) +
    ([.reuse_network[]? | "Использовать существующую сеть на новом сервере：\(.)"]) +
    ([.keep_volumes[]? | "сохранить существующие тома данных、данные миграции не записаны：\(.)"]) | .[]' "$decisions" 2>/dev/null
  if jq -e '(.skipped_reasons // []) | any(.project)' "$decisions" >/dev/null 2>&1; then
    printf '   после обработки，На новом сервере вставьте ту же ссылку снова — докачаете（Служба передачи на старом сервере должна ещё работать）。\n'
  fi
}
