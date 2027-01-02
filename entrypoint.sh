#!/bin/sh
set -u

log() { echo "[$(date +'%H:%M:%S')] $*"; }

MIHOMO_DIR=/etc/mihomo
APP_DIR="$MIHOMO_DIR/remnasub"
# state.conf belongs to the container; profiles/ contains independently editable subscriptions.
STATE="$APP_DIR/state.conf"
PROFILES_DIR="$APP_DIR/profiles"
LEGACY_PROFILE="$APP_DIR/profile.conf"
PROFILE=
SOURCE=
META=
ERROR_FILE=
RUNTIME_DIR=/dev/shm/remnasub
NETWORK_SIGNATURE_FILE="$RUNTIME_DIR/network.signature"
NETWORK_INFO_FILE="$RUNTIME_DIR/network.info"
NETWORK_SYSCTL_ORIGINAL_FILE="$RUNTIME_DIR/sysctl.original"
CHECKS_DIR="$RUNTIME_DIR/checks"
CORE_LOG="$RUNTIME_DIR/core.log"
CORE_FIFO="$RUNTIME_DIR/core.fifo"
CORE_STATUS="$RUNTIME_DIR/core.status"
JOBS_DIR="$RUNTIME_DIR/jobs"
STATUS_DIR="$RUNTIME_DIR/status"
ERRORS_DIR="$RUNTIME_DIR/errors"
EVENT_LOG="$RUNTIME_DIR/events.log"
UI_STATUS="$RUNTIME_DIR/ui.status"
UI_REQUEST="$RUNTIME_DIR/ui.request"
FINAL="$RUNTIME_DIR/config.yaml"
UI_DIR="$MIHOMO_DIR/ui"
WEB_ROOT=/www
WEBROOT=/dev/shm/web
HTTPD_CONF="$RUNTIME_DIR/httpd.conf"

BASIC_AUTH_HASH_DEFAULT='$1$mihomors$BipEGg3TOdgaQSFfGtisO1'
BASIC_AUTH="${BASIC_AUTH:-on}"
BASIC_AUTH_USER="${BASIC_AUTH_USER:-admin}"
BASIC_AUTH_HASH="${BASIC_AUTH_HASH:-$BASIC_AUTH_HASH_DEFAULT}"

# Восстановление из копии меняет каталог профилей целиком: старый
# переименовывается в profiles.old, на его место встаёт готовый новый, затем
# state.conf. Если контейнер выключили посередине, до замены каталога
# возвращается старый набор, после неё новый доводится до конца.
finish_interrupted_restore() {
  if [ -d "$PROFILES_DIR.old" ]; then
    if [ -d "$PROFILES_DIR" ]; then
      [ ! -f "$STATE.restore" ] || mv "$STATE.restore" "$STATE" || return 0
      rm -rf "$PROFILES_DIR.old"
      log "interrupted backup restore completed"
    else
      mv "$PROFILES_DIR.old" "$PROFILES_DIR" || return 0
      log "interrupted backup restore undone, the previous subscriptions are back"
    fi
  fi
  rm -rf "$PROFILES_DIR.new"
  rm -f "$STATE.restore"
}
finish_interrupted_restore

mkdir -p "$APP_DIR" "$PROFILES_DIR" "$RUNTIME_DIR" "$JOBS_DIR" "$STATUS_DIR" "$ERRORS_DIR" "$CHECKS_DIR"

# Фоновые циклы — подшеллы PID 1, и $$ у них у всех равен 1. Временные файлы
# с таким суффиксом у supervisor, воркера и таймера совпадали, поэтому каждый
# цикл при старте берёт свой настоящий PID: встроенный read открывает
# /proc/self от имени самого подшелла, без форка.
SELF_PID=$$
adopt_self_pid() {
  self_pid_value=
  if [ -r /proc/self/stat ]; then
    read -r self_pid_value self_pid_rest < /proc/self/stat 2>/dev/null || self_pid_value=
  fi
  case "$self_pid_value" in ''|*[!0-9]*) SELF_PID=$$ ;; *) SELF_PID=$self_pid_value ;; esac
}

# Начало фонового цикла $1. Если его предшественник погиб посреди работы, после
# него остались временные файлы с его PID: сборка держит до десятка копий
# подписки, панель — архив до 32 МиБ, и всё это в памяти роутера, где повтору
# их уже не хватит места. Сначала снимаются его дочерние процессы (wget, mihomo
# -t): они пережили его и пишут в эти же файлы. PID предшественника — в <цикл>.pid.
start_loop() {
  adopt_self_pid
  loop_pid_file="$RUNTIME_DIR/$1.pid"
  loop_old=
  [ ! -f "$loop_pid_file" ] || read -r loop_old < "$loop_pid_file" || true
  case "$loop_old" in
    ''|*[!0-9]*|"$SELF_PID") ;;
    *)
      pkill -9 -f "($RUNTIME_DIR|$APP_DIR|$PROFILES_DIR)/[^ ]*[.]$loop_old([.]| |\$)" 2>/dev/null || true
      state_lock
      for loop_dir in "$RUNTIME_DIR" "$JOBS_DIR" "$STATUS_DIR" "$ERRORS_DIR" "$CHECKS_DIR" "$APP_DIR" "$PROFILES_DIR"; do
        for loop_file in "$loop_dir"/*."$loop_old" "$loop_dir"/*."$loop_old".*; do
          [ ! -f "$loop_file" ] || rm -f "$loop_file"
        done
      done
      state_unlock
      ;;
  esac
  printf '%s\n' "$SELF_PID" > "$loop_pid_file" 2>/dev/null || true
}

# publish FILE — stdin в файл целиком или никак: прежний остаётся, если для нового
# не хватило места. Запись идёт через cat: awk из busybox и группа команд, у
# которой удалась последняя, о нехватке места не сообщают.
publish() {
  cat > "$1.tmp.$SELF_PID" && mv "$1.tmp.$SELF_PID" "$1" && return 0
  rm -f "$1.tmp.$SELF_PID"
  return 1
}

# whole FILE КОМАНДА… — вывод команды в файл целиком. Код возврата — её, а если
# не хватило места — NO_SPACE. Команда выполняется в подшелле.
NO_SPACE=28
whole() {
  whole_file="$1"
  shift
  (set -o pipefail; "$@" | { cat > "$whole_file" || exit "$NO_SPACE"; })
}

PERSIST_CHANGED=0
persist_file_if_changed() {
  persist_candidate="$1"
  persist_destination="$2"
  PERSIST_CHANGED=0
  if [ -f "$persist_destination" ] && cmp -s "$persist_candidate" "$persist_destination"; then
    rm -f "$persist_candidate"
    return 0
  fi
  persist_tmp="$persist_destination.tmp.$SELF_PID"
  if ! cp "$persist_candidate" "$persist_tmp"; then
    rm -f "$persist_candidate" "$persist_tmp"
    return 1
  fi
  chmod 600 "$persist_tmp" 2>/dev/null || true
  if ! mv "$persist_tmp" "$persist_destination"; then
    rm -f "$persist_candidate" "$persist_tmp"
    return 1
  fi
  rm -f "$persist_candidate"
  PERSIST_CHANGED=1
}

# Та же блокировка, что в _remna.sh: веб-панель меняет под ней подписки, фоновые
# циклы — ставят то, что для этих подписок собрали. Её держит открытый файл,
# поэтому ядро снимает её само, если процесс умер, и не раньше. Файл создаётся
# здесь: открыть готовый можно и при заполненной памяти.
STATE_LOCK="$RUNTIME_DIR/state.flock"
: >> "$STATE_LOCK"
state_lock() { exec 9>> "$STATE_LOCK"; flock 9; }
state_unlock() { exec 9>&-; }

# Remove interrupted atomic-write leftovers from older or terminated processes.
rm -f \
  "$STATE".tmp.* \
  "$PROFILES_DIR"/p-*.conf.tmp.* \
  "$PROFILES_DIR"/p-*.source.yaml.tmp.* \
  "$PROFILES_DIR"/p-*.source.meta.tmp.* \
  2>/dev/null || true

valid_number() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

# Значение ключа из KEY=VALUE-файла в CONF_VALUE. Только встроенный read:
# фоновые циклы читают так статусы и метаданные каждые несколько секунд.
conf_get() {
  CONF_VALUE=
  [ -f "$1" ] || return 1
  while IFS= read -r conf_line || [ -n "$conf_line" ]; do
    case "$conf_line" in "$2="*) CONF_VALUE=${conf_line#*=}; return 0 ;; esac
  done < "$1"
  return 1
}

valid_profile_id() {
  case "${1:-}" in
    p-*) ;;
    *) return 1 ;;
  esac
  case "${1#p-}" in
    ''|*[!0-9A-Za-z_-]*) return 1 ;;
    *) return 0 ;;
  esac
}

# SOURCE — последний ответ провайдера, принятый Mihomo: он лежит на накопителе,
# и после перезапуска конфиг собирается из него. RECEIVED — ответ новее, который
# ещё не принят или отклонён: он живёт в памяти и рабочий не заменяет. Рядом
# записано, на какой запрос он пришёл, см. drop_foreign_answer.
# SOURCE_PREVIOUS — прошлый принятый, на случай отката.
set_profile_paths() {
  PROFILE="$PROFILES_DIR/$1.conf"
  SOURCE="$PROFILES_DIR/$1.source.yaml"
  META="$PROFILES_DIR/$1.source.meta"
  ERROR_FILE="$ERRORS_DIR/$1.txt"
  RECEIVED="$RUNTIME_DIR/$1.source.received.yaml"
  RECEIVED_REQUEST="$RUNTIME_DIR/$1.source.received.request"
  ACCEPTED_REQUEST="$RUNTIME_DIR/$1.source.accepted.request"
  SOURCE_PREVIOUS="$RUNTIME_DIR/$1.source.previous.yaml"
  FINAL="$RUNTIME_DIR/$1.config.yaml"
  FINAL_PREVIOUS="$RUNTIME_DIR/$1.config.previous.yaml"
  FINAL_FAILED="$RUNTIME_DIR/$1.config.failed.yaml"
}

# Всё, что осталось от удалённого профиля вне его .conf. Идентификатор уже
# проверен, точка после него отделяет p-1 от p-1-1.
forget_profile_files() {
  rm -f "$PROFILES_DIR/$1.source.yaml" "$PROFILES_DIR/$1.source.meta" \
    "$RUNTIME_DIR/$1".*.yaml "$RUNTIME_DIR/$1".*.request "$ERRORS_DIR/$1.txt" \
    "$STATUS_DIR/$1.conf" "$STATUS_DIR/$1.version" "$STATUS_DIR/$1.denied" "$STATUS_DIR/$1.attempt"
}

set_profile_context() {
  context_profile_id="$1"
  valid_profile_id "$context_profile_id" || return 1
  [ -f "$PROFILES_DIR/$context_profile_id.conf" ] || return 1
  ACTIVE_PROFILE_ID="$context_profile_id"
  set_profile_paths "$context_profile_id"
}

event_log() {
  event_level="$1"
  event_profile="$2"
  shift 2
  event_message=$(printf '%s' "$*" | tr '\r\n' '  ' | head -c 2048)
  event_line="[$(date +'%Y-%m-%d %H:%M:%S')] [$event_level] [$event_profile] $event_message"
  printf '%s\n' "$event_line" >> "$EVENT_LOG"
  log "[$event_level][$event_profile] $event_message"
  event_size=$(wc -c < "$EVENT_LOG" 2>/dev/null || printf '0')
  valid_number "$event_size" || event_size=0
  if [ "$event_size" -gt 262144 ]; then
    tail -n 300 "$EVENT_LOG" > "$EVENT_LOG.tmp.$SELF_PID" 2>/dev/null && mv "$EVENT_LOG.tmp.$SELF_PID" "$EVENT_LOG"
  fi
}

write_profile_status() {
  status_id="$1"
  status_state="$2"
  status_stage="$3"
  status_action="$4"
  status_started="$5"
  status_finished="$6"
  status_http_code="$7"
  status_http_line="$8"
  status_bytes="$9"
  shift 9
  status_message="$1"
  status_validation="$2"
  umask 077
  publish "$STATUS_DIR/$status_id.conf" <<EOF
STATE=$status_state
STAGE=$status_stage
ACTION=$status_action
STARTED_EPOCH=$status_started
FINISHED_EPOCH=$status_finished
HTTP_STATUS=$status_http_code
HTTP_STATUS_LINE_B64=$(b64_encode "$status_http_line")
BYTES=$status_bytes
MESSAGE_B64=$(b64_encode "$status_message")
VALIDATION_B64=$(b64_encode "$status_validation")
EOF
}

queue_profile_job_runtime() {
  queue_id="$1"
  queue_action="$2"
  queue_reason="${3:-scheduled}"
  valid_profile_id "$queue_id" || return 1
  [ -f "$PROFILES_DIR/$queue_id.conf" ] || return 1
  case "$queue_action" in fetch|rebuild) ;; *) return 1 ;; esac
  queue_file="$JOBS_DIR/$queue_id.request"
  existing_action=$(awk -F= '$1 == "ACTION" { print $2; exit }' "$queue_file" 2>/dev/null || true)
  [ "$existing_action" != fetch ] || queue_action=fetch
  umask 077
  publish "$queue_file" <<EOF
ACTION=$queue_action
REQUESTED_EPOCH=$(date +%s)
REASON_B64=$(b64_encode "$queue_reason")
EOF
}

first_profile_id() {
  for profile_file_path in "$PROFILES_DIR"/p-*.conf; do
    [ -f "$profile_file_path" ] || continue
    profile_file_id=${profile_file_path##*/}
    profile_file_id=${profile_file_id%.conf}
    [ "$profile_file_id" = p-default ] && continue
    valid_profile_id "$profile_file_id" || continue
    printf '%s' "$profile_file_id"
    return 0
  done
  return 1
}

new_profile_id() {
  profile_id_base="p-$(date +%s)"
  profile_id_candidate=$profile_id_base
  profile_id_suffix=1
  while [ -e "$PROFILES_DIR/$profile_id_candidate.conf" ]; do
    profile_id_candidate="$profile_id_base-$profile_id_suffix"
    profile_id_suffix=$((profile_id_suffix + 1))
  done
  printf '%s' "$profile_id_candidate"
}

ensure_profile_name() {
  profile_name_file="$1"
  grep -q '^NAME_B64=' "$profile_name_file" 2>/dev/null && return 0
  profile_name_b64=$(printf '%s' 'Новая подписка' | openssl base64 -A 2>/dev/null)
  printf '\nNAME_B64=%s\n' "$profile_name_b64" >> "$profile_name_file"
}

create_empty_profile() {
  profile_create_id="$1"
  profile_create_path="$PROFILES_DIR/$profile_create_id.conf"
  profile_create_name=$(printf '%s' 'Новая подписка' | openssl base64 -A 2>/dev/null)
  umask 077
  cat > "$profile_create_path" <<EOF
PROFILE_VERSION=2
NAME_B64=$profile_create_name
SUB_URL_B64=
SUB_HEADERS_B64=
LOCAL_OVERRIDE_ENABLED=0
LOCAL_OVERRIDE_B64=
LOCAL_FIND_PROCESS_MODE=inherit
LOCAL_LOG_LEVEL=inherit
LOCAL_IPV6=inherit
LOCAL_STORE_SELECTED=inherit
LOCAL_STORE_FAKE_IP=inherit
LOCAL_SNIFFER_MODE=inherit
SUB_USE_PROVIDER_TITLE=1
SUB_USE_PROVIDER_INTERVAL=1
SUB_REFRESH_SECONDS=3600
SUB_TIMEOUT_SECONDS=30
SUB_INSECURE_TLS=0
EOF
  chmod 600 "$profile_create_path" 2>/dev/null || true
}

# Обе перезаписи state.conf ниже вызываются только из initialize_storage, то
# есть до старта httpd, поэтому с CGI они не конкурируют и блокировка из
# _remna.sh здесь не нужна. Фоновые циклы состояние только читают, а запись
# всегда атомарна (tmp + mv), так что читатель видит либо старый файл целиком,
# либо новый.
replace_state_active_profile() {
  replacement_id="$1"
  [ -f "$STATE" ] || return 0
  replacement_tmp="$RUNTIME_DIR/state-active.$SELF_PID"
  whole "$replacement_tmp" awk -F= -v id="$replacement_id" '
    BEGIN { replaced=0 }
    $1 == "ACTIVE_PROFILE_ID" { print "ACTIVE_PROFILE_ID=" id; replaced=1; next }
    { print }
    END { if (!replaced) print "ACTIVE_PROFILE_ID=" id }
  ' "$STATE" || { rm -f "$replacement_tmp"; return 1; }
  persist_file_if_changed "$replacement_tmp" "$STATE"
}

disable_state_runtime() {
  [ -f "$STATE" ] || return 0
  runtime_tmp="$RUNTIME_DIR/state-runtime.$SELF_PID"
  whole "$runtime_tmp" awk -F= '
    BEGIN { replaced=0 }
    $1 == "RUN_ENABLED" { print "RUN_ENABLED=0"; replaced=1; next }
    { print }
    END { if (!replaced) print "RUN_ENABLED=0" }
  ' "$STATE" || { rm -f "$runtime_tmp"; return 1; }
  persist_file_if_changed "$runtime_tmp" "$STATE"
}

move_profile_bundle() {
  old_profile_id="$1" new_profile_id_value="$2"
  [ -f "$PROFILES_DIR/$old_profile_id.conf" ] || return 1
  mv "$PROFILES_DIR/$old_profile_id.conf" "$PROFILES_DIR/$new_profile_id_value.conf"
  for profile_suffix in source.yaml source.meta; do
    [ -e "$PROFILES_DIR/$old_profile_id.$profile_suffix" ] || continue
    mv "$PROFILES_DIR/$old_profile_id.$profile_suffix" "$PROFILES_DIR/$new_profile_id_value.$profile_suffix"
  done
  [ ! -e "$ERRORS_DIR/$old_profile_id.txt" ] || mv "$ERRORS_DIR/$old_profile_id.txt" "$ERRORS_DIR/$new_profile_id_value.txt"
  [ ! -e "$RUNTIME_DIR/$old_profile_id.config.yaml" ] || mv "$RUNTIME_DIR/$old_profile_id.config.yaml" "$RUNTIME_DIR/$new_profile_id_value.config.yaml"
  [ ! -e "$RUNTIME_DIR/$old_profile_id.config.previous.yaml" ] || mv "$RUNTIME_DIR/$old_profile_id.config.previous.yaml" "$RUNTIME_DIR/$new_profile_id_value.config.previous.yaml"
  ensure_profile_name "$PROFILES_DIR/$new_profile_id_value.conf"
}

migrate_profile_storage() {
  if [ -f "$PROFILES_DIR/p-default.conf" ]; then
    migrated_id=$(new_profile_id)
    move_profile_bundle p-default "$migrated_id"
    current_active=$(awk -F= '$1 == "ACTIVE_PROFILE_ID" { print $2; exit }' "$STATE" 2>/dev/null || true)
    [ "$current_active" != p-default ] || replace_state_active_profile "$migrated_id"
    log "profile p-default migrated to $migrated_id"
  fi

  if ! first_profile_id >/dev/null 2>&1 && [ -f "$LEGACY_PROFILE" ]; then
    migrated_id=$(new_profile_id)
    mv "$LEGACY_PROFILE" "$PROFILES_DIR/$migrated_id.conf"
    ensure_profile_name "$PROFILES_DIR/$migrated_id.conf"
    replace_state_active_profile "$migrated_id"
    log "legacy profile migrated to $migrated_id"
  fi
}

seed_state() {
  initial_profile_id="$1"
  [ -f "$STATE" ] && return 0
  # Свой x-hwid у каждой установки: с общим значением все роутеры одного
  # пользователя выглядели для провайдера одним устройством. Установки,
  # сделанные раньше, ключа не имеют и остаются на прежнем общем значении:
  # смена x-hwid заняла бы у провайдера ещё одно место в лимите устройств.
  seed_hwid=RouterOS-$(openssl rand -hex 8 2>/dev/null || true)
  [ "${#seed_hwid}" -eq 25 ] || seed_hwid=RouterOS-Solomon
  cat > "$STATE" <<EOF
STATE_VERSION=5
ACTIVE_PROFILE_ID=$initial_profile_id
DEFAULT_HWID=$seed_hwid
RUN_ENABLED=0
GLOBAL_HEADERS_B64=
LISTENER_MODE=auto
REDIR_PORT=12345
TPROXY_PORT=12346
MIHOMO_FIND_PROCESS_MODE=off
MIHOMO_LOG_LEVEL=warning
MIHOMO_IPV6=0
MIHOMO_STORE_SELECTED=1
MIHOMO_STORE_FAKE_IP=0
MIHOMO_SNIFFER_OVERRIDE=0
MIHOMO_SNIFFER_ENABLE=0
MIHOMO_SNIFFER_FORCE_DNS_MAPPING=0
MIHOMO_SNIFFER_PARSE_PURE_IP=0
MIHOMO_SNIFFER_OVERRIDE_DESTINATION=0
MIHOMO_SNIFFER_QUIC_PORTS_B64=
MIHOMO_SNIFFER_TLS_PORTS_B64=
MIHOMO_SNIFFER_HTTP_PORTS_B64=ODAKODA4MC04ODgw
MIHOMO_SNIFFER_HTTP_OVERRIDE_DESTINATION=1
MIHOMO_SNIFFER_FORCE_DOMAIN_B64=
MIHOMO_SNIFFER_SKIP_DOMAIN_B64=
MIHOMO_SNIFFER_SKIP_SRC_ADDRESS_B64=
MIHOMO_SNIFFER_SKIP_DST_ADDRESS_B64=
EXTERNAL_UI_PRESET=zashboard-cdn
EXTERNAL_UI_URL_B64=
EXTERNAL_UI_SECRET_B64=
NETWORK_DISABLE_IPV6=1
NETWORK_QDISC=fq_codel
NETWORK_DISABLE_MULTICAST=1
NETWORK_CT_ESTABLISHED=86400
NETWORK_CT_SYN_SENT=5
NETWORK_CT_SYN_RECV=5
NETWORK_CT_FIN_WAIT=10
NETWORK_CT_CLOSE_WAIT=10
NETWORK_CT_LAST_ACK=10
NETWORK_CT_TIME_WAIT=10
NETWORK_CT_CLOSE=10
NETWORK_CT_UNACKNOWLEDGED=300
NETWORK_CT_UDP_STREAM=180
NETWORK_TCP_NOTSENT_LOWAT=131072
NETWORK_TCP_SLOW_START_AFTER_IDLE=0
NETWORK_TCP_MTU_PROBING=1
NETWORK_TCP_FIN_TIMEOUT=30
NETWORK_TCP_CONGESTION=system
NETWORK_TCP_BUFFER_MAX=system
EOF
  chmod 600 "$STATE" 2>/dev/null || true
}

