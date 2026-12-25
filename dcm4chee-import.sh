#!/bin/bash
#
# dcm4chee-import.sh
# Register existing DICOM files on disk into dcm4chee-arc storage, in batches,
# with resumable state, failed-file isolation and optional Telegram reports.
#
# Contributor: Rum Haidar Fauzan, S.Kom.
#

set -o pipefail
shopt -s nullglob

# Values from .env never override variables already set in the environment.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ENV_FILE:-$SCRIPT_DIR/.env}"

load_env() {
    local FILE="$1" LINE KEY VAL

    [[ -f "$FILE" ]] || return 1

    while IFS= read -r LINE || [[ -n "$LINE" ]]; do
        LINE="${LINE%$'\r'}"
        [[ "$LINE" =~ ^[[:space:]]*(#|$) ]] && continue

        if [[ "$LINE" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=(.*)$ ]]; then
            KEY="${BASH_REMATCH[2]}"
            VAL="${BASH_REMATCH[3]}"
            VAL="${VAL#"${VAL%%[![:space:]]*}"}"
            VAL="${VAL%"${VAL##*[![:space:]]}"}"

            if [[ "$VAL" =~ ^\"(.*)\"$ || "$VAL" =~ ^\'(.*)\'$ ]]; then
                VAL="${BASH_REMATCH[1]}"
            fi

            [[ -z "${!KEY+exists}" ]] && printf -v "$KEY" '%s' "$VAL"
        fi
    done < "$FILE"

    return 0
}

ENV_LOADED=false
load_env "$ENV_FILE" && ENV_LOADED=true

STORAGE_DIR="${STORAGE_DIR:-/media/pacs/fs1}"
STATE_DIR="${STATE_DIR:-$HOME/.dcm4chee-import}"

DCM4CHEE_BASE_URL="${DCM4CHEE_BASE_URL:-http://localhost:8080/dcm4chee-arc}"
PACS_AET="${PACS_AET:-DCM4CHEE}"
STORAGE_ID="${STORAGE_ID:-fs1}"
API_URL="${API_URL:-${DCM4CHEE_BASE_URL%/}/aets/${PACS_AET}/rs/instances/storage/${STORAGE_ID}}"

KEYCLOAK_URL="${KEYCLOAK_URL:-https://localhost:8843/realms/dcm4che/protocol/openid-connect/token}"
USERNAME="${KEYCLOAK_USERNAME:-}"
PASSWORD="${KEYCLOAK_PASSWORD:-}"

BATCH_SIZE="${BATCH_SIZE:-5000}"
MAX_RETRY="${MAX_RETRY:-10}"
RETRY_DELAY="${RETRY_DELAY:-5}"

# On a rejected batch, split it in half recursively to isolate the bad file(s).
SPLIT_ON_FAIL="${SPLIT_ON_FAIL:-true}"
SPLIT_RETRY="${SPLIT_RETRY:-2}"

EXCLUDE_NAMES=("*.md5")

# Folder layouts tried when a target is given as a date (strftime format).
DATE_LAYOUTS=("%Y/%m/%d" "%Y/%Y%m%d" "%Y-%m-%d" "%Y%m%d")

TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-}"
TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-}"

usage() {
    cat <<EOF
dcm4chee-import.sh - contributor: Rum Haidar Fauzan, S.Kom.

Usage:
  $0 [OPTIONS] <TARGET> [TARGET ...]

TARGET can be:
  - any folder (relative to $STORAGE_DIR, or an absolute path inside it)
      $0 .                       (entire storage)
      $0 2025/08                 $0 "studies/CT/patient A"
      $0 /media/pacs/fs1/xyz
  - a year / date (matched against layouts: ${DATE_LAYOUTS[*]})
      $0 2025                    $0 2022-2026
      $0 2025-03-15              $0 2025-03-01-2025-03-31
      $0 2024,2025-03-15

OPTIONS:
  --status    Show progress of all saved targets
  --reset     Delete saved state of the given targets and start over
  -h, --help  Show this help

Config file : $ENV_FILE
State dir   : $STATE_DIR
Re-running the same command RESUMES from pending/failed batches.
EOF
    exit "${1:-1}"
}

MODE="run"
RESET=false
declare -a ARGS=()

while (( $# )); do
    case "$1" in
        --status)  MODE="status" ;;
        --reset)   RESET=true ;;
        -h|--help) usage 0 ;;
        --)        shift; ARGS+=("$@"); break ;;
        -*)        echo "[ERROR] Unknown option: $1"; usage 1 ;;
        *)         ARGS+=("$1") ;;
    esac
    shift
done

if ! [[ "$BATCH_SIZE" =~ ^[1-9][0-9]*$ ]]; then
    echo "[ERROR] Invalid BATCH_SIZE: $BATCH_SIZE"
    exit 1
fi

for CMD in curl jq find split date md5sum sed head tail wc tr; do
    if ! command -v "$CMD" >/dev/null 2>&1; then
        echo "[ERROR] Missing dependency: $CMD"
        exit 1
    fi
done

if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 2) )); then
    now_ts()  { printf '%(%Y-%m-%d %H:%M:%S)T' -1; }
    now_sec() { printf '%(%s)T' -1; }
else
    now_ts()  { date '+%Y-%m-%d %H:%M:%S'; }
    now_sec() { date '+%s'; }
