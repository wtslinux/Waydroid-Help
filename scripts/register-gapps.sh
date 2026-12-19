#!/usr/bin/env bash
#
# register-gapps.sh - find the Google Services Framework (GSF) Android ID of
# the running Waydroid GAPPS session and guide registration of the
# "uncertified device" at https://www.google.com/android/uncertified/
#
# Nothing is submitted automatically: the ID is displayed (and copied to the
# clipboard when a tool is available) for you to paste into Google's form.
#
# Why queries used to fail: `waydroid shell` needs root. Run unprivileged it
# prints 'Action "shell" needs root access', which looks like an empty result.
# This script runs it through sudo, and falls back to reading a copy of the
# database directly from Waydroid's user-data directory (also needs sudo) and
# querying it with the host's sqlite3/python3, since Android images often ship
# no sqlite3 binary.
#
# Usage: ./scripts/register-gapps.sh [--check-only] [--id <android_id>]
#        [--no-clipboard] [--yes] [--no-anim]
#

set -Eeuo pipefail

SCRIPT_NAME="register-gapps.sh"
SCRIPT_VERSION="2.0.0"
SYSTEM_TYPE=""
MODE_DESCRIPTION=""

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TOOLKIT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
UI_LIB="${TOOLKIT_ROOT}/lib/ui.sh"

if [[ ! -r "$UI_LIB" ]]; then
    printf 'Error: shared UI library not found: %s\n' "$UI_LIB" >&2
    exit 1
fi

# shellcheck source=../lib/ui.sh
source "$UI_LIB"

SUDO_REASON="query the Waydroid container (waydroid shell needs root)"
SERVICE_NAME="waydroid-container.service"
WAYDROID_CFG="${WAYDROID_CFG:-/var/lib/waydroid/waydroid.cfg}"
GSF_DB_PATH="/data/data/com.google.android.gsf/databases/gservices.db"
USERDATA_DIR="${WAYDROID_USERDATA_DIR:-${XDG_DATA_HOME:-${HOME:-/root}/.local/share}/waydroid/data}"
REGISTRATION_URL="https://www.google.com/android/uncertified/"
SESSION_WAIT_SECS=90

CHECK_ONLY=0
ASSUME_YES=0
NO_ANIM="${NO_ANIM:-0}"
NO_CLIPBOARD=0
UI_NO_ALT_SCREEN=1
GIVEN_ID=""

IMAGE_TYPE="UNKNOWN"
SESSION_RUNNING=0
ANDROID_ID=""
ID_SOURCE=""
QUERY_REASON=""       # ok | db-missing | no-sqlite | no-row | no-session | error
QUERY_DETAIL=""
SECURE_ID_HINT=""
CLIPBOARD_STATUS="skipped"

usage() {
    cat <<EOF
${C_BOLD:-}Usage:${C_RESET:-} ./scripts/${SCRIPT_NAME} [OPTIONS]

Show the Google Services Framework Android ID for Play Protect registration
(GAPPS image + running session required; sudo is needed for 'waydroid shell').

Options:
  --check-only     Report image/service/session state only
  --id <id>        Use a known Android ID instead of querying Waydroid
  --no-clipboard   Do not copy the ID with wl-copy/xclip/xsel
  --yes, -y, --non-interactive
                   One query attempt, no prompts or retry loop
  --no-anim        Disable animations/spinners (static UI)
  -h, --help       Show this help and exit

Install the Google image first with: ./scripts/install-gapps-image.sh

Exit codes: 0 success, 1 state/query failure, 2 usage error, 130 interrupted.
EOF
}

status_line() {
    printf '  %s %s: %s\n' "$(badge_styled "$1")" "$2" "$3"
}

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------

parse_image_type() {
    [[ -f "$WAYDROID_CFG" ]] || { printf 'NONE'; return 0; }
    local line="" value=""
    line="$(grep -E '^[[:space:]]*system_ota[[:space:]]*=' "$WAYDROID_CFG" 2>/dev/null | head -n 1 || true)"
    value="$(printf '%s' "${line#*=}" | tr -d ' \t\r\"' || true)"
    case "${value^^}" in
        *GAPPS*)   printf 'GAPPS' ;;
        *VANILLA*) printf 'VANILLA' ;;
        *FOSS*)    printf 'FOSS' ;;
        *)         printf 'UNKNOWN' ;;
    esac
}