initialize_storage() {
  migrate_profile_storage
  initial_profile_created=0
  initial_profile_id=$(first_profile_id 2>/dev/null || true)
  if [ -z "$initial_profile_id" ]; then
    initial_profile_id=$(new_profile_id)
    create_empty_profile "$initial_profile_id"
    initial_profile_created=1
    log "created initial profile $initial_profile_id"
  fi
  ensure_profile_name "$PROFILES_DIR/$initial_profile_id.conf"
  seed_state "$initial_profile_id"
  configured_active=$(awk -F= '$1 == "ACTIVE_PROFILE_ID" { print $2; exit }' "$STATE" 2>/dev/null || true)
  if ! valid_profile_id "$configured_active" || [ ! -f "$PROFILES_DIR/$configured_active.conf" ]; then
    replace_state_active_profile "$initial_profile_id"
  fi
  [ "$initial_profile_created" = 0 ] || disable_state_runtime
}

initialize_storage

# TCP-тюнинг: system значит «не трогать», то есть вернуть значение ядра,
# с которым стартовал контейнер. Проверки те же, что в CGI.
normalize_tcp_tuning() {
  case "$NETWORK_TCP_NOTSENT_LOWAT" in
    system) ;;
    *) valid_number "$NETWORK_TCP_NOTSENT_LOWAT" && [ "$NETWORK_TCP_NOTSENT_LOWAT" -ge 4096 ] && [ "$NETWORK_TCP_NOTSENT_LOWAT" -le 67108864 ] || NETWORK_TCP_NOTSENT_LOWAT=131072 ;;
  esac
  case "$NETWORK_TCP_SLOW_START_AFTER_IDLE" in system|0|1) ;; *) NETWORK_TCP_SLOW_START_AFTER_IDLE=0 ;; esac
  case "$NETWORK_TCP_MTU_PROBING" in system|0|1|2) ;; *) NETWORK_TCP_MTU_PROBING=1 ;; esac
  case "$NETWORK_TCP_FIN_TIMEOUT" in
    system) ;;
    *) valid_number "$NETWORK_TCP_FIN_TIMEOUT" && [ "$NETWORK_TCP_FIN_TIMEOUT" -ge 5 ] && [ "$NETWORK_TCP_FIN_TIMEOUT" -le 120 ] || NETWORK_TCP_FIN_TIMEOUT=30 ;;
  esac
  case "$NETWORK_TCP_CONGESTION" in ''|*[!a-z0-9_]*) NETWORK_TCP_CONGESTION=system ;; esac
  case "$NETWORK_TCP_BUFFER_MAX" in system|1048576|2097152|4194304|8388608|16777216) ;; *) NETWORK_TCP_BUFFER_MAX=system ;; esac
}

# Фоновые циклы зовут load_state каждые пару секунд, поэтому здесь нет ни
# одного форка: только встроенный read и подстановки.
load_state() {
  ACTIVE_PROFILE_ID=
  RUN_ENABLED=0
  SETTINGS_REV=0
  GLOBAL_HEADERS_B64=
  DEFAULT_HWID=RouterOS-Solomon
  LISTENER_MODE=auto
  REDIR_PORT=12345 TPROXY_PORT=12346
  MIHOMO_FIND_PROCESS_MODE=off MIHOMO_LOG_LEVEL=warning MIHOMO_IPV6=0
  MIHOMO_STORE_SELECTED=1 MIHOMO_STORE_FAKE_IP=0
  MIHOMO_MODE=source GLOBAL_OVERRIDE_B64=
  INBOUND_STRIP_SOCKS=1 INBOUND_STRIP_HTTP=1 INBOUND_STRIP_MIXED=1
  LOCAL_SOCKS_ENABLED=0 LOCAL_SOCKS_PORT=1080 LOCAL_SOCKS_USER_B64= LOCAL_SOCKS_PASS_B64=
  LOCAL_HTTP_ENABLED=0 LOCAL_HTTP_PORT=1081 LOCAL_HTTP_USER_B64= LOCAL_HTTP_PASS_B64=
  MIHOMO_SNIFFER_MODE=source MIHOMO_SNIFFER_OVERRIDE=0 MIHOMO_SNIFFER_ENABLE=0
  MIHOMO_SNIFFER_FORCE_DNS_MAPPING=0 MIHOMO_SNIFFER_PARSE_PURE_IP=0 MIHOMO_SNIFFER_OVERRIDE_DESTINATION=0
  MIHOMO_SNIFFER_QUIC_PORTS_B64= MIHOMO_SNIFFER_TLS_PORTS_B64= MIHOMO_SNIFFER_HTTP_PORTS_B64=ODAKODA4MC04ODgw
  MIHOMO_SNIFFER_HTTP_OVERRIDE_DESTINATION=1 MIHOMO_SNIFFER_FORCE_DOMAIN_B64=
  MIHOMO_SNIFFER_SKIP_DOMAIN_B64= MIHOMO_SNIFFER_SKIP_SRC_ADDRESS_B64= MIHOMO_SNIFFER_SKIP_DST_ADDRESS_B64=
  EXTERNAL_UI_PRESET=zashboard-cdn EXTERNAL_UI_URL_B64= EXTERNAL_UI_SECRET_B64=
  NETWORK_DISABLE_IPV6=1 NETWORK_QDISC=fq_codel NETWORK_DISABLE_MULTICAST=1
  NETWORK_CT_ESTABLISHED=86400 NETWORK_CT_SYN_SENT=5 NETWORK_CT_SYN_RECV=5
  NETWORK_CT_FIN_WAIT=10 NETWORK_CT_CLOSE_WAIT=10 NETWORK_CT_LAST_ACK=10
  NETWORK_CT_TIME_WAIT=10 NETWORK_CT_CLOSE=10 NETWORK_CT_UNACKNOWLEDGED=300
  NETWORK_CT_UDP_STREAM=180
  NETWORK_TCP_NOTSENT_LOWAT=131072 NETWORK_TCP_SLOW_START_AFTER_IDLE=0 NETWORK_TCP_MTU_PROBING=1
  NETWORK_TCP_FIN_TIMEOUT=30 NETWORK_TCP_CONGESTION=system NETWORK_TCP_BUFFER_MAX=system
  # Строка режется вручную, а не через IFS='=': read с таким IFS съедает
  # одиночный '=' в конце значения, а это padding base64 (он появляется,
  # когда длина исходной строки даёт остаток 2 при делении на 3). Потеря
  # padding приводит к тому, что openssl молча декодирует неполный результат.
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in *=*) ;; *) continue ;; esac
    key=${line%%=*}
    value=${line#*=}
    case "$key" in
      ACTIVE_PROFILE_ID|RUN_ENABLED|SETTINGS_REV|GLOBAL_HEADERS_B64|DEFAULT_HWID|GLOBAL_OVERRIDE_B64|MIHOMO_MODE|LISTENER_MODE|REDIR_PORT|TPROXY_PORT|MIHOMO_FIND_PROCESS_MODE|MIHOMO_LOG_LEVEL|MIHOMO_IPV6|MIHOMO_STORE_SELECTED|MIHOMO_STORE_FAKE_IP|MIHOMO_SNIFFER_MODE|MIHOMO_SNIFFER_OVERRIDE|MIHOMO_SNIFFER_ENABLE|MIHOMO_SNIFFER_FORCE_DNS_MAPPING|MIHOMO_SNIFFER_PARSE_PURE_IP|MIHOMO_SNIFFER_OVERRIDE_DESTINATION|MIHOMO_SNIFFER_QUIC_PORTS_B64|MIHOMO_SNIFFER_TLS_PORTS_B64|MIHOMO_SNIFFER_HTTP_PORTS_B64|MIHOMO_SNIFFER_HTTP_OVERRIDE_DESTINATION|MIHOMO_SNIFFER_FORCE_DOMAIN_B64|MIHOMO_SNIFFER_SKIP_DOMAIN_B64|MIHOMO_SNIFFER_SKIP_SRC_ADDRESS_B64|MIHOMO_SNIFFER_SKIP_DST_ADDRESS_B64|EXTERNAL_UI_PRESET|EXTERNAL_UI_URL_B64|EXTERNAL_UI_SECRET_B64|NETWORK_DISABLE_IPV6|NETWORK_QDISC|NETWORK_DISABLE_MULTICAST|NETWORK_CT_ESTABLISHED|NETWORK_CT_SYN_SENT|NETWORK_CT_SYN_RECV|NETWORK_CT_FIN_WAIT|NETWORK_CT_CLOSE_WAIT|NETWORK_CT_LAST_ACK|NETWORK_CT_TIME_WAIT|NETWORK_CT_CLOSE|NETWORK_CT_UNACKNOWLEDGED|NETWORK_CT_UDP_STREAM|INBOUND_STRIP_SOCKS|INBOUND_STRIP_HTTP|INBOUND_STRIP_MIXED|LOCAL_SOCKS_ENABLED|LOCAL_SOCKS_PORT|LOCAL_SOCKS_USER_B64|LOCAL_SOCKS_PASS_B64|LOCAL_HTTP_ENABLED|LOCAL_HTTP_PORT|LOCAL_HTTP_USER_B64|LOCAL_HTTP_PASS_B64|NETWORK_TCP_NOTSENT_LOWAT|NETWORK_TCP_SLOW_START_AFTER_IDLE|NETWORK_TCP_MTU_PROBING|NETWORK_TCP_FIN_TIMEOUT|NETWORK_TCP_CONGESTION|NETWORK_TCP_BUFFER_MAX)
        export "$key=$value"
        ;;
    esac
  done < "$STATE"
  case "$RUN_ENABLED" in 0|1) ;; *) RUN_ENABLED=0 ;; esac
  valid_number "$SETTINGS_REV" || SETTINGS_REV=0
  case "$DEFAULT_HWID" in ''|*[!A-Za-z0-9._-]*) DEFAULT_HWID=RouterOS-Solomon ;; esac
  [ "${#DEFAULT_HWID}" -le 64 ] || DEFAULT_HWID=RouterOS-Solomon
  case "$NETWORK_DISABLE_IPV6" in 0|1) ;; *) NETWORK_DISABLE_IPV6=1 ;; esac
  case "$NETWORK_DISABLE_MULTICAST" in 0|1) ;; *) NETWORK_DISABLE_MULTICAST=1 ;; esac
  case "$NETWORK_QDISC" in fq_codel|cake|codel|sfq|pfifo|bfifo|system) ;; *) NETWORK_QDISC=fq_codel ;; esac
  case "$MIHOMO_FIND_PROCESS_MODE" in off|strict|always) ;; *) MIHOMO_FIND_PROCESS_MODE=off ;; esac
  case "$MIHOMO_LOG_LEVEL" in silent|error|warning|info|debug) ;; *) MIHOMO_LOG_LEVEL=warning ;; esac
  case "$MIHOMO_MODE" in source|rule|global|direct) ;; *) MIHOMO_MODE=source ;; esac
  # Вырезание входов из подписки включено по умолчанию: контейнер — шлюз, а
  # не персональный прокси, и лишний слушающий порт в LAN тут не нужен.
  case "$INBOUND_STRIP_SOCKS" in 0) ;; *) INBOUND_STRIP_SOCKS=1 ;; esac
  case "$INBOUND_STRIP_HTTP" in 0) ;; *) INBOUND_STRIP_HTTP=1 ;; esac
  case "$INBOUND_STRIP_MIXED" in 0) ;; *) INBOUND_STRIP_MIXED=1 ;; esac
  case "$LOCAL_SOCKS_ENABLED" in 1) ;; *) LOCAL_SOCKS_ENABLED=0 ;; esac
  case "$LOCAL_HTTP_ENABLED" in 1) ;; *) LOCAL_HTTP_ENABLED=0 ;; esac
  valid_number "$LOCAL_SOCKS_PORT" && [ "$LOCAL_SOCKS_PORT" -ge 1 ] && [ "$LOCAL_SOCKS_PORT" -le 65535 ] || LOCAL_SOCKS_PORT=1080
  valid_number "$LOCAL_HTTP_PORT" && [ "$LOCAL_HTTP_PORT" -ge 1 ] && [ "$LOCAL_HTTP_PORT" -le 65535 ] || LOCAL_HTTP_PORT=1081
  # Два входа на одном порту ядро не поднимет, поэтому спорную пару гасим
  # целиком, а не молча оставляем один из них.
  if [ "$LOCAL_SOCKS_ENABLED" = 1 ] && [ "$LOCAL_HTTP_ENABLED" = 1 ] && [ "$LOCAL_SOCKS_PORT" = "$LOCAL_HTTP_PORT" ]; then
    LOCAL_SOCKS_ENABLED=0 LOCAL_HTTP_ENABLED=0
  fi
  case "$MIHOMO_IPV6:$MIHOMO_STORE_SELECTED:$MIHOMO_STORE_FAKE_IP" in [01]:[01]:[01]) ;; *) MIHOMO_IPV6=0 MIHOMO_STORE_SELECTED=1 MIHOMO_STORE_FAKE_IP=0 ;; esac
  case "$MIHOMO_SNIFFER_OVERRIDE:$MIHOMO_SNIFFER_ENABLE:$MIHOMO_SNIFFER_FORCE_DNS_MAPPING:$MIHOMO_SNIFFER_PARSE_PURE_IP:$MIHOMO_SNIFFER_OVERRIDE_DESTINATION:$MIHOMO_SNIFFER_HTTP_OVERRIDE_DESTINATION" in
    [01]:[01]:[01]:[01]:[01]:[01]) ;;
    *) MIHOMO_SNIFFER_OVERRIDE=0 MIHOMO_SNIFFER_ENABLE=0 MIHOMO_SNIFFER_FORCE_DNS_MAPPING=0 MIHOMO_SNIFFER_PARSE_PURE_IP=0 MIHOMO_SNIFFER_OVERRIDE_DESTINATION=0 MIHOMO_SNIFFER_HTTP_OVERRIDE_DESTINATION=1 ;;
  esac
  valid_number "$NETWORK_CT_ESTABLISHED" || NETWORK_CT_ESTABLISHED=86400
  valid_number "$NETWORK_CT_SYN_SENT" || NETWORK_CT_SYN_SENT=5
  valid_number "$NETWORK_CT_SYN_RECV" || NETWORK_CT_SYN_RECV=5
  valid_number "$NETWORK_CT_FIN_WAIT" || NETWORK_CT_FIN_WAIT=10
  valid_number "$NETWORK_CT_CLOSE_WAIT" || NETWORK_CT_CLOSE_WAIT=10
  valid_number "$NETWORK_CT_LAST_ACK" || NETWORK_CT_LAST_ACK=10
  valid_number "$NETWORK_CT_TIME_WAIT" || NETWORK_CT_TIME_WAIT=10
  valid_number "$NETWORK_CT_CLOSE" || NETWORK_CT_CLOSE=10
  valid_number "$NETWORK_CT_UNACKNOWLEDGED" || NETWORK_CT_UNACKNOWLEDGED=300
  valid_number "$NETWORK_CT_UDP_STREAM" || NETWORK_CT_UDP_STREAM=180
  normalize_tcp_tuning
  if ! valid_profile_id "$ACTIVE_PROFILE_ID" || [ ! -f "$PROFILES_DIR/$ACTIVE_PROFILE_ID.conf" ]; then
    ACTIVE_PROFILE_ID=$(first_profile_id 2>/dev/null || true)
  fi
  set_profile_paths "$ACTIVE_PROFILE_ID"
}

setup_auth() {
  : > "$HTTPD_CONF" || return 1
  chmod 600 "$HTTPD_CONF" 2>/dev/null || true
  if [ "$BASIC_AUTH" != "off" ]; then
    printf '/:%s:%s\n' "$BASIC_AUTH_USER" "$BASIC_AUTH_HASH" >> "$HTTPD_CONF"
    log "web basic auth enabled for '$BASIC_AUTH_USER'"
  else
    log "WARNING: web basic auth is disabled"
  fi
}

