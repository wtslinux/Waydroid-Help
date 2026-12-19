#!/usr/bin/env bash
#
# lib/ui.sh - shared terminal UI, logging, spinner, progress, and animation helpers
# for waydroid-toolkit.
#
# This file is a library: source it from an entrypoint/script after resolving the
# toolkit root from that script's own location, for example:
#
#   SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
#   TOOLKIT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
#   source "${TOOLKIT_ROOT}/lib/ui.sh"
#
# It has no relative file dependencies, so the caller's current directory does
# not matter. The caller is expected to enable `set -Eeuo pipefail`.
#
# Environment / caller-provided values:
#   NO_COLOR=1        disable colors
#   NO_ANIM=1         disable animations, spinners, and cursor control (--no-anim)
#   ASSUME_YES=1      auto-confirm interactive prompts (--yes)
#   SCRIPT_VERSION    shown in the banner/summary boxes
#   SYSTEM_TYPE       "GAPPS" or "VANILLA" (shown in the banner when set)
#   MODE_DESCRIPTION  subtitle shown in the banner summary box
#   UI_NO_ALT_SCREEN=1  caller forces the alternate screen off (e.g. --check-only/--json)
#   WAYDROID_TOOLKIT_NO_ALT=1  user override to disable the alternate screen globally
#
# Alternate screen: ui_enter_alt_screen()/ui_leave_alt_screen() run the TUI in
# the terminal alternate buffer (like htop/vim). cleanup() (the single EXIT/
# INT/TERM trap) always leaves it and restores the cursor, so scrollback and
# the original screen survive exit, errors, and Ctrl+C. It is skipped
# automatically with --no-anim, NO_COLOR, UI_NO_ALT_SCREEN=1, or non-TTY
# stdin/stdout.
#

# Caller-provided values with safe defaults (do not clobber values set earlier).
: "${SCRIPT_VERSION:=0.0.0}"
: "${NO_ANIM:=0}"
: "${ASSUME_YES:=0}"
: "${SYSTEM_TYPE:=}"
: "${MODE_DESCRIPTION:=}"
: "${UI_NO_ALT_SCREEN:=0}"

# UI state (initialized by ui_init; plain defaults keep early errors clean).
INTERACTIVE=0
COLOR_ENABLED=0
COLOR_256=0
ANIM_ENABLED=0
CURSOR_HIDDEN=0
NO_COLOR_SET=0
ALT_ENABLED=0
ALT_ACTIVE=0
TMP_DIR=""
SPINNER_PID=""

C_RESET=""
C_BOLD=""
C_DIM=""
C_RED=""
C_GREEN=""
C_YELLOW=""
C_BLUE=""
C_CYAN=""
C_MAGENTA=""
C_BORDER=""
C_BADGE_PASS=""
C_BADGE_WARN=""
C_BADGE_FAIL=""

UI_WIDTH=64
UI_COLS=80
TABLE_KEY_W=14
TABLE_BADGE_W=6
TABLE_DETAIL_W=46
TOTAL_STEPS=5
CURRENT_STEP=0
LAST_PROGRESS=0
PROGRESS_WIDTH=20

BOOT_OS="Linux"
BOOT_CODENAME=""
BOOT_DISPLAY="No display"

# ---------------------------------------------------------------------------
# Low-level UI helpers: colors, cursor, text
# ---------------------------------------------------------------------------

ui_is_utf8_locale() {
    case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
        *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) return 0 ;;
        *) return 1 ;;
    esac
}

ui_ensure_utf8_locale() {
    # Box-drawing/block characters (█ ╭ ─ │ ✔ ✖) must never be sliced by
    # byte-oriented string ops. Under a C/POSIX locale bash counts bytes, not
    # characters, which corrupts multi-byte UTF-8 when truncating/padding.
    # Switch this process to a UTF-8 locale when one is available.
    if ui_is_utf8_locale; then
        return 0
    fi
    if ! command -v locale >/dev/null 2>&1; then
        return 0
    fi
    if locale -a 2>/dev/null | grep -qiE '^C\.utf-?8$'; then
        export LC_ALL=C.UTF-8
    elif locale -a 2>/dev/null | grep -qiE '^en_US\.utf-?8$'; then
        export LC_ALL=en_US.UTF-8
    fi
    return 0
}