waydroid_status_text() {
    timeout 8 waydroid status 2>&1 || true
}

refresh_session_state() {
    SESSION_RUNNING=0
    local st=""
    st="$(waydroid_status_text)"
    if grep -Eq '^Session:[[:space:]]*RUNNING' <<<"$st" \
        && grep -Eq '^Container:[[:space:]]*RUNNING' <<<"$st"; then
        SESSION_RUNNING=1
    fi
}

check_state() {
    # Returns 1 on blocking problems (no waydroid / not a GAPPS image).
    local blocking=0
    if command -v waydroid >/dev/null 2>&1; then
        status_line PASS "Waydroid binary" "$(command -v waydroid)"
    else
        status_line FAIL "Waydroid binary" "not found - run ./scripts/install-waydroid.sh"
        return 1
    fi

    IMAGE_TYPE="$(parse_image_type)"
    case "$IMAGE_TYPE" in
        GAPPS)   status_line PASS "Image" "GAPPS (Google Play)" ;;
        NONE)    status_line FAIL "Image" "no waydroid.cfg - run ./scripts/install-gapps-image.sh"; blocking=1 ;;
        UNKNOWN) status_line WARN "Image" "could not confirm GAPPS from waydroid.cfg" ;;
        *)       status_line FAIL "Image" "${IMAGE_TYPE} has no Google Services - run ./scripts/install-gapps-image.sh"; blocking=1 ;;
    esac

    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        if service_is_active; then
            status_line PASS "Service" "${SERVICE_NAME} active"
        else
            status_line WARN "Service" "${SERVICE_NAME} not active (sudo systemctl enable --now ${SERVICE_NAME})"
        fi
    fi

    refresh_session_state
    if (( SESSION_RUNNING )); then
        status_line PASS "Session" "RUNNING"
    else
        status_line WARN "Session" "not running"
    fi
    return "$blocking"
}

# ---------------------------------------------------------------------------
# Session handling
# ---------------------------------------------------------------------------

start_session() {
    # Launch the full UI detached (it keeps running after this script exits) and
    # wait for the session + container to report RUNNING.
    local log="" i=0
    ensure_tmp_dir || return 1
    log="${TMP_DIR}/show-full-ui.log"
    if command -v setsid >/dev/null 2>&1; then
        setsid -f waydroid show-full-ui >"$log" 2>&1 </dev/null
    else
        nohup waydroid show-full-ui >"$log" 2>&1 </dev/null &
    fi
    for (( i = 0; i < SESSION_WAIT_SECS / 2; i++ )); do
        refresh_session_state
        (( SESSION_RUNNING )) && return 0
        sleep 2
    done
    [[ -s "$log" ]] && cat "$log"
    printf 'Timed out waiting for the Waydroid session to become RUNNING.\n'
    return 1
}

ensure_session() {
    refresh_session_state
    (( SESSION_RUNNING )) && return 0
    log_warn "The Waydroid session is not running, so the Android ID cannot be read."
    if ! confirm "Start Waydroid (waydroid show-full-ui) now?"; then
        return 1
    fi
    if run_with_spinner "Starting Waydroid session" start_session; then
        log_ok "Waydroid session is RUNNING (the UI stays open when this script ends)."
        return 0
    fi
    log_fail "Could not start a session. Inspect: waydroid log   |   Networking? ./scripts/fix-waydroid-net.sh"
    return 1
}

# ---------------------------------------------------------------------------
# Android ID query
# ---------------------------------------------------------------------------

parse_id_from_output() {
    # Print the first line that is a plain Android ID: a decimal number (the
    # GSF form Google asks for) or a 16-digit hex string. Whole-line matches
    # only, so a long decimal ID is never truncated into a hex-looking prefix.
    local line="" cand=""
    while IFS= read -r line; do
        cand="${line##*|}"
        cand="$(printf '%s' "$cand" | tr -d ' \t\r"' || true)"
        if [[ "$cand" =~ ^[0-9]{10,20}$ || "$cand" =~ ^[0-9a-fA-F]{16}$ ]]; then
            printf '%s' "${cand,,}"
            return 0
        fi
    done
    return 1
}