build_webroot() {
  mount -o remount,exec /dev/shm 2>/dev/null || true
  rm -rf "$WEBROOT"
  mkdir -p "$WEBROOT/cgi-bin" "$WEBROOT/assets"
  # В webroot попадают только сами эндпоинты. _remna.sh сорсится по
  # абсолютному пути из /www, поэтому под cgi-bin ему делать нечего: httpd
  # пытается исполнить всё, что там лежит.
  for file in remna-profile remna-status remna-config remna-refresh remna-check remna-backup gen-hash remna-age-keygen; do
    cp "$WEB_ROOT/cgi-bin/$file" "$WEBROOT/cgi-bin/$file"
    chmod 0755 "$WEBROOT/cgi-bin/$file" 2>/dev/null || true
  done
  cp "$WEB_ROOT/index.html" "$WEBROOT/index.html"
  cp "$WEB_ROOT/assets/remna.css" "$WEBROOT/assets/remna.css"
  cp "$WEB_ROOT/assets/favicon.svg" "$WEBROOT/assets/favicon.svg"
  mkdir -p "$WEBROOT/assets/js"
  cp "$WEB_ROOT"/assets/js/*.js "$WEBROOT/assets/js/"
}

b64_decode_file() {
  value="$1"
  [ -n "$value" ] || return 0
  printf '%s' "$value" | openssl base64 -d -A 2>/dev/null
}

b64_encode() {
  printf '%s' "${1:-}" | openssl base64 -A 2>/dev/null
}

# Первая строка mihomo -v. В образах -upx каждый запуск ядра распаковывает его
# целиком, поэтому ответ лежит в tmpfs и спрашивается заново, только если файл
# ядра новее (обновление из дашборда).
core_version() {
  core_version_cache="$RUNTIME_DIR/core.version"
  if [ ! -s "$core_version_cache" ] || [ "$(command -v mihomo)" -nt "$core_version_cache" ]; then
    mihomo -v 2>/dev/null | head -n1 > "$core_version_cache.tmp"
    # время самого файла ядра: часы роутера до ответа NTP могут отставать
    touch -r "$(command -v mihomo)" "$core_version_cache.tmp" 2>/dev/null
    mv "$core_version_cache.tmp" "$core_version_cache" 2>/dev/null
  fi
  cat "$core_version_cache" 2>/dev/null
}

# Имя в первом поле зависит от сборки: «Mihomo» у MetaCubeX, «mihomo-proxy-ros» у нас.
default_mihomo_user_agent() {
  version=$(core_version | awk 'NR == 1 && $2 == "Meta" { print $3; exit }')
  [ -n "$version" ] || version=1.19.29
  printf 'clash.meta/%s' "$version"
}

effective_global_headers() {
  default_ua=$(default_mihomo_user_agent)
  b64_decode_file "$GLOBAL_HEADERS_B64" | awk -v default_ua="$default_ua" -v default_hwid="$DEFAULT_HWID" '
    BEGIN {
      count = 5
      order[1] = "x-hwid"
      order[2] = "x-device-os"
      order[3] = "x-ver-os"
      order[4] = "x-device-model"
      order[5] = "user-agent"
      fallback["x-hwid"] = default_hwid
      fallback["x-device-os"] = "RouterOS"
      fallback["x-ver-os"] = "7.23.3"
      fallback["x-device-model"] = "MikroTik RB5009UG+S+IN"
      fallback["user-agent"] = default_ua
    }
    {
      line = $0
      sub(/\r$/, "", line)
      if (line ~ /^[[:space:]]*$/) next
      # Строка, начинающаяся с решётки, выключена пользователем: значение
      # хранится вместе с остальными, чтобы вернуть его галочкой, но в
      # запрос она не попадает.
      off = 0
      if (sub(/^[[:space:]]*#/, "", line)) off = 1
      separator = index(line, ":")
      if (separator < 2) next
      key = substr(line, 1, separator - 1)
      value = substr(line, separator + 1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
      normalized = tolower(key)
      if (normalized in fallback) {
        supplied[normalized] = value
        seen[normalized] = 1
        disabled[normalized] = off
      } else if (key ~ /^[A-Za-z0-9-]+$/ && !off) {
        custom[++custom_count] = key ": " value
      }
    }
    END {
      for (i = 1; i <= count; i++) {
        key = order[i]
        # Снятая галочка убирает обязательный заголовок совсем: иначе он
        # ушёл бы со значением по умолчанию и выключить его было бы нельзя.
        if (disabled[key]) continue
        value = seen[key] && supplied[key] != "" ? supplied[key] : fallback[key]
        if (key == "user-agent" && value == "Mihomo-RemnaSub-RoS/1") value = fallback[key]
        print key ": " value
      }
      for (i = 1; i <= custom_count; i++) print custom[i]
    }
  '
}

effective_request_headers() {
  # Без временных файлов: обрезанный отправил бы запрос без x-hwid, и провайдер
  # счёл бы устройство чужим. Строка без двоеточия отделяет общие от своих.
  {
    effective_global_headers
    echo '----'
    [ "$LOCAL_OVERRIDE_ENABLED" != 1 ] || b64_decode_file "$SUB_HEADERS_B64"
  } | awk '
    function trim(value) {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
      return value
    }
    function add(line, local, separator, key, value, normalized) {
      sub(/\r$/, "", line)
      if (line ~ /^[[:space:]]*$/) return
      separator = index(line, ":")
      if (separator < 2) return
      key = trim(substr(line, 1, separator - 1))
      value = trim(substr(line, separator + 1))
      if (key !~ /^[A-Za-z0-9-]+$/) return
      normalized = tolower(key)
      if (local && value == "" && normalized ~ /^(x-hwid|x-device-os|x-ver-os|x-device-model|user-agent)$/) return
      if (!(normalized in position)) {
        position[normalized] = ++count
        order[count] = normalized
      }
      names[normalized] = key
      values[normalized] = value
    }
    $0 == "----" { own = 1; next }
    { add($0, own) }
    END {
      for (i = 1; i <= count; i++) {
        normalized = order[i]
        print names[normalized] ": " values[normalized]
      }
    }
  '
}

external_ui_preset_url() {
  case "$1" in
    zashboard) printf '%s' 'https://github.com/Zephyruso/zashboard/releases/latest/download/dist.zip' ;;
    zashboard-cdn) printf '%s' 'https://github.com/Zephyruso/zashboard/releases/latest/download/dist-cdn-fonts.zip' ;;
    metacubexd) printf '%s' 'https://github.com/MetaCubeX/metacubexd/archive/refs/heads/gh-pages.zip' ;;
    yacd-meta) printf '%s' 'https://github.com/MetaCubeX/Yacd-meta/archive/refs/heads/gh-pages.zip' ;;
    *) return 1 ;;
  esac
}

effective_external_ui_url() {
  case "$EXTERNAL_UI_PRESET" in
    custom) b64_decode_file "$EXTERNAL_UI_URL_B64" ;;
    *) external_ui_preset_url "$EXTERNAL_UI_PRESET" ;;
  esac
}

yaml_single_quote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"
}

load_profile() {
  SUB_URL_B64= SUB_HEADERS_B64= LOCAL_OVERRIDE_B64=
  LOCAL_OVERRIDE_ENABLED=missing
  LOCAL_FIND_PROCESS_MODE=inherit LOCAL_LOG_LEVEL=inherit LOCAL_IPV6=inherit
  LOCAL_STORE_SELECTED=inherit LOCAL_STORE_FAKE_IP=inherit LOCAL_SNIFFER_MODE=inherit
  LOCAL_MODE=inherit
  SUB_USE_PROVIDER_TITLE=1 SUB_USE_PROVIDER_INTERVAL=1
  SUB_REFRESH_SECONDS=3600 SUB_TIMEOUT_SECONDS=30 SUB_INSECURE_TLS=0
  SUB_AGE_KEY_B64=
  BUILD_REV=0
  # profile.conf is generated by our CGI and contains only KEY=VALUE lines.
  # Разбор такой же, как в load_state: сохраняем хвостовой '=' base64.
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in *=*) ;; *) continue ;; esac
    key=${line%%=*}
    value=${line#*=}
    case "$key" in
      SUB_URL_B64|SUB_HEADERS_B64|LOCAL_OVERRIDE_ENABLED|LOCAL_OVERRIDE_B64|LOCAL_MODE|LOCAL_FIND_PROCESS_MODE|LOCAL_LOG_LEVEL|LOCAL_IPV6|LOCAL_STORE_SELECTED|LOCAL_STORE_FAKE_IP|LOCAL_SNIFFER_MODE|SUB_USE_PROVIDER_TITLE|SUB_USE_PROVIDER_INTERVAL|SUB_REFRESH_SECONDS|SUB_TIMEOUT_SECONDS|SUB_INSECURE_TLS|SUB_AGE_KEY_B64|BUILD_REV)
        export "$key=$value"
        ;;
    esac
  done < "$PROFILE"
  if [ "$LOCAL_OVERRIDE_ENABLED" = missing ]; then
    [ -n "$LOCAL_OVERRIDE_B64" ] && LOCAL_OVERRIDE_ENABLED=1 || LOCAL_OVERRIDE_ENABLED=0
  fi
  normalize_profile_values
}

normalize_profile_values() {
  valid_number "$BUILD_REV" || BUILD_REV=0
  case "$LOCAL_MODE" in inherit|source|rule|global|direct) ;; *) LOCAL_MODE=inherit ;; esac
  case "$LOCAL_OVERRIDE_ENABLED:$SUB_USE_PROVIDER_TITLE:$SUB_USE_PROVIDER_INTERVAL" in [01]:[01]:[01]) ;; *) LOCAL_OVERRIDE_ENABLED=0 SUB_USE_PROVIDER_TITLE=1 SUB_USE_PROVIDER_INTERVAL=1 ;; esac
  case "$LOCAL_FIND_PROCESS_MODE" in inherit|off|strict|always) ;; *) LOCAL_FIND_PROCESS_MODE=inherit ;; esac
  case "$LOCAL_LOG_LEVEL" in inherit|silent|error|warning|info|debug) ;; *) LOCAL_LOG_LEVEL=inherit ;; esac
  case "$LOCAL_IPV6:$LOCAL_STORE_SELECTED:$LOCAL_STORE_FAKE_IP" in inherit:inherit:inherit|inherit:inherit:[01]|inherit:[01]:inherit|inherit:[01]:[01]|[01]:inherit:inherit|[01]:inherit:[01]|[01]:[01]:inherit|[01]:[01]:[01]) ;; *) LOCAL_IPV6=inherit LOCAL_STORE_SELECTED=inherit LOCAL_STORE_FAKE_IP=inherit ;; esac
  case "$LOCAL_SNIFFER_MODE" in inherit|source|disabled) ;; *) LOCAL_SNIFFER_MODE=inherit ;; esac
}

profile_meta_value() {
  conf_get "$META" "$1" || true
  printf '%s' "$CONF_VALUE"
}

# Результат в EFFECTIVE_REFRESH: таймер зовёт это для каждого профиля.
effective_refresh_seconds() {
  EFFECTIVE_REFRESH="$SUB_REFRESH_SECONDS"
  valid_number "$EFFECTIVE_REFRESH" || EFFECTIVE_REFRESH=3600
  [ "$EFFECTIVE_REFRESH" -ge 30 ] && [ "$EFFECTIVE_REFRESH" -le 86400 ] || EFFECTIVE_REFRESH=3600
  if [ "$SUB_USE_PROVIDER_INTERVAL" = 1 ] && conf_get "$META" provider_refresh_seconds; then
    if valid_number "$CONF_VALUE" && [ "$CONF_VALUE" -ge 30 ] && [ "$CONF_VALUE" -le 86400 ]; then
      EFFECTIVE_REFRESH="$CONF_VALUE"
    fi
  fi
}

resolve_listener_mode() {
  case "$LISTENER_MODE" in
    auto) grep -q '^nf_tables ' /proc/modules 2>/dev/null && ROUTE_MODE=redir-tproxy || ROUTE_MODE=redir-tun ;;
    redir-tun) ROUTE_MODE=redir-tun ;;
    redir-tproxy|tproxy)
      if grep -q '^nf_tables ' /proc/modules 2>/dev/null; then ROUTE_MODE="$LISTENER_MODE"; else ROUTE_MODE=redir-tun; fi
      ;;
    *) ROUTE_MODE=redir-tun ;;
  esac
}

# Первая строка рабочего конфига говорит, из чего он собран: версии общих
# настроек и настроек профиля, ответ провайдера, режим и порты перехвата.
# Правила перехвата ставятся по ней, а не по текущим настройкам: конфиг,
# собранный до их смены, слушает прежние порты.
write_config_stamp() {
  resolve_listener_mode
  printf '# remnasub settings=%s.%s source=%s mode=%s redir=%s tproxy=%s core=%s\n' \
    "$SETTINGS_REV" "$BUILD_REV" "$(file_sha256 "$1" | cut -c1-16)" "$ROUTE_MODE" "$REDIR_PORT" "$TPROXY_PORT" \
    "$(printf '%s|%s|%s|%s' "$ROUTE_MODE" "$REDIR_PORT" "$TPROXY_PORT" "$EXTERNAL_UI_SECRET_B64" |
      { sha256sum 2>/dev/null || openssl dgst -sha256 -r 2>/dev/null; } | cut -c1-16)"
}

read_config_stamp() {
  STAMP_SETTINGS= STAMP_SOURCE= STAMP_MODE= STAMP_REDIR= STAMP_TPROXY= STAMP_CORE=
  [ -s "$1" ] && read -r stamp_line < "$1" || return 1
  case "$stamp_line" in '# remnasub settings='*) ;; *) return 1 ;; esac
  for stamp_item in ${stamp_line#??remnasub }; do
    case "$stamp_item" in
      settings=*) STAMP_SETTINGS=${stamp_item#*=} ;;
      source=*) STAMP_SOURCE=${stamp_item#*=} ;;
      mode=*) STAMP_MODE=${stamp_item#*=} ;;
      redir=*) STAMP_REDIR=${stamp_item#*=} ;;
      tproxy=*) STAMP_TPROXY=${stamp_item#*=} ;;
      core=*) STAMP_CORE=${stamp_item#*=} ;;
    esac
  done
}

# Рабочий конфиг собран из текущих настроек. Состояние и профиль загружены.
final_is_current() {
  read_config_stamp "$FINAL" && [ "$STAMP_SETTINGS" = "$SETTINGS_REV.$BUILD_REV" ]
}

use_final_route() {
  resolve_listener_mode
  read_config_stamp "$FINAL" || return 0
  ROUTE_MODE=$STAMP_MODE REDIR_PORT=$STAMP_REDIR TPROXY_PORT=$STAMP_TPROXY
}

have_source() { [ -s "$RECEIVED" ] || [ -s "$SOURCE" ]; }

resolve_network_interface() {
  default_iface=$(ip -4 route show default 2>/dev/null | awk '
    { for (i = 1; i <= NF; i++) if ($i == "dev" && (i + 1) <= NF) { print $(i + 1); exit } }
  ')
  if [ -n "$default_iface" ] && ip link show dev "$default_iface" >/dev/null 2>&1; then
    case "$default_iface" in lo|Meta|hs5t*) ;; *) printf '%s' "$default_iface"; return 0 ;; esac
  fi
  ip -o link show up | awk -F': ' '/link\/ether/ {
    gsub(/@.*$/, "", $2)
    if ($2 != "lo" && $2 != "Meta" && $2 !~ /^hs5t/) { print $2; exit }
  }'
}

# Подпись собирается в переменную, а не печатается: вызов через $(...) стоил
# бы форк каждые две секунды.
network_signature() {
  NETWORK_SIGNATURE="$NETWORK_DISABLE_IPV6|$NETWORK_QDISC|$NETWORK_DISABLE_MULTICAST|$NETWORK_CT_ESTABLISHED|$NETWORK_CT_SYN_SENT|$NETWORK_CT_SYN_RECV|$NETWORK_CT_FIN_WAIT|$NETWORK_CT_CLOSE_WAIT|$NETWORK_CT_LAST_ACK|$NETWORK_CT_TIME_WAIT|$NETWORK_CT_CLOSE|$NETWORK_CT_UNACKNOWLEDGED|$NETWORK_CT_UDP_STREAM|$NETWORK_TCP_NOTSENT_LOWAT|$NETWORK_TCP_SLOW_START_AFTER_IDLE|$NETWORK_TCP_MTU_PROBING|$NETWORK_TCP_FIN_TIMEOUT|$NETWORK_TCP_CONGESTION|$NETWORK_TCP_BUFFER_MAX"
}

apply_network_settings() {
  reset_forwarding=${1:-0}
  route_iface=$(resolve_network_interface)
  [ -n "$route_iface" ] || { log "network setup failed: no active Ethernet interface"; return 1; }
  log "network interface: $route_iface"
  NETWORK_INTERFACE="$route_iface" \
  NETWORK_RESET_IPV4_FORWARDING="$reset_forwarding" \
  NETWORK_DISABLE_IPV6="$NETWORK_DISABLE_IPV6" \
  NETWORK_QDISC="$NETWORK_QDISC" \
  NETWORK_DISABLE_MULTICAST="$NETWORK_DISABLE_MULTICAST" \
  NETWORK_CT_ESTABLISHED="$NETWORK_CT_ESTABLISHED" \
  NETWORK_CT_SYN_SENT="$NETWORK_CT_SYN_SENT" \
  NETWORK_CT_SYN_RECV="$NETWORK_CT_SYN_RECV" \
  NETWORK_CT_FIN_WAIT="$NETWORK_CT_FIN_WAIT" \
  NETWORK_CT_CLOSE_WAIT="$NETWORK_CT_CLOSE_WAIT" \
  NETWORK_CT_LAST_ACK="$NETWORK_CT_LAST_ACK" \
  NETWORK_CT_TIME_WAIT="$NETWORK_CT_TIME_WAIT" \
  NETWORK_CT_CLOSE="$NETWORK_CT_CLOSE" \
  NETWORK_CT_UNACKNOWLEDGED="$NETWORK_CT_UNACKNOWLEDGED" \
  NETWORK_CT_UDP_STREAM="$NETWORK_CT_UDP_STREAM" \
  NETWORK_TCP_NOTSENT_LOWAT="$NETWORK_TCP_NOTSENT_LOWAT" \
  NETWORK_TCP_SLOW_START_AFTER_IDLE="$NETWORK_TCP_SLOW_START_AFTER_IDLE" \
  NETWORK_TCP_MTU_PROBING="$NETWORK_TCP_MTU_PROBING" \
  NETWORK_TCP_FIN_TIMEOUT="$NETWORK_TCP_FIN_TIMEOUT" \
  NETWORK_TCP_CONGESTION="$NETWORK_TCP_CONGESTION" \
  NETWORK_TCP_BUFFER_MAX="$NETWORK_TCP_BUFFER_MAX" \
  NETWORK_INFO_FILE="$NETWORK_INFO_FILE" \
  NETWORK_SYSCTL_ORIGINAL_FILE="$NETWORK_SYSCTL_ORIGINAL_FILE" \
    sh "$MIHOMO_DIR/scripts/10-network-alpine.sh"
}

route_cleanup() {
  nft delete table inet mihomo 2>/dev/null || true
  nft delete table inet mihomo_forward 2>/dev/null || true
  while iptables -t nat -D PREROUTING -j MIHOMO_PREROUTING 2>/dev/null; do :; done
  iptables -t nat -F MIHOMO_PREROUTING 2>/dev/null || true
  iptables -t nat -X MIHOMO_PREROUTING 2>/dev/null || true
  while iptables -D FORWARD -j MIHOMO_FORWARD 2>/dev/null; do :; done
  iptables -F MIHOMO_FORWARD 2>/dev/null || true
  iptables -X MIHOMO_FORWARD 2>/dev/null || true
  while ip rule del fwmark 1 table 100 2>/dev/null; do :; done
  for pref in 10000 10001 10002 10003 10004 10005; do
    while ip rule del pref "$pref" 2>/dev/null; do :; done
  done
  ip route flush table 100 2>/dev/null || true
  ip route flush table 110 2>/dev/null || true
  sysctl -w net.ipv4.ip_forward=0 >/dev/null 2>&1 || true
}

gateway_probe_cleanup() {
  if command -v nft >/dev/null 2>&1; then
    nft delete table inet mihomo_gateway 2>/dev/null || true
  fi
  if command -v iptables >/dev/null 2>&1; then
    while iptables -D INPUT -j MIHOMO_GATEWAY_INPUT 2>/dev/null; do :; done
    iptables -F MIHOMO_GATEWAY_INPUT 2>/dev/null || true
    iptables -X MIHOMO_GATEWAY_INPUT 2>/dev/null || true
  fi
}

gateway_probe_block() {
  [ "$GATEWAY_PROBE_BLOCKED" = 1 ] && return 0
  gateway_iface=$(resolve_network_interface)
  [ -n "$gateway_iface" ] || { log "WARNING: ICMP gateway probe could not resolve the RouterOS interface"; return 1; }
  gateway_probe_cleanup
  if grep -q '^nf_tables ' /proc/modules 2>/dev/null; then
    nft add table inet mihomo_gateway || return 1
    nft add chain inet mihomo_gateway input "{ type filter hook input priority filter; policy accept; }" || { gateway_probe_cleanup; return 1; }
    nft add rule inet mihomo_gateway input iifname "$gateway_iface" ip protocol icmp icmp type echo-request drop || { gateway_probe_cleanup; return 1; }
  else
    iptables -N MIHOMO_GATEWAY_INPUT || return 1
    iptables -I INPUT 1 -j MIHOMO_GATEWAY_INPUT || { gateway_probe_cleanup; return 1; }
    iptables -A MIHOMO_GATEWAY_INPUT -i "$gateway_iface" -p icmp --icmp-type echo-request -j DROP || { gateway_probe_cleanup; return 1; }
  fi
  GATEWAY_PROBE_BLOCKED=1
  event_log INFO system "ICMP gateway probe blocked until Mihomo is running"
}

gateway_probe_allow() {
  [ "$GATEWAY_PROBE_BLOCKED" = 0 ] && return 0
  gateway_probe_cleanup
  GATEWAY_PROBE_BLOCKED=0
  event_log INFO system "ICMP gateway probe enabled: Mihomo is running"
}

route_pre_start() {
  route_iface=$(resolve_network_interface)
  [ -n "$route_iface" ] || return 1
  case "$ROUTE_MODE" in
    tproxy) ROUTE_IFACE="$route_iface" TPROXY_PORT="$TPROXY_PORT" sh "$MIHOMO_DIR/scripts/20-nft-tproxy-tcp-udp.sh" ;;
    redir-tproxy) ROUTE_IFACE="$route_iface" REDIR_PORT="$REDIR_PORT" TPROXY_PORT="$TPROXY_PORT" sh "$MIHOMO_DIR/scripts/21-nft-redir-tcp-tproxy-udp.sh.disabled" ;;
  esac
}

route_post_start() {
  route_iface=$(resolve_network_interface)
  [ -n "$route_iface" ] || return 1
  case "$ROUTE_MODE" in
    redir-tun)
      if grep -q '^nf_tables ' /proc/modules 2>/dev/null; then
        ROUTE_IFACE="$route_iface" REDIR_PORT="$REDIR_PORT" sh "$MIHOMO_DIR/scripts-post/20-nft-redir-tcp-tun-udp.sh.disabled"
      else
        ROUTE_IFACE="$route_iface" REDIR_PORT="$REDIR_PORT" sh "$MIHOMO_DIR/scripts-post/22-iptables-redir-tcp-tun-udp.sh"
      fi
      ;;
  esac
}

# Маршрут в TUN пропадает вместе с устройством, а оно создаётся заново при
# перезапуске ядра из дашборда: PID при этом тот же, и supervisor его не видит.
watch_tun_route() {
  while sleep 3 && kill -0 "$1" 2>/dev/null; do
    [ -z "$(ip route show table 110 2>/dev/null)" ] || continue
    ip route replace default via 100.64.0.1 dev Meta table 110 2>/dev/null &&
      event_log INFO system "TUN Meta was created anew, the UDP route is restored"
  done
}

normalize_response_headers() {
  response_log="$1"
  response_headers="$2"
  awk '
    function trim(value) {
      sub(/\r$/, "", value)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
      return value
    }
    /^[[:space:]]*HTTP\/[0-9.]+[[:space:]]+[0-9][0-9][0-9]/ {
      for (key in headers) delete headers[key]
      in_response = 1
      next
    }
    in_response {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      separator = index(line, ":")
      if (separator < 2) next
      key = tolower(trim(substr(line, 1, separator - 1)))
      value = trim(substr(line, separator + 1))
      if (key ~ /^(profile-title|profile-update-interval|subscription-userinfo|profile-web-page-url|support-url|subscription-refill-date|announce|x-hwid-not-supported|x-hwid-max-devices-reached|x-hwid-limit)$/) {
        headers[key] = value
      }
    }
    END {
      order[1] = "profile-title"
      order[2] = "profile-update-interval"
      order[3] = "subscription-userinfo"
      order[4] = "profile-web-page-url"
      order[5] = "support-url"
      order[6] = "subscription-refill-date"
      order[7] = "announce"
      order[8] = "x-hwid-not-supported"
      order[9] = "x-hwid-max-devices-reached"
      order[10] = "x-hwid-limit"
      for (i = 1; i <= 10; i++) if (order[i] in headers) print order[i] "=" headers[order[i]]
    }
  ' "$response_log" > "$response_headers"
}

response_status_line() {
  awk '
    /^[[:space:]]*HTTP\/[0-9.]+[[:space:]]+[0-9][0-9][0-9]/ {
      line=$0
      sub(/^[[:space:]]+/, "", line)
      sub(/\r$/, "", line)
    }
    END { print line }
  ' "$1" 2>/dev/null
}

response_status_trace() {
  awk '
    /^[[:space:]]*HTTP\/[0-9.]+[[:space:]]+[0-9][0-9][0-9]/ {
      line=$0
      sub(/^[[:space:]]+/, "", line)
      sub(/\r$/, "", line)
      if (trace != "") trace=trace " -> "
      trace=trace line
    }
    END { print trace }
  ' "$1" 2>/dev/null
}

response_status_code() {
  printf '%s\n' "$1" | awk '{ print $2; exit }'
}

response_header_value() {
  response_headers="$1"
  response_key="$2"
  awk -F= -v key="$response_key" '$1 == key { sub(/^[^=]*=/, ""); print; exit }' "$response_headers" 2>/dev/null || true
}

decode_provider_text() {
  provider_text="$1"
  case "$provider_text" in
    base64:*)
      encoded_text=${provider_text#base64:}
      if decoded_text=$(printf '%s' "$encoded_text" | openssl base64 -d -A 2>/dev/null); then
        provider_text="$decoded_text"
      else
        provider_text=
      fi
      ;;
  esac
  printf '%s' "$provider_text" | tr -d '\r\n' | head -c 2048
}

# Один и тот же ключ в YAML пишется по-разному: listeners:, "listeners":,
# listeners : — и весь документ может стоять с отступом. Здесь ключи верхнего
# уровня приводятся к виду «ключ:» от начала строки, и дальше их ищут только
# так. Значения не меняются. Без файла читает stdin.
plain_top_keys() {
  awk '
    NR == 1 { sub(/^\357\273\277/, "") }
    { sub(/\r$/, "") }
    !seen && !/^[[:space:]]*(#|$)/ && !/^(---|%)/ { seen = 1; match($0, /^ */); shift = RLENGTH }
    shift && substr($0, 1, shift) ~ /^ *$/ { $0 = substr($0, shift + 1) }
    match($0, /^("[A-Za-z0-9_-]+"|\047[A-Za-z0-9_-]+\047|[A-Za-z0-9_-]+)[[:space:]]*:([[:space:]]|$)/) {
      name = substr($0, 1, RLENGTH)
      rest = substr($0, RLENGTH + 1)
      gsub(/["\047:[:space:]]/, "", name)
      $0 = name ":" (rest == "" ? "" : " " rest)
    }
    { print }
  ' "$@"
}

# Элементы списка верхнего уровня (proxies, listeners) в одном виде, как бы
# они ни были записаны: блоком с любым отступом, строкой [{...}, {...}] или
# вперемешку. Каждый элемент начинается с «  - », остальные его строки сдвинуты
# на столько же; {...} разворачивается в строки «ключ: значение».
# Код возврата отличает пустой список от непонятого: 0 — разобран до конца,
# 3 — запись не распознана, 4 — ключа нет, 5 — файл кончился сразу за ключом.
section_items() {
  awk -v key="$2" '
    function fail() { bad = 1; exit }
    function is_top(line) { return line ~ /^[^][:space:]#{},[-][^:]*:/ }
    function is_end(line) { return line ~ /^(---|\.\.\.)([[:space:]]|$)/ }
    function blank(line) { return line ~ /^[[:space:]]*(#|$)/ }
    function field(   k, v) {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", cur)
      if (cur == "") return
      k = cur; v = ""
      if (match(cur, /^"([^"\\]|\\.)*"[[:space:]]*:/) || match(cur, /^\047[^\047]*\047[[:space:]]*:/)) {
        k = substr(cur, 1, RLENGTH - 1)
        v = substr(cur, RLENGTH + 1)
        if (k ~ /^["\047][A-Za-z0-9_-]+["\047][[:space:]]*$/) gsub(/["\047[:space:]]/, "", k)
      } else if (match(cur, /:([[:space:]]|$)/)) {
        k = substr(cur, 1, RSTART - 1)
        v = substr(cur, RSTART + 1)
      }
      sub(/^[[:space:]]+/, "", v)
      print (fields++ ? "    " : "  - ") k ":" (v == "" ? "" : " " v)
      cur = ""
    }
    function flow_open(level) { base = level; depth = 0; stack = cur = acc = quote = ""; esc = inmap = closed = 0; flow = 1 }
    # Строка flow-записи: base 1 — весь список [...], base 0 — один {...}.
    function feed(line,   n, i, t, tok) {
      sub(/^[[:space:]]+/, "", line)
      if (esc) { sub(/\\$/, "", cur); esc = 0 }
      else if (cur != "") { cur = cur " "; if (quote == "") acc = acc " " }
      gsub(/[][{},"\047#\\]/, "\n&\n", line)
      n = split(line, tok, "\n")
      for (i = 1; i <= n; i++) {
        t = tok[i]
        if (t == "") continue
        if (closed) {
          if (t ~ /^[[:space:]]+$/) continue
          if (t == "#") return
          fail()
        }
        if (quote != "") {
          cur = cur t
          if (esc) esc = 0
          else if (quote == "\"" && t == "\\") esc = 1
          else if (t == quote) { quote = ""; acc = t }
          continue
        }
        if (t == "#" && (acc == "" || acc ~ /[[:space:]]$/)) return
        if (t == "\"" || t == "\047") {
          # Кавычка открывает строку только в начале значения; две одинарные
          # подряд внутри строки — это одна кавычка, строка продолжается.
          if (acc ~ /^[[:space:]]*$/ || acc ~ /:[[:space:]]+$/ || acc ~ /^["\047][[:space:]]*:$/ || (t == "\047" && acc == t)) quote = t
          else acc = acc t
          cur = cur t
          continue
        }
        if (t == "[" || t == "{") {
          if (depth == base && !inmap && t == "{" && cur ~ /^[[:space:]]*$/) { inmap = 1; fields = 0; cur = "" }
          else if (depth >= base) cur = cur t
          stack = stack t; depth++; acc = ""
          continue
        }
        if (t == "]" || t == "}") {
          if (depth < 1 || substr(stack, depth, 1) != (t == "]" ? "[" : "{")) fail()
          stack = substr(stack, 1, --depth)
          acc = ""
          if (depth == base && inmap) { field(); if (!fields) print "  - {}"; inmap = 0; cur = ""; done = 1 }
          else if (depth < base) raw()
          else cur = cur t
          if (depth == 0) closed = 1
          continue
        }
        if (t == ",") {
          acc = ""
          if (inmap && depth == base + 1) field()
          else if (!inmap && depth == base) raw()
          else cur = cur t
          continue
        }
        cur = cur t
        acc = acc t
      }
    }
    function raw() {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", cur)
      if (cur != "" && done) fail()
      if (cur != "") print "  - " cur
      cur = ""; done = 0
    }
    BEGIN { state = "seek" }
    { sub(/\r$/, "") }
    state == "seek" {
      if (index($0, key) != 1) next
      rest = substr($0, length(key) + 1)
      if (rest !~ /^[[:space:]]*:([[:space:]]|$)/) next
      sub(/^[[:space:]]*:[[:space:]]*/, "", rest)
      while (rest ~ /^[&!]/) if (!sub(/^[&!][^[:space:]]*[[:space:]]+/, "", rest)) rest = ""
      state = "value"
      if (blank(rest)) next
      if (rest ~ /^\[/) { state = "flow"; flow_open(1); feed(rest) }
      else if (rest ~ /^(~|null|Null|NULL)[[:space:]]*(#.*)?$/) state = "none"
      else fail()
      next
    }
    state == "flow" && !closed { feed($0); next }
    is_end($0) { ended = 1; exit }
    state != "block" && blank($0) { next }
    is_top($0) { ended = 1; exit }
    state == "value" && /^[[:space:]]*\[/ { state = "flow"; flow_open(1); feed($0); next }
    state == "value" && /^ *-([[:space:]]|$)/ { state = "block"; match($0, /^ */); item_indent = RLENGTH; flow = 0 }
    state != "block" { fail() }
    {
      if (flow && !closed) { feed($0); next }
      if (blank($0)) {
        if (!flow) { line = substr($0, item_indent + 1); sub(/[[:space:]]+$/, "", line); print (line == "" ? "" : "  " line) }
        next
      }
      if (/^ *\t/) fail()
      match($0, /^ */)
      if (RLENGTH == item_indent && substr($0, item_indent + 1) ~ /^-([[:space:]]|$)/) {
        line = substr($0, item_indent + 2)
        flow = 0
        if (line ~ /^[[:space:]]*\{/) { flow_open(0); feed(line); next }
      } else if (RLENGTH <= item_indent || flow) fail()
      print "  " substr($0, item_indent + 1)
    }
    END {
      if (bad || (state == "flow" && !closed) || (state == "block" && flow && !closed)) exit 3
      if (state == "seek") exit 4
      if (state == "value" && !ended) exit 5
    }
  ' "$1"
}

# Общая часть awk-программ, читающих элементы после section_items: item_start —
# начался новый элемент, item_key/item_value — его собственный ключ в этой
# строке (вложенные ключи сюда не попадают).
AWK_ITEM_LINE='
  function scalar(value) {
    if (value ~ /^"/) { sub(/^"/, "", value); sub(/".*$/, "", value) }
    else if (value ~ /^\047/) { sub(/^\047/, "", value); sub(/\047.*$/, "", value) }
    else { sub(/[[:space:]]+#.*$/, "", value); sub(/^#.*$/, "", value); sub(/[[:space:]]+$/, "", value) }
    return value
  }
  function item_line(line,   body) {
    item_start = 0
    item_key = item_value = ""
    if (line ~ /^  -([[:space:]]|$)/) {
      item_start = 1
      match(line, /^  -[[:space:]]*/)
      item_column = RLENGTH
      body = substr(line, RLENGTH + 1)
      if (body == "" || body ~ /^#/) { item_column = -1; return }
    } else {
      if (line ~ /^[[:space:]]*(#|$)/) return
      match(line, /^ */)
      if (item_column < 0) item_column = RLENGTH
      if (RLENGTH != item_column) return
      body = substr(line, RLENGTH + 1)
    }
    if (!match(body, /^["\047]?[A-Za-z0-9_-]+["\047]?[[:space:]]*:([[:space:]]+|$)/)) return
    item_key = substr(body, 1, RLENGTH)
    gsub(/["\047:[:space:]]/, "", item_key)
    item_value = scalar(substr(body, RLENGTH + 1))
  }
'

# Разбор списка proxies: заглушки VLESS с нулевым UUID (так Remnawave отдаёт
# истёкшую, отключённую или ограниченную по HWID подписку, а в имени прокси
# пишет причину), общее число прокси и наличие proxy-providers. Пустым список
# считается, только если он действительно пуст: SOURCE_PROXIES_KNOWN=0 значит,
# что запись не разобрана, и делать выводы об отзыве по ней нельзя. То же с
# провайдерами: SOURCE_HAS_PROVIDERS=0 — их точно нет. Ключ, который мы не
# прочитали (<<, ?, &якорь, !тег, "\x70roxy..."), мог быть и ими.
inspect_source_vless_state() {
  inspect_file="$RUNTIME_DIR/source-plain.$SELF_PID.yaml"
  source_items_file="$RUNTIME_DIR/source-items.$SELF_PID.txt"
  source_state_file="$RUNTIME_DIR/source-vless-state.$SELF_PID.txt"
  source_summary_file="$RUNTIME_DIR/source-summary.$SELF_PID.txt"
  SOURCE_ZERO_VLESS_COUNT=0
  SOURCE_ZERO_VLESS_ENTRIES=
  SOURCE_PROXY_COUNT=0
  SOURCE_PROXIES_KNOWN=0
  SOURCE_HAS_PROVIDERS=1
  whole "$inspect_file" plain_top_keys "${1:-$SOURCE}" || { rm -f "$inspect_file"; return 0; }
  ! whole "$source_items_file" section_items "$inspect_file" proxies 2>/dev/null || SOURCE_PROXIES_KNOWN=1
  awk -v summary="$source_summary_file" "$AWK_ITEM_LINE"'
    function flush(compact) {
      if (!have_item) return
      total++
      compact = tolower(uuid)
      gsub(/-/, "", compact)
      if (tolower(type) == "vless" && length(compact) == 32 && compact ~ /^0+$/) {
        found++
        print (name == "" ? "VLESS #" found : name)
      }
      name = type = uuid = ""
    }
    {
      item_line($0)
      if (item_start) { flush(); have_item = 1 }
      if (item_key == "name") name = item_value
      else if (item_key == "type") type = item_value
      else if (item_key == "uuid") uuid = item_value
    }
    END { flush(); print (total + 0) > summary }
  ' "$source_items_file" > "$source_state_file" 2>/dev/null || SOURCE_PROXIES_KNOWN=0
  if awk '
    /^["\047?&!*<{[]/ { found = 1; exit }
    /^[^][:space:]#{},[-][^:]*:/ {
      in_providers = 0
      if ($0 !~ /^proxy-providers[[:space:]]*:/) next
      in_providers = 1
      sub(/^[^:]*:[[:space:]]*/, "")
      sub(/[[:space:]]*#.*$/, "")
      sub(/[[:space:]]+$/, "")
      if ($0 != "" && $0 != "{}" && $0 != "~" && $0 != "null") { found = 1; exit }
      next
    }
    in_providers && $0 !~ /^[[:space:]]*(#|$)/ { found = 1; exit }
    END { exit found }
  ' "$inspect_file" 2>/dev/null; then SOURCE_HAS_PROVIDERS=0; fi
  SOURCE_ZERO_VLESS_COUNT=$(wc -l < "$source_state_file" | tr -d ' ')
  case "$SOURCE_ZERO_VLESS_COUNT" in ''|*[!0-9]*) SOURCE_ZERO_VLESS_COUNT=0 ;; esac
  SOURCE_ZERO_VLESS_ENTRIES=$(head -n 100 "$source_state_file")
  read -r SOURCE_PROXY_COUNT < "$source_summary_file" 2>/dev/null || SOURCE_PROXIES_KNOWN=0
  valid_number "$SOURCE_PROXY_COUNT" || SOURCE_PROXY_COUNT=0
  rm -f "$inspect_file" "$source_items_file" "$source_state_file" "$source_summary_file"
}

write_source_meta() {
  response_headers="$1"
  source_http_status="$2"
  source_http_line="$3"
  meta_tmp="$RUNTIME_DIR/meta.$ACTIVE_PROFILE_ID.$SELF_PID"
  provider_title=$(decode_provider_text "$(response_header_value "$response_headers" profile-title)")
  provider_interval=$(response_header_value "$response_headers" profile-update-interval)
  case "$provider_interval" in
    ''|*[!0-9]*|????*) provider_refresh= ;;
    *) provider_refresh=$((provider_interval * 3600)) ;;
  esac
  if [ -n "$provider_refresh" ] && { [ "$provider_refresh" -lt 30 ] || [ "$provider_refresh" -gt 86400 ]; }; then
    provider_refresh=
  fi
  subscription_userinfo=$(response_header_value "$response_headers" subscription-userinfo | tr -d '\r\n' | head -c 2048)
  profile_web_page_url=$(response_header_value "$response_headers" profile-web-page-url | tr -d '\r\n' | head -c 2048)
  support_url=$(response_header_value "$response_headers" support-url | tr -d '\r\n' | head -c 2048)
  subscription_refill_date=$(response_header_value "$response_headers" subscription-refill-date | tr -d '\r\n' | head -c 512)
  announce=$(decode_provider_text "$(response_header_value "$response_headers" announce)")
  meta_configuration_valid=pending
  meta_validation_b64=
  if [ "$FETCH_SOURCE_CHANGED" = 0 ] && [ -f "$META" ]; then
    previous_configuration_valid=$(awk -F= '$1 == "configuration_valid" { print $2; exit }' "$META" 2>/dev/null || true)
    case "$previous_configuration_valid" in
      0|1)
        meta_configuration_valid=$previous_configuration_valid
        meta_validation_b64=$(awk -F= '$1 == "validation_b64" { sub(/^[^=]*=/, ""); print; exit }' "$META" 2>/dev/null || true)
        ;;
    esac
  fi
  umask 077
  cat > "$meta_tmp" <<EOF || { rm -f "$meta_tmp"; return 1; }
fetched_at=$(date -Iseconds)
fetched_epoch=$(date +%s)
bytes=$FETCH_BYTES
http_status=$source_http_status
http_status_line_b64=$(b64_encode "$source_http_line")
configuration_valid=$meta_configuration_valid
validation_b64=$meta_validation_b64
provider_title_b64=$(b64_encode "$provider_title")
provider_refresh_seconds=$provider_refresh
subscription_userinfo_b64=$(b64_encode "$subscription_userinfo")
profile_web_page_url_b64=$(b64_encode "$profile_web_page_url")
support_url_b64=$(b64_encode "$support_url")
subscription_refill_date_b64=$(b64_encode "$subscription_refill_date")
announce_b64=$(b64_encode "$announce")
zero_vless_count=$SOURCE_ZERO_VLESS_COUNT
zero_vless_entries_b64=$(b64_encode "$SOURCE_ZERO_VLESS_ENTRIES")
EOF
  persist_file_if_changed "$meta_tmp" "$META"
}

update_source_meta_validation() {
  validation_state="$1"
  validation_text="$2"
  meta_tmp="$RUNTIME_DIR/meta-validation.$ACTIVE_PROFILE_ID.$SELF_PID"
  umask 077
  {
    [ ! -f "$META" ] || awk -F= '$1 != "configuration_valid" && $1 != "validation_b64" { print }' "$META"
    printf 'configuration_valid=%s\n' "$validation_state"
    printf 'validation_b64=%s\n' "$(b64_encode "$validation_text")"
  } | cat > "$meta_tmp" || { rm -f "$meta_tmp"; return 1; }
  persist_file_if_changed "$meta_tmp" "$META"
}

# Remnawave умеет отдавать подписку зашифрованной (Response Rules ->
# responseModifications.encryption). Тело приходит как age в ASCII-armor, а
# приватный ключ хранится в профиле. Расшифровка делается ядром: mihomo несёт
# в себе age и умеет "mihomo age decrypt <secret_key> <in> <out>".
#
# Ключ передаётся аргументом, потому что подкоманда age не читает его из
# окружения: она отрабатывает раньше разбора флагов, до SetGlobalSecretKeys.
# Внутри контейнера это единственный процесс от root, но иметь в виду стоит.
AGE_ARMOR_HEADER='-----BEGIN AGE ENCRYPTED FILE-----'

source_is_encrypted() {
  [ -s "$1" ] || return 1
  read -r decrypt_first_line < "$1" || return 1
  case "$decrypt_first_line" in "$AGE_ARMOR_HEADER"*) return 0 ;; esac
  return 1
}

# Возвращает 0, если файл готов к дальнейшей обработке (расшифрован или и не
# был зашифрован). При ошибке заполняет FETCH_ERROR.
decrypt_source_file() {
  decrypt_target="$1"
  if ! source_is_encrypted "$decrypt_target"; then
    if [ -n "$(b64_decode_file "$SUB_AGE_KEY_B64")" ]; then
      log "subscription is not encrypted, age key is unused"
    fi
    return 0
  fi
  decrypt_key="$(b64_decode_file "$SUB_AGE_KEY_B64")"
  if [ -z "$decrypt_key" ]; then
    FETCH_ERROR="Подписка зашифрована (age), но ключ расшифровки не задан в профиле"
    return 1
  fi
  decrypt_out="$decrypt_target.plain"
  decrypt_log="$RUNTIME_DIR/age-decrypt.$SELF_PID.log"
  rm -f "$decrypt_out"
  if ! mihomo age decrypt "$decrypt_key" "$decrypt_target" "$decrypt_out" > "$decrypt_log" 2>&1; then
    # Подкоманда age завершается через panic(), поэтому причина лежит в первой
    # строке вида "panic: ...", а всё остальное — стек горутины.
    decrypt_detail=$(sed -n 's/^panic: //p' "$decrypt_log" 2>/dev/null | head -n 1 | head -c 200)
    FETCH_ERROR="Не удалось расшифровать подписку: проверьте, что ключ соответствует публичному ключу в правиле панели"
    [ -z "$decrypt_detail" ] || FETCH_ERROR="$FETCH_ERROR ($decrypt_detail)"
    rm -f "$decrypt_out" "$decrypt_log"
    return 1
  fi
  rm -f "$decrypt_log"
  if [ ! -s "$decrypt_out" ]; then
    FETCH_ERROR="Расшифрованная подписка пуста"
    rm -f "$decrypt_out"
    return 1
  fi
  mv "$decrypt_out" "$decrypt_target" || {
    FETCH_ERROR="Расшифрованную подписку не удалось сохранить"
    rm -f "$decrypt_out"
    return 1
  }
  FETCH_DECRYPTED=1
  return 0
}

# Загрузка и проверка длятся до нескольких минут, а подписку за это время могут
# восстановить из копии, удалить или дать ей другой адрес. Поэтому всё, что
# задание пишет о подписке, оно пишет между claim_job и release_job: claim_job
# берёт блокировку и сверяет, что подписка всё та же. Если нет, задание
# бросается целиком (JOB_LOST=1), вместе с отказами и ошибками. Блокировку
# нельзя держать во время загрузки, mihomo -t и перезагрузки ядра.
# profiles.rev меняет remna-backup перед заменой подписок.
PROFILES_REV_FILE="$RUNTIME_DIR/profiles.rev"
JOB_ID= JOB_REV= JOB_REQUEST= JOB_HELD=0 JOB_LOST=0
read_profiles_rev() {
  PROFILES_REV=
  [ ! -f "$PROFILES_REV_FILE" ] || read -r PROFILES_REV < "$PROFILES_REV_FILE" || true
}

# Всё, от чего зависит ответ провайдера. Состояние и профиль загружены.
job_request() {
  printf '%s|%s|%s|%s' "$SUB_URL_B64" "$(effective_request_headers)" "$SUB_INSECURE_TLS" "$SUB_AGE_KEY_B64" |
    { sha256sum 2>/dev/null || openssl dgst -sha256 -r 2>/dev/null; } | cut -c1-16
}

# Ответ, который ещё не принят, годится, только пока подписка запрашивает то же
# самое: после смены адреса или заголовков это ответ на чужой запрос, и собирать
# из него нельзя. Последний принятый (SOURCE) остаётся в работе и тогда.
# Вызывается под блокировкой, состояние и профиль загружены.
drop_foreign_answer() {
  [ -e "$RECEIVED" ] || return 0
  read_received_request
  [ "$RECEIVED_FOR" != "$(job_request)" ] || return 0
  rm -f "$RECEIVED" "$RECEIVED_REQUEST"
}
read_received_request() {
  RECEIVED_FOR=
  [ ! -f "$RECEIVED_REQUEST" ] || read -r RECEIVED_FOR < "$RECEIVED_REQUEST" || true
  [ -n "$RECEIVED_FOR" ] || RECEIVED_FOR=unknown
}

claim_job() {
  [ "$JOB_LOST" = 0 ] || return 1
  [ "$JOB_HELD" = 0 ] || return 0
  state_lock
  JOB_HELD=1
  read_profiles_rev
  if [ "$PROFILES_REV" = "$JOB_REV" ] && [ -f "$PROFILE" ]; then
    [ -n "$JOB_REQUEST" ] || return 0
    # В подшелле: переменные задания должны остаться прежними.
    [ "$(load_state; set_profile_context "$JOB_ID" && load_profile && job_request)" != "$JOB_REQUEST" ] || return 0
  fi
  release_job
  JOB_LOST=1
  return 1
}

release_job() {
  [ "$JOB_HELD" = 1 ] || return 0
  JOB_HELD=0
  state_unlock
}

fetch_source() {
  FETCH_HTTP_CODE=
  FETCH_HTTP_LINE=
  FETCH_HTTP_TRACE=
  FETCH_BYTES=0
  FETCH_SOURCE_CHANGED=0
  FETCH_DECRYPTED=0
  FETCH_REVOKED=0
  FETCH_SHA256=
  FETCH_ERROR=
  url="$(b64_decode_file "$SUB_URL_B64")"
  [ -n "$url" ] || {
    FETCH_ERROR="Subscription URL is not configured"
    return 1
  }
  case "$url" in http://*|https://*) ;; *) FETCH_ERROR="Subscription URL must use http(s)"; return 1 ;; esac
  valid_number "$SUB_TIMEOUT_SECONDS" || SUB_TIMEOUT_SECONDS=30
  [ "$SUB_TIMEOUT_SECONDS" -ge 3 ] && [ "$SUB_TIMEOUT_SECONDS" -le 120 ] || SUB_TIMEOUT_SECONDS=30
  tmp="$RUNTIME_DIR/source.$ACTIVE_PROFILE_ID.$SELF_PID.yaml"
  response_log="$RUNTIME_DIR/wget-response.$SELF_PID.log"
  response_headers="$RUNTIME_DIR/wget-response.$SELF_PID.headers"
  set -- -S -T "$SUB_TIMEOUT_SECONDS" -O "$tmp"
  headers="$(effective_request_headers)"
  fetch_sent_headers=
  if [ -n "$headers" ]; then
    while IFS= read -r header; do
      [ -n "$header" ] || continue
      fetch_sent_headers="${fetch_sent_headers:+$fetch_sent_headers; }$header"
      case "$header" in
        [Uu][Ss][Ee][Rr]-[Aa][Gg][Ee][Nn][Tt]:*)
          user_agent=${header#*:}
          user_agent=${user_agent# }
          set -- "$@" --user-agent="$user_agent"
          ;;
        *) set -- "$@" --header="$header" ;;
      esac
    done <<EOF
$headers
EOF
  fi
  [ "$SUB_INSECURE_TLS" = 1 ] && set -- "$@" --no-check-certificate
  # В журнал уходит ровно то, что получит провайдер: ответ Remnawave зависит
  # от заголовков, и без этой строки «почему пришло не то» не разобрать — её
  # можно один в один повторить через curl -H.
  event_log INFO "$ACTIVE_PROFILE_ID" "request headers: ${fetch_sent_headers:-(none)}"
  wget_rc=0
  # Ответ пишется в /dev/shm, то есть в оперативную память роутера. Лимит
  # проверяется уже во время загрузки: ulimit -f в блоках по 512 байт, чуть
  # больше 16 МиБ, и ядро прерывает wget, как только файл его перерастёт.
  (ulimit -f 32770; exec wget "$@" "$url") 2> "$response_log" || wget_rc=$?
  FETCH_HTTP_LINE=$(response_status_line "$response_log")
  FETCH_HTTP_TRACE=$(response_status_trace "$response_log")
  FETCH_HTTP_CODE=$(response_status_code "$FETCH_HTTP_LINE")
  claim_job || { rm -f "$tmp" "$response_log" "$response_headers"; return 1; }
  fetch_denied_file="$STATUS_DIR/$ACTIVE_PROFILE_ID.denied"
  # Отказы считаются для одного и того же запроса: другой URL или другие
  # заголовки начинают счёт заново.
  fetch_denied_request=$(printf '%s|%s' "$url" "$headers" | { sha256sum 2>/dev/null || openssl dgst -sha256 -r 2>/dev/null; } | cut -c1-16)
  if [ "$wget_rc" -ne 0 ]; then
    fetch_partial=0
    [ ! -f "$tmp" ] || fetch_partial=$(wc -c < "$tmp")
    valid_number "$fetch_partial" || fetch_partial=0
    wget_detail=$(tail -n 1 "$response_log" 2>/dev/null | tr -d '\r\n' | head -c 1024)
    [ -n "$FETCH_HTTP_LINE" ] && FETCH_ERROR="$FETCH_HTTP_LINE" || FETCH_ERROR="Subscription download failed"
    [ -z "$wget_detail" ] || FETCH_ERROR="$FETCH_ERROR: $wget_detail"
    [ "$fetch_partial" -lt 16777216 ] || FETCH_ERROR="Subscription exceeds 16 MiB"
    case "$FETCH_HTTP_CODE" in
      401|403|404|410|451)
        # Один отказ ещё не значит, что подписку отозвали: так же выглядят
        # разовый 403 от защиты перед панелью и её короткий сбой. Работающую
        # конфигурацию снимаем только после третьего отказа подряд; повторы
        # при этом идут раз в пять минут, а не по интервалу обновления. Если
        # рабочей конфигурации ещё нет, беречь нечего — отказ действует сразу.
        fetch_denied=0 fetch_denied_seen=
        [ ! -f "$fetch_denied_file" ] || read -r fetch_denied fetch_denied_seen < "$fetch_denied_file" 2>/dev/null || true
        valid_number "$fetch_denied" && [ "$fetch_denied_seen" = "$fetch_denied_request" ] || fetch_denied=0
        fetch_denied=$((fetch_denied + 1))
        printf '%s %s\n' "$fetch_denied" "$fetch_denied_request" | publish "$fetch_denied_file" || true
        # Рабочий конфиг живёт в /dev/shm и после перезапуска контейнера
        # появляется не сразу, поэтому годным считается и сохранённый YAML:
        # на накопитель попадает только принятый.
        fetch_working=0
        if [ -s "$FINAL" ] || [ -s "$SOURCE" ]; then fetch_working=1; fi
        if [ "$fetch_denied" -lt 3 ] && [ "$fetch_working" = 1 ]; then
          FETCH_ERROR="Subscription access denied (HTTP $FETCH_HTTP_CODE), refusal $fetch_denied of 3 in a row; the working configuration is kept until the third one"
        else
          FETCH_ERROR="Subscription access denied (HTTP $FETCH_HTTP_CODE); the working configuration is removed"
          FETCH_REVOKED=denied
        fi
        ;;
      # Любой другой исход прерывает серию: отозвать доступ должны три
      # отказа подряд, а не три за всё время.
      *) rm -f "$fetch_denied_file" ;;
    esac
    rm -f "$tmp" "$response_log" "$response_headers"
    return 1
  fi
  rm -f "$fetch_denied_file"
  release_job
  normalize_response_headers "$response_log" "$response_headers"
  rm -f "$response_log"
  [ -s "$tmp" ] || { rm -f "$tmp" "$response_headers"; FETCH_ERROR="Subscription response is empty"; return 1; }
  FETCH_BYTES=$(wc -c < "$tmp")
  [ "$FETCH_BYTES" -le 16777216 ] || { rm -f "$tmp" "$response_headers"; FETCH_ERROR="Subscription exceeds 16 MiB"; return 1; }
  # Расшифровываем до сохранения: дальше по конвейеру (оверрайды, listeners,
  # mihomo -t, просмотр YAML в вебке) везде ожидается открытый текст.
  if ! decrypt_source_file "$tmp"; then
    rm -f "$tmp" "$response_headers"
    return 1
  fi
  FETCH_BYTES=$(wc -c < "$tmp")
  FETCH_SHA256=$({ sha256sum "$tmp" 2>/dev/null || openssl dgst -sha256 -r "$tmp" 2>/dev/null; } | cut -c1-16)
  inspect_source_vless_state "$tmp"
  claim_job || { rm -f "$tmp" "$response_headers"; return 1; }
  # Ответ 200, но провайдер подписку ограничил: явные заголовки HWID-политики
  # Remnawave, одни заглушки VLESS с нулевым UUID (истёкшая или отключённая
  # подписка) или конфиг без единого прокси. Старые credentials в этом случае
  # работать не должны, поэтому конфигурация снимается сразу, без повторов.
  # YAML без ключа proxies и запись, которую разобрать не удалось, сюда не
  # относятся: их судит mihomo -t, а прежняя рабочая версия остаётся.
  fetch_restriction=
  fetch_hwid_policy=
  for fetch_hwid_header in x-hwid-not-supported x-hwid-max-devices-reached x-hwid-limit; do
    fetch_hwid_value=$(response_header_value "$response_headers" "$fetch_hwid_header")
    case "$fetch_hwid_value" in ''|0|[Ff]alse) ;; *) fetch_hwid_policy=1 ;; esac
  done
  if [ -n "$fetch_hwid_policy" ]; then
    fetch_restriction=${SOURCE_ZERO_VLESS_ENTRIES:-Subscription access is restricted by HWID policy}
  elif [ "$SOURCE_PROXIES_KNOWN" = 0 ]; then
    :
  elif [ "$SOURCE_HAS_PROVIDERS" = 0 ] && [ "$SOURCE_ZERO_VLESS_COUNT" -gt 0 ] &&
       [ "$SOURCE_PROXY_COUNT" -le "$SOURCE_ZERO_VLESS_COUNT" ]; then
    fetch_restriction=$SOURCE_ZERO_VLESS_ENTRIES
  elif [ "$SOURCE_HAS_PROVIDERS" = 0 ] && [ "$SOURCE_PROXY_COUNT" = 0 ]; then
    fetch_restriction='Subscription contains no proxies'
  fi
  if [ -n "$fetch_restriction" ]; then
    # Сам YAML на флешку не пишется: в нём только заглушки, а при каждом
    # плановом повторе он перезаписывался бы заново. Метаданные остаются —
    # по ним карточка показывает трафик, срок и причину.
    rm -f "$tmp"
    FETCH_SOURCE_CHANGED=1
    write_source_meta "$response_headers" "$FETCH_HTTP_CODE" "$FETCH_HTTP_LINE" || true
    rm -f "$response_headers"
    FETCH_ERROR="Subscription is restricted by the provider: $(printf '%s' "$fetch_restriction" | head -n 5 | tr '\n' ';' | sed 's/;$//; s/;/; /g')"
    FETCH_REVOKED=restricted
    return 1
  fi
  # Рабочий YAML на накопителе заменит только принятый Mihomo ответ, см.
  # build_profile_config. Пока он ждёт проверки в памяти.
  if [ -s "$SOURCE" ] && cmp -s "$tmp" "$SOURCE"; then
    rm -f "$tmp" "$RECEIVED" "$RECEIVED_REQUEST"
    printf '%s\n' "$JOB_REQUEST" > "$ACCEPTED_REQUEST" || true
  elif [ -s "$RECEIVED" ] && cmp -s "$tmp" "$RECEIVED"; then
    rm -f "$tmp"
  else
    FETCH_SOURCE_CHANGED=1
    printf '%s\n' "$JOB_REQUEST" > "$RECEIVED_REQUEST" && mv "$tmp" "$RECEIVED" || {
      rm -f "$tmp" "$response_headers"
      FETCH_ERROR="Subscription response could not be saved"
      return 1
    }
  fi
  if ! write_source_meta "$response_headers" "$FETCH_HTTP_CODE" "$FETCH_HTTP_LINE"; then
    rm -f "$response_headers"
    FETCH_ERROR="Subscription metadata could not be saved"
    return 1
  fi
  rm -f "$response_headers"
  return 0
}

extract_preserved_listeners() {
  # Флаги вырезания приходят в awk отдельно: типы socks, http и mixed —
  # это то же самое, что top-level socks-port, port и mixed-port, только
  # записанное в listeners, и выключать их надо в обоих местах сразу.
  awk -v strip_socks="$INBOUND_STRIP_SOCKS" -v strip_http="$INBOUND_STRIP_HTTP" -v strip_mixed="$INBOUND_STRIP_MIXED" "$AWK_ITEM_LINE"'
    function dropped() {
      if (type == "redir" || type == "tproxy" || type == "tun") return 1
      if (type == "socks" && strip_socks == 1) return 1
      if (type == "http" && strip_http == 1) return 1
      if (type == "mixed" && strip_mixed == 1) return 1
      return 0
    }
    function flush() {
      if (item != "" && !dropped()) printf "%s", item
      item = type = ""
    }
    {
      item_line($0)
      if (item_start) flush()
      if (item_key == "type") type = tolower(item_value)
      item = item $0 ORS
    }
    END { flush() }
  ' "$1"
}

# Свой SOCKS/HTTP-вход. Пустой список users выключает авторизацию явно:
# без него вход унаследовал бы глобальный authentication из подписки, и
# «без пароля» в панели означало бы не то, что написано.
write_local_inbound() {
  local_kind="$1" local_port="$2" local_user="$3" local_pass="$4"
  printf '  - name: remnasub-%s
' "$local_kind"
  printf '    type: %s
' "$local_kind"
  printf '    port: %s
' "$local_port"
  printf '    listen: 0.0.0.0
'
  [ "$local_kind" != socks ] || printf '    udp: true
'
  if [ -n "$local_user" ]; then
    printf '    users:
'
    printf '      - username: %s
' "$(yaml_single_quote "$local_user")"
    printf '        password: %s
' "$(yaml_single_quote "$local_pass")"
  else
    printf '    users: []
'
  fi
}

write_listeners_overlay() {
  listeners_input="$1"
  resolve_listener_mode
  valid_number "$REDIR_PORT" || return 1
  valid_number "$TPROXY_PORT" || return 1
  [ "$REDIR_PORT" -ge 1 ] && [ "$REDIR_PORT" -le 65535 ] || return 1
  [ "$TPROXY_PORT" -ge 1 ] && [ "$TPROXY_PORT" -le 65535 ] || return 1
  [ "$ROUTE_MODE" != redir-tproxy ] || [ "$REDIR_PORT" != "$TPROXY_PORT" ] || return 1
  listeners_items="$RUNTIME_DIR/listeners-items.$SELF_PID.txt"
  listeners_rc=0
  whole "$listeners_items" section_items "$listeners_input" listeners || listeners_rc=$?
  case "$listeners_rc" in
    0|4|5) ;;
    "$NO_SPACE") rm -f "$listeners_items"; return "$NO_SPACE" ;;
    *) rm -f "$listeners_items"; return 2 ;;
  esac
  echo 'listeners:'
  extract_preserved_listeners "$listeners_items"
  rm -f "$listeners_items"
  case "$ROUTE_MODE" in
    tproxy)
      cat <<EOF
  - name: tproxy-in
    type: tproxy
    port: $TPROXY_PORT
    listen: 0.0.0.0
    udp: true
EOF
      ;;
    redir-tproxy)
      cat <<EOF
  - name: redir-in
    type: redir
    port: $REDIR_PORT
    listen: 0.0.0.0
  - name: tproxy-in
    type: tproxy
    port: $TPROXY_PORT
    listen: 0.0.0.0
    udp: true
EOF
      ;;
    redir-tun)
      cat <<EOF
  - name: redir-in
    type: redir
    port: $REDIR_PORT
    listen: 0.0.0.0
  - name: tun-in
    type: tun
    device: Meta
    stack: mips
    inet4-address:
      - 100.64.0.1/30
    mtu: 1500
EOF
      ;;
  esac
  if [ "$LOCAL_SOCKS_ENABLED" = 1 ]; then
    write_local_inbound socks "$LOCAL_SOCKS_PORT" \
      "$(b64_decode_file "$LOCAL_SOCKS_USER_B64")" "$(b64_decode_file "$LOCAL_SOCKS_PASS_B64")"
  fi
  if [ "$LOCAL_HTTP_ENABLED" = 1 ]; then
    write_local_inbound http "$LOCAL_HTTP_PORT" \
      "$(b64_decode_file "$LOCAL_HTTP_USER_B64")" "$(b64_decode_file "$LOCAL_HTTP_PASS_B64")"
  fi
}

yaml_boolean() {
  [ "$1" = 1 ] && printf 'true' || printf 'false'
}

write_sniffer_ports() {
  sniffer_protocol="$1" sniffer_ports_b64="$2"
  sniffer_ports=$(b64_decode_file "$sniffer_ports_b64" | tr ',' '\n')
  if [ -z "$(printf '%s' "$sniffer_ports" | tr -d '[:space:]')" ]; then
    printf '    %s: {}\n' "$sniffer_protocol"
    return 0
  fi
  printf '    %s:\n      ports:\n' "$sniffer_protocol"
  printf '%s\n' "$sniffer_ports" | while IFS= read -r sniffer_port; do
    sniffer_port=$(printf '%s' "$sniffer_port" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    [ -n "$sniffer_port" ] || continue
    case "$sniffer_port" in
      *-*) printf '        - '; yaml_single_quote "$sniffer_port"; printf '\n' ;;
      *) printf '        - %s\n' "$sniffer_port" ;;
    esac
  done
}

write_sniffer_string_list() {
  sniffer_list_key="$1" sniffer_list_b64="$2"
  sniffer_list=$(b64_decode_file "$sniffer_list_b64")
  [ -n "$(printf '%s' "$sniffer_list" | tr -d '[:space:]')" ] || return 0
  printf '  %s:\n' "$sniffer_list_key"
  printf '%s\n' "$sniffer_list" | while IFS= read -r sniffer_item; do
    sniffer_item=$(printf '%s' "$sniffer_item" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    [ -n "$sniffer_item" ] || continue
    printf '    - '
    yaml_single_quote "$sniffer_item"
    printf '\n'
  done
}

write_sniffer_overlay() {
  if [ "$MIHOMO_SNIFFER_ENABLE" != 1 ]; then
    cat <<'EOF'
sniffer:
  enable: false
EOF
    return 0
  fi
  cat <<EOF
sniffer:
  enable: true
  force-dns-mapping: $(yaml_boolean "$MIHOMO_SNIFFER_FORCE_DNS_MAPPING")
  parse-pure-ip: $(yaml_boolean "$MIHOMO_SNIFFER_PARSE_PURE_IP")
  override-destination: $(yaml_boolean "$MIHOMO_SNIFFER_OVERRIDE_DESTINATION")
  sniff:
EOF
  write_sniffer_ports QUIC "$MIHOMO_SNIFFER_QUIC_PORTS_B64"
  write_sniffer_ports TLS "$MIHOMO_SNIFFER_TLS_PORTS_B64"
  sniffer_http_ports_b64=$MIHOMO_SNIFFER_HTTP_PORTS_B64
  [ -n "$sniffer_http_ports_b64" ] || sniffer_http_ports_b64=ODAKODA4MC04ODgw
  write_sniffer_ports HTTP "$sniffer_http_ports_b64"
  printf '      override-destination: %s\n' "$(yaml_boolean "$MIHOMO_SNIFFER_HTTP_OVERRIDE_DESTINATION")"
  write_sniffer_string_list force-domain "$MIHOMO_SNIFFER_FORCE_DOMAIN_B64"
  write_sniffer_string_list skip-domain "$MIHOMO_SNIFFER_SKIP_DOMAIN_B64"
  write_sniffer_string_list skip-src-address "$MIHOMO_SNIFFER_SKIP_SRC_ADDRESS_B64"
  write_sniffer_string_list skip-dst-address "$MIHOMO_SNIFFER_SKIP_DST_ADDRESS_B64"
}

write_managed_overlay() {
  effective_find_process_mode=$MIHOMO_FIND_PROCESS_MODE
  effective_log_level=$MIHOMO_LOG_LEVEL
  effective_ipv6=$MIHOMO_IPV6
  effective_store_selected=$MIHOMO_STORE_SELECTED
  effective_store_fake_ip=$MIHOMO_STORE_FAKE_IP
  effective_sniffer_mode=inherit
  effective_mode=$MIHOMO_MODE
  if [ "$LOCAL_OVERRIDE_ENABLED" = 1 ]; then
    [ "$LOCAL_MODE" = inherit ] || effective_mode=$LOCAL_MODE
    [ "$LOCAL_FIND_PROCESS_MODE" = inherit ] || effective_find_process_mode=$LOCAL_FIND_PROCESS_MODE
    [ "$LOCAL_LOG_LEVEL" = inherit ] || effective_log_level=$LOCAL_LOG_LEVEL
    [ "$LOCAL_IPV6" = inherit ] || effective_ipv6=$LOCAL_IPV6
    [ "$LOCAL_STORE_SELECTED" = inherit ] || effective_store_selected=$LOCAL_STORE_SELECTED
    [ "$LOCAL_STORE_FAKE_IP" = inherit ] || effective_store_fake_ip=$LOCAL_STORE_FAKE_IP
    [ "$LOCAL_SNIFFER_MODE" = inherit ] || effective_sniffer_mode=$LOCAL_SNIFFER_MODE
  fi
  # mode со значением source означает "оставить как в подписке", поэтому
  # ключ в оверлей просто не попадает.
  case "$effective_mode" in
    rule|global|direct) printf 'mode: %s\n' "$effective_mode" ;;
  esac
  cat <<EOF
find-process-mode: $effective_find_process_mode
log-level: $effective_log_level
ipv6: $(yaml_boolean "$effective_ipv6")
profile:
  store-selected: $(yaml_boolean "$effective_store_selected")
  store-fake-ip: $(yaml_boolean "$effective_store_fake_ip")
EOF
  if [ "$effective_sniffer_mode" = disabled ]; then
    cat <<'EOF'
sniffer:
  enable: false
EOF
  elif [ "$effective_sniffer_mode" = inherit ] && [ "$MIHOMO_SNIFFER_OVERRIDE" = 1 ]; then
    write_sniffer_overlay
  fi
}

write_controller_overlay() {
  secret=$(b64_decode_file "$EXTERNAL_UI_SECRET_B64")
  echo 'external-controller: 0.0.0.0:9090'
  printf 'secret: '; yaml_single_quote "$secret"; printf '\n'
  echo 'external-ui: ui'
}

write_ui_status() {
  ui_state="$1"
  ui_message="$2"
  ui_source="$3"
  umask 077
  publish "$UI_STATUS" <<EOF
STATE=$ui_state
UPDATED_EPOCH=$(date +%s)
MESSAGE_B64=$(b64_encode "$ui_message")
SOURCE_B64=$(b64_encode "$ui_source")
EOF
}

# Незаконченная установка панели: прежняя возвращается, если новая не встала.
# Копия удаляется, только когда на месте стоит рабочая панель; если вернуть не
# вышло, она остаётся до следующей попытки.
clean_ui_stage() {
  rm -rf "${MIHOMO_DIR:?}"/.ui-stage.*
  for ui_left in "${MIHOMO_DIR:?}"/.ui-previous.*; do
    [ -d "$ui_left" ] || continue
    if [ ! -s "$UI_DIR/index.html" ] && [ -s "$ui_left/index.html" ]; then
      if rm -rf "${UI_DIR:?}" && mv "$ui_left" "$UI_DIR"; then
        event_log INFO panel "previous external UI restored"
      else
        event_log ERROR panel "previous external UI could not be restored; its copy is kept in $ui_left"
      fi
      continue
    fi
    rm -rf "$ui_left"
  done
}

prepare_external_ui() {
  ui_force="${1:-0}"
  PANEL_ERROR=
  ui_url=$(effective_external_ui_url) || return 1
  [ -n "$ui_url" ] || return 1
  marker="$APP_DIR/external-ui.source"
  current=$(cat "$marker" 2>/dev/null || true)
  [ "$ui_force" = 1 ] || { [ "$current" = "$ui_url" ] && [ -s "$UI_DIR/index.html" ] && return 0; }

  archive="$RUNTIME_DIR/external-ui.$SELF_PID.zip"
  panel_response="$RUNTIME_DIR/external-ui.$SELF_PID.response"
  stage="$MIHOMO_DIR/.ui-stage.$SELF_PID"
  previous="$MIHOMO_DIR/.ui-previous.$SELF_PID"
  rm -f "$archive" "$panel_response"
  clean_ui_stage
  mkdir -p "$stage"

  log "downloading external UI"
  if ! wget -S -T 90 -O "$archive" "$ui_url" 2> "$panel_response"; then
    panel_http=$(response_status_line "$panel_response")
    panel_detail=$(tail -n 1 "$panel_response" 2>/dev/null | tr -d '\r\n' | head -c 1024)
    [ -n "$panel_http" ] && PANEL_ERROR="$panel_http" || PANEL_ERROR="Panel download failed"
    [ -z "$panel_detail" ] || PANEL_ERROR="$PANEL_ERROR: $panel_detail"
    log "external UI download failed"
    rm -f "$archive" "$panel_response"
    rm -rf "$stage"
    return 1
  fi
  rm -f "$panel_response"
  archive_size=$(wc -c < "$archive" 2>/dev/null || printf '0')
  valid_number "$archive_size" || archive_size=0
  if [ "$archive_size" -lt 128 ] || [ "$archive_size" -gt 33554432 ]; then
    PANEL_ERROR="Panel archive has invalid size: $archive_size bytes"
    log "external UI archive has invalid size: $archive_size bytes"
    rm -f "$archive"
    rm -rf "$stage"
    return 1
  fi
  if ! unzip -q "$archive" -d "$stage"; then
    PANEL_ERROR="Panel archive could not be unpacked"
    log "external UI archive could not be unpacked"
    rm -f "$archive"
    rm -rf "$stage"
    return 1
  fi
  rm -f "$archive"

  ui_index=$(find "$stage" -type f -name index.html 2>/dev/null | head -n 1)
  [ -s "$ui_index" ] || {
    PANEL_ERROR="Panel archive does not contain index.html or it is empty"
    log "external UI archive does not contain index.html"
    rm -rf "$stage"
    return 1
  }
  ui_root=${ui_index%/index.html}
  if find "$ui_root" -type l 2>/dev/null | grep -q .; then
    PANEL_ERROR="Panel archive contains symbolic links"
    log "external UI archive contains symbolic links"
    rm -rf "$stage"
    return 1
  fi

  if [ -e "$UI_DIR" ] && ! mv "$UI_DIR" "$previous"; then
    PANEL_ERROR="Previous panel files could not be moved"
    rm -rf "$stage"
    return 1
  fi
  if ! mv "$ui_root" "$UI_DIR"; then
    PANEL_ERROR="Panel files could not be installed"
    clean_ui_stage
    return 1
  fi
  rm -rf "$stage" "$previous"
  umask 077
  printf '%s' "$ui_url" > "$marker.tmp.$SELF_PID"
  mv "$marker.tmp.$SELF_PID" "$marker"
  log "external UI installed into $UI_DIR"
}

NO_SPACE_TEXT="В памяти контейнера (/dev/shm) не хватило места, рабочая конфигурация не менялась"

replace_top_level_block() {
  whole "$2" replace_top_level_text "$1" "$3" "$4"
}
replace_top_level_text() {
  rtlb_input="$1" rtlb_key="$2" rtlb_replacement="$3"
  # Комментарии и пустые строки, идущие сразу за удаляемым блоком, обычно
  # относятся к следующему ключу, поэтому они придерживаются в буфере и
  # возвращаются, если дальше действительно начинается top-level ключ.
  awk -v key="$rtlb_key" '
    function is_top(line) { return line ~ /^[^][:space:]#{},[-][^:]*:/ }
    $0 ~ "^" key ":[[:space:]]*" { skip=1; held=0; next }
    skip && /^[[:space:]]*(#|$)/ { held++; hold[held]=$0; next }
    skip && is_top($0) { for (i = 1; i <= held; i++) print hold[i]; held=0; skip=0 }
    skip { held=0; next }
    !skip { print }
  ' "$rtlb_input"
  if [ -s "$rtlb_replacement" ]; then
    printf '\n'
    cat "$rtlb_replacement"
  fi
}

# Ключи вида prepend-<секция> и append-<секция> не заменяют секцию, а
# дописывают свои элементы в её начало или конец: так в rules можно добавить
# пару правил, не копируя весь список подписки, который потом устареет.
is_merge_key() {
  case "$1" in prepend-?*|append-?*) return 0 ;; esac
  return 1
}

# Дописывает дочерние строки блока в секцию target. Отступ элементов
# подгоняется под отступ секции в исходном файле. Секция в flow-стиле
# (rules: [a, b]) не поддерживается, пустая ([] или {}) считается пустой.
merge_top_level_block() {
  mtlb_input="$1" mtlb_output="$2" mtlb_target="$3" mtlb_op="$4" mtlb_children="$5"
  whole "$mtlb_output" awk -v key="$mtlb_target" -v op="$mtlb_op" -v children="$mtlb_children" '
    function is_top(line) { return line ~ /^[^][:space:]#{},[-][^:]*:/ }
    function indent(line, copy) { copy = line; sub(/[^ ].*$/, "", copy); return length(copy) }
    function content(line) { return line !~ /^[[:space:]]*(#|$)/ }
    function emit_children(target_indent,   i, line, pad) {
      pad = sprintf("%" target_indent "s", "")
      for (i = 1; i <= child_count; i++) {
        line = child[i]
        if (!content(line)) { sub(/^[[:space:]]+/, "", line); print (line == "" ? "" : pad line); continue }
        print pad substr(line, child_indent + 1)
      }
    }
    BEGIN {
      child_indent = -1
      while ((getline line < children) > 0) {
        child[++child_count] = line
        if (content(line) && (child_indent < 0 || indent(line) < child_indent)) child_indent = indent(line)
      }
      if (child_indent < 0) child_indent = 0
    }
    { lines[++n] = $0 }
    END {
      start = 0
      for (i = 1; i <= n; i++) if (lines[i] ~ "^" key ":([[:space:]]|$)") { start = i; break }
      if (!start) {
        for (i = 1; i <= n; i++) print lines[i]
        print key ":"
        emit_children(2)
        exit 0
      }
      inline = lines[start]
      sub("^" key ":[[:space:]]*", "", inline)
      sub(/[[:space:]]*#.*$/, "", inline)
      if (inline != "" && inline != "[]" && inline != "{}") exit 3
      finish = n
      for (i = start + 1; i <= n; i++) if (is_top(lines[i])) { finish = i - 1; break }
      target_indent = -1
      last = start
      for (i = start + 1; i <= finish; i++) {
        if (!content(lines[i])) continue
        if (target_indent < 0) target_indent = indent(lines[i])
        last = i
      }
      if (target_indent < 0) target_indent = 2
      for (i = 1; i <= n; i++) {
        if (i == start && inline != "") { print key ":" } else print lines[i]
        if ((op == "prepend" && i == start) || (op == "append" && i == last)) emit_children(target_indent)
      }
    }
  ' "$mtlb_input"
}

apply_top_level_override() {
  atlo_input="$1" atlo_output="$2" atlo_override="$3"
  ATLO_ERROR="$NO_SPACE_TEXT"
  cp "$atlo_input" "$atlo_output" || return 1
  [ -s "$atlo_override" ] || { ATLO_ERROR=; return 0; }
  atlo_keys="$atlo_output.keys"
  atlo_block="$atlo_output.block"
  whole "$atlo_keys" awk '/^[^[:space:]#-][^:]*:/ { sub(/:.*/, ""); print }' "$atlo_override" || return 1
  # Сначала замены, потом дописывания: так append-rules работает и поверх
  # rules, переписанных в том же оверрайде.
  for atlo_pass in replace merge; do
    while IFS= read -r atlo_key || [ -n "$atlo_key" ]; do
      case "$atlo_key" in ''|*[!0-9A-Za-z_-]*) continue ;; esac
      if is_merge_key "$atlo_key"; then
        [ "$atlo_pass" = merge ] || continue
      else
        [ "$atlo_pass" = replace ] || continue
      fi
      whole "$atlo_block" awk -v key="$atlo_key" -v body="$atlo_pass" '
        function is_top(line) { return line ~ /^[^][:space:]#{},[-][^:]*:/ }
        $0 ~ "^" key ":([[:space:]]|$)" { copy=1; if (body != "merge") print; next }
        copy && is_top($0) { exit }
        copy { print }
      ' "$atlo_override" || return 1
      if [ "$atlo_pass" = replace ]; then
        [ -s "$atlo_block" ] || continue
        replace_top_level_block "$atlo_output" "$atlo_output.next" "$atlo_key" "$atlo_block" || return 1
      else
        grep -q '^[[:space:]]*[^[:space:]#]' "$atlo_block" || continue
        atlo_op=${atlo_key%%-*}
        atlo_target=${atlo_key#*-}
        atlo_rc=0
        merge_top_level_block "$atlo_output" "$atlo_output.next" "$atlo_target" "$atlo_op" "$atlo_block" || atlo_rc=$?
        [ "$atlo_rc" != "$NO_SPACE" ] || return 1
        if [ "$atlo_rc" != 0 ]; then
          ATLO_ERROR="$atlo_key: секция $atlo_target в подписке записана в flow-стиле ([...]), дописать в неё нельзя"
          rm -f "$atlo_keys" "$atlo_block" "$atlo_output.next"
          return 1
        fi
      fi
      mv "$atlo_output.next" "$atlo_output" || return 1
    done < "$atlo_keys"
  done
  ATLO_ERROR=
  rm -f "$atlo_keys" "$atlo_block"
}

remove_top_level_keys() {
  rtlk_input="$1" rtlk_output="$2"; shift 2
  cp "$rtlk_input" "$rtlk_output" || return 1
  rtlk_empty="$RUNTIME_DIR/empty.yaml"
  : > "$rtlk_empty"
  for rtlk_key in "$@"; do
    replace_top_level_block "$rtlk_output" "$rtlk_output.next" "$rtlk_key" "$rtlk_empty" || return 1
    mv "$rtlk_output.next" "$rtlk_output" || return 1
  done
}

# Порты, которые слушает итоговый конфиг: верхнеуровневые *-port, записи
# listeners и DNS. mihomo -t порт не занимает, поэтому конфликт иначе
# всплывает только при запуске, и ядро уходит в цикл перезапусков.
# 80 занят веб-панелью, 9090 — контроллером.
find_port_conflict() {
  awk '
    function is_top(line) { return line ~ /^[^][:space:]#{},[-][^:]*:/ }
    function clean(value) {
      sub(/[[:space:]]*#.*$/, "", value)
      gsub(/^[[:space:]"\047]+|[[:space:]"\047]+$/, "", value)
      return value
    }
    function claim(port, owner) {
      if (port !~ /^[0-9]+$/) return
      port += 0
      if (port in owners) {
        if (!conflict) conflict = "Порт " port " занят дважды: " owners[port] " и " owner
        return
      }
      owners[port] = owner
    }
    BEGIN { owners[80] = "веб-панель контейнера"; owners[9090] = "контроллер Mihomo" }
    is_top($0) {
      section = $0
      sub(/:.*/, "", section)
      if (section ~ /^(port|socks-port|mixed-port|redir-port|tproxy-port)$/) {
        value = $0
        sub(/^[^:]*:/, "", value)
        claim(clean(value), section)
      }
      listener = ""
      next
    }
    section == "listeners" && /^[[:space:]]*-/ { listener = "" }
    section == "listeners" && /(^|[[:space:]-])name[[:space:]]*:/ {
      value = $0
      sub(/^.*name[[:space:]]*:/, "", value)
      sub(/,.*$/, "", value)
      listener = clean(value)
    }
    section == "listeners" && /(^|[[:space:]-])port[[:space:]]*:/ {
      value = $0
      sub(/^.*[[:space:]-]port[[:space:]]*:/, "", value)
      sub(/[,}].*$/, "", value)
      claim(clean(value), "listener " (listener != "" ? listener : "без имени"))
    }
    section == "dns" && /^[[:space:]]+listen[[:space:]]*:/ {
      value = clean(substr($0, index($0, ":") + 1))
      sub(/^.*:/, "", value)
      claim(value, "dns.listen")
    }
    END { if (conflict) print conflict }
  ' "$1"
}

# BUILD_DRY_RUN=1 — проверка из веб-панели: тот же конвейер, но без записи
# ошибок, метаданных и версии рабочего конфига профиля.
build_fail() {
  BUILD_ERROR="$1"
  if [ "${BUILD_DRY_RUN:-0}" != 1 ] && claim_job; then
    {
      printf '%s\n' "$BUILD_ERROR"
      [ -z "${2:-}" ] || printf '%s\n' "$2"
    } > "$ERROR_FILE"
    update_source_meta_validation 0 "${2:-$BUILD_ERROR}"
  fi
  rm -f "$build_prefix".*
  return 1
}

# Собирает и ставит рабочий конфиг из файла $1. Возвращается с блокировкой
# задания, см. claim_job; проверка из веб-панели её не берёт.
build_final_config() {
  release_job
  build_source="$1"
  BUILD_VALIDATION=
  BUILD_ERROR=
  BUILD_UNCHANGED=0
  [ -s "$build_source" ] || {
    BUILD_ERROR="No downloaded subscription"
    [ "${BUILD_DRY_RUN:-0}" = 1 ] || ! claim_job || printf '%s\n' "$BUILD_ERROR" > "$ERROR_FILE"
    return 1
  }
  build_prefix="$RUNTIME_DIR/build.$ACTIVE_PROFILE_ID.$SELF_PID"
  overlay="$build_prefix.listeners.yaml"
  controller_overlay="$build_prefix.controller.yaml"
  managed_overlay="$build_prefix.managed.yaml"
  local_override="$build_prefix.local-override.yaml"
  global_override="$build_prefix.global-override.yaml"
  local_config="$build_prefix.local.yaml"
  managed_config="$build_prefix.managed-config.yaml"
  listeners_config="$build_prefix.listeners-config.yaml"
  controller_base="$build_prefix.controller-base.yaml"
  candidate="$build_prefix.candidate.yaml"
  validate_log="$build_prefix.validate.log"
  : > "$overlay"
  : > "$controller_overlay"
  : > "$managed_overlay"
  : > "$local_override"
  # Обрезанный файл часто остаётся верным YAML, просто без части правил, и
  # проверку Mihomo проходит. Поэтому каждый шаг сверяет, что записал всё.
  if [ "$LOCAL_OVERRIDE_ENABLED" = 1 ]; then
    b64_decode_file "$LOCAL_OVERRIDE_B64" | plain_top_keys | cat > "$local_override" || { build_fail "$NO_SPACE_TEXT"; return 1; }
  fi
  : > "$global_override"
  b64_decode_file "$GLOBAL_OVERRIDE_B64" | plain_top_keys | cat > "$global_override" || { build_fail "$NO_SPACE_TEXT"; return 1; }
  plain_source="$build_prefix.source.yaml"
  whole "$plain_source" plain_top_keys "$build_source" || { build_fail "$NO_SPACE_TEXT"; return 1; }
  whole "$controller_overlay" write_controller_overlay || { build_fail "$NO_SPACE_TEXT"; return 1; }
  whole "$managed_overlay" write_managed_overlay || { build_fail "$NO_SPACE_TEXT"; return 1; }
  # Глобальный оверрайд накладывается первым, локальный поверх него: у
  # профиля должна быть возможность отменить общее правило.
  global_config="$build_prefix.global.yaml"
  apply_top_level_override "$plain_source" "$global_config" "$global_override" || { build_fail "Общий YAML: $ATLO_ERROR"; return 1; }
  apply_top_level_override "$global_config" "$local_config" "$local_override" || { build_fail "Локальный YAML: $ATLO_ERROR"; return 1; }
  apply_top_level_override "$local_config" "$managed_config" "$managed_overlay" || { build_fail "$ATLO_ERROR"; return 1; }
  overlay_rc=0
  whole "$overlay" write_listeners_overlay "$managed_config" || overlay_rc=$?
  case "$overlay_rc" in
    0) ;;
    2) build_fail "Секцию listeners не удалось разобрать: запишите её списком, по элементу «- name: ...» на вход"; return 1 ;;
    "$NO_SPACE") build_fail "$NO_SPACE_TEXT"; return 1 ;;
    *) build_fail "Listener settings are invalid"; return 1 ;;
  esac
  replace_top_level_block "$managed_config" "$listeners_config" listeners "$overlay" || { build_fail "$NO_SPACE_TEXT"; return 1; }
  # Входы живут в конфиге дважды: верхнеуровневыми ключами и записями в
  # listeners. Вырезать надо оба места, иначе выключённый в панели SOCKS
  # всё равно поднимется из socks-port.
  set -- redir-port tproxy-port tun
  [ "$INBOUND_STRIP_SOCKS" = 1 ] && set -- "$@" socks-port
  [ "$INBOUND_STRIP_HTTP" = 1 ] && set -- "$@" port
  [ "$INBOUND_STRIP_MIXED" = 1 ] && set -- "$@" mixed-port
  remove_top_level_keys "$listeners_config" "$controller_base" "$@" \
    external-controller \
    external-controller-tls \
    external-controller-unix \
    external-controller-pipe \
    external-controller-routing-mark \
    external-controller-cors \
    external-ui \
    external-ui-url \
    external-ui-name \
    external-doh-server \
    secret || { build_fail "$NO_SPACE_TEXT"; return 1; }
  apply_top_level_override "$controller_base" "$candidate" "$controller_overlay" || { build_fail "$ATLO_ERROR"; return 1; }
  port_conflict=$(find_port_conflict "$candidate")
  [ -z "$port_conflict" ] || { build_fail "$port_conflict"; return 1; }
  if ! mihomo -t -d "$MIHOMO_DIR" -f "$candidate" > "$validate_log" 2>&1; then
    BUILD_VALIDATION=$(cat "$validate_log" 2>/dev/null || true)
    build_fail "Рабочая конфигурация отклонена Mihomo" "$BUILD_VALIDATION"
    return 1
  fi
  BUILD_VALIDATION=$(cat "$validate_log" 2>/dev/null || true)
  if [ "${BUILD_DRY_RUN:-0}" = 1 ]; then
    mv "$candidate" "$FINAL" || { build_fail "Проверенную конфигурацию не удалось сохранить"; return 1; }
    rm -f "$build_prefix".*
    return 0
  fi
  { write_config_stamp "$build_source"; cat "$candidate"; } | cat > "$candidate.stamped" && mv "$candidate.stamped" "$candidate" || {
    build_fail "Проверенную конфигурацию не удалось сохранить"
    return 1
  }
  claim_job || { rm -f "$build_prefix".*; return 1; }
  # Конфиг, который уже не запустился и был откачен, повторно не ставится:
  # иначе каждое плановое обновление снова роняло бы ядро.
  if [ -s "$FINAL_FAILED" ] && cmp -s "$candidate" "$FINAL_FAILED"; then
    build_fail "Эта конфигурация уже не запустилась в Mihomo, оставлена предыдущая рабочая"
    return 1
  fi
  # Итог совпал с установленным: ставить и версию поднимать нечего.
  BUILD_UNCHANGED=0
  if [ -s "$FINAL" ] && cmp -s "$candidate" "$FINAL"; then
    BUILD_UNCHANGED=1
    rm -f "$candidate"
  else
    # Прошлый рабочий конфиг остаётся рядом: если новый пройдёт mihomo -t, но
    # не сможет запуститься, supervisor вернёт его.
    [ ! -s "$FINAL" ] || mv "$FINAL" "$FINAL_PREVIOUS" 2>/dev/null || true
    mv "$candidate" "$FINAL" || { build_fail "Validated configuration could not be installed"; return 1; }
    final_version_file="$STATUS_DIR/$ACTIVE_PROFILE_ID.version"
    final_version=$(cat "$final_version_file" 2>/dev/null || printf '0')
    valid_number "$final_version" || final_version=0
    final_version=$((final_version + 1))
    printf '%s\n' "$final_version" | publish "$final_version_file" || true
  fi
  update_source_meta_validation 1 "$BUILD_VALIDATION"
  rm -f "$build_prefix".*
  rm -f "$ERROR_FILE"
  return 0
}

# Принятый ответ становится рабочим и на накопителе. Прошлый остаётся в памяти
# до следующего: если ядро с новым не живёт, откат вернёт и его.
store_accepted_source() {
  if [ -s "$SOURCE" ]; then
    cp "$SOURCE" "$SOURCE_PREVIOUS" 2>/dev/null || rm -f "$SOURCE_PREVIOUS"
  fi
  # Запись на накопитель бывает долгой, под блокировкой только замена. Конфиг
  # из этого ответа уже стоит, поэтому новый адрес подписки ей не помеха.
  JOB_REQUEST=
  release_job
  store_tmp="$SOURCE.tmp.$SELF_PID"
  store_copied=0
  if cp "$RECEIVED" "$store_tmp" && cmp -s "$RECEIVED" "$store_tmp"; then
    chmod 600 "$store_tmp" 2>/dev/null || true
    store_copied=1
  fi
  claim_job || { rm -f "$store_tmp"; return 1; }
  if [ "$store_copied" = 1 ]; then
    if mv "$store_tmp" "$SOURCE"; then
      rm -f "$RECEIVED"
      mv "$RECEIVED_REQUEST" "$ACCEPTED_REQUEST" 2>/dev/null || true
      return 0
    fi
  fi
  rm -f "$store_tmp"
  return 1
}

# Сборка задания. Первым пробуется последний ответ. Если Mihomo его отклонил,
# а настройки с прошлой сборки поменялись, они применяются к последнему
# принятому: иначе плохой ответ провайдера не давал бы сохранить ни порт, ни
# правило. Карточка в этом случае всё равно показывает, что ответ отклонён.
build_profile_config() {
  # JOB_REQUEST — запрос, на который пришёл собираемый ответ. Принятый раньше
  # собирается при любом, новый — только пока подписка запрашивает то же.
  if [ ! -s "$RECEIVED" ]; then
    JOB_REQUEST=
    build_final_config "$SOURCE"
    return
  fi
  read_received_request
  JOB_REQUEST=$RECEIVED_FOR
  if build_final_config "$RECEIVED"; then
    if ! store_accepted_source; then
      [ "$JOB_LOST" = 0 ] || return 1
      event_log ERROR "$ACTIVE_PROFILE_ID" "the accepted response could not be saved to storage; after a restart the previous one will be used"
      printf '%s\n' "Подписка применена, но не сохранилась на накопитель: после перезапуска контейнера будет использована прежняя" > "$ERROR_FILE"
    fi
    return 0
  fi
  [ "$JOB_LOST" = 0 ] && [ -s "$SOURCE" ] && ! final_is_current || return 1
  rejected_error=$BUILD_ERROR rejected_validation=$BUILD_VALIDATION
  JOB_REQUEST=
  if build_final_config "$SOURCE"; then
    event_log INFO "$ACTIVE_PROFILE_ID" "current settings applied to the last accepted response"
  fi
  BUILD_VALIDATION=$rejected_validation
  build_fail "$rejected_error" "$rejected_validation"
  return 1
}

MIHOMO_PID=
RESTART_REQUESTED=0
STOPPING=0
ROUTING_ACTIVE=0
GATEWAY_PROBE_BLOCKED=

reload() {
  RESTART_REQUESTED=1
  [ -n "$MIHOMO_PID" ] && kill -TERM "$MIHOMO_PID" 2>/dev/null || true
}

stop() {
  STOPPING=1
  [ -n "$MIHOMO_PID" ] && kill -KILL "$MIHOMO_PID" 2>/dev/null || true
  route_cleanup
  gateway_probe_cleanup
  exit 0
}

trap reload USR1 HUP
trap stop TERM INT

write_check_result() {
  wcr_file="$1"
  umask 077
  {
    printf 'STATE=%s\n' "$2"
    printf 'FINISHED_EPOCH=%s\n' "$(date +%s)"
    printf 'MESSAGE_B64=%s\n' "$(b64_encode "${3:-}")"
    printf 'VALIDATION_B64=%s\n' "$(b64_encode "${4:-}")"
  } | publish "$wcr_file"
}

# Проверка из веб-панели: сборка с несохранёнными оверрайдами поверх
# сохранённых настроек. Рабочий конфиг и статус профиля не трогаются.
run_check_job() {
  check_request="$1"
  check_token=${check_request##*/}
  check_token=${check_token%.request}
  case "${check_token#c-}" in ''|*[!0-9-]*) rm -f "$check_request"; return 0 ;; esac
  check_work="$check_request.work.$SELF_PID"
  mv "$check_request" "$check_work" 2>/dev/null || return 0
  check_result="$CHECKS_DIR/$check_token.result"
  check_yaml="$CHECKS_DIR/$check_token.yaml"
  find "$CHECKS_DIR" -type f -mmin +15 2>/dev/null | while IFS= read -r check_old; do rm -f "$check_old"; done
  conf_get "$check_work" PROFILE_ID || true
  check_profile=$CONF_VALUE
  load_state
  if ! set_profile_context "$check_profile"; then
    rm -f "$check_work"
    write_check_result "$check_result" error "Подписка не найдена"
    return 0
  fi
  load_profile
  state_lock
  drop_foreign_answer
  state_unlock
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in *=*) ;; *) continue ;; esac
    key=${line%%=*}
    value=${line#*=}
    case "$key" in
      GLOBAL_OVERRIDE_B64|LOCAL_OVERRIDE_ENABLED|LOCAL_OVERRIDE_B64|LOCAL_MODE|LOCAL_FIND_PROCESS_MODE|LOCAL_LOG_LEVEL|LOCAL_IPV6|LOCAL_STORE_SELECTED|LOCAL_STORE_FAKE_IP|LOCAL_SNIFFER_MODE)
        export "$key=$value"
        ;;
    esac
  done < "$check_work"
  rm -f "$check_work"
  case "$LOCAL_OVERRIDE_ENABLED" in 0|1) ;; *) LOCAL_OVERRIDE_ENABLED=0 ;; esac
  normalize_profile_values
  write_check_result "$check_result" running
  FINAL="$check_yaml"
  BUILD_DRY_RUN=1
  check_source="$SOURCE"
  [ ! -s "$RECEIVED" ] || check_source="$RECEIVED"
  if build_final_config "$check_source"; then
    write_check_result "$check_result" ok "Конфигурация принята Mihomo" "$BUILD_VALIDATION"
  else
    rm -f "$check_yaml"
    write_check_result "$check_result" error "$BUILD_ERROR" "$BUILD_VALIDATION"
  fi
  BUILD_DRY_RUN=0
}

# Хеш конфига, с которым запущено ядро, пишет supervisor при старте и
# стирает при выходе ядра. Совпадение с текущим FINAL значит, что
# перезапускать незачем.
CORE_RUNNING_HASH="$RUNTIME_DIR/core.running.sha256"
file_sha256() {
  { sha256sum "$1" 2>/dev/null || openssl dgst -sha256 -r "$1" 2>/dev/null; } | cut -c1-64
}
core_runs_final() {
  [ -s "$FINAL" ] && [ -s "$CORE_RUNNING_HASH" ] || return 1
  read -r core_running_value < "$CORE_RUNNING_HASH" 2>/dev/null || return 1
  core_final_value=$(file_sha256 "$FINAL")
  [ -n "$core_final_value" ] && [ "$core_running_value" = "$ACTIVE_PROFILE_ID:$core_final_value" ]
}

# Что mihomo не может сменить на лету. Режим перехвата и порты redir/tproxy
# держат правила, которые supervisor ставит вокруг ядра. Secret и адрес
# контроллера горячая перезагрузка (PUT /configs) не перечитывает: они
# задаются только при старте. Остальное — прокси, правила, DNS, sniffer,
# свои листенеры подписки, log-level — ядро применяет без рестарта и без
# обрыва уже открытых соединений. Ключ хранится хешем: в нём secret.
CORE_RUNNING_KEY="$RUNTIME_DIR/core.running.key"
core_restart_key() {
  read_config_stamp "$FINAL" && printf '%s|%s\n' "$ACTIVE_PROFILE_ID" "$STAMP_CORE"
}
core_can_reload() {
  [ -s "$FINAL" ] && [ -s "$CORE_RUNNING_HASH" ] && [ -s "$CORE_RUNNING_KEY" ] || return 1
  read -r core_running_key < "$CORE_RUNNING_KEY" 2>/dev/null || return 1
  read -r core_running_value < "$CORE_RUNNING_HASH" 2>/dev/null || return 1
  case "$core_running_value" in "$ACTIVE_PROFILE_ID":?*) ;; *) return 1 ;; esac
  core_current_key=$(core_restart_key)
  [ -n "$core_current_key" ] && [ "$core_running_key" = "$core_current_key" ]
}

# PUT /configs без пути: ядро перечитывает свой -f, то есть FINAL. busybox
# wget умеет только GET и POST, поэтому запрос пишется руками и уходит
# через nc (busybox nc в Alpine, GNU netcat в armv5). HTTP/1.0: ответив,
# сервер сам закрывает соединение, и nc выходит.
core_soft_reload() {
  CORE_RELOAD_ERROR=
  csr_secret=$(b64_decode_file "$EXTERNAL_UI_SECRET_B64")
  case "$csr_secret" in
    *"
"*|*"$(printf '\r')"*) CORE_RELOAD_ERROR="secret contains a line break"; return 1 ;;
  esac
  csr_request="$RUNTIME_DIR/core.reload.$SELF_PID.request"
  csr_response="$RUNTIME_DIR/core.reload.$SELF_PID.response"
  umask 077
  {
    printf 'PUT /configs?force=true HTTP/1.0\r\n'
    printf 'Host: 127.0.0.1:9090\r\n'
    [ -z "$csr_secret" ] || printf 'Authorization: Bearer %s\r\n' "$csr_secret"
    printf 'Content-Type: application/json\r\n'
    printf 'Content-Length: 2\r\n'
    printf 'Connection: close\r\n\r\n{}'
  } > "$csr_request"
  # Провайдеры подписки ядро грузит внутри запроса, это может занять время.
  timeout -k 5 150 nc 127.0.0.1 9090 < "$csr_request" > "$csr_response" 2>/dev/null
  csr_rc=$?
  rm -f "$csr_request"
  csr_status=$(head -n 1 "$csr_response" 2>/dev/null | tr -d '\r')
  case "$csr_status" in
    "HTTP/1."[01]" 204"*|"HTTP/1."[01]" 200"*)
      rm -f "$csr_response"
      return 0
      ;;
  esac
  if [ -n "$csr_status" ]; then
    csr_body=$(awk 'body { print } /^\r?$/ { body = 1 }' "$csr_response" 2>/dev/null | tr '\r\n' '  ' | head -c 300)
    CORE_RELOAD_ERROR="$csr_status${csr_body:+: $csr_body}"
  else
    CORE_RELOAD_ERROR="controller did not answer (nc exit $csr_rc)"
  fi
  rm -f "$csr_response"
  return 1
}

# Провайдер отказал окончательно: снимаем всё, из чего ядро могло бы снова
# собраться со старыми credentials. Без YAML supervisor не станет его
# пересобирать, а статус error не даёт ему поставить загрузку самому:
# повтор пойдёт по обычному интервалу обновления, и первый успешный ответ
# вернёт подписку в работу. Метаданные остаются ради названия и трафика.
revoke_profile_runtime() {
  revoke_id="$1"
  revoke_reason="$2"
  rm -f "$PROFILES_DIR/$revoke_id.source.yaml" "$RUNTIME_DIR/$revoke_id".*.yaml "$RUNTIME_DIR/$revoke_id".*.request
  [ ! -f "$META" ] || update_source_meta_validation 0 "$revoke_reason"
}

# Переводит ядро на установленный конфиг активной подписки.
apply_active_config() {
  job_id="$1"
  load_state
  [ "$RUN_ENABLED" = 1 ] && [ "$ACTIVE_PROFILE_ID" = "$job_id" ] || return 0
  if [ -f "$JOBS_DIR/$job_id.request" ]; then
    event_log INFO "$job_id" "newer profile update is queued; delaying Mihomo switch"
  elif core_runs_final; then
    # Перезапуск рвёт все соединения через роутер, поэтому ядро, которое
    # уже работает ровно на этом конфиге, не трогаем: иначе каждое
    # плановое обновление с тем же ответом роняло бы трафик.
    event_log INFO "$job_id" "Mihomo already runs this configuration; left running"
  elif core_can_reload; then
    event_log INFO "$job_id" "applying the configuration to the running Mihomo without restart"
    if core_soft_reload; then
      printf '%s:%s\n' "$job_id" "$(file_sha256 "$FINAL")" > "$CORE_RUNNING_HASH.tmp.$SELF_PID" &&
        mv "$CORE_RUNNING_HASH.tmp.$SELF_PID" "$CORE_RUNNING_HASH"
      event_log INFO "$job_id" "configuration reloaded in Mihomo; open connections kept"
    else
      event_log ERROR "$job_id" "Mihomo hot reload failed: $CORE_RELOAD_ERROR; requesting Mihomo restart"
      kill -HUP 1 2>/dev/null || true
    fi
  else
    event_log INFO "$job_id" "requesting Mihomo restart with validated configuration"
    kill -HUP 1 2>/dev/null || true
  fi
}

process_profile_job() {
  JOB_ID="$1" JOB_REQUEST= JOB_HELD=0 JOB_LOST=0
  run_profile_job "$1" "$2"
  release_job
  [ "$JOB_LOST" = 1 ] || return 0
  event_log INFO "$JOB_ID" "the subscription was changed while the job was running; its result is dropped"
  rm -f "$RECEIVED" "$RECEIVED_REQUEST"
  [ ! -f "$JOBS_DIR/$JOB_ID.request" ] || return 0
  conf_get "$PROFILE" SUB_URL_B64 || true
  if [ -z "$CONF_VALUE" ] || ! queue_profile_job_runtime "$JOB_ID" fetch "subscription changed"; then
    rm -f "$STATUS_DIR/$JOB_ID.conf"
  fi
}

run_profile_job() {
  job_id="$1" job_action="$2"
  job_started=$(date +%s)
  # Под блокировкой, чтобы версия и сам профиль были от одного набора.
  state_lock
  read_profiles_rev
  JOB_REV=$PROFILES_REV
  load_state
  set_profile_context "$job_id" || { state_unlock; return 0; }
  load_profile
  drop_foreign_answer
  state_unlock
  [ "$job_action" = fetch ] || have_source || job_action=fetch
  [ "$job_action" != fetch ] || JOB_REQUEST=$(job_request)
  current_http=$(profile_meta_value http_status)
  current_http_line=$(b64_decode_file "$(profile_meta_value http_status_line_b64)")
  current_bytes=$(profile_meta_value bytes)
  valid_number "$current_bytes" || current_bytes=0

  if [ "$job_action" = fetch ]; then
    write_profile_status "$job_id" running downloading fetch "$job_started" 0 "" "" 0 "Downloading subscription" ""
    event_log INFO "$job_id" "subscription download started"
    fetch_rc=0
    fetch_source || fetch_rc=$?
    claim_job || return 0
    job_finished=$(date +%s)
    # Время попытки хранится отдельно от статуса: следом может пройти
    # пересборка, и без него таймер повторял бы неудачную загрузку сразу.
    printf '%s\n' "$job_finished" | publish "$STATUS_DIR/$job_id.attempt" || true
    if [ "$fetch_rc" -ne 0 ]; then
      if [ "$FETCH_REVOKED" = denied ]; then
        revoke_profile_runtime "$job_id" "Subscription access denied by the provider"
        job_error_title="Провайдер отказал в доступе к подписке, рабочая конфигурация снята"
      elif [ "$FETCH_REVOKED" = restricted ]; then
        revoke_profile_runtime "$job_id" "$FETCH_ERROR"
        job_error_title="Подписка истекла, отключена или ограничена по HWID, рабочая конфигурация снята"
      else
        job_error_title="Не удалось обновить подписку"
      fi
      {
        printf '%s\n' "$job_error_title"
        printf '%s\n' "$FETCH_ERROR"
      } > "$ERROR_FILE"
      write_profile_status "$job_id" error download fetch "$job_started" "$job_finished" "$FETCH_HTTP_CODE" "$FETCH_HTTP_LINE" "$FETCH_BYTES" "$FETCH_ERROR" ""
      event_log ERROR "$job_id" "download failed${FETCH_HTTP_TRACE:+: $FETCH_HTTP_TRACE}; $FETCH_ERROR"
      if [ "$FETCH_REVOKED" != 0 ]; then
        load_state
        if [ "$RUN_ENABLED" = 1 ] && [ "$ACTIVE_PROFILE_ID" = "$job_id" ]; then
          event_log INFO "$job_id" "stopping Mihomo: the subscription was revoked"
          kill -HUP 1 2>/dev/null || true
        fi
      elif have_source && ! final_is_current; then
        # Пересборка по новым настройкам могла слиться с этой загрузкой.
        queue_profile_job_runtime "$job_id" rebuild "settings changed"
      fi
      return 0
    fi
    current_http="$FETCH_HTTP_CODE"
    current_http_line="$FETCH_HTTP_LINE"
    current_bytes="$FETCH_BYTES"
    write_profile_status "$job_id" running validating fetch "$job_started" 0 "$current_http" "$current_http_line" "$current_bytes" "Response received; validating configuration" ""
    if [ "$FETCH_SOURCE_CHANGED" = 1 ]; then
      event_log INFO "$job_id" "download completed${FETCH_HTTP_TRACE:+: $FETCH_HTTP_TRACE}; $current_bytes bytes, sha256 ${FETCH_SHA256:-?}; response changed"
    else
      event_log INFO "$job_id" "download completed${FETCH_HTTP_TRACE:+: $FETCH_HTTP_TRACE}; $current_bytes bytes, sha256 ${FETCH_SHA256:-?}; response unchanged"
    fi
  else
    write_profile_status "$job_id" running building rebuild "$job_started" 0 "$current_http" "$current_http_line" "$current_bytes" "Building configuration from saved YAML" ""
    event_log INFO "$job_id" "configuration rebuild started"
  fi

  build_rc=0
  build_profile_config || build_rc=$?
  claim_job || return 0
  if [ "$build_rc" = 0 ]; then
    job_finished=$(date +%s)
    write_profile_status "$job_id" ready ready "$job_action" "$job_started" "$job_finished" "$current_http" "$current_http_line" "$current_bytes" "Configuration accepted by Mihomo" "$BUILD_VALIDATION"
    if [ "${BUILD_UNCHANGED:-0}" = 1 ]; then
      event_log INFO "$job_id" "configuration accepted; unchanged"
    else
      event_log INFO "$job_id" "configuration accepted and installed"
    fi
    release_job
    apply_active_config "$job_id"
  else
    job_finished=$(date +%s)
    job_message="$BUILD_ERROR"
    [ -n "$job_message" ] || job_message="Configuration validation failed"
    write_profile_status "$job_id" error validation "$job_action" "$job_started" "$job_finished" "$current_http" "$current_http_line" "$current_bytes" "$job_message" "$BUILD_VALIDATION"
    release_job
    if [ -s "$FINAL" ]; then
      event_log ERROR "$job_id" "$job_message; previous working configuration was kept"
      # Выбрана другая подписка или применились новые настройки: ядро
      # переходит на то, что для неё есть, а не остаётся на чужом конфиге.
      [ ! -s "$CORE_RUNNING_HASH" ] || core_runs_final || apply_active_config "$job_id"
    else
      event_log ERROR "$job_id" "$job_message"
    fi
  fi
}

# Пока задание ждёт, есть файл .request, пока идёт — .running. Статус для панели
# пишется отдельно и может отстать: воркер умер посреди работы (на роутере это
# обычно OOM) или в памяти не хватило места на новый. Поэтому, занята ли
# подписка, решают файлы, а статус queued или running без них значит, что
# задание потерялось: оно возвращается в очередь.
job_pending() { [ -f "$JOBS_DIR/$1.request" ] || [ -f "$JOBS_DIR/$1.running" ]; }

requeue_lost_job() {
  stalled_id="$1"
  ! job_pending "$stalled_id" || return 1
  conf_get "$STATUS_DIR/$stalled_id.conf" STATE || true
  case "$CONF_VALUE" in queued|running) ;; *) return 1 ;; esac
  conf_get "$STATUS_DIR/$stalled_id.conf" ACTION || true
  stalled_action=$CONF_VALUE
  case "$stalled_action" in fetch|rebuild) ;; *) stalled_action=fetch ;; esac
  set_profile_context "$stalled_id" || return 1
  [ "$stalled_action" = fetch ] || have_source || stalled_action=fetch
  if queue_profile_job_runtime "$stalled_id" "$stalled_action" "interrupted job"; then
    event_log INFO "$stalled_id" "interrupted $stalled_action job queued again"
  else
    write_profile_status "$stalled_id" error "$stalled_action" "$stalled_action" 0 "$(date +%s)" "" "" 0 "Задание было прервано" "" || true
  fi
}