ui_init() {
    ui_ensure_utf8_locale
    local no_color=0
    NO_COLOR_SET=0
    if [[ -n "${NO_COLOR:-}" ]]; then
        no_color=1
        NO_COLOR_SET=1
    fi

    INTERACTIVE=0
    if [[ -t 1 && "${TERM:-dumb}" != "dumb" ]]; then
        INTERACTIVE=1
    fi

    COLOR_ENABLED=0
    if (( INTERACTIVE && ! no_color )); then
        COLOR_ENABLED=1
    fi

    ANIM_ENABLED=0
    if (( INTERACTIVE && ! NO_ANIM && ! ${ASSUME_YES:-0} )); then
        ANIM_ENABLED=1
    fi

    CURSOR_HIDDEN=0
    SPINNER_PID=""

    if (( COLOR_ENABLED )); then
        C_RESET=$'\033[0m'
        C_BOLD=$'\033[1m'
        C_DIM=$'\033[2m'
        C_RED=$'\033[1;31m'
        C_GREEN=$'\033[1;32m'
        C_YELLOW=$'\033[1;33m'
        C_BLUE=$'\033[1;34m'
        C_CYAN=$'\033[1;36m'
        C_MAGENTA=$'\033[1;35m'
        C_BORDER=$'\033[2;36m'
        C_BADGE_PASS=$'\033[1;30;42m'
        C_BADGE_WARN=$'\033[1;30;43m'
        C_BADGE_FAIL=$'\033[1;37;41m'
    else
        C_RESET=""
        C_BOLD=""
        C_DIM=""
        C_RED=""
        C_GREEN=""
        C_YELLOW=""
        C_BLUE=""
        C_CYAN=""
        C_MAGENTA=""
        C_BORDER=""
        C_BADGE_PASS=""
        C_BADGE_WARN=""
        C_BADGE_FAIL=""
    fi

    COLOR_256=0
    if (( COLOR_ENABLED )); then
        local colors=""
        if command -v tput >/dev/null 2>&1; then
            colors="$(tput colors 2>/dev/null || true)"
        fi
        if [[ "$colors" =~ ^[0-9]+$ ]] && (( colors >= 256 )); then
            COLOR_256=1
        fi
    fi

    # Size the pre-flight table to the terminal (capped for readability).
    local cols=80
    if (( INTERACTIVE )); then
        local tcols=""
        tcols="$(tput cols 2>/dev/null || true)"
        if [[ "$tcols" =~ ^[0-9]+$ ]]; then
            cols="$tcols"
        fi
    fi
    local detail=$(( cols - 32 ))
    if (( detail > 46 )); then detail=46; fi
    if (( detail < 24 )); then detail=24; fi
    TABLE_DETAIL_W="$detail"
    UI_COLS="$cols"

    # Alternate screen is opt-in per call site (ui_enter_alt_screen) but only
    # ever enabled when it is safe: interactive TTY on stdin AND stdout, no
    # --no-anim, no NO_COLOR, and not disabled by caller/user override.
    ALT_ENABLED=0
    ALT_ACTIVE=0
    if (( INTERACTIVE )) && [[ -t 0 ]] && (( NO_ANIM == 0 && no_color == 0 )) \
        && (( UI_NO_ALT_SCREEN == 0 )) \
        && [[ -z "${WAYDROID_TOOLKIT_NO_ALT:-}" ]]; then
        ALT_ENABLED=1
    fi

    bootstrap_context
}

ui_refresh_size() {
    # Re-read the terminal width (call before drawing width-sensitive output so
    # resizes are honoured). Falls back to the previous value / 80 columns.
    local tcols=""
    if (( INTERACTIVE )); then
        tcols="$(tput cols 2>/dev/null || true)"
        [[ "$tcols" =~ ^[0-9]+$ ]] && (( tcols > 0 )) && UI_COLS="$tcols"
    fi
    return 0
}