query_in_container() {
    # Method 1: sqlite3 inside Android via `sudo waydroid shell`.
    local out="" id=""
    out="$(sudo timeout 25 waydroid shell -- sh -c \
        "sqlite3 -batch '${GSF_DB_PATH}' \"select value from main where name='android_id';\"" 2>&1 || true)"
    if id="$(parse_id_from_output <<<"$out")" && [[ -n "$id" ]]; then
        ANDROID_ID="$id"; ID_SOURCE="gservices.db (in container)"; QUERY_REASON="ok"
        return 0
    fi
    case "$out" in
        *"needs root"*|*"sudo"*"password"*)  QUERY_REASON="error"; QUERY_DETAIL="waydroid shell was refused: ${out%%$'\n'*}" ;;
        *"not found"*|*"inaccessible"*)
            if grep -qi 'sqlite3' <<<"$out"; then
                QUERY_REASON="no-sqlite"; QUERY_DETAIL="no sqlite3 inside the Android image"
            else
                QUERY_REASON="db-missing"; QUERY_DETAIL="${GSF_DB_PATH} does not exist yet"
            fi
            ;;
        *"unable to open"*|*"No such file"*)  QUERY_REASON="db-missing"; QUERY_DETAIL="${GSF_DB_PATH} does not exist yet" ;;
        "")                                   QUERY_REASON="no-row"; QUERY_DETAIL="query returned nothing" ;;
        *)                                    QUERY_REASON="no-row"; QUERY_DETAIL="${out%%$'\n'*}" ;;
    esac
    return 1
}

query_host_copy() {
    # Method 2: copy the database from Waydroid's user-data dir (root-owned
    # app uid) and query the copy with the host's sqlite3 or python3.
    local src="${USERDATA_DIR}${GSF_DB_PATH}" dir="" tmp="" out="" id="" ext=""
    ensure_tmp_dir || return 1
    if ! sudo test -f "$src" 2>/dev/null; then
        QUERY_REASON="db-missing"
        QUERY_DETAIL="${GSF_DB_PATH} not found (host path ${src})"
        return 1
    fi
    tmp="${TMP_DIR}/gservices.db"
    sudo cat "$src" >"$tmp" 2>/dev/null || { QUERY_REASON="error"; QUERY_DETAIL="could not read ${src}"; return 1; }
    for ext in -wal -journal; do   # recent rows may still live in the WAL
        if sudo test -f "${src}${ext}" 2>/dev/null; then
            sudo cat "${src}${ext}" >"${tmp}${ext}" 2>/dev/null || true
        fi
    done
    if command -v sqlite3 >/dev/null 2>&1; then
        out="$(sqlite3 -batch "$tmp" "select value from main where name='android_id';" 2>&1 || true)"
    elif command -v python3 >/dev/null 2>&1; then
        out="$(python3 -I - "$tmp" <<'PY' 2>&1 || true
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
for (v,) in con.execute("select value from main where name='android_id'"):
    print(v)
PY
)"
    else
        QUERY_REASON="no-sqlite"
        QUERY_DETAIL="install sqlite3 on the host: sudo apt install sqlite3"
        return 1
    fi
    if id="$(parse_id_from_output <<<"$out")" && [[ -n "$id" ]]; then
        ANDROID_ID="$id"; ID_SOURCE="gservices.db (host copy)"; QUERY_REASON="ok"
        return 0
    fi
    QUERY_REASON="no-row"
    QUERY_DETAIL="database exists but has no android_id row yet${out:+ (${out%%$'\n'*})}"
    return 1
}

query_secure_id() {
    # Informational only: Settings.Secure android_id is NOT the GSF ID that
    # Google's registration form needs.
    SECURE_ID_HINT="$(sudo timeout 15 waydroid shell -- settings get secure android_id 2>/dev/null | tr -d '\r' | head -n 1 || true)"
}