# При старте воркера, в том числе перезапуске сторожем.
requeue_interrupted_jobs() {
  # Пока шло прерванное задание, могло встать новое. Остаётся загрузка, если
  # хоть одно из двух — она: пересборка нового ответа не принесёт. Под
  # блокировкой, потому что очередь пополняет и панель.
  state_lock
  for stalled_job in "$JOBS_DIR"/p-*.running; do
    [ -f "$stalled_job" ] || continue
    stalled_request="${stalled_job%.running}.request"
    if conf_get "$stalled_request" ACTION && [ "$CONF_VALUE" = rebuild ]; then
      conf_get "$stalled_job" ACTION || true
      [ "$CONF_VALUE" = rebuild ] || { mv "$stalled_job" "$stalled_request"; continue; }
    fi
    if [ -f "$stalled_request" ]; then rm -f "$stalled_job"; else mv "$stalled_job" "$stalled_request"; fi
  done
  state_unlock
  for stalled_status in "$STATUS_DIR"/p-*.conf; do
    [ -f "$stalled_status" ] || continue
    stalled_id=${stalled_status##*/}
    stalled_id=${stalled_id%.conf}
    valid_profile_id "$stalled_id" || continue
    [ -f "$PROFILES_DIR/$stalled_id.conf" ] || { rm -f "$stalled_status"; continue; }
    requeue_lost_job "$stalled_id" || true
  done
}

subscription_worker() {
  start_loop subscription
  requeue_interrupted_jobs
  while :; do
    job_found=0
    # Проверку ведёт этот же цикл, поэтому «идёт» здесь — след прерванной.
    for stalled_check in "$CHECKS_DIR"/c-*.result; do
      conf_get "$stalled_check" STATE && [ "$CONF_VALUE" = running ] || continue
      write_check_result "$stalled_check" error "Проверка прервана, запустите её ещё раз" 2>/dev/null || true
    done
    for check_request in "$CHECKS_DIR"/c-*.request; do
      [ -f "$check_request" ] || continue
      job_found=1
      run_check_job "$check_request"
    done
    # Активная подписка первой: после смены общих настроек в очереди все.
    conf_get "$STATE" ACTIVE_PROFILE_ID || true
    for job_request in "$JOBS_DIR/$CONF_VALUE.request" "$JOBS_DIR"/p-*.request; do
      [ -f "$job_request" ] || continue
      job_found=1
      job_id=${job_request##*/}
      job_id=${job_id%.request}
      valid_profile_id "$job_id" || { rm -f "$job_request"; continue; }
      job_work="$JOBS_DIR/$job_id.running"
      mv "$job_request" "$job_work" 2>/dev/null || continue
      conf_get "$job_work" ACTION || true
      job_action=$CONF_VALUE
      # Нечитаемое задание не выбрасывается: загрузка включает и сборку.
      case "$job_action" in fetch|rebuild) ;; *) job_action=fetch ;; esac
      process_profile_job "$job_id" "$job_action"
      # Профиль могли удалить, пока шла загрузка: всё, что задание успело
      # записать, иначе осталось бы на флешке сиротами.
      # Под блокировкой: при восстановлении копии каталог подписок на миг
      # пропадает целиком.
      state_lock
      [ -f "$PROFILES_DIR/$job_id.conf" ] || forget_profile_files "$job_id"
      state_unlock
      # Итог не записался: места нет. Повтор поставит таймер, но не сразу.
      conf_get "$STATUS_DIR/$job_id.conf" STATE || true
      case "$CONF_VALUE" in running) [ -f "$job_request" ] || sleep 30 ;; esac
      rm -f "$job_work"
    done
    [ "$job_found" = 1 ] && sleep 1 || sleep 2
  done
}