fi

log() {
    printf '[%s] %s\n' "$(now_ts)" "$*"
}

log_err() {
    printf '[%s] %s\n' "$(now_ts)" "$*" >&2
}

format_duration() {
    local TOTAL="${1:-0}" D H M S

    (( TOTAL < 0 )) && TOTAL=0
    D=$(( TOTAL / 86400 ))
    H=$(( (TOTAL % 86400) / 3600 ))
    M=$(( (TOTAL % 3600) / 60 ))
    S=$(( TOTAL % 60 ))

    if (( D > 0 )); then
        printf '%dd %02dh %02dm %02ds' "$D" "$H" "$M" "$S"
    else
        printf '%02dh %02dm %02ds' "$H" "$M" "$S"
    fi
}

send_tele() {
    local MSG="$1" RESP TRY

    [[ -z "$TELEGRAM_BOT_TOKEN" || -z "$TELEGRAM_CHAT_ID" ]] && return 0

    for TRY in 1 2 3; do
        RESP=$(curl -sS --max-time 15 \
            -X POST \
            "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
            --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
            --data-urlencode "text=${MSG}" \
            --data-urlencode "parse_mode=HTML" 2>&1)

        if [[ "$(echo "$RESP" | jq -r '.ok // false' 2>/dev/null)" == "true" ]]; then
            log "[TELE] Sent."
            return 0
        fi

        log_err "[TELE] Send failed ($TRY/3): $RESP"
        sleep 2
    done

    return 0
}

get_token() {
    local RESPONSE HTTP_CODE BODY TOKEN CURL_EXIT ERROR

    log_err "[AUTH] Requesting token from Keycloak..."

    RESPONSE=$(curl -sS -k \
        --connect-timeout 10 \
        --max-time 30 \
        -w '\n%{http_code}' \
        -X POST "$KEYCLOAK_URL" \
        -H "Content-Type: application/x-www-form-urlencoded" \
        --data-urlencode "client_id=dcm4chee-arc-ui" \
        --data-urlencode "grant_type=password" \
        --data-urlencode "username=$USERNAME" \
        --data-urlencode "password=$PASSWORD")

    CURL_EXIT=$?

    if (( CURL_EXIT != 0 )); then
        log_err "[AUTH ERROR] curl failed, exit code: $CURL_EXIT"
        return 1
    fi

    HTTP_CODE="${RESPONSE##*$'\n'}"
    BODY="${RESPONSE%$'\n'*}"
    TOKEN=$(echo "$BODY" | jq -r '.access_token // empty' 2>/dev/null)

    if [[ -z "$TOKEN" ]]; then
        ERROR=$(echo "$BODY" | jq -r '.error_description // .error // "Unknown response"' 2>/dev/null)
        log_err "[AUTH ERROR] HTTP: $HTTP_CODE"
        log_err "[AUTH ERROR] Detail: $ERROR"
        return 1
    fi

    log_err "[AUTH] Token acquired."
    printf '%s' "$TOKEN"
}

