# решения восстановления：В предпроверке перед миграцией пользователь（ или  RESTORE_AUTO_RESOLVE）сделанный выбор， 
# DM_RESTORE_DECISIONS на который указывает JSON Файл передаётся скрипту восстановления и скрипту одного контейнера。
# Без этого файла все запросы возвращают пустой результат“нет особого решения”，Восстановление по исходной конфигурации。

decisions_present() {
  [[ -n "${DM_RESTORE_DECISIONS:-}" && -s "${DM_RESTORE_DECISIONS}" ]]
}

# decision_listed имя списка значение：Значение в списке, определяющем файл（например skip_projects）。
decision_listed() {
  decisions_present || return 1
  jq -e --arg k "$1" --arg v "$2" '(.[$k] // []) | index($v) != null' \
    "$DM_RESTORE_DECISIONS" >/dev/null 2>&1
}

# Менять ли auto-assign в сети контейнера IP（выбор по отдельности、При auto-подсети или использовании существующей сети — одинаково）。
decision_auto_ip() {
  local container="$1" network="$2"
  decisions_present || return 1
  jq -e --arg c "$container" --arg n "$network" '(.auto_ip // []) | any(.container == $c and .network == $n)' \
    "$DM_RESTORE_DECISIONS" >/dev/null 2>&1 ||
    decision_listed auto_subnet "$network" || decision_listed reuse_network "$network"
}

# Новый порт хоста в port mapping；Пустой вывод — больше не снаружи；при отсутствии изменений возвращает 1。
decision_port() {
  local container="$1" host_ip="$2" host_port="$3" container_port="$4" proto="$5"
  decisions_present || return 1
  jq -er --arg c "$container" --arg ip "$host_ip" --arg hp "$host_port" \
    --arg cp "$container_port" --arg proto "$proto" '
    [(.port_map // [])[] | select(.container == $c and .host_ip == $ip and .host_port == $hp and
      .container_port == $cp and .proto == $proto) | .new_port] | first // empty | tostring' \
    "$DM_RESTORE_DECISIONS" 2>/dev/null || {
    jq -e --arg c "$container" --arg ip "$host_ip" --arg hp "$host_port" \
      --arg cp "$container_port" --arg proto "$proto" '
      (.port_map // []) | any(.container == $c and .host_ip == $ip and .host_port == $hp and
        .container_port == $cp and .proto == $proto and .new_port == "")' \
      "$DM_RESTORE_DECISIONS" >/dev/null 2>&1 || return 1
    printf '\n'
  }
}
