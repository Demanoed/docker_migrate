#!/usr/bin/env bash
set -euo pipefail
umask 077

BUNDLE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
META="${BUNDLE_DIR}/meta/__NAME__.inspect.json"

# @include lib/log.sh

# @include lib/screen.sh

# @include lib/errors.sh

# @include lib/progress.sh

# @include lib/containers.sh

# @include lib/decisions.sh

dm_capture_command() {
  local output_file="$1"
  shift
  "$@" >"$output_file" 2>&1
}

if [[ ! -f "$META" ]]; then
  error_user "в пакете миграции нет контейнера __NAME__ файл конфигурации" "заново создайте резервную копию на исходном сервере"
  exit 1
fi
if ! command -v jq >/dev/null 2>&1; then
  error_user "восстановить контейнеры __NAME__ нужно jq" "установка jq затем повторите"
  exit 1
fi

resolve_container_mode() {
  local mode="$1"
  local ref f cid2 cname
  [[ "$mode" == container:* ]] || {
    printf '%s\n' "$mode"
    return 0
  }
  ref="${mode#container:}"
  [[ "$ref" =~ ^[0-9a-f]{12,}$ ]] || {
    printf '%s\n' "$mode"
    return 0
  }
  for f in "${BUNDLE_DIR}"/meta/*.inspect.json; do
    [[ -f "$f" ]] || continue
    cid2="$(jq -r '.[0].Id' "$f")"
    if [[ "$cid2" == "$ref" || "${cid2:0:12}" == "$ref" ]]; then
      cname="$(jq -r '.[0].Name | ltrimstr("/")' "$f")"
      printf 'container:%s\n' "$cname"
      return 0
    fi
  done
  log_line "зависимый контейнер ${ref:0:12} нет в пакете миграции"
  fail_reason "зависимый контейнер ${ref:0:12} нет в пакете миграции" "На старом сервере перенесите его вместе с зависимыми контейнерами"
  printf '%s\n' "$mode"
}

decode_base64() {
  if [[ "$(uname -s)" == "Darwin" ]]; then
    base64 -D
  else
    base64 -d
  fi
}

name="$(jq -r '.[0].Name | ltrimstr("/")' "$META")"
image="$(jq -r '.[0].Config.Image' "$META")"
if [[ -z "$name" || -z "$image" || "$image" == "null" ]]; then
  error_user "контейнер __NAME__ недействительный файл конфигурации" "заново создайте резервную копию на исходном сервере"
  exit 1
fi

replacement_backup_name=""
replacement_original_state=""
replacement_networks_file=""
replacement_active=0
transaction_mode=0
if [[ -n "${RESTORE_TRANSACTION_DIR:-}" && -d "${RESTORE_TRANSACTION_DIR}" ]]; then
  transaction_mode=1
fi

disconnect_container_networks() {
  local container="$1" metadata_file="$2" network
  while IFS= read -r network; do
    case "$network" in "" | host | none) continue ;; esac
    dm_quiet docker network disconnect -f "$network" "$container" || return 1
  done < <(jq -r 'keys[]?' "$metadata_file")
}

restore_previous_container() {
  ((replacement_active == 1)) || return 0
  log_line "новый контейнер ${name} проверка не пройдена，Удалить и откатить старые контейнеры"
  dm_quiet docker rm -f "$name" || true
  if ((transaction_mode == 1)); then
    # Данные сначала откатывает главный скрипт восстановления；Старый контейнер вернёт прежнее имя и состояние только после этого。
    replacement_active=0
    return 0
  fi
  if ! rename_container_with_retry "$replacement_backup_name" "$name"; then
    warn_user "Автоматический откат старых контейнеров не удался，его текущее имя ${replacement_backup_name}"
    return 1
  fi
  if ! restore_container_networks "$name" "$replacement_networks_file"; then
    warn_user "прежний контейнер ${name} исходное имя восстановлено，Но сеть восстановлена не полностью"
    return 1
  fi
  case "$replacement_original_state" in
    running | restarting)
      dm_quiet docker start "$name" || return 1
      ;;
    paused)
      dm_quiet docker start "$name" || return 1
      dm_quiet docker pause "$name" || return 1
      ;;
  esac
  replacement_active=0
  log_line "старый контейнер восстановлен：${name}"
}

replacement_exit_handler() {
  local rc=$?
  trap - EXIT
  if ((rc != 0 && replacement_active == 1)); then
    restore_previous_container || rc=1
  fi
  if ((transaction_mode == 0)) && [[ -n "$replacement_networks_file" ]]; then
    rm -f "$replacement_networks_file" >/dev/null 2>&1 || true
  fi
  exit "$rc"
}
trap replacement_exit_handler EXIT

if ! docker image inspect "$image" >/dev/null 2>&1; then
  detail "образ ${image} не на этой машине，сначала скачать онлайн（Существующие контейнеры ещё не изменены）"
  DM_PROGRESS_HINT="Загрузка из реестра образов，при медленной сети может занять несколько минут" \
    run_with_activity "загрузка образа ${image}" dm_quiet docker pull "$image" || {
    fail_with_output "контейнер ${name} образ ${image} сбой загрузки（существующие контейнеры не меняются）" "$(log_tail_text 10)"
    exit 1
  }
fi

if docker container inspect "$name" >/dev/null 2>&1; then
  existing_state="$(docker inspect -f '{{.State.Status}}' "$name" 2>/dev/null || true)"
  if ((transaction_mode == 1)) && [[ -f "${RESTORE_TRANSACTION_DIR}/standalone.tsv" ]]; then
    transaction_state="$(awk -F '\t' -v name="$name" '$1 == name && $2 == "1" { print $3; exit }' \
      "${RESTORE_TRANSACTION_DIR}/standalone.tsv")"
    [[ -z "$transaction_state" ]] || existing_state="$transaction_state"
  fi
  case "${RESTORE_EXISTING:-replace}" in
    replace)
      detail "На новом сервере уже есть контейнер с таким именем ${name}，Заменить его, чтобы восстановить полную конфигурацию（при сбое будет откат）"
      replacement_original_state="$existing_state"
      replacement_backup_name="${name}.docker-migrate-backup-$$"
      if docker container inspect "$replacement_backup_name" >/dev/null 2>&1; then
        error_user "имя контейнера для отката ${replacement_backup_name} уже занят" "Удалите или переименуйте этот контейнер и повторите"
        exit 1
      fi
      if ((transaction_mode == 1)); then
        mkdir -p "${RESTORE_TRANSACTION_DIR}/standalone_networks"
        replacement_networks_file="${RESTORE_TRANSACTION_DIR}/standalone_networks/${name}.json"
      else
        replacement_networks_file="$(mktemp "${TMPDIR:-/tmp}/docker-migrate-networks.XXXXXX")" || exit 1
      fi
      if ! docker inspect "$name" | jq '.[0].NetworkSettings.Networks // {}' \
        >"$replacement_networks_file"; then
        error_user "Не удалось зафиксировать существующие контейнеры ${name} сетевая конфигурация（существующие контейнеры не меняются）"
        exit 1
      fi
      if ((transaction_mode == 1)); then
        # Write-ahead：прежний контейнер rename Сначала зарегистрировать имена для отката；При сбое регистрации цель ещё не тронута。
        printf '%s\t%s\t%s\n' "$name" "$replacement_backup_name" "$replacement_original_state" \
          >>"${RESTORE_TRANSACTION_DIR}/standalone_backups.tsv" || exit 1
      fi
      [[ "$existing_state" == "paused" ]] && dm_quiet docker unpause "$name" || true
      case "$existing_state" in
        running | restarting | paused)
          run_with_activity "остановить существующий контейнер ${name}" dm_quiet docker stop "$name" || {
            fail_with_output "Не удалось остановить существующие контейнеры ${name}（оно не изменяется）" "$(log_tail_text 10)"
            exit 1
          }
          ;;
      esac
      dm_quiet docker rename "$name" "$replacement_backup_name" || {
        fail_with_output "Не удалось сначала сделать резервную копию существующих контейнеров ${name}（оно не изменяется）" "$(log_tail_text 10)"
        exit 1
      }
      replacement_active=1
      if ! disconnect_container_networks "$replacement_backup_name" "$replacement_networks_file"; then
        fail_with_output "Не удалось освободить существующие контейнеры ${name} занятый сетевой адрес" "$(log_tail_text 10)"
        exit 1
      fi
      ;;
    skip)
      warn_user "контейнер ${name} уже существует，по RESTORE_EXISTING=skip без изменений"
      exit 0
      ;;
    fail)
      error_user "контейнер ${name} уже существует（RESTORE_EXISTING=fail замена запрещена）" "удалить этот контейнер，или используйте RESTORE_EXISTING=replace"
      exit 1
      ;;
    *)
      error_user "RESTORE_EXISTING  недопустимое значение ：${RESTORE_EXISTING}" "допустимые значения replace、skip  или  fail"
      exit 1
      ;;
  esac
fi

original_running="$(jq -r '.[0].State.Running // false' "$META")"
original_paused="$(jq -r '.[0].State.Paused // false' "$META")"
if [[ "$original_running" == "true" ]]; then
  args=(docker run -d --name "$name")
else
  args=(docker create --name "$name")
fi
cmd_args=()

mapfile -t entrypoint < <(jq -r '.[0].Config.Entrypoint[]?' "$META")
mapfile -t cmd < <(jq -r '.[0].Config.Cmd[]?' "$META")
# docker run --entrypoint можно записать только один фрагмент：точка входа для нескольких сегментов（например dumb-init -- entrypoint.sh）
# будет разбито в команде，Конфигурация уже не совпадает с исходной，После обновления образа команда тоже фиксируется。
# Части, совпадающие с дефолтом образа, не передавать，предоставляется самим образом。
image_entry_cmd="$(docker image inspect "$image" 2>/dev/null |
  jq -c '.[0].Config | [.Entrypoint // [], .Cmd // []]' 2>/dev/null || echo null)"
container_entry_cmd="$(jq -c '.[0].Config | [.Entrypoint // [], .Cmd // []]' "$META")"
if [[ "$image_entry_cmd" != "null" ]] &&
  [[ "$(jq -c '.[0]' <<<"$image_entry_cmd")" == "$(jq -c '.[0]' <<<"$container_entry_cmd")" ]]; then
  entrypoint=()
  if [[ "$(jq -c '.[1]' <<<"$image_entry_cmd")" == "$(jq -c '.[1]' <<<"$container_entry_cmd")" ]]; then
    cmd=()
  fi
fi
if ((${#entrypoint[@]})); then
  args+=(--entrypoint "${entrypoint[0]}")
  if ((${#entrypoint[@]} > 1)); then
    cmd_args+=("${entrypoint[@]:1}")
  fi
fi
if ((${#cmd[@]})); then
  cmd_args+=("${cmd[@]}")
fi

user="$(jq -r '.[0].Config.User // empty' "$META")"
[[ -n "$user" ]] && args+=(-u "$user")

workdir="$(jq -r '.[0].Config.WorkingDir // empty' "$META")"
[[ -n "$workdir" ]] && args+=(-w "$workdir")

# общий host Или в network namespace другого контейнера，hostname、DNS、hosts и порты наследуются от
# хост/зависимый контейнер：inspect Там записано значение с другой стороны，передать далее docker run будет отклонено
# （conflicting options: hostname and the network mode）Или искажение на новом сервере。
raw_network_mode="$(jq -r '.[0].HostConfig.NetworkMode // empty' "$META")"
netns_shared=""
case "$raw_network_mode" in
  host) netns_shared="host" ;;
  container:*) netns_shared="container" ;;
esac

cid="$(jq -r '.[0].Id' "$META")"
default_host="${cid:0:12}"
hostname="$(jq -r '.[0].Config.Hostname // empty' "$META")"
if [[ -z "$netns_shared" && -n "$hostname" && "$hostname" != "$default_host" ]]; then
  args+=(--hostname "$hostname")
fi

domainname="$(jq -r '.[0].Config.Domainname // empty' "$META")"
[[ -n "$netns_shared" || -z "$domainname" ]] || args+=(--domainname "$domainname")

mapfile -t envs < <(jq -r '.[0].Config.Env[]?' "$META")
for e in "${envs[@]}"; do args+=(-e "$e"); done

mapfile -t labels < <(jq -r '.[0].Config.Labels // {} | to_entries[]? | "\(.key)=\(.value)"' "$META")
for l in "${labels[@]}"; do args+=(--label "$l"); done

restart_name="$(jq -r '.[0].HostConfig.RestartPolicy.Name // empty' "$META")"
restart_max="$(jq -r '.[0].HostConfig.RestartPolicy.MaximumRetryCount // 0' "$META")"
if [[ -n "$restart_name" && "$restart_name" != "no" ]]; then
  if [[ "$restart_name" == "on-failure" && "$restart_max" -gt 0 ]]; then
    args+=(--restart "${restart_name}:${restart_max}")
  else
    args+=(--restart "$restart_name")
  fi
fi

jq -e '.[0].HostConfig.Privileged == true' "$META" >/dev/null 2>&1 && args+=(--privileged)
jq -e '.[0].HostConfig.ReadonlyRootfs == true' "$META" >/dev/null 2>&1 && args+=(--read-only)
jq -e '.[0].HostConfig.Init == true' "$META" >/dev/null 2>&1 && args+=(--init)

# --- отображение устройств: --device ---
mapfile -t devices < <(jq -r '.[0].HostConfig.Devices[]? | "\(.PathOnHost):\(.PathInContainer)\(if .CgroupPermissions then ":\(.CgroupPermissions)" else "" end)"' "$META")
for d in "${devices[@]}"; do args+=(--device "$d"); done

# --- лимиты ресурсов: --memory, --cpus, --shm-size ---
shm_size="$(jq -r '.[0].HostConfig.ShmSize // 0' "$META")"
if [[ "$shm_size" != "0" && "$shm_size" != "null" ]]; then args+=(--shm-size "${shm_size}b"); fi

mem="$(jq -r '.[0].HostConfig.Memory // 0' "$META")"
if [[ "$mem" != "0" && "$mem" != "null" ]]; then args+=(--memory "$mem"); fi

mem_swap="$(jq -r '.[0].HostConfig.MemorySwap // 0' "$META")"
if [[ "$mem_swap" != "0" && "$mem_swap" != "null" ]]; then args+=(--memory-swap "$mem_swap"); fi

mem_res="$(jq -r '.[0].HostConfig.MemoryReservation // 0' "$META")"
if [[ "$mem_res" != "0" && "$mem_res" != "null" ]]; then args+=(--memory-reservation "$mem_res"); fi

nano_cpus="$(jq -r '.[0].HostConfig.NanoCpus // 0' "$META")"
if [[ "$nano_cpus" != "0" && "$nano_cpus" != "null" ]]; then
  cpus="$(awk -v n="$nano_cpus" 'BEGIN { printf "%.9g", n / 1000000000 }')"
  args+=(--cpus "$cpus")
fi

cpu_shares="$(jq -r '.[0].HostConfig.CpuShares // 0' "$META")"
if [[ "$cpu_shares" != "0" && "$cpu_shares" != "null" ]]; then args+=(--cpu-shares "$cpu_shares"); fi

cpu_period="$(jq -r '.[0].HostConfig.CpuPeriod // 0' "$META")"
if [[ "$cpu_period" != "0" && "$cpu_period" != "null" ]]; then args+=(--cpu-period "$cpu_period"); fi

cpu_quota="$(jq -r '.[0].HostConfig.CpuQuota // 0' "$META")"
if [[ "$cpu_quota" != "0" && "$cpu_quota" != "null" ]]; then args+=(--cpu-quota "$cpu_quota"); fi

cpuset_cpus="$(jq -r '.[0].HostConfig.CpusetCpus // empty' "$META")"
[[ -n "$cpuset_cpus" ]] && args+=(--cpuset-cpus "$cpuset_cpus")

cpuset_mems="$(jq -r '.[0].HostConfig.CpusetMems // empty' "$META")"
[[ -n "$cpuset_mems" ]] && args+=(--cpuset-mems "$cpuset_mems")

oom_kill_disable="$(jq -r '.[0].HostConfig.OomKillDisable // false' "$META")"
[[ "$oom_kill_disable" == "true" ]] && args+=(--oom-kill-disable)

# --- режим namespace: --pid, --ipc, --uts ---
pid_mode="$(jq -r '.[0].HostConfig.PidMode // empty' "$META")"
if [[ -n "$pid_mode" && "$pid_mode" != "null" ]]; then
  pid_mode="$(resolve_container_mode "$pid_mode")"
  args+=(--pid "$pid_mode")
fi

ipc_mode="$(jq -r '.[0].HostConfig.IpcMode // empty' "$META")"
if [[ -n "$ipc_mode" && "$ipc_mode" != "null" ]]; then
  ipc_mode="$(resolve_container_mode "$ipc_mode")"
  args+=(--ipc "$ipc_mode")
fi

uts_mode="$(jq -r '.[0].HostConfig.UTSMode // empty' "$META")"
if [[ -n "$uts_mode" && "$uts_mode" != "null" && "$uts_mode" != "default" ]]; then
  args+=(--uts "$uts_mode")
fi

# --- healthcheck: корректно различать NONE / CMD / CMD-SHELL ---
# образ（содержит docker commit сгенерированный снимок-образ）Если уже тот же healthcheck — параметры не передавать：
# docker run может выражать только CMD-SHELL， exec в форме CMD переписать как shell форма приведёт к
# нет /bin/sh образ（например distroless）Health check всегда падает。
hc_kind="$(jq -r '.[0].Config.Healthcheck.Test[0] // empty' "$META" 2>/dev/null || true)"
meta_hc="$(jq -cS '.[0].Config.Healthcheck // null' "$META" 2>/dev/null || echo null)"
image_hc="$(docker image inspect "$image" 2>/dev/null | jq -cS '.[0].Config.Healthcheck // null' 2>/dev/null || echo null)"
if [[ "$meta_hc" == "$image_hc" ]]; then
  :
elif [[ "$hc_kind" == "NONE" ]]; then
  args+=(--no-healthcheck)
elif [[ "$hc_kind" == "CMD" || "$hc_kind" == "CMD-SHELL" ]]; then
  if [[ "$hc_kind" == "CMD-SHELL" ]]; then
    hc_test="$(jq -r '.[0].Config.Healthcheck.Test[1] // empty' "$META")"
  else
    hc_test="$(jq -r '.[0].Config.Healthcheck.Test[1:] | map(@sh) | join(" ")' "$META")"
    warn_user "контейнер ${name} health check переписан как shell форма（образ должен содержать /bin/sh）：${hc_test}"
  fi
  hc_interval="$(jq -r '.[0].Config.Healthcheck.Interval // 30000000000' "$META")"
  hc_timeout="$(jq -r '.[0].Config.Healthcheck.Timeout // 30000000000' "$META")"
  hc_retries="$(jq -r '.[0].Config.Healthcheck.Retries // 3' "$META")"
  hc_start_period="$(jq -r '.[0].Config.Healthcheck.StartPeriod // 0' "$META")"
  hc_start_interval="$(jq -r '.[0].Config.Healthcheck.StartInterval // 5000000000' "$META")"
  args+=(--health-cmd "$hc_test")
  args+=(--health-interval "${hc_interval}ns")
  args+=(--health-timeout "${hc_timeout}ns")
  args+=(--health-retries "$hc_retries")
  [[ "$hc_start_period" != "0" ]] && args+=(--health-start-period "${hc_start_period}ns")
  if [[ "$hc_start_interval" != "0" ]] && docker run --help 2>/dev/null | grep -q -- '--health-start-interval'; then
    args+=(--health-start-interval "${hc_start_interval}ns")
  fi
fi

# --- runtime: --runtime (например nvidia) ---
runtime="$(jq -r '.[0].HostConfig.Runtime // empty' "$META")"
if [[ -n "$runtime" && "$runtime" != "null" && "$runtime" != "runc" ]]; then
  args+=(--runtime "$runtime")
fi

# --- --group-add ---
mapfile -t group_add < <(jq -r '.[0].HostConfig.GroupAdd[]?' "$META")
for g in "${group_add[@]}"; do args+=(--group-add "$g"); done

# --- storage opt: --storage-opt ---
mapfile -t storage_opts < <(jq -r '.[0].HostConfig.StorageOpt // {} | to_entries[]? | "\(.key)=\(.value)"' "$META")
for s in "${storage_opts[@]}"; do args+=(--storage-opt "$s"); done

if [[ "$netns_shared" != "container" ]]; then
  mapfile -t extra_hosts < <(jq -r '.[0].HostConfig.ExtraHosts[]?' "$META")
  for h in "${extra_hosts[@]}"; do args+=(--add-host "$h"); done

  mapfile -t dns_list < <(jq -r '.[0].HostConfig.Dns[]?' "$META")
  for d in "${dns_list[@]}"; do args+=(--dns "$d"); done
  mapfile -t dns_search < <(jq -r '.[0].HostConfig.DnsSearch[]?' "$META")
  for d in "${dns_search[@]}"; do args+=(--dns-search "$d"); done
  mapfile -t dns_opts < <(jq -r '.[0].HostConfig.DnsOptions[]?' "$META")
  for d in "${dns_opts[@]}"; do args+=(--dns-option "$d"); done
fi

mapfile -t cap_add < <(jq -r '.[0].HostConfig.CapAdd[]?' "$META")
for c in "${cap_add[@]}"; do args+=(--cap-add "$c"); done
mapfile -t cap_drop < <(jq -r '.[0].HostConfig.CapDrop[]?' "$META")
for c in "${cap_drop[@]}"; do args+=(--cap-drop "$c"); done
mapfile -t sec_opts < <(jq -r '.[0].HostConfig.SecurityOpt[]?' "$META")
for s in "${sec_opts[@]}"; do args+=(--security-opt "$s"); done
mapfile -t sysctls < <(jq -r '.[0].HostConfig.Sysctls // {} | to_entries[]? | "\(.key)=\(.value)"' "$META")
for s in "${sysctls[@]}"; do args+=(--sysctl "$s"); done
mapfile -t ulimits < <(jq -r '.[0].HostConfig.Ulimits[]? | "\(.Name)=\(.Soft):\(.Hard)"' "$META")
for u in "${ulimits[@]}"; do args+=(--ulimit "$u"); done
mapfile -t tmpfs < <(jq -r '.[0].HostConfig.Tmpfs // {} | to_entries[]? | "\(.key):\(.value)"' "$META")
for t in "${tmpfs[@]}"; do args+=(--tmpfs "$t"); done

log_driver="$(jq -r '.[0].HostConfig.LogConfig.Type // empty' "$META")"
if [[ -n "$log_driver" && "$log_driver" != "json-file" ]]; then
  args+=(--log-driver "$log_driver")
fi
mapfile -t log_opts < <(jq -r '.[0].HostConfig.LogConfig.Config // {} | to_entries[]? | "\(.key)=\(.value)"' "$META")
for o in "${log_opts[@]}"; do args+=(--log-opt "$o"); done

publish_all="$(jq -r '.[0].HostConfig.PublishAllPorts // false' "$META")"
if [[ "$publish_all" == "true" && -z "$netns_shared" ]]; then
  args+=(-P)
fi

# критическое исправление：надёжное восстановление PortBindings。
# старый скрипт в HostPort пустое или IPv6 HostIp В таком сценарии легко получить недействительный -p；здесь пропускать пустые HostPort，и задать IPv6 добавить []。
port_bindings=()
# host Порт в сети напрямую на хосте，container Порт в сети принадлежит зависимому контейнеру；
# оба режима не могут（также не требуется） снова  -p выпуск。
if [[ -z "$netns_shared" ]]; then
  mapfile -t port_bindings < <(jq -r '.[0].HostConfig.PortBindings // {} | to_entries[]? | .key as $c | .value[]? | "\(.HostIp // "")|\(.HostPort // "")|\($c)"' "$META")
fi
published_ports=()
for p in "${port_bindings[@]}"; do
  host_ip="${p%%|*}"
  rest="${p#*|}"
  host_port="${rest%%|*}"
  cont_port="${rest#*|}"

  # пусто HostPort   Docker случайное назначение порта（например -p 80  или  -p 0.0.0.0::80），сохранить пустым HostPort   Docker заново назначить случайно
  [[ -z "$cont_port" ]] && continue

  # Когда на префлайте выбран другой порт или отказ от внешнего доступа，скорректировать по выбору。
  if [[ -n "$host_port" ]] &&
    decided_port="$(decision_port "$name" "$host_ip" "$host_port" "${cont_port%%/*}" "$([[ "$cont_port" == */* ]] && echo "${cont_port#*/}" || echo tcp)")"; then
    if [[ -z "$decided_port" ]]; then
      detail "порт ${host_port} По выбору префлайта — без внешнего доступа"
      continue
    fi
    detail "Порт по выбору префлайта изменён на：${host_port} -> ${decided_port}"
    host_port="$decided_port"
  fi

  if [[ -z "$host_port" || "$host_port" == "null" ]]; then
    # случайный порт：формат: -p [ip::]containerPort[/proto]
    host_port=""
  fi

  if [[ -n "$host_ip" && "$host_ip" != "0.0.0.0" ]]; then
    if [[ "$host_ip" == *:* ]]; then
      port_binding="[${host_ip}]:${host_port}:${cont_port}"
    else
      port_binding="${host_ip}:${host_port}:${cont_port}"
    fi
  else
    port_binding="${host_port}:${cont_port}"
  fi
  args+=(-p "$port_binding")
  published_ports+=("$port_binding")
  detail "отображение портов：${host_ip:-0.0.0.0}:${host_port} -> ${cont_port}"