bootstrap_context() {
    BOOT_OS="Linux"
    BOOT_CODENAME=""
    BOOT_DISPLAY="No display"

    local key="" val="" pretty="" name="" vc="" uc=""
    if [[ -r /etc/os-release ]]; then
        while IFS='=' read -r key val || [[ -n "$key" ]]; do
            val="${val%\"}"
            val="${val#\"}"
            case "$key" in
                PRETTY_NAME)      pretty="$val" ;;
                NAME)             name="$val" ;;
                VERSION_CODENAME) vc="$val" ;;
                UBUNTU_CODENAME)  uc="$val" ;;
            esac
        done < /etc/os-release
        BOOT_OS="${pretty:-${name:-Linux}}"
        BOOT_CODENAME="${uc:-$vc}"
    fi

    if [[ "${XDG_SESSION_TYPE:-}" == "wayland" || -n "${WAYLAND_DISPLAY:-}" ]]; then
        BOOT_DISPLAY="Wayland"
    elif [[ "${XDG_SESSION_TYPE:-}" == "x11" || -n "${DISPLAY:-}" ]]; then
        BOOT_DISPLAY="X11"
    else
        BOOT_DISPLAY="No display"
    fi
}

cursor_hide() {
    if (( INTERACTIVE && ! CURSOR_HIDDEN )); then
        if command -v tput >/dev/null 2>&1; then
            tput civis 2>/dev/null || printf '\033[?25l'
        else
            printf '\033[?25l'
        fi
        CURSOR_HIDDEN=1
    fi
}

cursor_show() {
    # Restore whenever we may have hidden it (also covers a spinner subshell
    # that was killed mid-hide); harmless when the cursor is already visible.
    if (( CURSOR_HIDDEN || ${SPINNER_PID:+1}0 )); then
        if command -v tput >/dev/null 2>&1; then
            tput cnorm 2>/dev/null || printf '\033[?25h'
        else
            printf '\033[?25h'
        fi
        CURSOR_HIDDEN=0
    fi
}

# Named aliases (preferred API for new full-screen call sites).
ui_cursor_hide() { cursor_hide; }
ui_cursor_show() { cursor_show; }

ui_enter_alt_screen() {
    if (( ALT_ENABLED == 0 || ALT_ACTIVE == 1 )); then
        return 0
    fi
    if command -v tput >/dev/null 2>&1; then
        tput smcup 2>/dev/null || printf '\033[?1049h'
    else
        printf '\033[?1049h'
    fi
    ALT_ACTIVE=1
    return 0
}

ui_leave_alt_screen() {
    if (( ALT_ACTIVE == 0 )); then
        return 0
    fi
    ALT_ACTIVE=0
    cursor_show
    if command -v tput >/dev/null 2>&1; then
        tput rmcup 2>/dev/null || printf '\033[?1049l'
    else
        printf '\033[?1049l'
    fi
    return 0
}

ui_alt_active() {
    (( ALT_ACTIVE == 1 ))
}

ui_clear_screen() {
    if (( ALT_ACTIVE == 1 )) || (( ANIM_ENABLED && COLOR_ENABLED )); then
        printf '\033[2J\033[H'
    fi
    return 0
}

repeat_char() {
    local ch="$1" n="$2" out=""
    printf -v out '%*s' "$n" ''
    printf '%s' "${out// /$ch}"
}