# Состояние панели пересчитывается, только когда в state.conf поменялся её
# источник: раньше URL декодировался и маркер читался каждые две секунды.
panel_worker() {
  start_loop panel
  clean_ui_stage
  panel_retry_at=0
  panel_signature=
  panel_url=
  panel_ready_reported=0
  panel_marker=$(cat "$APP_DIR/external-ui.source" 2>/dev/null || true)
  while :; do
    load_state
    if [ "$EXTERNAL_UI_PRESET|$EXTERNAL_UI_URL_B64" != "$panel_signature" ]; then
      panel_signature="$EXTERNAL_UI_PRESET|$EXTERNAL_UI_URL_B64"
      panel_url=$(effective_external_ui_url 2>/dev/null || true)
      panel_ready_reported=0
    fi
    panel_force=0
    if [ -f "$UI_REQUEST" ]; then
      panel_work="$UI_REQUEST.work.$SELF_PID"
      if mv "$UI_REQUEST" "$panel_work" 2>/dev/null; then
        rm -f "$panel_work"
        panel_force=1
      fi
    fi
    if [ -n "$panel_url" ] && { [ "$panel_force" = 1 ] || [ "$panel_marker" != "$panel_url" ] || [ ! -s "$UI_DIR/index.html" ]; }; then
      panel_now=$(date +%s)
      if [ "$panel_force" = 1 ] || [ "$panel_now" -ge "$panel_retry_at" ]; then
        write_ui_status downloading "Downloading Mihomo panel" "$panel_url"
        event_log INFO panel "external UI download started"
        if prepare_external_ui "$panel_force"; then
          write_ui_status ready "Mihomo panel is ready" "$panel_url"
          event_log INFO panel "external UI installed without restarting Mihomo"
          panel_marker=$panel_url
          panel_ready_reported=1
          panel_retry_at=0
        else
          [ -n "$PANEL_ERROR" ] || PANEL_ERROR="Mihomo panel download failed"
          write_ui_status error "$PANEL_ERROR" "$panel_url"
          event_log ERROR panel "$PANEL_ERROR"
          panel_retry_at=$((panel_now + 60))
        fi
      fi
    elif [ "$panel_ready_reported" = 0 ] && [ -s "$UI_DIR/index.html" ]; then
      write_ui_status ready "Mihomo panel is ready" "$panel_url"
      panel_ready_reported=1
    fi
    sleep 2
  done
}