done

mapfile -t mounts < <(jq -r '.[0].Mounts[]? | @base64' "$META")
for m in "${mounts[@]}"; do
  _jq() { echo "$m" | decode_base64 | jq -r "$1"; }
  m_type="$(_jq '.Type')"
  dest="$(_jq '.Destination')"
  rw="$(_jq '.RW')"
  mode="$(_jq '.Mode // empty')"
  src=""
  case "$m_type" in
    volume) src="$(_jq '.Name')" ;;
    bind) src="$(_jq '.Source')" ;;
    tmpfs) continue ;;
    *) continue ;;
  esac
  [[ -z "$src" || -z "$dest" || "$src" == "null" || "$dest" == "null" ]] && continue

  opts=()
  if [[ -n "$mode" && "$mode" != "null" ]]; then
    IFS=',' read -r -a mode_parts <<<"$mode"
    # Mode  в  ro/rw  и  RW дублирование поля；атрибуты чтения/записи единообразно задаются RW решение，иначе будет создан
    # Docker отклонённое ro,ro。
    for part in "${mode_parts[@]}"; do
      case "$part" in "" | ro | rw) ;; *) opts+=("$part") ;; esac
    done
  fi
  [[ "$rw" != "true" ]] && opts+=(ro)
  if ((${#opts[@]})); then
    optstr="$(
      IFS=,
      echo "${opts[*]}"
    )"
    args+=(-v "${src}:${dest}:${optstr}")
  else
    args+=(-v "${src}:${dest}")
  fi
done

network_mode="$(jq -r '.[0].HostConfig.NetworkMode // empty' "$META")"
network_mode="$(resolve_container_mode "$network_mode")"

primary_net=""
if [[ -n "$network_mode" && "$network_mode" != "default" && "$network_mode" != "bridge" ]]; then
  args+=(--network "$network_mode")
  primary_net="$network_mode"
else
  primary_net="bridge"
fi

if [[ "$primary_net" != "bridge" && "$primary_net" != "host" &&
  "$primary_net" != "none" && "$primary_net" != container:* ]]; then
  # Восстанавливать только явно указанные static-привязки IP（IPAMConfig）。Docker Если динамически назначенный адрес
  # зафиксировать，Конфликт с другими контейнерами в той же сети на целевой стороне，Также изменена исходная конфигурация。
  primary_ip="$(jq -r --arg n "$primary_net" '.[0].NetworkSettings.Networks[$n].IPAMConfig.IPv4Address // empty' "$META")"
  primary_ip6="$(jq -r --arg n "$primary_net" '.[0].NetworkSettings.Networks[$n].IPAMConfig.IPv6Address // empty' "$META")"
  if decision_auto_ip "$name" "$primary_net"; then
    detail "сеть ${primary_net} По выбору префлайта — auto-assign IP"
    primary_ip=""
    primary_ip6=""
  fi
  [[ -z "$primary_ip" ]] || args+=(--ip "$primary_ip")
  [[ -z "$primary_ip6" ]] || args+=(--ip6 "$primary_ip6")
  mapfile -t primary_aliases < <(jq -r --arg n "$primary_net" '.[0].NetworkSettings.Networks[$n].Aliases[]? // empty' "$META")
  for primary_alias in "${primary_aliases[@]}"; do
    [[ -z "$primary_alias" || "$primary_alias" == "$name" ]] || args+=(--network-alias "$primary_alias")
  done
fi

args+=("$image")
if ((${#cmd_args[@]})); then
  args+=("${cmd_args[@]}")
fi

run_output=""
run_log="$(mktemp "${TMPDIR:-/tmp}/docker-migrate-run.XXXXXX")" || exit 1
set +e
log_line "\$ ${args[*]}"
run_with_activity "${name}" dm_capture_command "$run_log" "${args[@]}"
run_rc=$?
set -e
run_output="$(cat "$run_log")"
rm -f "$run_log"

if [[ $run_rc -ne 0 ]]; then
  log_line "контейнер ${name} создание не удалось（код выхода ${run_rc}）：${run_output}"
  ((${#published_ports[@]} == 0)) || log_line "Порт, к которому привязывались в этой попытке：${published_ports[*]}"
  fail_with_output "контейнер ${name} создание не удалось" "$run_output"
  exit "$run_rc"
fi

# подключить дополнительную сеть。
network_restore_failed=0
if [[ "$network_mode" != "host" && "$network_mode" != "none" && "$network_mode" != container:* ]]; then
  mapfile -t net_entries < <(jq -r '.[0].NetworkSettings.Networks | to_entries[]? | @base64' "$META")
  for entry in "${net_entries[@]}"; do
    _net() { echo "$entry" | decode_base64 | jq -r "$1"; }
    net_name="$(_net '.key')"
    [[ -z "$net_name" || "$net_name" == "$primary_net" || "$net_name" == "bridge" ]] && continue
    ip="$(_net '.value.IPAMConfig.IPv4Address // empty')"
    ip6="$(_net '.value.IPAMConfig.IPv6Address // empty')"
    aliases_raw="$(_net '.value.Aliases // empty | join(" ")')"
    conn_args=()
    if decision_auto_ip "$name" "$net_name"; then
      ip=""
      ip6=""
    fi
    [[ -n "$ip" && "$ip" != "null" ]] && conn_args+=(--ip "$ip")
    [[ -n "$ip6" && "$ip6" != "null" ]] && conn_args+=(--ip6 "$ip6")
    if [[ -n "$aliases_raw" && "$aliases_raw" != "null" ]]; then
      for a in $aliases_raw; do conn_args+=(--alias "$a"); done
    fi
    dm_quiet docker network connect "${conn_args[@]}" "$net_name" "$name" || {
      network_restore_failed=1
      fail_with_output "контейнер ${name} не удаётся подключиться к сети ${net_name}" "$(log_tail_text 10)" \
        "macvlan、ipvlan、overlay Сеть нужно сначала создать вручную на новом сервере"
    }
  done
fi
if ((network_restore_failed == 1)); then
  exit 1
fi

# Работающие исходные контейнеры должны пройти проверку запуска，чтобы избежать“docker run -d Успех, но процесс сразу завершился” после 
# преждевременное удаление старого контейнера。явно healthcheck Сохранить полное ожидание health；нет healthcheck требуется при
# Контейнер в коротком окне продолжает работать running。
health_kind="$(jq -r '.[0].Config.Healthcheck.Test[0] // empty' "$META" 2>/dev/null || true)"
if [[ "$original_running" == "true" &&
  ("$health_kind" == "CMD" || "$health_kind" == "CMD-SHELL") ]]; then
  health_timeout="${RESTORE_HEALTH_TIMEOUT:-60}"
  if ! [[ "$health_timeout" =~ ^[1-9][0-9]*$ ]] || ((health_timeout > 3600)); then
    error_user "RESTORE_HEALTH_TIMEOUT  недопустимое значение ：$health_timeout" "задайте 1  до  3600 секунд между"
    exit 1
  fi
  health_timeout="$(health_wait_seconds "$health_timeout" "$name")"
  health_deadline=$((SECONDS + health_timeout))
  health_started=$SECONDS
  health_next_report=0
  health_last_status=""
  while ((SECONDS < health_deadline)); do
    health_status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$name" 2>/dev/null || true)"
    health_elapsed=$((SECONDS - health_started))
    case "$health_status" in
      healthy)
        log_line "[готово] healthcheck контейнера：$name · ${health_elapsed}с"
        break
        ;;
      unhealthy | exited | dead)
        error_user "контейнер ${name} healthcheck не прошёл（${health_status}）" "выполнение docker logs ${name} смотрите журнал приложения"
        exit 1
        ;;
    esac
    if [[ "$health_status" != "$health_last_status" ]] || ((health_elapsed >= health_next_report)); then
      log_line "[прогресс] healthcheck контейнера：$name · ${health_status:-неизвестно} · ${health_elapsed}/${health_timeout}с"
      health_last_status="$health_status"
      health_next_report=$((health_elapsed + 5))
    fi
    progress_note "${name} healthcheck · ${health_status:-starting} · ${health_elapsed}/${health_timeout} с"
    sleep 1
  done
  if [[ "${health_status:-}" != "healthy" ]]; then
    error_user "контейнер ${name} таймаут healthcheck（${health_timeout} с）" \
      "выполнение docker logs ${name} смотрите журнал приложения；Для медленного старта службы увеличьте таймаут RESTORE_HEALTH_TIMEOUT"
    exit 1
  fi
elif [[ "$original_running" == "true" ]]; then
  startup_grace="${RESTORE_STARTUP_GRACE:-3}"
  if ! [[ "$startup_grace" =~ ^[1-9][0-9]*$ ]] || ((startup_grace > 300)); then
    error_user "RESTORE_STARTUP_GRACE  недопустимое значение ：$startup_grace" "задайте 1  до  300 секунд между"
    exit 1
  fi
  startup_deadline=$((SECONDS + startup_grace))
  startup_started=$SECONDS
  startup_next_report=5
  while :; do
    startup_status="$(docker inspect -f '{{.State.Status}}' "$name" 2>/dev/null || true)"
    case "$startup_status" in
      running) ;;
      *)
        error_user "контейнер ${name} сразу завершается после запуска（${startup_status:-missing}）" "выполнение docker logs ${name} смотрите журнал приложения"
        exit 1
        ;;
    esac
    startup_elapsed=$((SECONDS - startup_started))
    if ((startup_elapsed >= startup_next_report)); then
      log_line "[прогресс] проверка запуска контейнера：$name · running · ${startup_elapsed}/${startup_grace}с"
      startup_next_report=$((startup_elapsed + 5))
    fi
    ((SECONDS >= startup_deadline)) && break
    sleep 1
  done
  log_line "[готово] проверка запуска контейнера：$name · $((SECONDS - startup_started))с"
fi

snapshot_original="$(jq -r '.[0].DockerMigrate.original_image // empty' "$META")"
if [[ -n "$snapshot_original" ]]; then
  warn_user "${name} Снимок образа сохранил изменения внутри контейнера，При обновлении используйте исходный образ ${snapshot_original} пересоздание"
fi

if [[ "$original_paused" == "true" ]]; then
  dm_quiet docker pause "$name" || {
    error_user "нельзя поместить контейнер ${name} восстановить в состояние паузы"
    exit 1
  }
fi

if ((replacement_active == 1)); then
  if ((transaction_mode == 1)); then
    # Глобальной транзакцией по всему проекту、После успеха данных и healthcheck единообразно удалить контейнеры отката。
    replacement_active=0
    log_line "замена проверена，откат контейнера ${replacement_backup_name} сохранять до фиксации транзакции"
  elif dm_quiet docker rm -f "$replacement_backup_name"; then
    replacement_active=0
    log_line "замена проверена，контейнер отката удалён ${replacement_backup_name}"
  else
    warn_user "новый контейнер запущен，но контейнер отката ${replacement_backup_name} не удалось удалить，можно выполнить вручную docker rm -f ${replacement_backup_name}"
  fi
fi