valid_date() {
    local DATE="$1" PARSED

    [[ "$DATE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 1
    PARSED=$(date -d "$DATE" '+%Y-%m-%d' 2>/dev/null) || return 1
    [[ "$PARSED" == "$DATE" ]]
}

count_lines() {
    local N=0 F

    for F in "$@"; do
        [[ -f "$F" ]] && N=$(( N + $(wc -l < "$F") ))
    done

    echo "$N"
}

# Print a path relative to the storage root.
# Returns 1 if the folder does not exist, 2 if it lies outside the storage.
to_rel() {
    local P="$1" ABS

    [[ "$P" != /* ]] && P="$STORAGE_REAL/$P"
    [[ -d "$P" ]] || return 1

    ABS=$(cd "$P" 2>/dev/null && pwd) || return 1

    if [[ "$ABS" == "$STORAGE_REAL" ]]; then
        printf '.'
        return 0
    fi

    if [[ "$ABS" != "$STORAGE_REAL"/* ]]; then
        log_err "[ERROR] Folder is outside the storage ($STORAGE_REAL): $1"
        return 2
    fi

    printf '%s' "${ABS#"$STORAGE_REAL"/}"
}

state_path_for() {
    local REL="$1" NAME HASH

    HASH=$(printf '%s|%s' "$STORAGE_REAL" "$REL" | md5sum | cut -c1-10)
    NAME="${REL//\//_}"
    NAME="${NAME//[^A-Za-z0-9._-]/_}"
    NAME="${NAME:0:60}"

    printf '%s/%s_%s' "$STATE_DIR" "$NAME" "$HASH"
}

STORAGE_REAL=$(cd "$STORAGE_DIR" 2>/dev/null && pwd) || {
    echo "[ERROR] Storage not found: $STORAGE_DIR"
    exit 1
}

cd "$STORAGE_REAL" || exit 1

mkdir -p "$STATE_DIR" || {
    echo "[ERROR] Cannot create state directory: $STATE_DIR"
    exit 1
}

is_target_active() {
    local ST_DIR="$1" ACTIVE_PID="" ACTIVE_SINCE="" CMDLINE="" SELF_NAME="${BASH_SOURCE[0]##*/}"

    [[ -f "$ST_DIR/active" ]] || return 1

    # shellcheck disable=SC1090
    source "$ST_DIR/active" 2>/dev/null || return 1

    [[ "$ACTIVE_PID" =~ ^[0-9]+$ ]] || return 1
    kill -0 "$ACTIVE_PID" 2>/dev/null || return 1

    if [[ -r "/proc/$ACTIVE_PID/cmdline" ]]; then
        CMDLINE=$(tr '\0' ' ' < "/proc/$ACTIVE_PID/cmdline" 2>/dev/null)
        [[ "$CMDLINE" == *"$SELF_NAME"* ]] || return 1
    fi

    return 0
}

get_target_elapsed() {
    local ST_DIR="$1" SAVED=0 NOW EXTRA=0 ACTIVE_PID="" ACTIVE_SINCE=""

    if [[ -f "$ST_DIR/elapsed" ]]; then
        SAVED=$(<"$ST_DIR/elapsed")
        [[ "$SAVED" =~ ^[0-9]+$ ]] || SAVED=0
    fi

    if is_target_active "$ST_DIR"; then
        # shellcheck disable=SC1090
        source "$ST_DIR/active" 2>/dev/null
        if [[ "$ACTIVE_SINCE" =~ ^[0-9]+$ ]]; then
            NOW=$(now_sec)
            EXTRA=$(( NOW - ACTIVE_SINCE ))
            (( EXTRA < 0 )) && EXTRA=0
        fi
    fi

    echo $(( SAVED + EXTRA ))
}

if [[ "$MODE" == "status" ]]; then
    echo
    printf '%-10s %10s %10s %10s %15s  %s\n' "STATUS" "TOTAL" "SUCCESS" "REMAINING" "ELAPSED" "FOLDER"
    printf '%s\n' "------------------------------------------------------------------------------------------"

    for META in "$STATE_DIR"/.[!.]*/meta "$STATE_DIR"/..?*/meta "$STATE_DIR"/[!.]*/meta; do
        D="${META%/meta}"

        unset META_PATH META_TOTAL
        # shellcheck disable=SC1090
        source "$META"

        DONE=$(count_lines "$D"/chunks/*.done)
        TOTAL="${META_TOTAL:-?}"
        ELAPSED=$(format_duration "$(get_target_elapsed "$D")")

        if [[ -f "$D/COMPLETE" ]]; then
            ST="DONE"
        elif [[ -f "$D/LIST_OK" ]]; then
            if is_target_active "$D"; then
                ST="RUNNING"
            else
                ST="STOPPED"
            fi
        else
            if is_target_active "$D"; then
                ST="INDEXING"
            else
                ST="STOPPED"
            fi
        fi

        if [[ "$TOTAL" =~ ^[0-9]+$ ]]; then
            LEFT=$(( TOTAL - DONE ))
        else
            LEFT="?"
        fi

        printf '%-10s %10s %10s %10s %15s  %s\n' "$ST" "$TOTAL" "$DONE" "$LEFT" "$ELAPSED" "$META_PATH"
    done

    echo
    exit 0
fi

(( ${#ARGS[@]} > 0 )) || usage 1

[[ "$ENV_LOADED" != true ]] && log "[WARN] .env file not found: $ENV_FILE"

if [[ -n "$USERNAME" && -n "$PASSWORD" ]]; then
    AUTH_ENABLED=true
elif [[ -z "$USERNAME" && -z "$PASSWORD" ]]; then
    AUTH_ENABLED=false
    log "[INFO] Keycloak not configured, sending requests without authentication."
else
    log "[ERROR] Set both KEYCLOAK_USERNAME and KEYCLOAK_PASSWORD (or leave both empty)."
    exit 1
fi

if [[ -z "$TELEGRAM_BOT_TOKEN" || -z "$TELEGRAM_CHAT_ID" ]]; then
    log "[INFO] Telegram not configured, notifications disabled."
fi

log "[INFO] API URL: $API_URL"

# Prevent two instances from working on the same state.
if command -v flock >/dev/null 2>&1; then
    exec 9>"$STATE_DIR/.lock"
    if ! flock -n 9; then
        log "[ERROR] Another instance is already running (lock: $STATE_DIR/.lock)"
        exit 1
    fi
fi

declare -a TARGETS=()
declare -A SEEN=()
declare -A LABELS=()

add_target() {
    local REL="$1" LABEL="${2:-$1}"

    if [[ -z "${SEEN[$REL]+exists}" ]]; then
        TARGETS+=("$REL")
        SEEN["$REL"]=1
        LABELS["$REL"]="$LABEL"
    fi
}

resolve_date() {
    local D="$1" FMT CAND REL

    for FMT in "${DATE_LAYOUTS[@]}"; do
        CAND=$(date -d "$D" "+$FMT")
        if REL=$(to_rel "$CAND" 2>/dev/null); then
            add_target "$REL" "$D"
            return 0
        fi
    done

    log "[SKIP] No folder found for date $D"
}

resolve_part() {
    local PART="$1" REL RC START_DATE END_DATE CURRENT_DATE START_YEAR END_YEAR Y YS

    REL=$(to_rel "$PART")
    RC=$?

    if (( RC == 0 )); then
        add_target "$REL" "$PART"
        return 0
    elif (( RC == 2 )); then
        exit 1
    fi

    if [[ "$PART" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2})-([0-9]{4}-[0-9]{2}-[0-9]{2})$ ]]; then
        START_DATE="${BASH_REMATCH[1]}"
        END_DATE="${BASH_REMATCH[2]}"

        if ! valid_date "$START_DATE" || ! valid_date "$END_DATE"; then
            log "[ERROR] Invalid date: $PART"
            exit 1
        fi

        if [[ "$START_DATE" > "$END_DATE" ]]; then
            log "[ERROR] Start date is after end date: $PART"
            exit 1
        fi

        CURRENT_DATE="$START_DATE"
        while [[ ! "$CURRENT_DATE" > "$END_DATE" ]]; do
            resolve_date "$CURRENT_DATE"
            CURRENT_DATE=$(date -d "$CURRENT_DATE + 1 day" '+%Y-%m-%d')
        done

    elif [[ "$PART" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
        if ! valid_date "$PART"; then
            log "[ERROR] Invalid date: $PART"
            exit 1
        fi
        resolve_date "$PART"

    elif [[ "$PART" =~ ^([0-9]{4})-([0-9]{4})$ ]]; then
        START_YEAR="${BASH_REMATCH[1]}"
        END_YEAR="${BASH_REMATCH[2]}"

        if (( 10#$START_YEAR > 10#$END_YEAR )); then
            log "[ERROR] Invalid year range: $PART"
            exit 1
        fi

        for ((Y=10#$START_YEAR; Y<=10#$END_YEAR; Y++)); do
            YS=$(printf '%04d' "$Y")
            if REL=$(to_rel "$YS" 2>/dev/null); then
                add_target "$REL" "$YS"
            else
                log "[SKIP] Folder not found: $YS"
            fi
        done

    elif [[ "$PART" =~ ^[0-9]{4}$ ]]; then
        log "[SKIP] Folder not found: $PART"

    else
        log "[ERROR] Unknown folder or format: $PART"
        exit 1
    fi
}

for ARG in "${ARGS[@]}"; do
    # An existing folder is used as-is, even if its name contains commas.
    if to_rel "$ARG" >/dev/null 2>&1; then
        resolve_part "$ARG"
        continue
    fi

    IFS=',' read -ra PARTS <<< "$ARG"
    for PART in "${PARTS[@]}"; do
        [[ -n "$PART" ]] && resolve_part "$PART"
    done
done

if (( ${#TARGETS[@]} == 0 )); then
    log "[INFO] Nothing to process."
    exit 0
fi

# Build the file list once per target and keep it in the state directory.
prepare_list() {
    local STATE="$1" REL="$2" N TOTAL T0
    local -a EX=() PS

    [[ -f "$STATE/LIST_OK" ]] && return 0

    log "[INDEX] Building file list for: $REL"
    T0=$SECONDS

    rm -rf "$STATE/chunks" "$STATE/chunks.tmp"
    mkdir -p "$STATE/chunks.tmp" || return 1

    for N in "${EXCLUDE_NAMES[@]}"; do
        EX+=(! -name "$N")
    done

    find "$REL" -type f -size +0c "${EX[@]}" -print 2>"$STATE/find_errors.log" |
        sed 's|^\./||' |
        split -a 6 -d -l "$BATCH_SIZE" - "$STATE/chunks.tmp/chunk_"

    PS=("${PIPESTATUS[@]}")

    if (( PS[1] != 0 || PS[2] != 0 )); then
        log "[ERROR] Failed to build file list."
        return 1
    fi

    (( PS[0] != 0 )) && log "[WARN] Some files/folders could not be read, see: $STATE/find_errors.log"

    mv "$STATE/chunks.tmp" "$STATE/chunks" || return 1

    TOTAL=$(count_lines "$STATE"/chunks/chunk_*)

    {
        printf 'META_PATH=%q\n'    "$REL"
        printf 'META_TOTAL=%q\n'   "$TOTAL"
        printf 'META_INDEXED=%q\n' "$(now_ts)"
    } > "$STATE/meta"

    touch "$STATE/LIST_OK"
    log "[INDEX] Done: $TOTAL files ($(( SECONDS - T0 ))s)"
}

LAST_HTTP=""
LAST_ERR=""
RESP_FILE="$STATE_DIR/.http_response.$$"
CURL_ERR_FILE="$STATE_DIR/.curl_err.$$"
CURRENT_STATE=""
SLICE_START=0
SESSION_ELAPSED=0

write_active() {
    local ST_DIR="$1" SINCE="$2"

    {
        printf 'ACTIVE_PID=%q\n'   "$$"
        printf 'ACTIVE_SINCE=%q\n' "$SINCE"
    } > "$ST_DIR/active.tmp" && mv "$ST_DIR/active.tmp" "$ST_DIR/active"
}

start_target_timer() {
    CURRENT_STATE="$1"
    SESSION_ELAPSED=0
    SLICE_START=$(now_sec)
    write_active "$CURRENT_STATE" "$SLICE_START"
}

checkpoint_elapsed() {
    local NOW DELTA SAVED=0 TOTAL

    [[ -n "$CURRENT_STATE" && -d "$CURRENT_STATE" ]] || return 0
    (( SLICE_START > 0 )) || return 0

    NOW=$(now_sec)
    DELTA=$(( NOW - SLICE_START ))
    (( DELTA < 0 )) && DELTA=0

    if [[ -f "$CURRENT_STATE/elapsed" ]]; then
        SAVED=$(<"$CURRENT_STATE/elapsed")
        [[ "$SAVED" =~ ^[0-9]+$ ]] || SAVED=0
    fi

    TOTAL=$(( SAVED + DELTA ))
    SESSION_ELAPSED=$(( SESSION_ELAPSED + DELTA ))
    SLICE_START="$NOW"

    printf '%s\n' "$TOTAL" > "$CURRENT_STATE/elapsed.tmp" &&
        mv "$CURRENT_STATE/elapsed.tmp" "$CURRENT_STATE/elapsed"
    write_active "$CURRENT_STATE" "$SLICE_START"
}

stop_target_timer() {
    [[ -n "$CURRENT_STATE" ]] || return 0
    checkpoint_elapsed
    rm -f "$CURRENT_STATE/active" "$CURRENT_STATE/active.tmp"
    CURRENT_STATE=""
    SLICE_START=0
}

cleanup() {
    stop_target_timer
    rm -f "$RESP_FILE" "$CURL_ERR_FILE"
}

trap cleanup EXIT

# Extract a short single-line error summary from an HTTP response body file.
extract_error() {
    local FILE="$1" MSG=""

    [[ -s "$FILE" ]] || return 0

    MSG=$(jq -r '.errorMessage // .error_description // .error // empty' "$FILE" 2>/dev/null)

    if [[ -z "$MSG" ]]; then
        MSG=$(head -n 30 "$FILE" 2>/dev/null | sed 's/<[^>]*>/ /g')
    fi

    MSG="${MSG:0:600}"
    MSG="${MSG//$'\r'/ }"
    MSG="${MSG//$'\n'/ }"
    MSG="${MSG//$'\t'/ }"
    MSG=$(printf '%s' "$MSG" | sed 's/  */ /g; s/^ //; s/ $//')

    printf '%s' "${MSG:0:200}"
}

# Verify that dcm4chee-arc endpoint, AET, storage ID, and auth roles are ready
# before indexing or modifying chunk states. An empty payload touches no files/DB.
check_endpoint() {
    local CODE="000" DETAIL=""
    local -a AUTH_HDR=()

    log "[CHECK] Verifying endpoint: $API_URL"

    [[ "$AUTH_ENABLED" == true ]] && AUTH_HDR=(-H "Authorization: Bearer $TOKEN")

    : > "$RESP_FILE"
    CODE=$(curl -sS \
        --connect-timeout 10 \
        --max-time 30 \
        -o "$RESP_FILE" \
        -w "%{http_code}" \
        -H "Expect:" \
        "${AUTH_HDR[@]}" \
        -H "Content-Type: text/plain" \
        --data-binary "" \
        "$API_URL" 2>/dev/null)

    CODE="${CODE:-000}"

    case "$CODE" in
        200|202|204|409)
            log "[CHECK] Endpoint ready (HTTP $CODE)."
            return 0
            ;;
    esac

    DETAIL=$(extract_error "$RESP_FILE")

    case "$CODE" in
        000)
            log_err "[FATAL] Cannot reach dcm4chee-arc at: $API_URL"
            ;;
        401)
            if [[ "$AUTH_ENABLED" != true ]]; then
                log_err "[FATAL] Server requires authentication (HTTP 401). Set KEYCLOAK_USERNAME and KEYCLOAK_PASSWORD in .env."
            else
                log_err "[FATAL] Token rejected by dcm4chee-arc (HTTP 401). Check KEYCLOAK_URL and realm configuration."
            fi
            ;;
        403)
            log_err "[FATAL] Access denied (HTTP 403). User '$USERNAME' lacks required role for AET '$PACS_AET'."
            ;;
        404)
            log_err "[FATAL] Endpoint not found (HTTP 404). Check DCM4CHEE_BASE_URL, PACS_AET ('$PACS_AET'), and STORAGE_ID ('$STORAGE_ID')."
            ;;
        *)
            log_err "[FATAL] Endpoint not ready (HTTP $CODE)."
            ;;
    esac

    [[ -n "$DETAIL" ]] && log_err "[FATAL] Server detail: $DETAIL"
    return 1
}