refresh_timer() {
  start_loop timer
  while :; do
    sleep 10
    now=$(date +%s)
    for timer_profile in "$PROFILES_DIR"/p-*.conf; do
      [ -f "$timer_profile" ] || continue
      timer_id=${timer_profile##*/}
      timer_id=${timer_id%.conf}
      set_profile_context "$timer_id" || continue
      load_profile
      ! job_pending "$timer_id" || continue
      ! requeue_lost_job "$timer_id" || continue
      [ -n "$SUB_URL_B64" ] || continue
      timer_attempt=0
      [ ! -f "$STATUS_DIR/$timer_id.attempt" ] || read -r timer_attempt < "$STATUS_DIR/$timer_id.attempt" 2>/dev/null || true
      valid_number "$timer_attempt" || timer_attempt=0
      effective_refresh_seconds
      # Провайдер отказал, но рабочая конфигурация пока оставлена:
      # перепроверяем быстро, чтобы отозванная подписка не жила ещё
      # несколько интервалов.
      timer_denied=
      [ ! -f "$STATUS_DIR/$timer_id.denied" ] || read -r timer_denied timer_request < "$STATUS_DIR/$timer_id.denied" 2>/dev/null || true
      case "$timer_denied" in
        1|2) [ "$EFFECTIVE_REFRESH" -le 300 ] || EFFECTIVE_REFRESH=300 ;;
      esac
      if ! have_source; then
        [ $((now - timer_attempt)) -ge "$EFFECTIVE_REFRESH" ] || continue
        queue_profile_job_runtime "$timer_id" fetch "initial download"
        continue
      fi
      conf_get "$META" fetched_epoch || true
      fetched_epoch=$CONF_VALUE
      valid_number "$fetched_epoch" || fetched_epoch=0
      [ "$timer_attempt" -le "$fetched_epoch" ] || fetched_epoch=$timer_attempt
      [ $((now - fetched_epoch)) -ge "$EFFECTIVE_REFRESH" ] || continue
      queue_profile_job_runtime "$timer_id" fetch "scheduled refresh"
    done
  done
}

