#!/usr/bin/env bash
#
# play-register.sh - extract the Google Services Framework android_id from a
# running Waydroid (GAPPS) session and highlight it for manual registration at
# Google's uncertified-device page so the Play Store works.
#
# No browser submission is automated: this script only displays the ID (and
# URL) for you to paste into https://www.google.com/android/uncertified/
#
# Usage:
#   ./scripts/play-register.sh [--check-only] [--id <android_id>]
#                              [--json] [--quiet] [--no-anim] [--no-clipboard]
#
# Shared TUI/spinner helpers are sourced from ../lib/ui.sh (resolved from this
# script's own location, so any working directory works). If the library is
# unavailable, small pure-Bash fallbacks below keep the output usable.
# Output follows the toolkit rules: NO_COLOR, --no-anim, TERM=dumb, and
# non-TTY stdout disable colors/animations automatically (see lib/ui.sh).
#

set -Eeuo pipefail

SCRIPT_NAME="play-register.sh"
SCRIPT_VERSION="1.0.0"
# Caller-provided values read by lib/ui.sh (must be set before sourcing it).
SYSTEM_TYPE=""
MODE_DESCRIPTION=""

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TOOLKIT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
UI_LIB="${TOOLKIT_ROOT}/lib/ui.sh"

UI_AVAILABLE=0
if [[ -r "$UI_LIB" ]]; then
    # shellcheck source=../lib/ui.sh
    source "$UI_LIB"
    UI_AVAILABLE=1
fi

# ---------------------------------------------------------------------------
# Pure-Bash fallbacks (only used when lib/ui.sh cannot be sourced)
# ---------------------------------------------------------------------------