# Quietly test if the endpoint is alive right now (refreshes token on 401).
# Returns 0 if endpoint is responsive, 1 if unreachable/unhealthy.
probe_endpoint() {
    local PCODE=""
    local -a AUTH_HDR=()

    [[ "$AUTH_ENABLED" == true ]] && AUTH_HDR=(-H "Authorization: Bearer $TOKEN")

    PCODE=$(curl -sS \
        --connect-timeout 5 \
        --max-time 15 \
        -o /dev/null \
        -w "%{http_code}" \
        -H "Expect:" \
        "${AUTH_HDR[@]}" \
        -H "Content-Type: text/plain" \
        --data-binary "" \
        "$API_URL" 2>/dev/null)

    if [[ "$PCODE" == "401" && "$AUTH_ENABLED" == true ]]; then
        log "[AUTH] Refreshing token..."
        TOKEN=$(get_token) || return 1
        AUTH_HDR=(-H "Authorization: Bearer $TOKEN")
        PCODE=$(curl -sS \
            --connect-timeout 5 \
            --max-time 15 \
            -o /dev/null \
            -w "%{http_code}" \
            -H "Expect:" \
            "${AUTH_HDR[@]}" \
            -H "Content-Type: text/plain" \
            --data-binary "" \
            "$API_URL" 2>/dev/null)
    fi

    case "$PCODE" in
        200|202|204|409) return 0 ;;
    esac

    return 1
}