query_android_id() {
    ANDROID_ID=""; ID_SOURCE=""; QUERY_REASON=""; QUERY_DETAIL=""
    refresh_session_state
    if (( ! SESSION_RUNNING )); then
        QUERY_REASON="no-session"; QUERY_DETAIL="Waydroid session/container not running"
        return 1
    fi
    query_in_container && return 0
    local first_reason="$QUERY_REASON"
    # Fall back to the host-side copy unless the in-container run already proved
    # the database is missing on the container side too.
    query_host_copy && return 0
    if [[ "$QUERY_REASON" == "db-missing" || "$first_reason" == "db-missing" ]]; then
        QUERY_REASON="db-missing"
    fi
    return 1
}

# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------

copy_to_clipboard() {
    CLIPBOARD_STATUS="skipped"
    (( NO_CLIPBOARD )) && return 0
    local tool=""
    for tool in wl-copy xclip xsel; do
        command -v "$tool" >/dev/null 2>&1 || continue
        case "$tool" in
            wl-copy) printf '%s' "$ANDROID_ID" | wl-copy 2>/dev/null ;;
            xclip)   printf '%s' "$ANDROID_ID" | xclip -selection clipboard 2>/dev/null ;;
            xsel)    printf '%s' "$ANDROID_ID" | xsel --clipboard --input 2>/dev/null ;;
        esac && { CLIPBOARD_STATUS="copied:${tool}"; return 0; }
    done
    CLIPBOARD_STATUS="unavailable"
    return 0
}

print_id_block() {
    printf '\n'
    box_top "Google Play Registration" "v${SCRIPT_VERSION}"
    box_row "Android ID found (source: ${ID_SOURCE})"
    box_row "1. Open the URL below and paste the ID (second line)."
    box_row "2. Submit, then wait ~10-30 minutes for Google to apply it."
    box_row "3. Run: waydroid session stop"
    box_row "4. Relaunch: waydroid show-full-ui, then open Play Store."
    case "$CLIPBOARD_STATUS" in
        copied:*) box_row "Clipboard: ID copied with ${CLIPBOARD_STATUS#copied:}." ;;
        unavailable) box_row "Clipboard: no wl-copy/xclip/xsel; copy the ID by hand." ;;
    esac
    box_bottom
    # Plain, unframed lines so triple-click selects exactly the value.
    printf '\n  %sRegister at:%s\n  %s\n' "$C_BOLD" "$C_RESET" "$REGISTRATION_URL"
    printf '\n  %sAndroid ID (copy this):%s\n  %s%s%s\n\n' "$C_BOLD" "$C_RESET" "$C_GREEN" "$ANDROID_ID" "$C_RESET"
}

print_failure_help() {
    case "$QUERY_REASON" in
        db-missing)
            log_warn "The GSF database does not exist yet (normal before Google Play first initializes)."
            log_info "1. Open the Waydroid window: waydroid show-full-ui"
            log_info "2. Open the Play Store (or any Google app) once and wait 1-2 minutes."
            log_info "3. Come back here and press Enter to retry."
            ;;
        no-sqlite)  log_warn "No sqlite3 available: ${QUERY_DETAIL}" ;;
        no-row)     log_warn "${QUERY_DETAIL}. Wait a minute for GSF to finish first-run setup, then retry." ;;
        no-session) log_warn "${QUERY_DETAIL}." ;;
        *)          log_warn "Query failed: ${QUERY_DETAIL:-unknown error}" ;;
    esac
    if [[ -n "$SECURE_ID_HINT" && "$SECURE_ID_HINT" != "null" ]]; then
        log_info "(Settings android_id ${SECURE_ID_HINT} is NOT the GSF ID Google needs; do not register it.)"
    fi
    log_info "Manual command: sudo waydroid shell -- sh -c \"sqlite3 ${GSF_DB_PATH} 'select value from main where name=\\\"android_id\\\";'\""
}