fit_text() {
    # Truncate plain text to $2 visible characters (with an ellipsis if needed).
    # Under a non-UTF-8 locale bash slicing is byte-based and would corrupt
    # multi-byte characters, so never slice there (ui_ensure_utf8_locale
    # normally switches to UTF-8 first; this is the belt-and-braces guard).
    local text="${1:-}" width="$2"
    if ! ui_is_utf8_locale; then
        printf '%s' "$text"
        return 0
    fi
    if (( ${#text} > width )); then
        if (( width > 1 )); then
            text="${text:0:width-1}…"
        else
            text="${text:0:width}"
        fi
    fi
    printf '%s' "$text"
}

pad_text() {
    local text="${1:-}" width="$2" len=0
    if (( ${#text} > width )); then
        text="$(fit_text "$text" "$width")"
    fi
    len=${#text}
    if (( len < width )); then
        printf '%s%*s' "$text" $(( width - len )) ''
    else
        printf '%s' "$text"
    fi
}

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

log_step() {
    printf '\n  %s==>%s %s%s%s\n' "$C_BLUE" "$C_RESET" "$C_BOLD" "$*" "$C_RESET"
}

log_info() {
    printf '  %s[INFO]%s %s\n' "$C_CYAN" "$C_RESET" "$*"
}

log_ok() {
    printf '  %s[ OK ]%s %s\n' "$C_GREEN" "$C_RESET" "$*"
}

log_warn() {
    printf '  %s[WARN]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2
}

log_fail() {
    printf '  %s[FAIL]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2
}

# ---------------------------------------------------------------------------
# Cleanup and signal handling
# ---------------------------------------------------------------------------

stop_spinner() {
    if [[ -n "${SPINNER_PID:-}" ]]; then
        kill "$SPINNER_PID" 2>/dev/null || true
        wait "$SPINNER_PID" 2>/dev/null || true
        SPINNER_PID=""
    fi
}

cleanup() {
    stop_spinner
    ui_leave_alt_screen || true
    cursor_show
    # Optional caller hook (e.g. stop a smoke-test session) defined by scripts
    # that source this library after setup. Guarded so failures never mask exit.
    if declare -F installer_cleanup_hook >/dev/null 2>&1; then
        installer_cleanup_hook || true
    fi
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf -- "$TMP_DIR"
    fi
}

on_error() {
    local rc=$?
    local line="$1"
    local cmd="$2"
    trap - ERR
    stop_spinner
    ui_leave_alt_screen || true
    cursor_show
    printf '\n  %s[FAIL]%s Unexpected error (exit %s) at line %s: %s\n' \
        "$C_RED" "$C_RESET" "$rc" "$line" "$cmd" >&2
    printf '         Fix the issue above and re-run this script; completed phases are skipped.\n' >&2
    exit "$rc"
}

on_interrupt() {
    trap - INT TERM
    stop_spinner
    ui_leave_alt_screen || true
    cursor_show
    printf '\n  %s[INTERRUPT]%s Interrupted by user; cleaning up temporary files...\n' \
        "$C_YELLOW" "$C_RESET" >&2
    exit 130
}

# Single trap registration for the whole toolkit: EXIT always restores the
# original screen + cursor (via cleanup), INT/TERM route through on_interrupt.
setup_traps() {
    trap cleanup EXIT
    trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR
    trap on_interrupt INT TERM
}

ensure_tmp_dir() {
    if [[ -z "${TMP_DIR:-}" || ! -d "$TMP_DIR" ]]; then
        TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/waydroid-installer.XXXXXX")" || return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Shared system helpers (previously copy-pasted into every script)
# ---------------------------------------------------------------------------

ensure_sudo() {
    # Callers may set SUDO_REASON to explain why privileges are needed.
    if ! command -v sudo >/dev/null 2>&1; then
        log_fail "sudo is required to ${SUDO_REASON:-apply system changes}."
        exit 1
    fi
    if sudo -n true 2>/dev/null; then
        return 0
    fi
    log_info "Requesting sudo privileges (you may be prompted for your password)..."
    if ! sudo -v; then
        log_fail "sudo authentication failed or was cancelled."
        exit 1
    fi
}

service_is_enabled() {
    systemctl is-enabled --quiet "${SERVICE_NAME:-waydroid-container.service}" 2>/dev/null
}

service_is_active() {
    systemctl is-active --quiet "${SERVICE_NAME:-waydroid-container.service}" 2>/dev/null
}

module_loaded() {
    [[ -d "${SYS_MODULE_DIR:-/sys/module}/$1" ]]
}

# ---------------------------------------------------------------------------
# Boxes, badges, tables
# ---------------------------------------------------------------------------

box_top() {
    local title="$1" right="${2:-}" dashes_len=0 dashes=""
    if [[ -n "$right" ]]; then
        dashes_len=$(( UI_WIDTH - 8 - ${#title} - ${#right} ))
        (( dashes_len < 1 )) && dashes_len=1
        dashes="$(repeat_char '─' "$dashes_len")"
        printf '  %s╭─%s %s%s%s %s%s%s %s%s%s %s─╮%s\n' \
            "$C_BORDER" "$C_RESET" \
            "$C_BOLD" "$title" "$C_RESET" \
            "$C_BORDER" "$dashes" "$C_RESET" \
            "$C_BOLD$C_MAGENTA" "$right" "$C_RESET" \
            "$C_BORDER" "$C_RESET"
    else
        dashes_len=$(( UI_WIDTH - 6 - ${#title} ))
        (( dashes_len < 1 )) && dashes_len=1
        dashes="$(repeat_char '─' "$dashes_len")"
        printf '  %s╭─%s %s%s%s %s%s%s─╮%s\n' \
            "$C_BORDER" "$C_RESET" \
            "$C_BOLD" "$title" "$C_RESET" \
            "$C_BORDER" "$dashes" "$C_RESET"
    fi
}

box_divider() {
    printf '  %s├%s┤%s\n' "$C_BORDER" "$(repeat_char '─' $(( UI_WIDTH - 2 )))" "$C_RESET"
}

box_bottom() {
    printf '  %s╰%s╯%s\n' "$C_BORDER" "$(repeat_char '─' $(( UI_WIDTH - 2 )))" "$C_RESET"
}

box_row() {
    local text="$1"
    printf '  %s│%s %s %s│%s\n' "$C_BORDER" "$C_RESET" \
        "$(pad_text "$text" $(( UI_WIDTH - 4 )))" "$C_BORDER" "$C_RESET"
}

box_status_row() {
    # $1 icon, $2 icon color, $3 plain text
    local icon="$1" color="$2" text="$3"
    local inner_width=$(( UI_WIDTH - 4 ))
    local max_text=$(( inner_width - 2 ))
    local pad=0
    text="$(fit_text "$text" "$max_text")"
    pad=$(( max_text - ${#text} ))
    printf '  %s│%s %s%s%s %s%*s %s│%s\n' \
        "$C_BORDER" "$C_RESET" "$color" "$icon" "$C_RESET" \
        "$text" "$pad" '' "$C_BORDER" "$C_RESET"
}

badge_styled() {
    local status="$1" style="" padded=""
    case "$status" in
        PASS) style="$C_BADGE_PASS"; padded=" PASS " ;;
        WARN) style="$C_BADGE_WARN"; padded=" WARN " ;;
        FAIL) style="$C_BADGE_FAIL"; padded=" FAIL " ;;
        *)    padded=" $(pad_text "$status" 4) " ;;
    esac
    printf '%s%s%s' "$style" "$padded" "$C_RESET"
}

# ---------------------------------------------------------------------------
# Banner, step tracker, progress bar
# ---------------------------------------------------------------------------

banner_lines() {
    BANNER_LINES=(
        '██╗    ██╗ █████╗ ██╗   ██╗██████╗ ██████╗  ██████╗ ██╗██████╗ '
        '██║    ██║██╔══██╗╚██╗ ██╔╝██╔══██╗██╔══██╗██╔═══██╗██║██╔══██╗'
        '██║ █╗ ██║███████║ ╚████╔╝ ██║  ██║██████╔╝██║   ██║██║██║  ██║'
        '██║███╗██║██╔══██║  ╚██╔╝  ██║  ██║██╔══██╗██║   ██║██║██║  ██║'
        '╚███╔███╔╝██║  ██║   ██║   ██████╔╝██║  ██║╚██████╔╝██║██████╔╝'
        ' ╚══╝╚══╝ ╚═╝  ╚═╝   ╚═╝   ╚═════╝ ╚═╝  ╚═╝ ╚═════╝ ╚═╝╚═════╝ '
    )
}

banner_color() {
    # $1 = line index, $2 = animation frame
    local idx="$1" frame="$2" pos=0
    if (( COLOR_256 )); then
        local palette=(51 45 39 33 63 99)
        pos=$(( (idx + frame) % ${#palette[@]} ))
        printf '\033[38;5;%dm' "${palette[$pos]}"
    else
        local fallback=("$C_CYAN" "$C_BLUE" "$C_MAGENTA" "$C_CYAN" "$C_BLUE" "$C_MAGENTA")
        pos=$(( (idx + frame) % ${#fallback[@]} ))
        printf '%s' "${fallback[$pos]}"
    fi
}

ui_play_banner_animation() {
    # Plays the shared WAYDROID ASCII banner once. Animated color-wave when
    # animations+colors are enabled (and the banner fits); otherwise a single
    # static rendering. Safe to call on every entry point: callers that redraw
    # (menus/wizards) should call this ONCE at startup, not per redraw.
    banner_lines
    ui_refresh_size
    local i=0 c=""

    if (( ANIM_ENABLED && COLOR_ENABLED && UI_COLS >= 67 )); then
        # Soft color-wave reveal (only when the banner fits on one line). Optional gum alternative:
        #   gum style --foreground 51 --border rounded "$(cat banner.txt)"
        cursor_hide
        local frames=7 f=0
        for (( f = 0; f < frames; f++ )); do
            for (( i = 0; i < ${#BANNER_LINES[@]}; i++ )); do
                c="$(banner_color "$i" "$f")"
                printf '  %s%s%s\n' "$c" "${BANNER_LINES[$i]}" "$C_RESET"
            done
            if (( f < frames - 1 )); then
                printf '\033[%dA' "${#BANNER_LINES[@]}"
                sleep 0.04
            fi
        done
        cursor_show
    elif (( UI_COLS < 68 )); then
        # Too narrow for the block banner: a one-line wordmark never wraps.
        printf '  %s%sWAYDROID%s %stoolkit%s\n' "$C_BOLD" "$C_CYAN" "$C_RESET" "$C_DIM" "$C_RESET"
    else
        for (( i = 0; i < ${#BANNER_LINES[@]}; i++ )); do
            if (( COLOR_ENABLED )); then
                c="$(banner_color "$i" 0)"
            else
                c=""
            fi
            printf '  %s%s%s\n' "$c" "${BANNER_LINES[$i]}" "$C_RESET"
        done
    fi
}

print_banner() {
    ui_play_banner_animation

    printf '\n'
    local image_desc=""
    if [[ "${SYSTEM_TYPE:-}" == "GAPPS" ]]; then
        image_desc="GAPPS (Google Apps / Play Store)"
    elif [[ "${SYSTEM_TYPE:-}" == "VANILLA" ]]; then
        image_desc="VANILLA (minimal Android, no Google Apps)"
    fi
    box_top "Waydroid Installer" ""
    box_row "v${SCRIPT_VERSION}  ·  ${BOOT_OS}${BOOT_CODENAME:+ (${BOOT_CODENAME})}  ·  ${BOOT_DISPLAY}"
    if [[ -n "$image_desc" ]]; then
        box_row "image: ${image_desc}"
    fi
    box_row "${MODE_DESCRIPTION}"
    box_bottom
}

bar_cells() {
    # Print 20 bar cells for percentage $1, colored when colors are enabled.
    local pct="$1"
    local filled=$(( (pct * PROGRESS_WIDTH + 50) / 100 ))
    if (( filled < 0 )); then filled=0; fi
    if (( filled > PROGRESS_WIDTH )); then filled=$PROGRESS_WIDTH; fi
    local full="" empty=""
    printf -v full '%*s' "$filled" ''
    printf -v empty '%*s' $(( PROGRESS_WIDTH - filled )) ''
    full="${full// /█}"
    empty="${empty// /░}"
    if (( COLOR_ENABLED )); then
        printf '%s[%s%s%s%s%s]%s' \
            "$C_BORDER" "$C_CYAN" "$full" "$C_DIM" "$empty" "$C_BORDER" "$C_RESET"
    else
        printf '[%s%s]' "$full" "$empty"
    fi
}

print_progress_line() {
    local pct="$1"
    printf '  '
    bar_cells "$pct"
    if (( COLOR_ENABLED )); then
        printf ' %s%3d%%%s' "$C_BOLD" "$pct" "$C_RESET"
    else
        printf ' %3d%%' "$pct"
    fi
}

animate_progress_to() {
    local target="$1"
    local start="$LAST_PROGRESS"
    if (( target < start )); then
        start=0
    fi

    if (( ANIM_ENABLED && target > start )); then
        local frames=4 i=0 pct=0
        for (( i = 1; i <= frames; i++ )); do
            pct=$(( start + (target - start) * i / frames ))
            printf '\r'
            print_progress_line "$pct"
            if (( i < frames )); then
                sleep 0.03
            fi
        done
        printf '\n'
    else
        print_progress_line "$target"
        printf '\n'
    fi
    LAST_PROGRESS="$target"
}

step_begin() {
    local title="$1"
    CURRENT_STEP=$(( CURRENT_STEP + 1 ))
    local target=$(( CURRENT_STEP * 100 / TOTAL_STEPS ))
    printf '\n  %s[%d/%d]%s %s%s...%s\n' \
        "$C_CYAN" "$CURRENT_STEP" "$TOTAL_STEPS" "$C_RESET" "$C_BOLD" "$title" "$C_RESET"
    animate_progress_to "$target"
}

# ---------------------------------------------------------------------------
# Spinner helper
# ---------------------------------------------------------------------------

now_ns() {
    local ns=""
    ns="$(date +%s%N 2>/dev/null || true)"
    if [[ ! "$ns" =~ ^[0-9]+$ ]]; then
        ns=$(( $(date +%s) * 1000000000 ))
    fi
    printf '%s' "$ns"
}

print_captured_log() {
    local log_file="$1" rc="$2" line=""
    {
        printf '  %s──── captured error output ────%s\n' "$C_DIM" "$C_RESET"
        if [[ -s "$log_file" ]]; then
            while IFS= read -r line || [[ -n "$line" ]]; do
                line="${line//$'\r'/}"
                printf '  %s│%s %s\n' "$C_DIM" "$C_RESET" "$line"
            done < "$log_file"
        else
            printf '  %s│%s (no output captured; exit status %s)\n' "$C_DIM" "$C_RESET" "$rc"
        fi
        printf '  %s────────────────────────────────%s\n' "$C_DIM" "$C_RESET"
    } >&2
}

# Reusable spinner helper:
#   run_with_spinner "<label>" <command...>
#
# Runs <command...> with stdout/stderr captured to a temporary log. While the
# task runs, a smooth Braille spinner is shown (interactive + animations on).
# On success the line becomes a green checkmark with elapsed time; on failure
# it becomes a red cross and the captured log is printed.
#
# Optional gum enhancement (not required):
#   gum spin --spinner dot --spinner-delay 80ms --title "$label" -- "$@"
run_with_spinner() {
    local label="${1:-Working}"
    shift || true
    if (( $# == 0 )); then
        log_fail "run_with_spinner: no command supplied for '${label}'"
        return 2
    fi

    if ! ensure_tmp_dir; then
        log_fail "Could not create a temporary directory for task logs."
        return 1
    fi

    local log_file=""
    if ! log_file="$(mktemp "${TMP_DIR}/task.XXXXXX")"; then
        log_fail "Could not create a temporary log file."
        return 1
    fi

    local frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
    local spin_pid=""
    local start_ns="" end_ns="" elapsed_ms=0 elapsed=""
    start_ns="$(now_ns)"

    if (( ANIM_ENABLED )); then
        cursor_hide
        ui_refresh_size
        local spin_cols="$UI_COLS"
        (
            trap - ERR
            trap 'exit 0' TERM INT
            local i=0 secs=0 hint="" shown="" room=0 t0="$SECONDS"
            local fit_label=""
            fit_label="$(fit_text "$label" $(( spin_cols - 14 )))"
            while :; do
                secs=$(( SECONDS - t0 ))
                if (( i % 6 == 0 )); then
                    # Newest captured output line, sanitized and trimmed, as a dim hint.
                    hint="$(tail -n 1 -- "$log_file" 2>/dev/null | tr -d '\r' | tr -c '[:print:]' ' ' || true)"
                    hint="${hint#"${hint%%[![:space:]]*}"}"
                    room=$(( spin_cols - ${#fit_label} - 14 ))
                    if (( room > 12 && ${#hint} > 0 )); then
                        shown="$(fit_text "$hint" "$room")"
                    else
                        shown=""
                    fi
                fi
                printf '\r\033[2K  %s%s%s %s %s%ds%s' "$C_CYAN" "${frames[$((i % ${#frames[@]}))]}" "$C_RESET" \
                    "$fit_label" "$C_DIM" "$secs" "$C_RESET"
                [[ -n "$shown" ]] && printf ' %s· %s%s' "$C_DIM" "$shown" "$C_RESET"
                i=$(( i + 1 ))
                sleep 0.08
            done
        ) &
        spin_pid=$!
        SPINNER_PID="$spin_pid"
    fi

    local rc=0
    if "$@" >"$log_file" 2>&1; then
        rc=0
    else
        rc=$?
    fi

    if [[ -n "$spin_pid" ]]; then
        kill "$spin_pid" 2>/dev/null || true
        wait "$spin_pid" 2>/dev/null || true
        SPINNER_PID=""
        cursor_show
    fi

    label="$(fit_text "$label" $(( ${UI_COLS:-80} - 14 )))"
    end_ns="$(now_ns)"
    elapsed_ms=$(( (end_ns - start_ns) / 1000000 ))
    if (( elapsed_ms < 0 )); then
        elapsed_ms=0
    fi
    printf -v elapsed '%d.%ds' $(( elapsed_ms / 1000 )) $(( (elapsed_ms % 1000) / 100 ))

    if (( rc == 0 )); then
        if (( ANIM_ENABLED )); then
            printf '\r\033[2K  %s✔%s %s %s(%s)%s\n' \
                "$C_GREEN" "$C_RESET" "$label" "$C_DIM" "$elapsed" "$C_RESET"
        else
            printf '  %s✔%s %s %s(%s)%s\n' \
                "$C_GREEN" "$C_RESET" "$label" "$C_DIM" "$elapsed" "$C_RESET"
        fi
        rm -f -- "$log_file" 2>/dev/null || true
        return 0
    fi

    if (( ANIM_ENABLED )); then
        printf '\r\033[2K  %s✖%s %s %s(%s)%s\n' \
            "$C_RED" "$C_RESET" "$label" "$C_DIM" "$elapsed" "$C_RESET"
    else
        printf '  %s✖%s %s %s(%s)%s\n' \
            "$C_RED" "$C_RESET" "$label" "$C_DIM" "$elapsed" "$C_RESET"
    fi
    print_captured_log "$log_file" "$rc"
    rm -f -- "$log_file" 2>/dev/null || true
    return "$rc"
}

# ---------------------------------------------------------------------------
# Interactive prompts and text wrapping
# ---------------------------------------------------------------------------

confirm() {
    local prompt="$1"
    local reply=""
    if (( ASSUME_YES )); then
        log_info "--yes specified; proceeding: ${prompt}"
        return 0
    fi
    if [[ ! -t 0 ]]; then
        log_warn "No interactive terminal available; refusing to continue without --yes."
        return 1
    fi
    while true; do
        read -r -p "  ${prompt} [y/N] " reply || return 1
        case "${reply,,}" in
            y|yes) return 0 ;;
            n|no|"") return 1 ;;
            *) printf '  Please answer yes (y) or no (n).\n' ;;
        esac
    done
}

press_enter_to_continue() {
    # Intentional pause so logs/output can be read before the next screen
    # (summary, next page, or return to menu). Waits for Enter via a
    # line-based read. Skipped only for explicit non-interactive runs
    # (--yes / --non-interactive, which set ASSUME_YES) or non-TTY stdin
    # (pipes/CI), so scripted use never blocks or consumes piped input.
    local prompt="${1:-Press Enter to continue...}"
    if (( ASSUME_YES )); then
        return 0
    fi
    if [[ ! -t 0 ]]; then
        return 0
    fi
    local _discard=""
    read -r -p "  ${prompt} " _discard || true
    return 0
}

wrap_text() {
    # Word-wrap plain text to $2 columns, printing one line per output line.
    local remaining="${1:-}" width="$2" line="" word=""
    local -a words=()
    read -r -a words <<<"$remaining" || true
    for word in "${words[@]}"; do
        if [[ -z "$line" ]]; then
            line="$word"
        elif (( ${#line} + 1 + ${#word} <= width )); then
            line+=" $word"
        else
            printf '%s\n' "$line"
            line="$word"
        fi
    done
    if [[ -n "$line" ]]; then
        printf '%s\n' "$line"
    fi
}