# Returns 0 = success, 1 = rejected/timed-out batch (can split), 2 = endpoint/server/auth unavailable.
upload_chunk() {
    local F="$1" MAX="$2" N="${3:-1}" ATTEMPT=0 AUTH_RETRIES=0 CODE="000" DETAIL="" REQ_T0 REQ_DUR
    local -a AUTH_HDR=()

    LAST_ERR=""

    while (( ATTEMPT < MAX )); do
        AUTH_HDR=()
        [[ "$AUTH_ENABLED" == true ]] && AUTH_HDR=(-H "Authorization: Bearer $TOKEN")

        : > "$RESP_FILE"
        : > "$CURL_ERR_FILE"
        REQ_T0=$SECONDS

        CODE=$(curl -sS \
            --connect-timeout 15 \
            --max-time 600 \
            --keepalive-time 30 \
            -o "$RESP_FILE" \
            -w "%{http_code}" \
            -H "Expect:" \
            "${AUTH_HDR[@]}" \
            -H "Content-Type: text/plain" \
            --data-binary @"$F" \
            "$API_URL" 2>"$CURL_ERR_FILE")

        REQ_DUR=$(( SECONDS - REQ_T0 ))
        CODE="${CODE:-000}"

        case "$CODE" in
            200|202|409)
                LAST_HTTP="$CODE"
                return 0
                ;;
            401)
                if [[ "$AUTH_ENABLED" != true ]]; then
                    log "[AUTH ERROR] Server requires authentication (HTTP 401). Set KEYCLOAK_USERNAME/KEYCLOAK_PASSWORD in .env."
                    LAST_HTTP="401"
                    return 2
                fi
                AUTH_RETRIES=$((AUTH_RETRIES + 1))
                if (( AUTH_RETRIES > 2 )); then
                    LAST_HTTP="401"
                    LAST_ERR=$(extract_error "$RESP_FILE")
                    log "[AUTH ERROR] Still unauthorized after token refresh (HTTP 401)."
                    return 2
                fi
                log "[AUTH] Refreshing token..."
                if ! TOKEN=$(get_token); then
                    LAST_HTTP="401"
                    return 2
                fi
                sleep 1
                ;;
            403|405|406|415)
                LAST_HTTP="$CODE"
                LAST_ERR=$(extract_error "$RESP_FILE")
                return 2
                ;;
            *)
                AUTH_RETRIES=0
                ATTEMPT=$((ATTEMPT + 1))
                DETAIL=$(extract_error "$RESP_FILE")
                [[ -z "$DETAIL" ]] && DETAIL=$(extract_error "$CURL_ERR_FILE")

                # If a multi-file batch dropped/timed out (000/502/504) after running for a while,
                # check if the server is actually alive; if so, split immediately instead of
                # repeating MAX retries of the same oversized batch.
                if [[ "$SPLIT_ON_FAIL" == true ]] && (( N > 1 )) &&
                   [[ "$CODE" =~ ^(000|502|504)$ ]] && (( REQ_DUR >= 20 || ATTEMPT >= 2 )); then
                    sleep "$RETRY_DELAY"
                    if probe_endpoint; then
                        LAST_HTTP="$CODE"
                        LAST_ERR="$DETAIL"
                        log "[TIMEOUT] HTTP $CODE after ${REQ_DUR}s${DETAIL:+ ($DETAIL)}; endpoint is alive, splitting batch."
                        return 1
                    fi
                fi

                if [[ -n "$DETAIL" ]]; then
                    log "[RETRY] HTTP $CODE ($ATTEMPT/$MAX, ${REQ_DUR}s): $DETAIL"
                else
                    log "[RETRY] HTTP $CODE ($ATTEMPT/$MAX, ${REQ_DUR}s)"
                fi
                (( ATTEMPT < MAX )) && sleep "$RETRY_DELAY"
                ;;
        esac
    done

    LAST_HTTP="$CODE"
    LAST_ERR=$(extract_error "$RESP_FILE")
    [[ -z "$LAST_ERR" ]] && LAST_ERR=$(extract_error "$CURL_ERR_FILE")

    case "$CODE" in
        404|503)
            return 2
            ;;
        000|502|504)
            if probe_endpoint; then
                return 1
            fi
            return 2
            ;;
    esac
    return 1
}