if (( UI_AVAILABLE == 0 )); then
    INTERACTIVE=0
    COLOR_ENABLED=0
    COLOR_256=0
    ANIM_ENABLED=0
    CURSOR_HIDDEN=0
    TMP_DIR=""
    SPINNER_PID=""
    C_RESET="" C_BOLD="" C_DIM="" C_RED="" C_GREEN="" C_YELLOW=""
    C_BLUE="" C_CYAN="" C_MAGENTA="" C_BORDER=""
    C_BADGE_PASS="" C_BADGE_WARN="" C_BADGE_FAIL=""
    UI_WIDTH=64
    UI_COLS=80
    TOTAL_STEPS=3
    CURRENT_STEP=0
    LAST_PROGRESS=0
    PROGRESS_WIDTH=20

    ui_init() {
        # Ensure UTF-8 so box characters are handled per-character, not per-byte.
        case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
            *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) : ;;
            *) locale -a 2>/dev/null | grep -qiE '^C\.utf-?8$' && export LC_ALL=C.UTF-8 || true ;;
        esac
        if [[ -t 1 && "${TERM:-dumb}" != "dumb" && -z "${NO_COLOR+x}" ]]; then
            COLOR_ENABLED=1
            C_RESET=$'\033[0m' C_BOLD=$'\033[1m' C_RED=$'\033[1;31m'
            C_GREEN=$'\033[1;32m' C_YELLOW=$'\033[1;33m' C_BLUE=$'\033[1;34m'
            C_CYAN=$'\033[1;36m' C_MAGENTA=$'\033[1;35m' C_BORDER=$'\033[2;36m'
            C_BADGE_PASS=$'\033[1;30;42m' C_BADGE_WARN=$'\033[1;30;43m' C_BADGE_FAIL=$'\033[1;37;41m'
        fi
        if [[ -t 1 && "${TERM:-dumb}" != "dumb" && "${NO_ANIM:-0}" != "1" ]]; then
            ANIM_ENABLED=1
        fi
        BOOT_OS="$(. /etc/os-release 2>/dev/null && printf '%s' "${PRETTY_NAME:-Linux}")"
        BOOT_DISPLAY="No display"
        if [[ "${XDG_SESSION_TYPE:-}" == "wayland" || -n "${WAYLAND_DISPLAY:-}" ]]; then
            BOOT_DISPLAY="Wayland"
        elif [[ "${XDG_SESSION_TYPE:-}" == "x11" || -n "${DISPLAY:-}" ]]; then
            BOOT_DISPLAY="X11"
        fi
    }
    cursor_hide() { :; }
    cursor_show() { :; }
    repeat_char() { local out=""; printf -v out '%*s' "$2" ''; printf '%s' "${out// /$1}"; }
    fit_text() { local t="${1:-}"; if (( ${#t} > $2 )); then t="${t:0:$2-1}…"; fi; printf '%s' "$t"; }
    pad_text() { local t="${1:-}"; if (( ${#t} > $2 )); then t="$(fit_text "$t" "$2")"; fi; printf '%s%*s' "$t" $(( $2 - ${#t} )) ''; }
    log_step() { printf '\n  %s%s\n' "$C_BOLD" "$*"; }
    log_info() { printf '  [INFO] %s\n' "$*"; }
    log_ok()   { printf '  [ OK ] %s\n' "$*"; }
    log_warn() { printf '  [WARN] %s\n' "$*" >&2; }
    log_fail() { printf '  [FAIL] %s\n' "$*" >&2; }
    ensure_tmp_dir() {
        if [[ -z "${TMP_DIR:-}" || ! -d "$TMP_DIR" ]]; then
            TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/waydroid-toolkit.XXXXXX")" || return 1
        fi
    }
    now_ns() { printf '%s' $(( $(date +%s) * 1000000 )); }
    bar_cells() { local f=$(( ($1 * PROGRESS_WIDTH + 50) / 100 )) s=""; printf -v s '%*s' "$f" ''; printf '[%s%s]' "${s// /█}" "$(printf '%*s' $(( PROGRESS_WIDTH - f )) '' | tr ' ' '░')"; }
    print_progress_line() { printf '  '; bar_cells "$1"; printf ' %3d%%\n' "$1"; LAST_PROGRESS="$1"; }
    animate_progress_to() { print_progress_line "$1"; }
    step_begin() {
        CURRENT_STEP=$(( CURRENT_STEP + 1 ))
        printf '\n  [%d/%d] %s...\n' "$CURRENT_STEP" "$TOTAL_STEPS" "$1"
        animate_progress_to $(( CURRENT_STEP * 100 / TOTAL_STEPS ))
    }
    badge_styled() {
        case "$1" in
            PASS) printf '%s PASS %s' "$C_BADGE_PASS" "$C_RESET" ;;
            WARN) printf '%s WARN %s' "$C_BADGE_WARN" "$C_RESET" ;;
            FAIL) printf '%s FAIL %s' "$C_BADGE_FAIL" "$C_RESET" ;;
            *)    printf ' %s ' "$(pad_text "$1" 4)" ;;
        esac
    }
    box_top() {
        local title="$1" right="${2:-}" dashes=""
        local dlen=$(( UI_WIDTH - 6 - ${#title} ))
        if [[ -n "$right" ]]; then dlen=$(( UI_WIDTH - 8 - ${#title} - ${#right} )); fi
        dashes="$(repeat_char '─' "$dlen")"
        if [[ -n "$right" ]]; then
            printf '  ╭─ %s %s %s ─╮\n' "$title" "$dashes" "$right"
        else
            printf '  ╭─ %s %s─╮\n' "$title" "$dashes"
        fi
    }
    box_divider() { printf '  ├%s┤\n' "$(repeat_char '─' $(( UI_WIDTH - 2 )))"; }
    box_bottom()  { printf '  ╰%s╯\n' "$(repeat_char '─' $(( UI_WIDTH - 2 )))"; }
    box_row()     { printf '  │ %s │\n' "$(pad_text "$1" $(( UI_WIDTH - 4 )))"; }
    box_status_row() {
        local icon="$1" text="$3"
        printf '  │ %s %s │\n' "$icon" "$(pad_text "$(fit_text "$text" $(( UI_WIDTH - 6 )))" $(( UI_WIDTH - 6 )))"
    }
    wrap_text() {
        local remaining="${1:-}" width="$2" line="" word=""
        local -a words=()
        read -r -a words <<<"$remaining" || true
        for word in "${words[@]}"; do
            if [[ -z "$line" ]]; then line="$word";
            elif (( ${#line} + 1 + ${#word} <= width )); then line+=" $word";
            else printf '%s\n' "$line"; line="$word"; fi
        done
        [[ -n "$line" ]] && printf '%s\n' "$line"
        return 0
    }
    press_enter_to_continue() {
        local prompt="${1:-Press Enter to continue...}"
        if (( ASSUME_YES )); then return 0; fi
        if [[ ! -t 0 ]]; then return 0; fi
        local _discard=""
        read -r -p "  ${prompt} " _discard || true
        return 0
    }
    on_interrupt() {
        trap - INT TERM
        exit 130
    }
    cleanup() {
        if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
            rm -rf -- "$TMP_DIR"
        fi
    }
    BANNER_LINES=(
        '██╗    ██╗ █████╗ ██╗   ██╗██████╗ ██████╗  ██████╗ ██╗██████╗ '
        '██║    ██║██╔══██╗╚██╗ ██╔╝██╔══██╗██╔══██╗██╔═══██╗██║██╔══██╗'
        '██║ █╗ ██║███████║ ╚████╔╝ ██║  ██║██████╔╝██║   ██║██║██║  ██║'
        '██║███╗██║██╔══██║  ╚██╔╝  ██║  ██║██╔══██╗██║   ██║██║██║  ██║'
        '╚███╔███╔╝██║  ██║   ██║   ██████╔╝██║  ██║╚██████╔╝██║██████╔╝'
        ' ╚══╝╚══╝ ╚═╝  ╚═╝   ╚═╝   ╚═════╝ ╚═╝  ╚═╝ ╚═════╝ ╚═╝╚═════╝ '
    )
    banner_color() { printf '%s' "$C_CYAN"; }
fi

# Spinner-compatible runner is provided by lib/ui.sh when available
# (run_task below falls back to a plain run with captured output otherwise).

# ---------------------------------------------------------------------------
# Options and state
# ---------------------------------------------------------------------------

CHECK_ONLY=0
JSON_MODE=0
QUIET=0
ASSUME_YES=0
NO_CLIPBOARD=0
PROVIDED_ID=""

REGISTRATION_URL="https://www.google.com/android/uncertified/"
PLAY_CERT_CMD="$(cat <<'EOF'
waydroid shell -- sh -c "sqlite3 /data/data/*/*/gservices.db 'select * from main where name = \"android_id\";'"
EOF
)"
WAYDROID_CFG="${WAYDROID_CFG:-/var/lib/waydroid/waydroid.cfg}"
SERVICE_NAME="${SERVICE_NAME:-waydroid-container.service}"

ANDROID_ID=""
ID_SOURCE=""              # gservices.db | provided | none
CLIPBOARD_STATUS="skipped" # copied:<tool> | unavailable | failed | skipped
SESSION_STATE="unknown"
SERVICE_STATE="unknown"
IMAGE_TYPE="UNKNOWN"
INSTALLED=0

usage() {
    cat <<EOF
${C_BOLD:-}Usage:${C_RESET:-} ./scripts/${SCRIPT_NAME} [OPTIONS]

Show the Google Services Framework android_id for Play Protect certification
(GAPPS only). Registration itself is manual; nothing is submitted automatically.

Options:
  --check-only     Only report Waydroid install/service/session/image state
  --id <id>        Use a known 16-hex android_id instead of querying Waydroid
  --id=<id>        Same as --id
  --json           Print only JSON to stdout (TUI/logs go to stderr)
  --quiet, -q      Print only the ID and registration URL lines (no box/TUI)
  --yes, -y, --non-interactive
                   Skip the Enter pause before the summary/highlight box
  --no-anim        Disable animations, spinners, and cursor control (static UI)
  --no-clipboard   Do not try wl-copy/xclip/xsel
  -h, --help       Show this help and exit

Environment:
  NO_COLOR         Disable colors (animations still require a TTY).
  WAYDROID_CFG     Path to waydroid.cfg (default: /var/lib/waydroid/waydroid.cfg).

Exit codes: 0 success, 1 state/extraction failure, 2 usage error, 130 interrupted.
EOF
}

# Output wrappers: JSON -> stderr, quiet -> suppressed (except essential lines).
ui_info() { if (( JSON_MODE )); then log_info "$@" >&2; elif (( ! QUIET )); then log_info "$@"; fi; }
ui_ok()   { if (( JSON_MODE )); then log_ok "$@" >&2; elif (( ! QUIET )); then log_ok "$@"; fi; }
ui_warn() { if (( JSON_MODE )); then log_warn "$@" >&2; elif (( ! QUIET )); then log_warn "$@"; fi; }
ui_fail() { log_fail "$@" >&2; }
ui_step() { if (( ! JSON_MODE && ! QUIET )); then step_begin "$1"; fi; }

run_task() {
    # run_task "<label>" <command...>
    local label="$1"; shift
    if (( JSON_MODE || QUIET )); then
        ensure_tmp_dir || return 1
        local lf="" rc=0
        lf="$(mktemp "${TMP_DIR}/task.XXXXXX")" || return 1
        if "$@" >"$lf" 2>&1; then rc=0; else rc=$?; fi
        if (( rc != 0 )) && [[ -s "$lf" ]]; then
            if declare -F print_captured_log >/dev/null 2>&1; then
                print_captured_log "$lf" "$rc"
            else
                cat "$lf" >&2
            fi
        fi
        rm -f -- "$lf" 2>/dev/null || true
        return "$rc"
    fi
    if declare -F run_with_spinner >/dev/null 2>&1 && (( UI_AVAILABLE )); then
        run_with_spinner "$label" "$@"
    else
        printf '  %s... ' "$label"
        if "$@" >/dev/null 2>&1; then printf ✔' done\n'; return 0; fi
        printf ✖' failed\n' >&2; return 1
    fi
}

ensure_tmp_dir() {
    if [[ -z "${TMP_DIR:-}" || ! -d "$TMP_DIR" ]]; then
        TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/waydroid-toolkit.XXXXXX")" || return 1
    fi
}

# ---------------------------------------------------------------------------
# Header, status lines, and the highlighted box
# ---------------------------------------------------------------------------

print_header() {
    if (( JSON_MODE || QUIET )); then
        return 0
    fi
    if declare -F banner_lines >/dev/null 2>&1; then
        banner_lines
    fi
    local i=0
    if (( ANIM_ENABLED && COLOR_ENABLED )) && declare -F banner_color >/dev/null 2>&1; then
        cursor_hide
        local f=0
        for (( f = 0; f < 4; f++ )); do
            for (( i = 0; i < ${#BANNER_LINES[@]}; i++ )); do
                printf '  %s%s%s\n' "$(banner_color "$i" "$f")" "${BANNER_LINES[$i]}" "$C_RESET"
            done
            if (( f < 3 )); then
                printf '\033[%dA' "${#BANNER_LINES[@]}"
                sleep 0.04
            fi
        done
        cursor_show
    else
        for (( i = 0; i < ${#BANNER_LINES[@]}; i++ )); do
            if (( COLOR_ENABLED )) && declare -F banner_color >/dev/null 2>&1; then
                printf '  %s%s%s\n' "$(banner_color "$i" 0)" "${BANNER_LINES[$i]}" "$C_RESET"
            else
                printf '  %s\n' "${BANNER_LINES[$i]}"
            fi
        done
    fi
    printf '\n'
    box_top "Waydroid Play Register" "v${SCRIPT_VERSION}"
    box_row "v${SCRIPT_VERSION}  ·  ${BOOT_OS:-Linux}${BOOT_CODENAME:+ (${BOOT_CODENAME})}  ·  ${BOOT_DISPLAY:-No display}"
    box_row "${MODE_DESCRIPTION}"
    box_bottom
}

status_line() {
    # status_line <PASS|WARN|FAIL> <label> <detail>
    local badge=""
    if declare -F badge_styled >/dev/null 2>&1; then
        badge="$(badge_styled "$1")"
    else
        badge="[$1]"
    fi
    printf '  %s %s: %s\n' "$badge" "$2" "$3"
}

status_line_ui() {
    if (( JSON_MODE )); then
        status_line "$@" >&2
    elif (( ! QUIET )); then
        status_line "$@"
    fi
}

double_box_row() {
    # Plain visible text is padded; $3 (optional highlight) is wrapped in color.
    local plain="$1" hi="${2:-}" inner=$(( UI_WIDTH - 4 )) pad=0
    pad=$(( inner - ${#plain} ))
    if (( pad < 0 )); then pad=0; fi
    if [[ -n "$hi" && (( COLOR_ENABLED )) ]]; then
        local prefix="${plain%%"$hi"*}"
        local suffix="${plain#*"$hi"}"
        printf '  %s║%s %s%s%s%s%*s %s║%s\n' \
            "$C_BORDER" "$C_RESET" "$prefix" "$C_BOLD$C_YELLOW" "$hi" "$C_RESET" "$pad" '' "$C_BORDER" "$C_RESET"
    else
        printf '  %s║%s %s%*s %s║%s\n' "$C_BORDER" "$C_RESET" "$plain" "$pad" '' "$C_BORDER" "$C_RESET"
    fi
}

print_highlight_box() {
    # Highlights the Android ID and registration URL (stderr in JSON mode).
    # NOTE: use fd duplication (>&2), never >/dev/stdout: reopening /dev/stdout
    # truncates regular files and would overwrite earlier output.
    local inner=$(( UI_WIDTH - 4 ))
    local steps=()
    steps=(
        "1. Paste the code into the form and submit it."
        "2. Wait a few minutes for Google to register the device."
        "3. Run: waydroid session stop"
        "4. Relaunch: waydroid show-full-ui (open Play Store)"
    )
    local step="" line=""
    _highlight_box_body() {
        printf '\n'
        printf '  %s╔%s╗%s\n' "$C_BORDER" "$(repeat_char '═' $(( UI_WIDTH - 2 )))" "$C_RESET"
        local title="GOOGLE PLAY CERTIFICATION"
        double_box_row "$title"
        printf '  %s║%s%s║%s\n' "$C_BORDER" "$(repeat_char '═' $(( UI_WIDTH - 2 )))" "$C_BORDER" "$C_RESET"
        double_box_row "ENTER THIS CODE -> ${ANDROID_ID}" "$ANDROID_ID"
        double_box_row "Source: ${ID_SOURCE}"
        double_box_row "REGISTER AT:"
        double_box_row "$REGISTRATION_URL" "$REGISTRATION_URL"
        printf '  %s║%s%s║%s\n' "$C_BORDER" "$(repeat_char '═' $(( UI_WIDTH - 2 )))" "$C_BORDER" "$C_RESET"
        for step in "${steps[@]}"; do
            while IFS= read -r line; do
                double_box_row "$line"
            done < <(wrap_text "$step" "$inner")
        done
        case "$CLIPBOARD_STATUS" in
            copied:*) double_box_row "Clipboard: copied with ${CLIPBOARD_STATUS#copied:}." ;;
            failed)   double_box_row "Clipboard: copy failed (see hints above)." ;;
            skipped)  double_box_row "Clipboard: skipped (--no-clipboard)." ;;
            *)        double_box_row "Clipboard: unavailable (install wl-clipboard/xclip/xsel)." ;;
        esac
        printf '  %s╚%s╝%s\n' "$C_BORDER" "$(repeat_char '═' $(( UI_WIDTH - 2 )))" "$C_RESET"
    }
    if (( JSON_MODE )); then
        _highlight_box_body >&2
    else
        _highlight_box_body
    fi
}

print_plain_lines() {
    printf 'ENTER THIS CODE -> %s\n' "$ANDROID_ID"
    printf '%s\n' "$REGISTRATION_URL"
}

json_escape() {
    local s="${1:-}"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

print_json() {
    # $1 = status (ok|error|check-only), $2 = error message (may be empty)
    local status="$1" err="${2:-}" id_json="null"
    [[ -n "$ANDROID_ID" ]] && id_json="\"$(json_escape "$ANDROID_ID")\""
    printf '{\n'
    printf '  "status": "%s",\n' "$(json_escape "$status")"
    printf '  "android_id": %s,\n' "$id_json"
    printf '  "registration_url": "%s",\n' "$(json_escape "$REGISTRATION_URL")"
    printf '  "id_source": "%s",\n' "$(json_escape "${ID_SOURCE:-none}")"
    printf '  "clipboard": "%s",\n' "$(json_escape "$CLIPBOARD_STATUS")"
    printf '  "session": "%s",\n' "$(json_escape "$SESSION_STATE")"
    printf '  "service": "%s",\n' "$(json_escape "$SERVICE_STATE")"
    printf '  "image_type": "%s",\n' "$(json_escape "$IMAGE_TYPE")"
    printf '  "error": "%s"\n' "$(json_escape "$err")"
    printf '}\n'
}

# ---------------------------------------------------------------------------
# State checks
# ---------------------------------------------------------------------------

parse_cfg_image_type() {
    if [[ ! -f "$WAYDROID_CFG" ]]; then
        printf 'NONE'
        return 0
    fi
    local line="" value=""
    line="$(grep -E '^[[:space:]]*system_ota[[:space:]]*=' "$WAYDROID_CFG" 2>/dev/null | head -n 1 || true)"
    value="${line#*=}"
    value="$(printf '%s' "$value" | tr -d ' \t\r\"' || true)"
    value="${value^^}"
    case "$value" in
        *GAPPS*)   printf 'GAPPS' ;;
        *VANILLA*) printf 'VANILLA' ;;
        *FOSS*)    printf 'FOSS' ;;
        *)         printf 'UNKNOWN' ;;
    esac
}

waydroid_status_text() {
    if command -v timeout >/dev/null 2>&1; then
        timeout 5 waydroid status 2>&1 || true
    else
        waydroid status 2>&1 || true
    fi
}

check_wayland_session() {
    local st=""
    st="$(waydroid_status_text)"
    if grep -Eq '^Session:[[:space:]]*RUNNING' <<<"$st"; then
        SESSION_STATE="RUNNING"
        local container=""
        container="$(grep -E '^Container:' <<<"$st" | head -n 1 | sed 's/^Container:[[:space:]]*//' || true)"
        status_line_ui PASS "Session" "RUNNING (container: ${container:-unknown})"
        return 0
    fi
    SESSION_STATE="STOPPED"
    if grep -Eq '^Session:' <<<"$st"; then
        status_line_ui WARN "Session" "STOPPED - start Waydroid (waydroid show-full-ui) before querying the ID"
    else
        status_line_ui WARN "Session" "unknown - 'waydroid status' returned no session (start Waydroid first)"
    fi
    return 1
}

check_state() {
    # Sets INSTALLED, IMAGE_TYPE, SERVICE_STATE, SESSION_STATE. Returns non-zero
    # only for blocking problems (not installed / no config); callers decide.
    local blocking=0

    if command -v waydroid >/dev/null 2>&1; then
        INSTALLED=1
        local ver=""
        ver="$(waydroid --version 2>/dev/null | head -n 1 || true)"
        status_line_ui PASS "Waydroid binary" "$(command -v waydroid)${ver:+ (${ver})}"
    else
        INSTALLED=0
        status_line_ui FAIL "Waydroid binary" "not found - install Waydroid first (./scripts/install-waydroid.sh)"
        blocking=1
    fi

    IMAGE_TYPE="$(parse_cfg_image_type)"
    case "$IMAGE_TYPE" in
        GAPPS)
            status_line_ui PASS "Image" "${IMAGE_TYPE} (Google Apps / Play Store)"
            ;;
        VANILLA|FOSS)
            status_line_ui FAIL "Image" "${IMAGE_TYPE} (no Google Services Framework - re-initialize with GAPPS to use the Play Store)"
            blocking=1
            ;;
        NONE)
            status_line_ui FAIL "Image" "no waydroid.cfg at ${WAYDROID_CFG} - run ./scripts/install-waydroid.sh first"
            blocking=1
            ;;
        *)
            status_line_ui WARN "Image" "${IMAGE_TYPE} (could not confirm GAPPS from system_ota in waydroid.cfg)"
            ;;
    esac

    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        local enabled="" active=""
        enabled="$(systemctl is-enabled "$SERVICE_NAME" 2>/dev/null || true)"
        active="$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)"
        SERVICE_STATE="${active:-unknown}"
        if [[ "$active" == "active" ]]; then
            status_line_ui PASS "Service" "${SERVICE_NAME} enabled=${enabled:-unknown} active=active"
        else
            status_line_ui WARN "Service" "${SERVICE_NAME} enabled=${enabled:-unknown} active=${active:-unknown} (start it with: sudo systemctl enable --now ${SERVICE_NAME})"
        fi
    else
        SERVICE_STATE="unknown"
        status_line_ui WARN "Service" "systemd not detected; container service state unknown"
    fi

    check_wayland_session || true
    return "$blocking"
}

# ---------------------------------------------------------------------------
# ID extraction and clipboard
# ---------------------------------------------------------------------------

extract_android_id_once() {
    local out=""
    out="$(timeout 15 waydroid shell -- sh -c "sqlite3 /data/data/*/*/gservices.db 'select * from main where name = \"android_id\";'" 2>&1 || true)"
    printf '%s\n' "$out"
    local line="" candidate="" found=""
    while IFS= read -r line; do
        candidate="${line##*|}"
        candidate="$(printf '%s' "$candidate" | tr -d ' \t\r\"' || true)"
        if [[ "$candidate" =~ ^[0-9a-fA-F]{16}$ ]]; then
            found="$candidate"
            break
        fi
    done <<<"$out"
    if [[ -z "$found" ]]; then
        found="$(printf '%s' "$out" | grep -oE '[0-9a-fA-F]{16}' | head -n 1 || true)"
    fi
    if [[ "$found" =~ ^[0-9a-fA-F]{16}$ ]]; then
        printf '%s\n' "${found,,}" > "${TMP_DIR}/android-id.txt"
        return 0
    fi
    return 1
}

extract_android_id() {
    ensure_tmp_dir || return 1
    local attempt=1
    for (( attempt = 1; attempt <= 2; attempt++ )); do
        if extract_android_id_once; then
            ANDROID_ID="$(cat "${TMP_DIR}/android-id.txt" 2>/dev/null || true)"
            if [[ "$ANDROID_ID" =~ ^[0-9a-fA-F]{16}$ ]]; then
                ID_SOURCE="gservices.db"
                printf 'Extracted android_id from gservices.db.\n'
                return 0
            fi
        fi
        if (( attempt == 1 )); then
            sleep 2
        fi
    done
    printf 'No android_id row returned yet (sqlite3 missing, database locked, or not initialized).\n'
    return 1
}

try_clipboard() {
    if (( NO_CLIPBOARD )); then
        CLIPBOARD_STATUS="skipped"
        return 0
    fi
    local tool=""
    # Prefer Wayland clipboard on Wayland sessions, then X11 tools.
    if [[ -n "${WAYLAND_DISPLAY:-}" ]] && command -v wl-copy >/dev/null 2>&1; then
        if printf '%s' "$ANDROID_ID" | timeout 5 wl-copy >/dev/null 2>&1; then
            CLIPBOARD_STATUS="copied:wl-copy"
            return 0
        fi
    fi
    if command -v xclip >/dev/null 2>&1; then
        if printf '%s' "$ANDROID_ID" | timeout 5 xclip -selection clipboard >/dev/null 2>&1; then
            CLIPBOARD_STATUS="copied:xclip"
            return 0
        fi
    fi
    if command -v xsel >/dev/null 2>&1; then
        if printf '%s' "$ANDROID_ID" | timeout 5 xsel --clipboard --input >/dev/null 2>&1; then
            CLIPBOARD_STATUS="copied:xsel"
            return 0
        fi
    fi
    if command -v wl-copy >/dev/null 2>&1 || command -v xclip >/dev/null 2>&1 || command -v xsel >/dev/null 2>&1; then
        CLIPBOARD_STATUS="failed"
    else
        CLIPBOARD_STATUS="unavailable"
    fi
    return 0
}

microg_hint_probe() {
    # Best-effort only (called after a failed extraction): detect microG/GMS.
    timeout 10 waydroid shell -- sh -c "pm list packages" 2>/dev/null \
        | grep -qiE 'microg|com\.google\.android\.gms|com\.android\.vending' || return 1
}

print_extraction_guidance() {
    printf '\n'
    ui_warn "Could not read the android_id automatically. Common causes and fixes:"
    ui_info "  * sqlite3 missing inside Android: the GAPPS image normally ships it; retry the exact command below in a booted session."
    ui_info "  * Database locked/not ready: wait until Waydroid has fully booted (and the Play Store is closed), then re-run."
    ui_info "  * VANILLA or microG-only setup: there is no Google Services Framework ID to register; install the GAPPS image for Play Store support."
    if microg_hint_probe; then
        ui_warn "Detected microG/Google packages inside Waydroid: Play Protect (GSF) certification does not apply the same way; use microG's own setup instead."
    fi
    ui_info "Manual command:"
    printf '    %s\n' "$PLAY_CERT_CMD" >&2
    printf '  Manual command also shown on stderr (JSON/quiet safe).\n' >&2
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

main() {
    while (( $# > 0 )); do
        case "$1" in
            --check-only) CHECK_ONLY=1 ;;
            --yes|-y|--non-interactive) ASSUME_YES=1 ;;
            --json)       JSON_MODE=1 ;;
            --quiet|-q)   QUIET=1 ;;
            --no-anim)    NO_ANIM=1 ;;
            --no-clipboard) NO_CLIPBOARD=1 ;;
            --id)
                if (( $# < 2 )); then
                    printf 'Option --id requires a value.\n' >&2
                    usage >&2
                    exit 2
                fi
                PROVIDED_ID="$2"
                shift
                ;;
            --id=*)
                PROVIDED_ID="${1#*=}"
                ;;
            -h|--help) usage; exit 0 ;;
            --) shift; break ;;
            *)
                printf 'Unknown option: %s\n' "$1" >&2
                usage >&2
                exit 2
                ;;
        esac
        shift
    done
    if (( $# > 0 )); then
        printf 'Unexpected argument: %s\n' "$1" >&2
        usage >&2
        exit 2
    fi

    if [[ -n "$PROVIDED_ID" ]]; then
        PROVIDED_ID="$(printf '%s' "$PROVIDED_ID" | tr -d ' \t\r\"' || true)"
        if [[ ! "$PROVIDED_ID" =~ ^[0-9a-fA-F]{16}$ ]]; then
            printf 'Invalid --id value: expected exactly 16 hex characters.\n' >&2
            exit 2
        fi
        PROVIDED_ID="${PROVIDED_ID,,}"
    fi

    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        printf 'Do not run this script as root or with sudo (Waydroid sessions are per-user).\n' >&2
        exit 1
    fi

    if (( CHECK_ONLY )); then
        MODE_DESCRIPTION="check-only mode  ·  no ID is queried and nothing is copied"
        TOTAL_STEPS=2
    elif (( JSON_MODE )); then
        MODE_DESCRIPTION="json mode  ·  machine-readable output on stdout"
        TOTAL_STEPS=3
    elif (( QUIET )); then
        MODE_DESCRIPTION="quiet mode  ·  ID and registration URL only"
        TOTAL_STEPS=3
    else
        MODE_DESCRIPTION="interactive mode  ·  manual registration only (nothing auto-submitted)"
        TOTAL_STEPS=3
    fi

    if declare -F setup_traps >/dev/null 2>&1; then
        setup_traps
    else
        trap cleanup EXIT
        trap on_interrupt INT TERM
    fi
    ui_init
    print_header

    local state_rc=0
    ui_step "Checking Waydroid state"
    if ! check_state; then
        state_rc=1
    fi

    if (( CHECK_ONLY )); then
        ui_step "Summarizing checks"
        if (( ! JSON_MODE && ! QUIET )); then
            press_enter_to_continue "Press Enter to view summary..."
            printf '\n'
            box_top "Check-only Summary" "v${SCRIPT_VERSION}"
            if (( INSTALLED )) && [[ "$IMAGE_TYPE" == "GAPPS" ]]; then
                box_status_row "✔" "$C_GREEN" "Ready: GAPPS installed (session: ${SESSION_STATE})"
                box_divider
                box_row "Next: ${SCRIPT_NAME}   (queries android_id; copies to clipboard)"
            elif (( INSTALLED )); then
                box_status_row "!" "$C_YELLOW" "Image is ${IMAGE_TYPE}, not GAPPS"
                box_divider
                box_row "Re-initialize with GAPPS first:"
                box_row "    ./scripts/install-waydroid.sh"
            else
                box_status_row "✖" "$C_RED" "Waydroid is not installed/initialized"
                box_divider
                box_row "Install first:  ./scripts/install-waydroid.sh"
            fi
            box_bottom
        fi
        if (( JSON_MODE )); then
            if [[ -n "$PROVIDED_ID" ]]; then
                ANDROID_ID="$PROVIDED_ID"
                ID_SOURCE="provided"
            fi
            print_json "check-only" ""
        fi
        exit "$state_rc"
    fi

    ui_step "Getting android_id"
    if [[ -n "$PROVIDED_ID" ]]; then
        ANDROID_ID="$PROVIDED_ID"
        ID_SOURCE="provided"
        ui_ok "Using user-provided android_id (--id)."
    else
        if (( INSTALLED == 0 )); then
            ui_fail "Waydroid is not installed; cannot query gservices.db."
            if (( JSON_MODE )); then print_json "error" "waydroid not installed"; fi
            exit 1
        fi
        if [[ "$IMAGE_TYPE" == "VANILLA" || "$IMAGE_TYPE" == "FOSS" ]]; then
            ui_fail "Image type is ${IMAGE_TYPE}: no Google Services Framework android_id exists to register."
            ui_info "Install GAPPS instead (./scripts/install-waydroid.sh), or pass --id with a known ID."
            if (( JSON_MODE )); then print_json "error" "image is not GAPPS"; fi
            exit 1
        fi
        if [[ "$SESSION_STATE" != "RUNNING" ]]; then
            ui_fail "Waydroid session is not RUNNING; the ID cannot be queried yet."
            ui_info "Start Waydroid first (waydroid show-full-ui in a Wayland session), wait for it to finish booting, then re-run this script."
            ui_info "Manual command once booted:"
            printf '    %s\n' "$PLAY_CERT_CMD" >&2
            if (( JSON_MODE )); then print_json "error" "waydroid session is not running"; fi
            exit 1
        fi
        if ! run_task "Querying gservices.db (android_id)" extract_android_id; then
            print_extraction_guidance
            if (( JSON_MODE )); then print_json "error" "android_id query failed (sqlite3 missing, database locked, or not initialized)"; fi
            exit 1
        fi
    fi

    ui_step "Highlighting registration details"
    try_clipboard || true
    case "$CLIPBOARD_STATUS" in
        copied:*) ui_ok "Android ID copied to clipboard with ${CLIPBOARD_STATUS#copied:}." ;;
        failed)   ui_warn "Clipboard copy failed; copy the highlighted code manually." ;;
        skipped)  ui_info "Clipboard copy skipped (--no-clipboard)." ;;
        *)        ui_info "Clipboard unavailable (install wl-clipboard, xclip, or xsel to enable copying)." ;;
    esac

    if (( JSON_MODE )); then
        print_json "ok" ""
    elif (( QUIET )); then
        print_plain_lines
    else
        press_enter_to_continue "Press Enter to view summary..."
        print_highlight_box
    fi
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
