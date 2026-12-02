#####################################
# генерация скрипта восстановления одного контейнера
#####################################
write_run_script() {
  local name="$1"
  local out="$2"
  cat >"$out" <<'RUN_SH'
# @include templates/run.sh
RUN_SH
  # Безопасное экранирование в имени контейнера \ / &，предотвратить sed ошибка при замене
  local escaped_name="$name"
  escaped_name="${escaped_name//\\/\\\\}" # \ → \\
  escaped_name="${escaped_name//\//\\/}"  # / → \/
  escaped_name="${escaped_name//&/\\&}"   # & → \&
  local rendered="${out}.rendered"
  sed "s/__NAME__/${escaped_name}/g" "$out" >"$rendered"
  mv "$rendered" "$out"
  chmod +x "$out"
}

#####################################
# Сформировать главный restore-скрипт
#####################################
write_bundle_restore_script() {
  local out="$1"
  cat >"$out" <<'REST_SH'
# @include templates/restore.sh
REST_SH
  chmod +x "$out"
}