# Chunk state is kept in the file suffix: (none)=pending, .done, .split, .fail
# Returns 0 = all ok, 1 = some files failed, 2 = server unavailable (abort).
process_chunk() {
    local F="$1" MAX="$2" NAME N HALF RC RES=0 C T0 DUR

    NAME=$(basename "$F")
    N=$(( $(wc -l < "$F") ))

    if (( N > BATCH_SIZE )); then
        HALF=$(( (N + 1) / 2 ))
        log "[RESIZE] $NAME ($N files > BATCH_SIZE=$BATCH_SIZE), splitting: $HALF + $((N - HALF))"

        head -n "$HALF" "$F"          > "${F}_a.tmp" &&
        tail -n "+$((HALF + 1))" "$F" > "${F}_b.tmp" &&
        mv "${F}_a.tmp" "${F}_a" &&
        mv "${F}_b.tmp" "${F}_b" &&
        mv "$F" "$F.split" || return 1

        for C in "${F}_a" "${F}_b"; do
            process_chunk "$C" "$MAX"
            RC=$?
            (( RC == 2 )) && return 2
            (( RC == 1 )) && RES=1
        done

        return "$RES"
    fi

    log "[BATCH] $NAME ($N files)"
    T0=$SECONDS

    upload_chunk "$F" "$MAX" "$N"
    RC=$?
    DUR=$(( SECONDS - T0 ))

    if (( RC == 0 )); then
        mv "$F" "$F.done"
        checkpoint_elapsed
        log "[OK] $NAME succeeded (HTTP $LAST_HTTP, ${DUR}s)"
        return 0
    fi

    if (( RC == 2 )); then
        if [[ -n "$LAST_ERR" ]]; then
            log "[ERROR] Endpoint/server unavailable (HTTP $LAST_HTTP, ${DUR}s): $LAST_ERR"
        else
            log "[ERROR] Endpoint/server unavailable (HTTP $LAST_HTTP, ${DUR}s)."
        fi
        return 2
    fi

    if (( N <= 1 )); then
        mv "$F" "$F.fail"
        checkpoint_elapsed
        if [[ -n "$LAST_ERR" ]]; then
            log "[FAIL] Problematic file (HTTP $LAST_HTTP, ${DUR}s): $(head -n1 "$F.fail") ($LAST_ERR)"
        else
            log "[FAIL] Problematic file (HTTP $LAST_HTTP, ${DUR}s): $(head -n1 "$F.fail")"
        fi
        return 1
    fi

    if [[ "$SPLIT_ON_FAIL" != true ]]; then
        checkpoint_elapsed
        log "[FAIL] $NAME failed (${DUR}s), will be retried on the next run."
        return 1
    fi

    HALF=$(( (N + 1) / 2 ))
    log "[SPLIT] $NAME failed (HTTP $LAST_HTTP, ${DUR}s), splitting: $HALF + $((N - HALF))"

    head -n "$HALF" "$F"          > "${F}_a.tmp" &&
    tail -n "+$((HALF + 1))" "$F" > "${F}_b.tmp" &&
    mv "${F}_a.tmp" "${F}_a" &&
    mv "${F}_b.tmp" "${F}_b" &&
    mv "$F" "$F.split" || return 1

    for C in "${F}_a" "${F}_b"; do
        process_chunk "$C" "$SPLIT_RETRY"
        RC=$?
        (( RC == 2 )) && return 2
        (( RC == 1 )) && RES=1
    done

    return "$RES"
}

