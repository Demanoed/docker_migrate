# определение пути монтирования：обнаружение пересечений、Системные пути хоста и разрешение symlink。Общее для главного и restore-скриптов。

mount_paths_overlap() {
  local left="$1" right="$2"
  while [[ "$left" != "/" && "$left" == */ ]]; do left="${left%/}"; done
  while [[ "$right" != "/" && "$right" == */ ]]; do right="${right%/}"; done
  [[ "$left" != "/" && "$right" != "/" ]] || return 0
  [[ "$left" == "$right" || "$left" == "${right}/"* || "$right" == "${left}/"* ]]
}

# Системные пути хоста на целевой стороне — только пересобрать mount，не переносить его содержимое：Эти пути относятся к хосту
# сам по себе（часовой пояс、DNS、модуль ядра、псевдо-ФС и т.д.），Перезапись на целевой стороне разрушит новый сервер。
# Первая группа — сам путь и все вложенные；Вторая группа — крупные каталоги, считающиеся системными путями только при полном совпадении。
SYSTEM_BIND_PREFIXES=(
  /proc /sys /dev /run /var/run /boot /lib/modules /usr/lib/modules
  /var/lib/docker /var/lib/containerd /var/log /etc/docker /etc/systemd
  /lib/systemd /usr/lib/systemd /etc/localtime /etc/timezone /usr/share/zoneinfo
  /etc/hostname /etc/hosts /etc/resolv.conf /etc/machine-id /etc/os-release
  /usr/lib/os-release /etc/passwd /etc/group /etc/shadow /etc/gshadow
  /etc/ssl /etc/pki /etc/ca-certificates
)
SYSTEM_BIND_EXACT=(
  / /etc /usr /usr/lib /usr/bin /usr/local /var /var/lib /lib /lib64 /bin /sbin
  /opt /home /root /srv /mnt /media /tmp
)

bind_path_is_system() {
  local path="$1" prefix
  [[ "$path" == "/" ]] || path="${path%/}"
  for prefix in "${SYSTEM_BIND_EXACT[@]}"; do
    [[ "$path" != "$prefix" ]] || return 0
  done
  for prefix in "${SYSTEM_BIND_PREFIXES[@]}"; do
    [[ "$path" != "$prefix" && "$path" != "${prefix}/"* ]] || return 0
  done
  return 1
}

# bind Когда источник — символьная ссылка（например /srv/app -> /data/app），Docker Смонтирована цель ссылки。
# вернуть реальный путь，для резервного копирования реальных данных；При невозможности разбора — вернуть как есть。
bind_resolve_source() {
  local path="$1" resolved=""
  if [[ -L "$path" ]]; then
    resolved="$(realpath "$path" 2>/dev/null || readlink -f "$path" 2>/dev/null || true)"
  fi
  printf '%s\n' "${resolved:-$path}"
}