write_core_status() {
  umask 077
  {
    printf 'STATE=%s\n' "$1"
    printf 'PROFILE_ID=%s\n' "${2:-}"
    printf 'EXIT_CODE=%s\n' "${3:-}"
    printf 'FAST_FAILS=%s\n' "${4:-0}"
    printf 'RETRY_IN=%s\n' "${5:-0}"
    printf 'UPDATED_EPOCH=%s\n' "$(date +%s)"
    printf 'REASON_B64=%s\n' "$(b64_encode "${6:-}")"
  } | publish "$CORE_STATUS"
}

# Вывод ядра идёт через FIFO в awk: тот печатает его в журнал контейнера, как
# раньше, и дописывает в кольцевой файл для веб-панели. Через FIFO, а не
# через конвейер, чтобы $! остался PID самого mihomo.
CORE_LOG_PID=
start_core() {
  if [ -f "$CORE_LOG" ]; then
    core_log_size=$(wc -c < "$CORE_LOG")
    valid_number "$core_log_size" || core_log_size=0
    [ "$core_log_size" -le 262144 ] || mv -f "$CORE_LOG" "$CORE_LOG.1"
  fi
  printf '===== %s · %s · %s =====\n' "$(date +'%Y-%m-%d %H:%M:%S')" "$1" "$(core_version)" >> "$CORE_LOG"
  CORE_LOG_PID=
  rm -f "$CORE_FIFO"
  if mkfifo "$CORE_FIFO" 2>/dev/null; then
    awk -v f="$CORE_LOG" '{
      print; fflush()
      print >> f; fflush(f)
      if (++n >= 1500) { close(f); system("mv -f \"" f "\" \"" f ".1\""); n = 0 }
    }' < "$CORE_FIFO" &
    CORE_LOG_PID=$!
    mihomo -d "$MIHOMO_DIR" -f "$FINAL" > "$CORE_FIFO" 2>&1 &
  else
    mihomo -d "$MIHOMO_DIR" -f "$FINAL" &
  fi
  MIHOMO_PID=$!
}