CURRENT_LABEL=""

on_interrupt() {
    local CUR_ST="$CURRENT_STATE" ELAPSED_STR=""

    stop_target_timer
    if [[ -n "$CUR_ST" && -d "$CUR_ST" ]]; then
        ELAPSED_STR=$(format_duration "$(get_target_elapsed "$CUR_ST")")
    fi

    echo
    log "[INTERRUPT] Stopped. Progress saved in $STATE_DIR${ELAPSED_STR:+ (active time: $ELAPSED_STR)}"
    log "[INTERRUPT] Re-run the same command to resume."

    send_tele "🛑 <b>PACS Import Interrupted</b>
Last target: <b>${CURRENT_LABEL}</b>${ELAPSED_STR:+
Active time: <b>${ELAPSED_STR}</b>}
Progress saved, re-run to resume."

    exit 130
}

trap on_interrupt INT TERM

TOKEN=""

if [[ "$AUTH_ENABLED" == true ]]; then
    TOKEN=$(get_token) || {
        log_err "[FATAL] Failed to get Keycloak token."
        exit 1
    }
fi

check_endpoint || exit 1

GRAND_TOTAL=0
GRAND_SUCCESS=0
GRAND_FAILED=0
GRAND_SESSION_ELAPSED=0
GRAND_TOTAL_ELAPSED=0
ABORTED=false

