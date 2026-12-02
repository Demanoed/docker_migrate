#####################################
# создать отдельный контейнер run скрипт
#####################################
stage_begin 5 7 "сохранение образов"
if ((${#IDS[@]})); then
  detail "генерация скрипта восстановления одного контейнера"
  for id in "${IDS[@]}"; do
    if [[ "${CONTAINER_IS_COMPOSE[$id]}" == "1" ]]; then
      continue
    fi
    n="${CONTAINER_NAME[$id]}"
    run_file="${BUNDLE}/runs/${n}.sh"
    write_run_script "$n" "$run_file"
    RUNS+=("runs/$(basename "$run_file")")
  done
fi

#####################################
# сохранение образов images.tar
#####################################
mapfile -t IMAGES < <(printf "%s\n" "${!IMGSET[@]}" | awk 'NF' | sort -u)
if ((${#IMAGES[@]})); then
  OUT_IMG="${BUNDLE}/images.tar"
  IMAGES_TOTAL_BYTES="$(images_total_bytes "${IMAGES[@]}")"
  if progress_docker_save "${OUT_IMG}" "$IMAGES_TOTAL_BYTES" \
    docker image save "${IMAGES[@]}"; then
    detail "images.tar сгенерировано：$(human "$(progress_file_size "$OUT_IMG")")"
    if ! cleanup_snapshot_images; then
      detail "Часть временных snapshot-образов пока не удалена，При выходе и очистке — автоматический повтор"
    fi
  else
    rm -f "${OUT_IMG}" 2>/dev/null || true
    fail_with_output "не удалось сохранить образ" "$(log_tail_text)" "выполнение df -h проверка места на диске，и подтвердить Docker работает нормально"
    exit 1
  fi
else
  warn_user "Не найдено образов для сохранения，Новый сервер попытается pull онлайн"
fi
stage_end "${#IMAGES[@]} образ(ов) · $(human "$(progress_file_size "${OUT_IMG:-/dev/null}")")"

#####################################
# генерация manifest.json  и  restore.sh
#####################################
generate_manifest_and_restore() {
  declare -a MAN_PROJECTS=()
  local key
  for key in "${!COMPOSE_GROUP[@]}"; do
    local proj="${key%%|*}"
    local wdir="${key#*|}"
    local files_json="[]"
    local cfgs_json="[]"
    if [[ -d "${BUNDLE}/compose/${proj}" ]]; then
      mapfile -t FLS < <(find "${BUNDLE}/compose/${proj}" -maxdepth 1 -type f -exec basename {} \; 2>/dev/null | sort || true)
      if ((${#FLS[@]})); then
        files_json="$(json_array_from_lines "${FLS[@]}")"
      fi
    fi
    # Приоритет у разобранного однофайлового конфига；иначе оставить исходное config_files порядок。
    local cfs="${COMPOSE_CFGS[$key]:-}"
    if [[ -f "${BUNDLE}/compose/${proj}/_resolved_config.yml" ]]; then
      if [[ -f "${BUNDLE}/compose/${proj}/_migration_images.yml" ]]; then
        cfgs_json='["_resolved_config.yml","_migration_images.yml"]'
      else
        cfgs_json='["_resolved_config.yml"]'
      fi
    elif [[ -n "$cfs" ]]; then
      mapfile -t CFS_ARR < <(compose_config_files_split "$cfs")
      declare -a cfgs_abs
      cfgs_abs=()
      for c in "${CFS_ARR[@]}"; do
        c="${c#./}"
        [[ -z "$c" ]] && continue
        if [[ "$c" == /* ]]; then cfgs_abs+=("$c"); elif [[ -n "$wdir" ]]; then cfgs_abs+=("${wdir}/${c}"); else cfgs_abs+=("$c"); fi
      done
      if ((${#cfgs_abs[@]})); then
        if [[ -f "${BUNDLE}/compose/${proj}/_migration_images.yml" ]]; then
          cfgs_abs+=("_migration_images.yml")
        fi
        cfgs_json="$(json_array_from_lines "${cfgs_abs[@]}")"
      fi
    fi
    MAN_PROJECTS+=("$(jq -cn --arg name "$proj" --arg working_dir "$wdir" --argjson files "$files_json" --argjson config_files "$cfgs_json" '{name:$name,working_dir:$working_dir,files:$files,config_files:$config_files}')")
  done

  local images_json nets_json projects_json vols_json binds_json runs_json
  # использовать правильный bash синтаксис раскрытия массива，Избегать пустых аргументов из пустого массива
  images_json="$(json_array_from_lines ${IMAGES[@]+"${IMAGES[@]}"})"
  runs_json="$(json_array_from_lines ${RUNS[@]+"${RUNS[@]}"})"
  mapfile -t NETWORK_FILES < <(find "${BUNDLE}/networks" -maxdepth 1 -type f -name '*.json' -print 2>/dev/null | sort || true)
  if ((${#NETWORK_FILES[@]})); then
    nets_json="$(jq -s . "${NETWORK_FILES[@]}")"
  else
    nets_json='[]'
  fi

  if ((${#MAN_PROJECTS[@]})); then
    projects_json="$(printf '%s\n' "${MAN_PROJECTS[@]}" | jq -cs .)"
  else
    projects_json='[]'
  fi
  if ((${#MAN_VOL[@]})); then
    vols_json="$(printf '%s\n' "${MAN_VOL[@]}" | jq -cs .)"
  else
    vols_json='[]'
  fi
  if ((${#MAN_BIND[@]})); then
    binds_json="$(printf '%s\n' "${MAN_BIND[@]}" | jq -cs .)"
  else
    binds_json='[]'
  fi

  jq -n \
    --arg created_at "$STAMP" \
    --arg script_version "$SCRIPT_VERSION" \
    --argjson images "$images_json" \
    --argjson networks "$nets_json" \
    --argjson projects "$projects_json" \
    --argjson volumes "$vols_json" \
    --argjson binds "$binds_json" \
    --argjson runs "$runs_json" \
    '{created_at:$created_at,script_version:$script_version,images:$images,networks:$networks,projects:$projects,volumes:$volumes,binds:$binds,runs:$runs}' \
    >"${BUNDLE}/manifest.json"

  write_bundle_restore_script "${BUNDLE}/restore.sh"

  cat >"${BUNDLE}/README.txt" <<README
Docker пакет миграции
время создания：${STAMP}

способ восстановления：
1. На новом сервере та же копия docker_migrate_perfect.sh，выбор 2，Затем вставьте ссылку для загрузки； или 
2. после ручной распаковки этого пакета，выполнять в каталоге пакета：bash restore.sh
README
}

stage_begin 6 7 "зашифрованная упаковка"
generate_manifest_and_restore
# план миграции：На новом сервере префлайт перед загрузкой по этому（порт、диск、CPU тип и т.д.）。
if ! plan_build "$BUNDLE" "${IMAGES_TOTAL_BYTES:-0}" >"${BUNDLE}/plan.json"; then
  rm -f "${BUNDLE}/plan.json"
  warn_user "Не удалось сформировать план миграции，Новый сервер пропустит префлайт миграции"
fi
run_with_activity "вычислить контрольную сумму файла" generate_bundle_checksums "$BUNDLE"

#####################################
# Потоковое сжатие и шифрование в один файл
#####################################
BUNDLE_BASENAME="docker_migrate_${STAMP}_${RID}"
SINGLE_TAR_PATH="${BUNDLE_ROOT}/${BUNDLE_BASENAME}.tar.gz"
BUNDLE_SECRET="$(openssl rand -hex 64)" || {
  error_user "Не удалось сгенерировать ключ шифрования пакета миграции" "подтвердите openssl может работать нормально"
  exit 1
}
BUNDLE_IV="$(openssl rand -hex 16)" || {
  error_user "Не удалось зашифровать пакет миграции IV" "подтвердите openssl может работать нормально"
  exit 1
}
valid_hex_length "$BUNDLE_SECRET" 128 && valid_hex_length "$BUNDLE_IV" 32 || {
  error_user "OpenSSL Возвращён недействительный случайный ключ" "подтвердите openssl может работать нормально"
  exit 1
}
BUNDLE_ENCRYPTION_KEY="$(bundle_secret_encryption_key "$BUNDLE_SECRET")"
BUNDLE_MAC_KEY="$(bundle_secret_mac_key "$BUNDLE_SECRET")"
ENCRYPTED_TAR_PATH="${SINGLE_TAR_PATH}.enc"
ENCRYPTED_PARTIAL_PATH="${ENCRYPTED_TAR_PATH}.partial.$$"
# Максимальный размер шифрованного пакета примерно равен размеру открытого каталога（Слои образа обычно уже сжаты）。
bundle_plain_bytes="$(du -sk "$BUNDLE" 2>/dev/null | awk '{ printf "%.0f\n", $1 * 1024 }')"
# Итоговый .enc пишется на BUNDLE_ROOT; исходные данные для tar лежат в WORKDIR/${RID}.
if ! ensure_free_space "$BUNDLE_ROOT" "${bundle_plain_bytes:-0}" "создать зашифрованный пакет миграции"; then
  exit 1
fi
mkdir -p "$BUNDLE_ROOT" || exit 1
PACK_COUNT_FILE="${ENCRYPTED_PARTIAL_PATH}.count"
if ! BUNDLE_DIGESTS="$(DM_PROGRESS_HINT="идёт сжатие，При большом объёме данных — несколько минут" \
  run_with_progress "сжать и зашифровать" "count:${PACK_COUNT_FILE}" "${bundle_plain_bytes:-0}" \
  bundle_pack_encrypt_directory \
  "$WORKDIR" "$RID" "$ENCRYPTED_PARTIAL_PATH" \
  "$BUNDLE_ENCRYPTION_KEY" "$BUNDLE_MAC_KEY" "$BUNDLE_IV" "$PACK_COUNT_FILE")"; then
  rm -f "$PACK_COUNT_FILE"
  fail_with_output "Сбой сжатия или шифрования пакета миграции" "$(log_tail_text)" "выполнение df -h проверьте место на диске и повторите"
  exit 1
fi
rm -f "$PACK_COUNT_FILE"
IFS=$'\t' read -r BUNDLE_SHA256 BUNDLE_HMAC BUNDLE_DIGEST_EXTRA <<<"$BUNDLE_DIGESTS"
if [[ -n "$BUNDLE_DIGEST_EXTRA" ]] || ! valid_sha256 "$BUNDLE_SHA256" ||
  ! valid_sha256 "$BUNDLE_HMAC"; then
  error_user "Не удалось сформировать digest зашифрованного пакета миграции"
  exit 1
fi
if ! mv "$ENCRYPTED_PARTIAL_PATH" "$ENCRYPTED_TAR_PATH"; then
  error_user "Не удалось сохранить зашифрованный пакет миграции" "выполнение df -h проверьте место на диске и повторите"
  exit 1
fi
# План миграции шифруется отдельно，В том же случайном каталоге, что и пакет миграции，Новый сервер вычисляет адрес из той же ссылки。
PLAN_NAME="${BUNDLE_BASENAME}.plan"
PLAN_PATH="${BUNDLE_ROOT}/${PLAN_NAME}"
if [[ -f "${BUNDLE}/plan.json" ]] && ! plan_encrypt "${BUNDLE}/plan.json" "$PLAN_PATH" \
  "$BUNDLE_ENCRYPTION_KEY" "$BUNDLE_MAC_KEY" "$BUNDLE_IV"; then
  rm -f "$PLAN_PATH"
  warn_user "Сбой шифрования плана миграции，Новый сервер пропустит префлайт миграции"
fi
[[ -f "$PLAN_PATH" ]] || PLAN_PATH=""
# Весь открытый каталог уже в шифрованном пакете：удалить немедленно，Освободить диск и меньше держать данные в открытом виде。
rm -rf "$BUNDLE" 2>/dev/null || detail "Каталог миграции в открытом виде пока не удалён，При выходе — повторная очистка：$BUNDLE"
TRANSFER_NAME="${BUNDLE_BASENAME}.tar.gz.enc"
TRANSFER_PATH="$ENCRYPTED_TAR_PATH"
TRANSFER_FRAGMENT="#sha256=${BUNDLE_SHA256}&enc=${BUNDLE_ENCRYPTION_SCHEME}&secret=${BUNDLE_SECRET}&iv=${BUNDLE_IV}&mac=${BUNDLE_HMAC}"
BUNDLE_ENCRYPTION_KEY=""
BUNDLE_MAC_KEY=""
BUNDLE_SECRET=""
SOURCE_PACKAGE_READY=1
# Сразу помечаем сохранение .enc: при сбое записи .meta нельзя удалять уже готовый пакет.
PRESERVE_PACKAGE=1
stage_end "$(human "$(progress_file_size "$TRANSFER_PATH")")"