# Причина падения — последняя строка error/fatal/panic текущего запуска.
core_exit_reason() {
  awk '
    /^===== / { line = "" ; next }
    /level=(error|fatal)|^panic:|^fatal error:/ { line = $0 }
    END {
      if (line == "") exit
      if (match(line, /msg="[^"]*"/)) line = substr(line, RSTART + 5, RLENGTH - 6)
      print substr(line, 1, 400)
    }
  ' "$CORE_LOG" 2>/dev/null
}

# Новый конфиг прошёл mihomo -t, но ядро с ним не живёт: возвращаем прошлый
# рабочий, а упавший запоминаем, чтобы плановое обновление не поставило его
# снова.
rollback_final_config() {
  rollback_reason="$1"
  [ -s "$FINAL_PREVIOUS" ] || return 1
  cmp -s "$FINAL_PREVIOUS" "$FINAL" && return 1
  mv "$FINAL" "$FINAL_FAILED" || return 1
  mv "$FINAL_PREVIOUS" "$FINAL" || { mv "$FINAL_FAILED" "$FINAL"; return 1; }
  rollback_message="Новая конфигурация не запускается в Mihomo, возвращена предыдущая рабочая"
  {
    printf '%s\n' "$rollback_message"
    [ -z "$rollback_reason" ] || printf '%s\n' "$rollback_reason"
  } > "$ERROR_FILE"
  update_source_meta_validation 0 "$rollback_message${rollback_reason:+: $rollback_reason}"
  # Вместе с конфигом возвращается и ответ, из которого он собран: иначе после
  # перезапуска контейнера ядро снова получило бы тот, с которым не живёт.
  read_config_stamp "$FINAL_FAILED" || true
  rollback_failed_source=$STAMP_SOURCE
  read_config_stamp "$FINAL" || true
  if [ -n "$STAMP_SOURCE" ] && [ "$STAMP_SOURCE" != "$rollback_failed_source" ] && [ -s "$SOURCE_PREVIOUS" ] &&
     [ "$(file_sha256 "$SOURCE_PREVIOUS" | cut -c1-16)" = "$STAMP_SOURCE" ] &&
     [ "$(file_sha256 "$SOURCE" | cut -c1-16)" = "$rollback_failed_source" ]; then
    if [ ! -s "$RECEIVED" ]; then
      cp "$SOURCE" "$RECEIVED" 2>/dev/null && mv "$ACCEPTED_REQUEST" "$RECEIVED_REQUEST" 2>/dev/null ||
        rm -f "$RECEIVED" "$RECEIVED_REQUEST"
    fi
    persist_file_if_changed "$SOURCE_PREVIOUS" "$SOURCE" ||
      event_log ERROR "$ACTIVE_PROFILE_ID" "the previous response could not be put back to storage"
  fi
  rollback_version_file="$STATUS_DIR/$ACTIVE_PROFILE_ID.version"
  rollback_version=$(cat "$rollback_version_file" 2>/dev/null || printf '0')
  valid_number "$rollback_version" || rollback_version=0
  printf '%s\n' "$((rollback_version + 1))" | publish "$rollback_version_file" || true
  event_log ERROR "$ACTIVE_PROFILE_ID" "$rollback_message"
  return 0
}

rebuild_pending() {
  conf_get "$JOBS_DIR/$1.request" ACTION && [ "$CONF_VALUE" = rebuild ] && return 0
  conf_get "$STATUS_DIR/$1.conf" ACTION && [ "$CONF_VALUE" = rebuild ] || return 1
  conf_get "$STATUS_DIR/$1.conf" STATE || return 1
  case "$CONF_VALUE" in queued|running) return 0 ;; esac
  return 1
}

supervisor() {
  CORE_FAST_FAILS=0
  core_profile=
  while [ "$STOPPING" = 0 ]; do
    load_state
    if [ "$RUN_ENABLED" != 1 ]; then
      gateway_probe_block || true
      if [ "$ROUTING_ACTIVE" = 1 ]; then
        route_cleanup
        ROUTING_ACTIVE=0
        log "network interception stopped and cleaned"
      fi
      if [ "$core_profile" != stopped ]; then
        write_core_status stopped
        core_profile=stopped
        CORE_FAST_FAILS=0
      fi
      RESTART_REQUESTED=0
      sleep 1
      continue
    fi

    active_id="$ACTIVE_PROFILE_ID"
    set_profile_context "$active_id" || { gateway_probe_block || true; sleep 2; continue; }
    load_profile
    if [ ! -s "$FINAL" ]; then
      gateway_probe_block || true
      active_job_state=$(awk -F= '$1 == "STATE" { print $2; exit }' "$STATUS_DIR/$active_id.conf" 2>/dev/null || true)
      if [ ! -f "$JOBS_DIR/$active_id.request" ]; then
        case "$active_job_state" in
          ''|idle|ready)
            if have_source; then
              queue_profile_job_runtime "$active_id" rebuild "runtime needs final configuration"
            else
              queue_profile_job_runtime "$active_id" fetch "runtime needs subscription"
            fi
            ;;
        esac
      fi
      sleep 1
      continue
    fi

    # Настройки сменились, и пересборка уже в очереди: прежний конфиг не
    # запускается ради нескольких секунд.
    if ! final_is_current && rebuild_pending "$active_id"; then
      gateway_probe_block || true
      sleep 1
      continue
    fi

    [ "$core_profile" = "$active_id" ] || CORE_FAST_FAILS=0
    core_profile=$active_id
    RESTART_REQUESTED=0
    gateway_probe_block || true
    route_cleanup
    ROUTING_ACTIVE=0
    load_state
    set_profile_context "$active_id" || { sleep 2; continue; }
    load_profile
    use_final_route
    if ! route_pre_start > "$RUNTIME_DIR/route.log" 2>&1; then
      printf '%s\n' "Failed to apply pre-start routing rules" > "$ERROR_FILE"
      event_log ERROR "$active_id" "routing pre-start failed"
      sleep 5
      continue
    fi
    case "$ROUTE_MODE" in tproxy|redir-tproxy) ROUTING_ACTIVE=1 ;; esac
    event_log INFO "$active_id" "starting Mihomo ($(core_version))"
    printf '%s:%s\n' "$active_id" "$(file_sha256 "$FINAL")" > "$CORE_RUNNING_HASH.tmp" &&
      mv "$CORE_RUNNING_HASH.tmp" "$CORE_RUNNING_HASH"
    core_restart_key > "$CORE_RUNNING_KEY.tmp" && mv "$CORE_RUNNING_KEY.tmp" "$CORE_RUNNING_KEY"
    start_core "$active_id"
    core_pid=$MIHOMO_PID
    core_started=$(date +%s)
    write_core_status running "$active_id" "" "$CORE_FAST_FAILS"
    if ! route_post_start >> "$RUNTIME_DIR/route.log" 2>&1; then
      printf '%s\n' "Failed to apply post-start routing rules" > "$ERROR_FILE"
      kill -TERM "$core_pid" 2>/dev/null || true
    else
      if [ "$ROUTE_MODE" = redir-tun ]; then
        ROUTING_ACTIVE=1
        watch_tun_route "$core_pid" &
      fi
      if kill -0 "$core_pid" 2>/dev/null; then
        gateway_probe_allow
      fi
    fi
    # wait прерывается пойманным сигналом раньше, чем ядро завершится, и
    # новый запуск упёрся бы в ещё занятые порты старого.
    wait "$core_pid"
    rc=$?
    while kill -0 "$core_pid" 2>/dev/null; do
      wait "$core_pid"
      rc=$?
    done
    MIHOMO_PID=
    rm -f "$CORE_RUNNING_HASH" "$CORE_RUNNING_KEY"
    [ -z "$CORE_LOG_PID" ] || wait "$CORE_LOG_PID" 2>/dev/null
    gateway_probe_block || true
    route_cleanup
    ROUTING_ACTIVE=0
    [ "$STOPPING" = 1 ] && break
    if [ "$RESTART_REQUESTED" = 1 ]; then
      CORE_FAST_FAILS=0
      continue
    fi
    core_runtime=$(( $(date +%s) - core_started ))
    if [ "$core_runtime" -lt 30 ]; then
      CORE_FAST_FAILS=$((CORE_FAST_FAILS + 1))
    else
      CORE_FAST_FAILS=1
    fi
    core_reason=$(core_exit_reason)
    event_log ERROR "$active_id" "Mihomo exited with code $rc${core_reason:+: $core_reason}"
    if [ "$CORE_FAST_FAILS" -ge 3 ]; then
      state_lock
      core_rolled_back=0
      ! rollback_final_config "$core_reason" || core_rolled_back=1
      state_unlock
      if [ "$core_rolled_back" = 1 ]; then
        CORE_FAST_FAILS=0
        continue
      fi
    fi
    # Повторы реже с каждым быстрым падением подряд: 5, 10, 20, 40, 60 секунд.
    core_delay=5
    core_step=1
    while [ "$core_step" -lt "$CORE_FAST_FAILS" ] && [ "$core_delay" -lt 60 ]; do
      core_delay=$((core_delay * 2))
      core_step=$((core_step + 1))
    done
    [ "$core_delay" -le 60 ] || core_delay=60
    write_core_status crashed "$active_id" "$rc" "$CORE_FAST_FAILS" "$core_delay" "$core_reason"
    sleep "$core_delay"
  done
}

network_settings_watcher() {
  start_loop network
  applied_signature=$(cat "$NETWORK_SIGNATURE_FILE" 2>/dev/null || true)
  while :; do
    sleep 2
    load_state
    network_signature
    current_signature=$NETWORK_SIGNATURE
    [ "$current_signature" != "$applied_signature" ] || continue
    if apply_network_settings 0 > "$RUNTIME_DIR/network.log" 2>&1; then
      applied_signature=$current_signature
      printf '%s' "$applied_signature" > "$NETWORK_SIGNATURE_FILE"
      log "Alpine network settings changed and applied"
    else
      log "WARNING: changed Alpine network settings could not be applied"
      sleep 3
    fi
  done
}

sh "$MIHOMO_DIR/scripts/05-fw-modules.sh" || log "WARNING: firewall backend setup was incomplete"
for persistent_error in "$PROFILES_DIR"/p-*.error.txt; do
  [ -f "$persistent_error" ] || continue
  persistent_error_name=${persistent_error##*/}
  persistent_error_id=${persistent_error_name%.error.txt}
  if valid_profile_id "$persistent_error_id" && [ -s "$persistent_error" ] && [ ! -s "$ERRORS_DIR/$persistent_error_id.txt" ]; then
    cp "$persistent_error" "$ERRORS_DIR/$persistent_error_id.txt" 2>/dev/null || true
  fi
  rm -f "$persistent_error"
done
load_state
network_signature
startup_network_signature=$NETWORK_SIGNATURE
if apply_network_settings 1 > "$RUNTIME_DIR/network.log" 2>&1; then
  printf '%s' "$startup_network_signature" > "$NETWORK_SIGNATURE_FILE"
  log "Alpine network settings applied"
else
  rm -f "$NETWORK_SIGNATURE_FILE"
  log "WARNING: Alpine network settings could not be applied"
fi
route_cleanup
rm -f "$CORE_RUNNING_HASH" "$CORE_RUNNING_KEY" "$RUNTIME_DIR"/core.reload.*
gateway_probe_block || log "WARNING: ICMP gateway probe could not be blocked"
start_httpd() { httpd -f -p 80 -h "$WEBROOT" -c "$HTTPD_CONF" & HTTPD_PID=$!; }
start_network_watcher() { network_settings_watcher & NETWORK_WATCHER_PID=$!; }
start_panel_worker() { panel_worker & PANEL_WORKER_PID=$!; }
start_subscription_worker() { subscription_worker & SUBSCRIPTION_WORKER_PID=$!; }
start_refresh_timer() { refresh_timer & REFRESH_TIMER_PID=$!; }

# Сторож веб-сервера и фоновых циклов. Без него процесс, убитый OOM на
# слабом роутере, пропадал до перезапуска контейнера: панель не открывалась
# или подписки переставали обновляться. Живёт в подшелле, поэтому цикл
# бесконечный: с завершением PID 1 его снимет ядро.
watchdog() {
  adopt_self_pid
  while :; do
    sleep 5
    if ! kill -0 "$HTTPD_PID" 2>/dev/null; then
      event_log ERROR system "web server stopped; restarting it"
      start_httpd
    fi
    if ! kill -0 "$SUBSCRIPTION_WORKER_PID" 2>/dev/null; then
      event_log ERROR system "subscription worker stopped; restarting it"
      start_subscription_worker
    fi
    if ! kill -0 "$REFRESH_TIMER_PID" 2>/dev/null; then
      event_log ERROR system "refresh timer stopped; restarting it"
      start_refresh_timer
    fi
    if ! kill -0 "$PANEL_WORKER_PID" 2>/dev/null; then
      event_log ERROR system "panel worker stopped; restarting it"
      start_panel_worker
    fi
    if ! kill -0 "$NETWORK_WATCHER_PID" 2>/dev/null; then
      event_log ERROR system "network settings watcher stopped; restarting it"
      start_network_watcher
    fi
  done
}

setup_auth
build_webroot
start_httpd
log "web UI started on :80"
start_network_watcher
start_panel_worker
start_subscription_worker
start_refresh_timer
watchdog &
supervisor