for REL in "${TARGETS[@]}"; do

    LABEL="${LABELS[$REL]}"
    CURRENT_LABEL="$LABEL"
    STATE=$(state_path_for "$REL")

    if [[ "$RESET" == true && -d "$STATE" ]]; then
        log "[RESET] Removing state: $REL"
        rm -rf "$STATE"
    fi

    if [[ -f "$STATE/COMPLETE" ]]; then
        log "[SKIP] $LABEL already completed (use --reset to run again)."
        continue
    fi

    mkdir -p "$STATE"
    [[ -f "$STATE/meta" ]] || printf 'META_PATH=%q\n' "$REL" > "$STATE/meta"

    START_TIME=$(now_ts)
    start_target_timer "$STATE"

    echo
    echo "================================================"
    echo "[PRE] Target : $LABEL"
    echo "[PRE] Folder : $REL"
    echo "[PRE] State  : $STATE"
    echo "[PRE] Start  : $START_TIME"
    echo "================================================"

    if ! prepare_list "$STATE" "$REL"; then
        stop_target_timer
        log "[ERROR] Skipping target: $LABEL"
        continue
    fi

    checkpoint_elapsed

    # Previously failed files are queued again; leftover temp files are removed.
    rm -f "$STATE"/chunks/*.tmp
    for F in "$STATE"/chunks/*.fail; do
        mv "$F" "${F%.fail}"
    done

    unset META_TOTAL
    # shellcheck disable=SC1090
    source "$STATE/meta"
    TOTAL_FILES="${META_TOTAL:-0}"

    PENDING=()
    for F in "$STATE"/chunks/chunk_*; do
        case "$F" in
            *.done|*.split|*.fail|*.tmp) ;;
            *) PENDING+=("$F") ;;
        esac
    done

    ALREADY=$(count_lines "$STATE"/chunks/*.done)
    PREV_ELAPSED=$(format_duration "$(get_target_elapsed "$STATE")")

    log "[INFO] Total files         : $TOTAL_FILES"
    log "[INFO] Already done (state): $ALREADY"
    log "[INFO] Pending batches     : ${#PENDING[@]}"
    log "[INFO] Active time so far  : $PREV_ELAPSED"

    I=0
    for F in "${PENDING[@]}"; do
        I=$((I + 1))
        [[ -f "$F" ]] || continue

        echo
        log "[QUEUE] $I/${#PENDING[@]}"

        process_chunk "$F" "$MAX_RETRY"
        if (( $? == 2 )); then
            ABORTED=true
            break
        fi
    done

    stop_target_timer
    THIS_SESSION_ELAPSED=$SESSION_ELAPSED
    TARGET_ELAPSED=$(get_target_elapsed "$STATE")
    SESSION_DURATION=$(format_duration "$THIS_SESSION_ELAPSED")
    TOTAL_DURATION=$(format_duration "$TARGET_ELAPSED")

    SUCCESS_FILES=$(count_lines "$STATE"/chunks/*.done)
    FAILED_FILES=$(( TOTAL_FILES - SUCCESS_FILES ))

    cat "$STATE"/chunks/*.fail > "$STATE/failed_files.txt" 2>/dev/null

    if (( FAILED_FILES == 0 )) && [[ "$ABORTED" != true ]]; then
        touch "$STATE/COMPLETE"
    fi

    END_TIME=$(now_ts)

    GRAND_TOTAL=$((GRAND_TOTAL + TOTAL_FILES))
    GRAND_SUCCESS=$((GRAND_SUCCESS + SUCCESS_FILES))
    GRAND_FAILED=$((GRAND_FAILED + FAILED_FILES))
    GRAND_SESSION_ELAPSED=$((GRAND_SESSION_ELAPSED + THIS_SESSION_ELAPSED))
    GRAND_TOTAL_ELAPSED=$((GRAND_TOTAL_ELAPSED + TARGET_ELAPSED))

    POST_LOG="================================================
[POST] Target       : $LABEL
[POST] Folder       : $REL
[POST] Total files  : $TOTAL_FILES
[POST] Success      : $SUCCESS_FILES
[POST] Failed       : $FAILED_FILES
[POST] Session time : $SESSION_DURATION
[POST] Total time   : $TOTAL_DURATION
[POST] Finished     : $END_TIME
================================================"

    echo
    echo "$POST_LOG"

    if (( FAILED_FILES > 0 )); then
        log "[INFO] Failed file list: $STATE/failed_files.txt"
        log "[INFO] Re-run the same command to retry."
    fi

    if [[ "$ABORTED" == true ]]; then
        STATUS="🛑"
        STATUS_TEXT="PACS Import Stopped (HTTP ${LAST_HTTP:-000})"
    elif (( FAILED_FILES == 0 )); then
        STATUS="✅"
        STATUS_TEXT="PACS Import Completed"
    else
        STATUS="⚠️"
        STATUS_TEXT="PACS Import Partially Failed"
    fi

    send_tele "$STATUS <b>$STATUS_TEXT</b>
<pre>$POST_LOG</pre>"

    [[ "$ABORTED" == true ]] && break
done

GRAND_SESSION_DURATION=$(format_duration "$GRAND_SESSION_ELAPSED")
GRAND_TOTAL_DURATION=$(format_duration "$GRAND_TOTAL_ELAPSED")

echo
echo "================================================"
echo "PACS IMPORT FINISHED"
echo "Total files  : $GRAND_TOTAL"
echo "Success      : $GRAND_SUCCESS"
echo "Failed       : $GRAND_FAILED"
echo "Session time : $GRAND_SESSION_DURATION"
echo "Total time   : $GRAND_TOTAL_DURATION"
[[ "$ABORTED" == true ]] && echo "Status       : STOPPED (re-run to resume)"
echo "------------------------------------------------"
echo "Contributor  : Rum Haidar Fauzan, S.Kom."
echo "================================================"

if [[ "$ABORTED" == true ]]; then
    FINAL_TITLE="🛑 <b>PACS Import Stopped</b> (re-run to resume)"
else
    FINAL_TITLE="🏁 <b>PACS Import Finished</b>"
fi

send_tele "$FINAL_TITLE

Total files: <b>$GRAND_TOTAL</b>
Success: <b>$GRAND_SUCCESS</b>
Failed: <b>$GRAND_FAILED</b>
Session time: <b>$GRAND_SESSION_DURATION</b>
Total time: <b>$GRAND_TOTAL_DURATION</b>"

if (( GRAND_FAILED > 0 )) || [[ "$ABORTED" == true ]]; then
    exit 1
fi

exit 0