print_summary() {
    # $1 = ok|check-only|failed|skipped
    press_enter_to_continue "Press Enter to view summary..."
    printf '\n'
    box_top "Android ID Summary" "v${SCRIPT_VERSION}"
    case "$1" in
        ok)         box_status_row "✔" "$C_GREEN" "Android ID found; register it at Google (see above)." ;;
        check-only) box_status_row "✔" "$C_GREEN" "Check-only complete: nothing was changed." ;;
        skipped)    box_status_row "!" "$C_YELLOW" "No query was made." ;;
        *)          box_status_row "✖" "$C_RED" "Android ID not retrieved; see guidance above." ;;
    esac
    box_divider
    box_row "Image install/reinstall: ./scripts/install-gapps-image.sh"
    box_row "Retry anytime:           ./scripts/${SCRIPT_NAME}"
    box_bottom
}

retry_prompt() {
    # Enter = retry, q = stop. Returns 0 to retry. Never loops under --yes/no TTY.
    local line=""
    (( ASSUME_YES )) && return 1
    [[ -t 0 ]] || return 1
    while true; do
        read -r -p "  Press Enter to retry, or type q + Enter to stop: " line || return 1
        line="$(printf '%s' "$line" | tr -d ' \t\r' | tr '[:upper:]' '[:lower:]')"
        case "$line" in
            "") return 0 ;;
            q|quit|0) return 1 ;;
            *) log_warn "Invalid selection: '${line}'. Press Enter to retry or q to stop." ;;
        esac
    done
}

main() {
    while (( $# > 0 )); do
        case "$1" in
            --check-only)   CHECK_ONLY=1 ;;
            --no-clipboard) NO_CLIPBOARD=1 ;;
            --yes|-y|--non-interactive) ASSUME_YES=1 ;;
            --no-anim)      NO_ANIM=1 ;;
            --id)
                if (( $# < 2 )); then printf 'Option --id requires a value.\n' >&2; usage >&2; exit 2; fi
                GIVEN_ID="$2"; shift
                ;;
            --id=*)         GIVEN_ID="${1#*=}" ;;
            -h|--help)      usage; exit 0 ;;
            --)             shift; break ;;
            *) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
        esac
        shift
    done
    if (( $# > 0 )); then printf 'Unexpected argument: %s\n' "$1" >&2; usage >&2; exit 2; fi
    if [[ -n "$GIVEN_ID" ]] && ! [[ "$GIVEN_ID" =~ ^[0-9]{10,20}$ || "$GIVEN_ID" =~ ^[0-9a-fA-F]{16}$ ]]; then
        printf "Invalid --id '%s': expected a decimal Android ID or 16 hex digits.\n" "$GIVEN_ID" >&2
        exit 2
    fi
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        printf 'Do not run this script as root or with sudo.\n' >&2
        exit 1
    fi

    if (( CHECK_ONLY )); then
        MODE_DESCRIPTION="check-only mode  ·  nothing will be changed"
    else
        MODE_DESCRIPTION="query mode  ·  registration is manual"
    fi
    TOTAL_STEPS=3

    setup_traps
    ui_init
    ui_play_banner_animation
    printf '\n'
    box_top "Google Android ID / GSF Registration" "v${SCRIPT_VERSION}"
    box_row "${MODE_DESCRIPTION}"
    box_bottom

    step_begin "Checking Waydroid state"
    local blocking=0
    check_state || blocking=1

    if (( CHECK_ONLY )); then
        step_begin "Done"
        step_begin "Summarizing"
        print_summary "check-only"
        return "$blocking"
    fi
    if (( blocking )); then
        step_begin "Summarizing"
        print_summary "failed"
        exit 1
    fi

    step_begin "Querying the Android ID"
    if [[ -n "$GIVEN_ID" ]]; then
        ANDROID_ID="${GIVEN_ID,,}"; ID_SOURCE="--id"; QUERY_REASON="ok"
    else
        if ! ensure_session; then
            step_begin "Summarizing"
            print_summary "skipped"
            exit 1
        fi
        ensure_sudo
        while true; do
            if run_with_spinner "Reading gservices.db (GSF Android ID)" query_android_id; then
                break
            fi
            query_secure_id
            print_failure_help
            if ! retry_prompt; then
                step_begin "Summarizing"
                print_summary "failed"
                exit 1
            fi
        done
    fi

    copy_to_clipboard
    print_id_block
    step_begin "Summarizing"
    print_summary "ok"
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
