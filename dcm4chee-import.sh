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

for CMD in curl jq find split date md5sum sed head tail wc; do
    if ! command -v "$CMD" >/dev/null 2>&1; then
        echo "[ERROR] Missing dependency: $CMD"
        exit 1
    fi
done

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
            echo "[TELE] Sent."
            return 0
        fi

        echo "[TELE] Send failed ($TRY/3): $RESP" >&2
        sleep 2
    done

    return 0
}

get_token() {
    local RESPONSE HTTP_CODE BODY TOKEN CURL_EXIT ERROR

    echo "[AUTH] Requesting token from Keycloak..." >&2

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
        echo "[AUTH ERROR] curl failed, exit code: $CURL_EXIT" >&2
        return 1
    fi

    HTTP_CODE="${RESPONSE##*$'\n'}"
    BODY="${RESPONSE%$'\n'*}"
    TOKEN=$(echo "$BODY" | jq -r '.access_token // empty' 2>/dev/null)

    if [[ -z "$TOKEN" ]]; then
        ERROR=$(echo "$BODY" | jq -r '.error_description // .error // "Unknown response"' 2>/dev/null)
        echo "[AUTH ERROR] HTTP: $HTTP_CODE" >&2
        echo "[AUTH ERROR] Detail: $ERROR" >&2
        return 1
    fi

    echo "[AUTH] Token acquired." >&2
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
        echo "[ERROR] Folder is outside the storage ($STORAGE_REAL): $1" >&2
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

if [[ "$MODE" == "status" ]]; then
    echo
    printf '%-10s %10s %10s %10s  %s\n' "STATUS" "TOTAL" "SUCCESS" "REMAINING" "FOLDER"
    printf '%s\n' "--------------------------------------------------------------------------"

    for META in "$STATE_DIR"/.[!.]*/meta "$STATE_DIR"/..?*/meta "$STATE_DIR"/[!.]*/meta; do
        D="${META%/meta}"

        unset META_PATH META_TOTAL
        # shellcheck disable=SC1090
        source "$META"

        DONE=$(count_lines "$D"/chunks/*.done)
        TOTAL="${META_TOTAL:-?}"

        if [[ -f "$D/COMPLETE" ]]; then
            ST="DONE"
        elif [[ -f "$D/LIST_OK" ]]; then
            ST="RUNNING"
        else
            ST="INDEXING"
        fi

        if [[ "$TOTAL" =~ ^[0-9]+$ ]]; then
            LEFT=$(( TOTAL - DONE ))
        else
            LEFT="?"
        fi

        printf '%-10s %10s %10s %10s  %s\n' "$ST" "$TOTAL" "$DONE" "$LEFT" "$META_PATH"
    done

    echo
    exit 0
fi

(( ${#ARGS[@]} > 0 )) || usage 1

[[ "$ENV_LOADED" != true ]] && echo "[WARN] .env file not found: $ENV_FILE"

if [[ -n "$USERNAME" && -n "$PASSWORD" ]]; then
    AUTH_ENABLED=true
elif [[ -z "$USERNAME" && -z "$PASSWORD" ]]; then
    AUTH_ENABLED=false
    echo "[INFO] Keycloak not configured, sending requests without authentication."
else
    echo "[ERROR] Set both KEYCLOAK_USERNAME and KEYCLOAK_PASSWORD (or leave both empty)."
    exit 1
fi

if [[ -z "$TELEGRAM_BOT_TOKEN" || -z "$TELEGRAM_CHAT_ID" ]]; then
    echo "[INFO] Telegram not configured, notifications disabled."
fi

echo "[INFO] API URL: $API_URL"

# Prevent two instances from working on the same state.
if command -v flock >/dev/null 2>&1; then
    exec 9>"$STATE_DIR/.lock"
    if ! flock -n 9; then
        echo "[ERROR] Another instance is already running (lock: $STATE_DIR/.lock)"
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

    echo "[SKIP] No folder found for date $D"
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
            echo "[ERROR] Invalid date: $PART"
            exit 1
        fi

        if [[ "$START_DATE" > "$END_DATE" ]]; then
            echo "[ERROR] Start date is after end date: $PART"
            exit 1
        fi

        CURRENT_DATE="$START_DATE"
        while [[ ! "$CURRENT_DATE" > "$END_DATE" ]]; do
            resolve_date "$CURRENT_DATE"
            CURRENT_DATE=$(date -d "$CURRENT_DATE + 1 day" '+%Y-%m-%d')
        done

    elif [[ "$PART" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
        if ! valid_date "$PART"; then
            echo "[ERROR] Invalid date: $PART"
            exit 1
        fi
        resolve_date "$PART"

    elif [[ "$PART" =~ ^([0-9]{4})-([0-9]{4})$ ]]; then
        START_YEAR="${BASH_REMATCH[1]}"
        END_YEAR="${BASH_REMATCH[2]}"

        if (( 10#$START_YEAR > 10#$END_YEAR )); then
            echo "[ERROR] Invalid year range: $PART"
            exit 1
        fi

        for ((Y=10#$START_YEAR; Y<=10#$END_YEAR; Y++)); do
            YS=$(printf '%04d' "$Y")
            if REL=$(to_rel "$YS" 2>/dev/null); then
                add_target "$REL" "$YS"
            else
                echo "[SKIP] Folder not found: $YS"
            fi
        done

    elif [[ "$PART" =~ ^[0-9]{4}$ ]]; then
        echo "[SKIP] Folder not found: $PART"

    else
        echo "[ERROR] Unknown folder or format: $PART"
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
    echo "[INFO] Nothing to process."
    exit 0
fi

# Build the file list once per target and keep it in the state directory.
prepare_list() {
    local STATE="$1" REL="$2" N TOTAL
    local -a EX=() PS

    [[ -f "$STATE/LIST_OK" ]] && return 0

    echo "[INDEX] Building file list for: $REL"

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
        echo "[ERROR] Failed to build file list."
        return 1
    fi

    (( PS[0] != 0 )) && echo "[WARN] Some files/folders could not be read, see: $STATE/find_errors.log"

    mv "$STATE/chunks.tmp" "$STATE/chunks" || return 1

    TOTAL=$(count_lines "$STATE"/chunks/chunk_*)

    {
        printf 'META_PATH=%q\n'    "$REL"
        printf 'META_TOTAL=%q\n'   "$TOTAL"
        printf 'META_INDEXED=%q\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    } > "$STATE/meta"

    touch "$STATE/LIST_OK"
    echo "[INDEX] Done: $TOTAL files"
}

LAST_HTTP=""
LAST_ERR=""
RESP_FILE="$STATE_DIR/.http_response.$$"

cleanup() {
    rm -f "$RESP_FILE"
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

    echo "[CHECK] Verifying endpoint: $API_URL"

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
            echo "[CHECK] Endpoint ready (HTTP $CODE)."
            return 0
            ;;
    esac

    DETAIL=$(extract_error "$RESP_FILE")

    case "$CODE" in
        000)
            echo "[FATAL] Cannot reach dcm4chee-arc at: $API_URL" >&2
            ;;
        401)
            if [[ "$AUTH_ENABLED" != true ]]; then
                echo "[FATAL] Server requires authentication (HTTP 401). Set KEYCLOAK_USERNAME and KEYCLOAK_PASSWORD in .env." >&2
            else
                echo "[FATAL] Token rejected by dcm4chee-arc (HTTP 401). Check KEYCLOAK_URL and realm configuration." >&2
            fi
            ;;
        403)
            echo "[FATAL] Access denied (HTTP 403). User '$USERNAME' lacks required role for AET '$PACS_AET'." >&2
            ;;
        404)
            echo "[FATAL] Endpoint not found (HTTP 404). Check DCM4CHEE_BASE_URL, PACS_AET ('$PACS_AET'), and STORAGE_ID ('$STORAGE_ID')." >&2
            ;;
        *)
            echo "[FATAL] Endpoint not ready (HTTP $CODE)." >&2
            ;;
    esac

    [[ -n "$DETAIL" ]] && echo "[FATAL] Server detail: $DETAIL" >&2
    return 1
}

# Returns 0 = success, 1 = rejected by server, 2 = endpoint/server/auth unavailable.
upload_chunk() {
    local F="$1" MAX="$2" ATTEMPT=0 AUTH_RETRIES=0 CODE="000" DETAIL=""
    local -a AUTH_HDR=()

    LAST_ERR=""

    while (( ATTEMPT < MAX )); do
        AUTH_HDR=()
        [[ "$AUTH_ENABLED" == true ]] && AUTH_HDR=(-H "Authorization: Bearer $TOKEN")

        : > "$RESP_FILE"
        CODE=$(curl -sS \
            --connect-timeout 15 \
            --max-time 600 \
            -o "$RESP_FILE" \
            -w "%{http_code}" \
            -H "Expect:" \
            "${AUTH_HDR[@]}" \
            -H "Content-Type: text/plain" \
            --data-binary @"$F" \
            "$API_URL" 2>/dev/null)

        CODE="${CODE:-000}"

        case "$CODE" in
            200|202|409)
                LAST_HTTP="$CODE"
                return 0
                ;;
            401)
                if [[ "$AUTH_ENABLED" != true ]]; then
                    echo "[AUTH ERROR] Server requires authentication (HTTP 401). Set KEYCLOAK_USERNAME/KEYCLOAK_PASSWORD in .env."
                    LAST_HTTP="401"
                    return 2
                fi
                AUTH_RETRIES=$((AUTH_RETRIES + 1))
                if (( AUTH_RETRIES > 2 )); then
                    LAST_HTTP="401"
                    LAST_ERR=$(extract_error "$RESP_FILE")
                    echo "[AUTH ERROR] Still unauthorized after token refresh (HTTP 401)."
                    return 2
                fi
                echo "[AUTH] Refreshing token..."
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
                if [[ -n "$DETAIL" ]]; then
                    echo "[RETRY] HTTP $CODE ($ATTEMPT/$MAX): $DETAIL"
                else
                    echo "[RETRY] HTTP $CODE ($ATTEMPT/$MAX)"
                fi
                (( ATTEMPT < MAX )) && sleep "$RETRY_DELAY"
                ;;
        esac
    done

    LAST_HTTP="$CODE"
    LAST_ERR=$(extract_error "$RESP_FILE")
    case "$CODE" in
        000|404|502|503|504)
            return 2
            ;;
    esac
    return 1
}

# Chunk state is kept in the file suffix: (none)=pending, .done, .split, .fail
# Returns 0 = all ok, 1 = some files failed, 2 = server unavailable (abort).
process_chunk() {
    local F="$1" MAX="$2" NAME N HALF RC RES=0 C

    NAME=$(basename "$F")
    N=$(( $(wc -l < "$F") ))

    echo "[BATCH] $NAME ($N files)"

    upload_chunk "$F" "$MAX"
    RC=$?

    if (( RC == 0 )); then
        mv "$F" "$F.done"
        echo "[OK] $NAME succeeded (HTTP $LAST_HTTP)"
        return 0
    fi

    if (( RC == 2 )); then
        if [[ -n "$LAST_ERR" ]]; then
            echo "[ERROR] Endpoint/server unavailable (HTTP $LAST_HTTP): $LAST_ERR"
        else
            echo "[ERROR] Endpoint/server unavailable (HTTP $LAST_HTTP)."
        fi
        return 2
    fi

    if (( N <= 1 )); then
        mv "$F" "$F.fail"
        if [[ -n "$LAST_ERR" ]]; then
            echo "[FAIL] Problematic file (HTTP $LAST_HTTP): $(head -n1 "$F.fail") ($LAST_ERR)"
        else
            echo "[FAIL] Problematic file (HTTP $LAST_HTTP): $(head -n1 "$F.fail")"
        fi
        return 1
    fi

    if [[ "$SPLIT_ON_FAIL" != true ]]; then
        echo "[FAIL] $NAME failed, will be retried on the next run."
        return 1
    fi

    HALF=$(( (N + 1) / 2 ))
    echo "[SPLIT] $NAME failed (HTTP $LAST_HTTP), splitting: $HALF + $((N - HALF))"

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
    echo
    echo "[INTERRUPT] Stopped. Progress saved in $STATE_DIR"
    echo "[INTERRUPT] Re-run the same command to resume."

    send_tele "🛑 <b>PACS Import Interrupted</b>
Last target: <b>${CURRENT_LABEL}</b>
Progress saved, re-run to resume."

    exit 130
}

trap on_interrupt INT TERM

TOKEN=""

if [[ "$AUTH_ENABLED" == true ]]; then
    TOKEN=$(get_token) || {
        echo "[FATAL] Failed to get Keycloak token."
        exit 1
    }
fi

check_endpoint || exit 1

GRAND_TOTAL=0
GRAND_SUCCESS=0
GRAND_FAILED=0
ABORTED=false

for REL in "${TARGETS[@]}"; do

    LABEL="${LABELS[$REL]}"
    CURRENT_LABEL="$LABEL"
    STATE=$(state_path_for "$REL")

    if [[ "$RESET" == true && -d "$STATE" ]]; then
        echo "[RESET] Removing state: $REL"
        rm -rf "$STATE"
    fi

    if [[ -f "$STATE/COMPLETE" ]]; then
        echo "[SKIP] $LABEL already completed (use --reset to run again)."
        continue
    fi

    mkdir -p "$STATE"
    [[ -f "$STATE/meta" ]] || printf 'META_PATH=%q\n' "$REL" > "$STATE/meta"

    START_TIME=$(date '+%Y-%m-%d %H:%M:%S')

    echo
    echo "================================================"
    echo "[PRE] Target : $LABEL"
    echo "[PRE] Folder : $REL"
    echo "[PRE] State  : $STATE"
    echo "[PRE] Start  : $START_TIME"
    echo "================================================"

    if ! prepare_list "$STATE" "$REL"; then
        echo "[ERROR] Skipping target: $LABEL"
        continue
    fi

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

    echo "[INFO] Total files         : $TOTAL_FILES"
    echo "[INFO] Already done (state): $ALREADY"
    echo "[INFO] Pending batches     : ${#PENDING[@]}"

    I=0
    for F in "${PENDING[@]}"; do
        I=$((I + 1))
        [[ -f "$F" ]] || continue

        echo
        echo "[QUEUE] $I/${#PENDING[@]}"

        process_chunk "$F" "$MAX_RETRY"
        if (( $? == 2 )); then
            ABORTED=true
            break
        fi
    done

    SUCCESS_FILES=$(count_lines "$STATE"/chunks/*.done)
    FAILED_FILES=$(( TOTAL_FILES - SUCCESS_FILES ))

    cat "$STATE"/chunks/*.fail > "$STATE/failed_files.txt" 2>/dev/null

    if (( FAILED_FILES == 0 )) && [[ "$ABORTED" != true ]]; then
        touch "$STATE/COMPLETE"
    fi

    END_TIME=$(date '+%Y-%m-%d %H:%M:%S')

    GRAND_TOTAL=$((GRAND_TOTAL + TOTAL_FILES))
    GRAND_SUCCESS=$((GRAND_SUCCESS + SUCCESS_FILES))
    GRAND_FAILED=$((GRAND_FAILED + FAILED_FILES))

    POST_LOG="================================================
[POST] Target      : $LABEL
[POST] Folder      : $REL
[POST] Total files : $TOTAL_FILES
[POST] Success     : $SUCCESS_FILES
[POST] Failed      : $FAILED_FILES
[POST] Finished    : $END_TIME
================================================"

    echo
    echo "$POST_LOG"

    if (( FAILED_FILES > 0 )); then
        echo "[INFO] Failed file list: $STATE/failed_files.txt"
        echo "[INFO] Re-run the same command to retry."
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

echo
echo "================================================"
echo "PACS IMPORT FINISHED"
echo "Total files : $GRAND_TOTAL"
echo "Success     : $GRAND_SUCCESS"
echo "Failed      : $GRAND_FAILED"
[[ "$ABORTED" == true ]] && echo "Status      : STOPPED (re-run to resume)"
echo "------------------------------------------------"
echo "Contributor : Rum Haidar Fauzan, S.Kom."
echo "================================================"

if [[ "$ABORTED" == true ]]; then
    FINAL_TITLE="🛑 <b>PACS Import Stopped</b> (re-run to resume)"
else
    FINAL_TITLE="🏁 <b>PACS Import Finished</b>"
fi

send_tele "$FINAL_TITLE

Total files: <b>$GRAND_TOTAL</b>
Success: <b>$GRAND_SUCCESS</b>
Failed: <b>$GRAND_FAILED</b>"

if (( GRAND_FAILED > 0 )) || [[ "$ABORTED" == true ]]; then
    exit 1
fi

exit 0
