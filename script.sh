#!/usr/bin/env bash
#
# script.sh - waydroid-toolkit categorized, paginated TUI menu.
#
# Shows a compact system status strip, then lets you browse tools by category
# (or all tools) with numbered selections, at most PAGE_SIZE rows per screen.
# Missing future modules are marked [SOON] and never crash the menu.
#
# Navigation:
#   [1]-[9]  run the numbered tool on this page
#   [C]      category list (with counts) / switch category
#   [A]      all tools (paginated)
#   [N]/[P]  next / previous page (when there is more than one page)
#   [0]      exit (or back, from the category list)
#
# All selections are Enter-confirmed line input (type the number/letter,
# then press Enter; nothing fires on a raw keypress). Invalid/empty input
# shows "Invalid selection: '<input>'. Please enter a valid option from
# the menu.", waits for Enter, then re-displays the menu. Sub-script
# output is followed by a "Press Enter..." pause before returning here.
#
# The "Install & Repair" category starts with a smart flow: it first runs a
# quick state/health scan (installed? broken/partial? corrupt image?
# service/network/drop-in issues?). Not installed -> fresh Install. Healthy
# -> Reinstall / Repair / Cancel. Issues found -> the exact problems are
# listed and you choose Repair (recommended), Reinstall from scratch,
# Network/Kernel Fix, or Cancel. A separate Repair Waydroid entry runs
# scripts/repair-waydroid.sh directly.
#
# Usage: ./script.sh [--no-anim] [--yes] [--check-only]
#        curl -fsSL https://raw.githubusercontent.com/wtslinux/Waydroid-Help/main/script.sh | bash
#        (direct execution: see the bootstrap block below and the README)
#
# Shared TUI helpers live in lib/ui.sh (sourced via a path resolved from this
# script's own location). NO_COLOR, --no-anim, TERM=dumb, and non-TTY stdin /
# stdout all fall back to a plain static menu. Forwarded flags:
# --no-anim is forwarded to every tool; --yes/--check-only are forwarded only
# to tools that support them (installer: both; register-gapps: --check-only).
#
# The animated banner is played once on entry and stays as the persistent
# top header of the full-screen (alternate-screen) menu: redraws clear and
# repaint only the region below it (status strip + menu body) with a static
# banner frame, never re-running the sleeping animation per keypress. When
# the terminal is too short/narrow for the full frame, the layout falls back
# to a compact one-line banner and a compact status strip (and smaller page
# size only as a last resort) so the options stay on screen together.
#

# ---------------------------------------------------------------------------
# Direct execution (curl | bash) bootstrap
#
# When this file is piped into bash (or run through process substitution) there is
# no repository next to it. In that case: fetch a shallow copy of the repo into the
# user's cache dir (never into the working directory), then re-run the real script.sh
# from there. Nothing is installed or changed on the system by this step.
#   - override: WAYDROID_TOOLKIT_REPO / WAYDROID_TOOLKIT_BRANCH / WAYDROID_TOOLKIT_DIR
#   - without a controlling terminal it only runs --check-only (no tool is launched)
# ---------------------------------------------------------------------------
wt_bootstrap() {
    local repo="${WAYDROID_TOOLKIT_REPO:-https://github.com/wtslinux/Waydroid-Help.git}"
    local branch="${WAYDROID_TOOLKIT_BRANCH:-main}"
    local dest="${WAYDROID_TOOLKIT_DIR:-${XDG_CACHE_HOME:-${HOME:-/tmp}/.cache}/waydroid-toolkit/src}"
    local marker=".waydroid-toolkit-bootstrap" url_ok=0
    [[ "$repo" =~ ^https://[A-Za-z0-9._~/-]+$ ]] && url_ok=1
    [[ "${WAYDROID_TOOLKIT_ALLOW_LOCAL:-0}" == 1 && "$repo" =~ ^file:///[A-Za-z0-9._~/-]+$ ]] && url_ok=1
    (( url_ok )) || { printf 'waydroid-toolkit: refusing repository URL (https only): %s\n' "$repo" >&2; exit 2; }
    [[ "$branch" =~ ^[A-Za-z0-9._/-]+$ ]] || { printf 'waydroid-toolkit: invalid branch name.\n' >&2; exit 2; }
    [[ "${EUID:-$(id -u)}" -ne 0 ]] || { printf 'waydroid-toolkit: do not run this as root; it calls sudo where needed.\n' >&2; exit 1; }
    command -v git >/dev/null 2>&1 || { printf 'waydroid-toolkit: git is required for direct execution (sudo apt install git).\n' >&2; exit 1; }

    printf 'waydroid-toolkit: fetching %s (%s) into %s\n' "$repo" "$branch" "$dest" >&2
    if [[ -e "$dest" ]]; then
        [[ -f "${dest}/${marker}" && -d "${dest}/.git" ]] || { printf 'waydroid-toolkit: %s exists and is not a bootstrap copy; remove it or set WAYDROID_TOOLKIT_DIR.\n' "$dest" >&2; exit 1; }
        [[ "$(git -C "$dest" remote get-url origin 2>/dev/null)" == "$repo" ]] || { printf 'waydroid-toolkit: %s points at a different repository; remove it first.\n' "$dest" >&2; exit 1; }
        git -C "$dest" fetch --quiet --depth 1 origin "$branch" && git -C "$dest" checkout --quiet --force FETCH_HEAD \
            || { printf 'waydroid-toolkit: update failed (check the network); using the existing copy.\n' >&2; }
    else
        mkdir -p -- "$(dirname -- "$dest")" || exit 1
        git clone --quiet --depth 1 --branch "$branch" -- "$repo" "$dest" || { printf 'waydroid-toolkit: clone failed.\n' >&2; exit 1; }
        : >"${dest}/${marker}"
    fi
    [[ -r "${dest}/script.sh" && -r "${dest}/lib/ui.sh" ]] || { printf 'waydroid-toolkit: fetched copy is incomplete.\n' >&2; exit 1; }

    # The piped stdin is the script itself: give the menu the real terminal, or fall back to a safe report.
    if ( exec </dev/tty ) 2>/dev/null; then
        exec bash "${dest}/script.sh" "$@" </dev/tty
    fi
    printf 'waydroid-toolkit: no terminal available; running --check-only (nothing is launched or changed).\n' >&2
    exec bash "${dest}/script.sh" "$@" --check-only --no-anim </dev/null
}

_wt_self="${BASH_SOURCE[0]:-}"
if [[ -z "$_wt_self" || ! -f "$_wt_self" || ! -r "$(dirname -- "$_wt_self")/lib/ui.sh" ]]; then
    wt_bootstrap "$@"
fi
unset _wt_self

set -Eeuo pipefail

SCRIPT_NAME="script.sh"
SCRIPT_VERSION="1.1.0"
# Caller-provided values read by lib/ui.sh (must be set before sourcing it).
SYSTEM_TYPE=""
MODE_DESCRIPTION="toolkit menu  ·  pick a tool to run"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TOOLKIT_ROOT="$SCRIPT_DIR"
UI_LIB="${TOOLKIT_ROOT}/lib/ui.sh"

UI_AVAILABLE=0
if [[ -r "$UI_LIB" ]]; then
    # shellcheck source=lib/ui.sh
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
    TOTAL_STEPS=5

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
            INTERACTIVE=1
        fi
        if [[ -t 1 && "${TERM:-dumb}" != "dumb" && "${NO_ANIM:-0}" != "1" ]]; then
            ANIM_ENABLED=1
        fi
    }
    cursor_hide() { :; }
    cursor_show() { :; }
    ui_enter_alt_screen() { :; }
    ui_leave_alt_screen() { :; }
    ui_clear_screen() { if (( ANIM_ENABLED && COLOR_ENABLED )); then printf '\033[2J\033[H'; fi; }
    repeat_char() { local out=""; printf -v out '%*s' "$2" ''; printf '%s' "${out// /$1}"; }
    fit_text() { local t="${1:-}"; if (( ${#t} > $2 )); then t="${t:0:$2-1}…"; fi; printf '%s' "$t"; }
    pad_text() { local t="${1:-}"; if (( ${#t} > $2 )); then t="$(fit_text "$t" "$2")"; fi; printf '%s%*s' "$t" $(( $2 - ${#t} )) ''; }
    log_step() { printf '\n  %s%s\n' "$C_BOLD" "$*"; }
    log_info() { printf '  [INFO] %s\n' "$*"; }
    log_ok()   { printf '  [ OK ] %s\n' "$*"; }
    log_warn() { printf '  [WARN] %s\n' "$*" >&2; }
    log_fail() { printf '  [FAIL] %s\n' "$*" >&2; }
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
        printf '  │ %s %s │\n' "$1" "$(pad_text "$(fit_text "$3" $(( UI_WIDTH - 6 )))" $(( UI_WIDTH - 6 )))"
    }
    ensure_tmp_dir() { :; }
    cleanup() { :; }
    on_interrupt() { trap - INT TERM; exit 130; }
    setup_traps() { trap cleanup EXIT; trap on_interrupt INT TERM; }
    BANNER_LINES=(
        '██╗    ██╗ █████╗ ██╗   ██╗██████╗ ██████╗  ██████╗ ██╗██████╗ '
        '██║    ██║██╔══██╗╚██╗ ██╔╝██╔══██╗██╔══██╗██╔═══██╗██║██╔══██╗'
        '██║ █╗ ██║███████║ ╚████╔╝ ██║  ██║██████╔╝██║   ██║██║██║  ██║'
        '██║███╗██║██╔══██║  ╚██╔╝  ██║  ██║██╔══██╗██║   ██║██║██║  ██║'
        '╚███╔███╔╝██║  ██║   ██║   ██████╔╝██║  ██║╚██████╔╝██║██████╔╝'
        ' ╚══╝╚══╝ ╚═╝  ╚═╝   ╚═╝   ╚═════╝ ╚═╝  ╚═╝ ╚═════╝ ╚═╝╚═════╝ '
    )
    ui_play_banner_animation() {
        local i=0 f=0 frames=4
        if (( ANIM_ENABLED && COLOR_ENABLED )); then
            for (( f = 0; f < frames; f++ )); do
                for (( i = 0; i < ${#BANNER_LINES[@]}; i++ )); do
                    printf '  %s%s%s\n' "$C_CYAN" "${BANNER_LINES[$i]}" "$C_RESET"
                done
                if (( f < frames - 1 )); then
                    printf '\033[%dA' "${#BANNER_LINES[@]}"
                    sleep 0.04
                fi
            done
        else
            for (( i = 0; i < ${#BANNER_LINES[@]}; i++ )); do
                printf '  %s\n' "${BANNER_LINES[$i]}"
            done
        fi
    }
    press_enter_to_continue() {
        local prompt="${1:-Press Enter to continue...}"
        if (( ASSUME_YES )); then return 0; fi
        if [[ ! -t 0 ]]; then return 0; fi
        local _discard=""
        read -r -p "  ${prompt} " _discard || true
        return 0
    }
fi

# ---------------------------------------------------------------------------
# Options and menu data
# ---------------------------------------------------------------------------

CHECK_ONLY=0
ASSUME_YES=0
NO_ANIM="${NO_ANIM:-0}"

PAGE_SIZE=9
PAGE_SIZE_MAX=9
SERVICE_NAME="waydroid-container.service"
WAYDROID_CFG="${WAYDROID_CFG:-/var/lib/waydroid/waydroid.cfg}"
WAYDROID_IMAGES_DIR="${WAYDROID_IMAGES_DIR:-/var/lib/waydroid/images}"
WAYDROID_ROOTFS_DIR="${WAYDROID_ROOTFS_DIR:-/var/lib/waydroid/rootfs}"
DROPIN_DIR="${DROPIN_DIR:-/etc/systemd/system/waydroid-container.service.d}"
WAYDROID_NET_SCRIPT="${WAYDROID_NET_SCRIPT:-/usr/lib/waydroid/data/scripts/waydroid-net.sh}"
DPKG_INFO_DIR="${DPKG_INFO_DIR:-/var/lib/dpkg/info}"
SYS_MODULE_DIR="${SYS_MODULE_DIR:-/sys/module}"

CATEGORIES=("Install & Repair" "Google & Apps" "Image Tweaks" "Desktop & Tweaks" "System & Repo")

# Items are stored as "label|path-or-action|kind" per category.
declare -A CAT_ITEMS=()
CAT_ITEMS["Install & Repair"]=$'Install & Repair Waydroid|install-repair|action\nRepair Waydroid|scripts/repair-waydroid.sh|tool\nFix Network/Kernel|scripts/fix-waydroid-net.sh|tool\nUninstall Waydroid|scripts/uninstall-waydroid.sh|tool\nService & Network Diagnostics|diagnostics|action'
CAT_ITEMS["Google & Apps"]=$'Install Google Play (GApps) Image|scripts/install-gapps-image.sh|tool\nGoogle Android ID / Registration|scripts/register-gapps.sh|tool\nDebloat Waydroid Apps|scripts/debloat-waydroid.sh|tool'
CAT_ITEMS["Image Tweaks"]=$'Install ARM Translation (libhoudini)|scripts/install-libhoudini.sh|tool\nRoot (Magisk via Overlay)|scripts/root-waydroid.sh|tool'
CAT_ITEMS["Desktop & Tweaks"]=$'Keyboard, Clipboard & Mouse (Input)|scripts/fix-waydroid-input.sh|tool\nWireless ADB & Permissions|scripts/setup-wireless-adb.sh|tool\nMulti-Window Mode (Floating Apps)|scripts/waydroid-multiwindow.sh|tool\nClean Desktop Shortcuts|scripts/clean-desktop-shortcuts.sh|tool\nKeymapper & Macros (Rust + Overlay)|scripts/setup-keymapper-rust.sh|tool'
CAT_ITEMS["System & Repo"]=$'Re-run System Detection|redetect|action\nCheck Script Health|health|action'

VIEW_MODE="cat"        # cat | all | cats
CUR_CAT=0
CUR_PAGE=0

SYS_DISTRO=""
SYS_KERNEL=""
SYS_GPU=""
SYS_DISPLAY=""
SYS_WAYDROID=""
SYS_IMAGE=""
SYS_SERVICE=""

# Quick Install & Repair scan state (populated by wp_scan_state).
WP_INSTALLED=0
WP_BIN_OK=0
WP_STATE=""        # not-installed | healthy | issues
WP_ISSUES=()
WP_SERVICE_STATE="unknown"

# Persistent-frame layout state (populated by compute_*_frame_layout).
FRAME_ROWS=24
FRAME_COLS=80
FRAME_BUDGET=23
FRAME_HEADER_MODE="full"       # full | compact (desired for current frame)
FRAME_STATUS_MODE="full"       # full | compact | line
FRAME_HEADER_DRAWN=0           # 1 once the header is on the alt screen
FRAME_HEADER_MODE_DRAWN=""     # mode actually drawn (full|compact|"")
FRAME_HEADER_STALE=0           # 1 when transient output may have scrolled the alt screen
declare -p BANNER_LINES >/dev/null 2>&1 || BANNER_LINES=()

usage() {
    cat <<EOF
${C_BOLD:-}Usage:${C_RESET:-} ./script.sh [OPTIONS]

Categorized, paginated TUI menu for the waydroid-toolkit scripts.

Options:
  --no-anim       Disable animations/cursor control (forwarded to tools)
  --yes, -y, --non-interactive
                  Auto-confirm prompts; skip Enter pauses (forwarded where supported)
  --check-only    Forward check-only mode to tools that support it
  -h, --help      Show this help and exit

Keys: [1]-[9] run item · [C] categories · [A] all tools · [N]/[P] paging · [R] refresh · [0] exit/back
Environment: NO_COLOR disables colors; non-TTY stdin/stdout uses a line prompt.
Exit codes: 0 exit via menu, 1 usage/startup error, 2 usage error, 130 interrupted.
EOF
}

# ---------------------------------------------------------------------------
# Fast system detection (status strip)
# ---------------------------------------------------------------------------

detect_gpu_short() {
    local line="" vendor="Other" desc=""
    if command -v lspci >/dev/null 2>&1; then
        line="$(lspci -nn 2>/dev/null | grep -E 'VGA compatible controller|3D controller|Display controller' | head -n 1 || true)"
    fi
    if [[ -z "$line" ]]; then
        local vf="" vid=""
        for vf in /sys/class/drm/card*/device/vendor; do
            [[ -r "$vf" ]] || continue
            vid="$(<"$vf")"
            case "$vid" in
                0x1002) vendor="AMD" ;;
                0x10de) vendor="NVIDIA" ;;
                0x8086) vendor="Intel" ;;
                *)      vendor="Other" ;;
            esac
            break
        done
        printf '%s' "$vendor"
        return 0
    fi
    case "$line" in
        *"[1002:"*) vendor="AMD" ;;
        *"[10de:"*) vendor="NVIDIA" ;;
        *"[8086:"*) vendor="Intel" ;;
    esac
    desc="${line#*: }"
    if [[ "$desc" =~ ^(.*[^[:space:]])[[:space:]]+\[[0-9a-fA-F]{4}:[0-9a-fA-F]{4}\].*$ ]]; then
        desc="${BASH_REMATCH[1]}"
    fi
    desc="${desc#Advanced Micro Devices, Inc. }"
    desc="${desc#NVIDIA Corporation }"
    desc="${desc#Intel Corporation }"
    if [[ "$desc" == "[AMD/ATI] "* ]]; then
        desc="${desc:10}"
    fi
    printf '%s · %s' "$vendor" "$desc"
}

detect_system_summary() {
    SYS_KERNEL="$(uname -r 2>/dev/null || echo unknown)"

    SYS_DISTRO="unknown"
    if [[ -r /etc/os-release ]]; then
        local pretty="" codename=""
        # shellcheck disable=SC1091
        . /etc/os-release
        pretty="${PRETTY_NAME:-${NAME:-Linux}}"
        codename="${UBUNTU_CODENAME:-${DEBIAN_CODENAME:-${VERSION_CODENAME:-}}}"
        SYS_DISTRO="${pretty}${codename:+ (${codename})}"
    fi

    SYS_GPU="$(detect_gpu_short)"
    [[ -n "$SYS_GPU" ]] || SYS_GPU="unknown"

    if [[ "${XDG_SESSION_TYPE:-}" == "wayland" || -n "${WAYLAND_DISPLAY:-}" ]]; then
        SYS_DISPLAY="Wayland"
    elif [[ "${XDG_SESSION_TYPE:-}" == "x11" || -n "${DISPLAY:-}" ]]; then
        SYS_DISPLAY="X11"
    else
        SYS_DISPLAY="No display"
    fi

    SYS_WAYDROID="not installed"
    if command -v waydroid >/dev/null 2>&1; then
        SYS_WAYDROID="binary only"
        if command -v dpkg-query >/dev/null 2>&1; then
            local v=""
            v="$(dpkg-query -W -f='${Version}' waydroid 2>/dev/null || true)"
            [[ -n "$v" ]] && SYS_WAYDROID="installed (${v})"
        elif command -v pacman >/dev/null 2>&1; then
            local v=""
            v="$(pacman -Q waydroid 2>/dev/null | awk 'NR==1{print $2}' || true)"
            [[ -n "$v" ]] && SYS_WAYDROID="installed (${v})"
        elif command -v rpm >/dev/null 2>&1; then
            local v=""
            v="$(rpm -q --qf '%{VERSION}' waydroid 2>/dev/null || true)"
            [[ -n "$v" && "$v" != *"not installed"* ]] && SYS_WAYDROID="installed (${v})"
        fi
    fi

    SYS_IMAGE="NONE"
    if [[ -f "$WAYDROID_CFG" ]]; then
        local line="" value=""
        line="$(grep -E '^[[:space:]]*system_ota[[:space:]]*=' "$WAYDROID_CFG" 2>/dev/null | head -n 1 || true)"
        value="${line#*=}"
        value="$(printf '%s' "$value" | tr -d ' \t\r\"' || true)"
        value="${value^^}"
        case "$value" in
            *GAPPS*)   SYS_IMAGE="GAPPS" ;;
            *VANILLA*) SYS_IMAGE="VANILLA" ;;
            *FOSS*)    SYS_IMAGE="FOSS" ;;
            *)         SYS_IMAGE="UNKNOWN" ;;
        esac
    fi

    SYS_SERVICE="unknown"
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        SYS_SERVICE="$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)"
        [[ -n "$SYS_SERVICE" ]] || SYS_SERVICE="unknown"
    fi
}

strip_row() {
    # strip_row <label> <value>  (value truncated to the box width)
    local label="$1" value="$2"
    local text="${label}: ${value}"
    box_row "$(fit_text "$text" $(( UI_WIDTH - 4 )))"
}

render_status_strip() {
    case "${FRAME_STATUS_MODE:-full}" in
        compact)
            box_top "System" "v${SCRIPT_VERSION}"
            box_row "$(fit_text "Distro: ${SYS_DISTRO} · Kernel: ${SYS_KERNEL}" $(( UI_WIDTH - 4 )))"
            box_row "$(fit_text "GPU: ${SYS_GPU} · Display: ${SYS_DISPLAY}" $(( UI_WIDTH - 4 )))"
            box_row "$(fit_text "Waydroid: ${SYS_WAYDROID} · Image: ${SYS_IMAGE} · Service: ${SYS_SERVICE}" $(( UI_WIDTH - 4 )))"
            box_bottom
            ;;
        line)
            local text="System: ${SYS_WAYDROID} · Image: ${SYS_IMAGE} · Service: ${SYS_SERVICE}"
            local width=$(( FRAME_COLS - 4 ))
            if (( width < 1 )); then width=1; fi
            printf '  %s\n' "$(fit_text "$text" "$width")"
            ;;
        *)
            box_top "System" "v${SCRIPT_VERSION}"
            strip_row "Distro" "$SYS_DISTRO"
            strip_row "Kernel" "$SYS_KERNEL"
            strip_row "GPU" "$SYS_GPU"
            strip_row "Display" "$SYS_DISPLAY"
            strip_row "Waydroid" "$SYS_WAYDROID"
            strip_row "Image" "$SYS_IMAGE"
            strip_row "Service" "${SERVICE_NAME} · ${SYS_SERVICE}"
            box_bottom
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Menu data helpers
# ---------------------------------------------------------------------------

cat_item_count() {
    local cat="$1" n=0
    n="$(printf '%s\n' "${CAT_ITEMS[$cat]}" | grep -c . || true)"
    printf '%s' "$n"
}

cat_soon_count() {
    # Count tool items whose script file does not exist yet.
    local cat="$1" line="" label="" path="" kind="" n=0
    while IFS='|' read -r label path kind; do
        [[ -n "$label" ]] || continue
        if [[ "$kind" == "tool" && ! -f "${TOOLKIT_ROOT}/${path}" ]]; then
            n=$(( n + 1 ))
        fi
    done <<<"${CAT_ITEMS[$cat]}"
    printf '%s' "$n"
}

current_items() {
    # Populates CURRENT_ITEMS with "label|path|kind|category" rows for the view.
    CURRENT_ITEMS=()
    local cat="" line=""
    if [[ "$VIEW_MODE" == "all" ]]; then
        local name=""
        for name in "${CATEGORIES[@]}"; do
            while IFS= read -r line; do
                [[ -n "$line" ]] && CURRENT_ITEMS+=("${line}|${name}")
            done <<<"${CAT_ITEMS[$name]}"
        done
    else
        cat="${CATEGORIES[$CUR_CAT]}"
        while IFS= read -r line; do
            [[ -n "$line" ]] && CURRENT_ITEMS+=("${line}|${cat}")
        done <<<"${CAT_ITEMS[$cat]}"
    fi
}

total_pages() {
    local n="$1"
    if (( n <= 0 )); then
        printf '1'
    else
        printf '%s' $(( (n + PAGE_SIZE - 1) / PAGE_SIZE ))
    fi
}

item_tag_plain() {
    local path="$1" kind="$2"
    if [[ "$kind" == "action" ]]; then
        printf '[BUILT-IN]'
    elif [[ -f "${TOOLKIT_ROOT}/${path}" ]]; then
        printf '[READY]'
    else
        printf '[SOON]'
    fi
}

item_tag() {
    # Echo a colorized [READY]/[SOON]/[BUILT-IN] tag padded to 10 visible chars.
    local path="$1" kind="$2" plain=""
    plain="$(item_tag_plain "$path" "$kind")"
    local padded=""
    padded="$(pad_text "$plain" 10)"
    if [[ "$kind" == "action" ]]; then
        if (( COLOR_ENABLED )); then printf '%s%s%s' "$C_BLUE" "$padded" "$C_RESET"; else printf '%s' "$padded"; fi
    elif [[ -f "${TOOLKIT_ROOT}/${path}" ]]; then
        if (( COLOR_ENABLED )); then printf '%s%s%s' "$C_GREEN" "$padded" "$C_RESET"; else printf '%s' "$padded"; fi
    else
        if (( COLOR_ENABLED )); then printf '%s%s%s' "$C_YELLOW" "$padded" "$C_RESET"; else printf '%s' "$padded"; fi
    fi
}

frame_repaint_enabled() {
    # True only inside the alternate screen (animated TTY menu). Outside it
    # (line mode, --no-anim/NO_COLOR, pipes) we never emit cursor movement.
    declare -F ui_alt_active >/dev/null 2>&1 && ui_alt_active
}

menu_enter_alt_screen() {
    if declare -F ui_enter_alt_screen >/dev/null 2>&1; then ui_enter_alt_screen; fi
    # A freshly entered alt screen is blank: the next frame must draw the
    # persistent header again (statically, without replaying animation).
    FRAME_HEADER_DRAWN=0
    FRAME_HEADER_MODE_DRAWN=""
}

menu_term_size() {
    # Refresh FRAME_ROWS/FRAME_COLS (+ UI_WIDTH) from the terminal.
    FRAME_ROWS=24
    FRAME_COLS="${UI_COLS:-80}"
    if [[ -t 1 ]]; then
        local rows="" cols=""
        rows="$(tput lines 2>/dev/null || true)"
        cols="$(tput cols 2>/dev/null || true)"
        if [[ "$rows" =~ ^[0-9]+$ ]] && (( rows >= 1 )); then
            FRAME_ROWS="$rows"
        fi
        if [[ "$cols" =~ ^[0-9]+$ ]] && (( cols >= 1 )); then
            FRAME_COLS="$cols"
        fi
    fi
    # Optional overrides (tests / terminals where tput disagrees).
    if [[ "${WAYDROID_MENU_ROWS:-}" =~ ^[0-9]+$ ]] && (( WAYDROID_MENU_ROWS >= 1 )); then
        FRAME_ROWS="$WAYDROID_MENU_ROWS"
    fi
    if [[ "${WAYDROID_MENU_COLS:-}" =~ ^[0-9]+$ ]] && (( WAYDROID_MENU_COLS >= 1 )); then
        FRAME_COLS="$WAYDROID_MENU_COLS"
    fi
    UI_COLS="$FRAME_COLS"
    # Boxes are UI_WIDTH+2 visible chars; keep them inside the terminal.
    if (( FRAME_COLS >= 70 )); then
        UI_WIDTH=64
    elif (( FRAME_COLS > 30 )); then
        UI_WIDTH=$(( FRAME_COLS - 6 ))
    else
        UI_WIDTH=24
    fi
    # Reserve 2 lines: the prompt itself and the newline echoed when the user
    # presses Enter. With only 1 reserved, a full-height frame makes that
    # newline scroll the terminal and push the persistent banner off the top.
    FRAME_BUDGET=$(( FRAME_ROWS - 2 ))
    if (( FRAME_BUDGET < 0 )); then FRAME_BUDGET=0; fi
}

banner_line_count() {
    if declare -F banner_lines >/dev/null 2>&1; then
        banner_lines
    fi
    printf '%s' "${#BANNER_LINES[@]}"
}

choose_frame_layout() {
    # $1 = body lines (status strip and prompt excluded, banner excluded).
    # Picks the richest header/status combination that fits FRAME_BUDGET:
    # full banner + full status, then full banner + compact status, then
    # compact banner + compact status, else compact banner + 1-line status.
    local body="$1" banner_n=6 full_ok=0
    banner_n="$(banner_line_count)"
    if [[ "$banner_n" =~ ^[0-9]+$ ]] && (( banner_n >= 1 )); then
        :
    else
        banner_n=6
    fi
    if (( FRAME_COLS >= 68 )); then
        full_ok=1
    fi
    FRAME_HEADER_MODE="compact"
    FRAME_STATUS_MODE="line"
    if (( full_ok && banner_n + 9 + body <= FRAME_BUDGET )); then
        FRAME_HEADER_MODE="full"
        FRAME_STATUS_MODE="full"
    elif (( full_ok && banner_n + 5 + body <= FRAME_BUDGET )); then
        FRAME_HEADER_MODE="full"
        FRAME_STATUS_MODE="compact"
    elif (( full_ok && banner_n + 1 + body <= FRAME_BUDGET )); then
        # Keep the banner; shed the status strip down to one line first.
        FRAME_HEADER_MODE="full"
        FRAME_STATUS_MODE="line"
    elif (( 1 + 5 + body <= FRAME_BUDGET )); then
        FRAME_HEADER_MODE="compact"
        FRAME_STATUS_MODE="compact"
    fi
}

frame_fits() {
    # $1 = body lines. True when header+status+body fit the budget.
    local header=1 status=1
    case "${FRAME_HEADER_MODE:-compact}" in
        full) header="$(banner_line_count)" ;;
        *)    header=1 ;;
    esac
    case "${FRAME_STATUS_MODE:-line}" in
        full)    status=9 ;;
        compact) status=5 ;;
        *)       status=1 ;;
    esac
    (( header + status + $1 <= FRAME_BUDGET ))
}

widest_menu_body() {
    # Body rows of the tallest menu page across all views (All Tools page,
    # any single category, category list), at the current PAGE_SIZE.
    local name="" line="" total_all=0 widest=0 n=0 visible=0 footer=1 pages=1
    for name in "${CATEGORIES[@]}"; do
        n=0
        while IFS= read -r line; do
            [[ -n "$line" ]] && n=$(( n + 1 ))
        done <<<"${CAT_ITEMS[$name]}"
        total_all=$(( total_all + n ))
        visible=$(( n > PAGE_SIZE ? PAGE_SIZE : n ))
        footer=1; (( n > PAGE_SIZE )) && footer=2
        (( 5 + visible + footer - 1 > widest )) && widest=$(( 5 + visible + footer - 1 ))
    done
    visible=$(( total_all > PAGE_SIZE ? PAGE_SIZE : total_all ))
    footer=1; (( total_all > PAGE_SIZE )) && footer=2
    (( 5 + visible + footer - 1 > widest )) && widest=$(( 5 + visible + footer - 1 ))
    n=$(( ${#CATEGORIES[@]} + 5 ))
    (( n > widest )) && widest="$n"
    printf '%s' "$widest"
}

compute_menu_frame_layout() {
    # TTY only: pick PAGE_SIZE + header/status modes so the whole frame
    # (banner + status + menu + prompt) fits the terminal height, shrinking
    # the page size only as a last resort. Assumes CURRENT_ITEMS populated.
    is_tty_input || return 0
    menu_term_size
    PAGE_SIZE="$PAGE_SIZE_MAX"
    local total="${#CURRENT_ITEMS[@]}" pages=1 footer=1 visible=0 body=0
    local guard=0
    while (( guard < 12 )); do
        guard=$(( guard + 1 ))
        pages="$(total_pages "$total")"
        footer=1
        if (( pages > 1 )); then
            footer=2
        fi
        visible="$PAGE_SIZE"
        if (( visible > total )); then
            visible="$total"
        fi
        if (( total == 0 )); then
            visible=1
        fi
        body=$(( 1 + 1 + visible + 1 + footer + 1 ))
        # Size the header for the tallest view (All Tools page) so switching
        # between category and All Tools never swaps the banner for a
        # compact one (or back): the header stays the same on every redraw.
        local ref_body=""
        ref_body="$(widest_menu_body)"
        if (( ref_body > body )); then
            choose_frame_layout "$ref_body"
        else
            choose_frame_layout "$body"
        fi
        if frame_fits "$body"; then
            break
        fi
        if (( PAGE_SIZE <= 1 )); then
            break
        fi
        PAGE_SIZE=$(( PAGE_SIZE - 1 ))
    done
    pages="$(total_pages "$total")"
    if (( CUR_PAGE >= pages )); then
        CUR_PAGE=$(( pages - 1 ))
    fi
    if (( CUR_PAGE < 0 )); then
        CUR_PAGE=0
    fi
}

compute_categories_frame_layout() {
    # TTY only: same fit logic for the category-list body (4 rows).
    is_tty_input || return 0
    menu_term_size
    choose_frame_layout $(( ${#CATEGORIES[@]} + 5 ))
}

render_banner_frame() {
    # Static banner header (no animation, no sleeps): full frame when it
    # fits the width, else a compact one-liner.
    local mode="${1:-${FRAME_HEADER_MODE:-full}}"
    if [[ "$mode" == "compact" ]] || (( FRAME_COLS < 68 )); then
        local width=$(( FRAME_COLS - 2 ))
        if (( width < 1 )); then width=1; fi
        printf '  %s%s%s\n' "$C_CYAN" \
            "$(fit_text "████████ WAYDROID TOOLKIT ████████" "$width")" "$C_RESET"
        return 0
    fi
    if declare -F banner_lines >/dev/null 2>&1; then
        banner_lines
    fi
    local i=0 c=""
    for (( i = 0; i < ${#BANNER_LINES[@]}; i++ )); do
        c=""
        if (( COLOR_ENABLED )) && declare -F banner_color >/dev/null 2>&1; then
            c="$(banner_color "$i" 0)"
        fi
        printf '  %s%s%s\n' "$c" "${BANNER_LINES[$i]}" "$C_RESET"
    done
}

frame_begin() {
    # Start a menu frame. In alt-screen mode the persistent banner header is
    # left untouched when its mode is unchanged: we only move to the first
    # body row and clear below it, then the caller repaints status+body.
    # When the header mode changes (resize) or the alt screen was just
    # (re-)entered, clear from the top and redraw the static header frame.
    frame_repaint_enabled || return 0
    if [[ "${FRAME_HEADER_MODE:-compact}" == "full" ]] && (( FRAME_COLS < 68 )); then
        FRAME_HEADER_MODE="compact"
    fi
    local stale="$FRAME_HEADER_STALE"
    FRAME_HEADER_STALE=0
    if (( ! FRAME_HEADER_DRAWN || stale )) || [[ "$FRAME_HEADER_MODE_DRAWN" != "$FRAME_HEADER_MODE" ]]; then
        printf '\033[H\033[J'
        render_banner_frame "$FRAME_HEADER_MODE"
        FRAME_HEADER_DRAWN=1
        FRAME_HEADER_MODE_DRAWN="$FRAME_HEADER_MODE"
    else
        # Repaint the (static, identical) header in place from the top row
        # without clearing first, then clear only below it: no flicker, and it
        # self-heals if the terminal scrolled or was resized between frames.
        printf '\033[H'
        render_banner_frame "$FRAME_HEADER_MODE"
        printf '\033[J'
    fi
}

is_tty_input() {
    [[ -t 0 && -t 1 ]]
}

play_intro_banner() {
    # Played ONCE on entry (animated in TTY mode, static otherwise).
    # Redraws (category/page switches, child returns) never replay it:
    # frame_begin() keeps this header and repaints only below it (or redraws
    # a static frame after a resize / alt-screen re-entry).
    if frame_repaint_enabled; then
        if [[ "${FRAME_HEADER_MODE:-full}" == "compact" ]]; then
            # Too short/narrow for the full banner: the first frame draws
            # the compact header instead (no tall animation to scroll off).
            return 0
        fi
        if declare -F ui_play_banner_animation >/dev/null 2>&1; then
            ui_play_banner_animation
        elif declare -F banner_lines >/dev/null 2>&1; then
            banner_lines
            local i=0
            for (( i = 0; i < ${#BANNER_LINES[@]}; i++ )); do
                printf '  %s\n' "${BANNER_LINES[$i]}"
            done
        fi
        FRAME_HEADER_DRAWN=1
        FRAME_HEADER_MODE_DRAWN="full"
        return 0
    fi
    if is_tty_input && [[ "${FRAME_HEADER_MODE:-full}" == "compact" ]]; then
        # Non-alt TTY (--no-anim/NO_COLOR): header printed once, compact
        # when the terminal cannot fit the full frame.
        render_banner_frame "compact"
        return 0
    fi
    if declare -F ui_play_banner_animation >/dev/null 2>&1; then
        ui_play_banner_animation
    elif declare -F banner_lines >/dev/null 2>&1; then
        banner_lines
        local i=0
        for (( i = 0; i < ${#BANNER_LINES[@]}; i++ )); do
            printf '  %s\n' "${BANNER_LINES[$i]}"
        done
    fi
    return 0
}

render_categories() {
    if is_tty_input; then compute_categories_frame_layout; fi
    frame_begin
    render_status_strip
    printf '\n'
    box_top "Categories" ""
    local i=0 cat="" label=""
    for i in "${!CATEGORIES[@]}"; do
        cat="${CATEGORIES[$i]}"
        local n="" soon=""
        n="$(cat_item_count "$cat")"
        soon="$(cat_soon_count "$cat")"
        label="[$(( i + 1 ))] ${cat} — ${n} tool(s)"
        if (( soon > 0 )); then
            label+=" (${soon} soon)"
        fi
        if (( i == CUR_CAT )); then
            label+="  ← current"
        fi
        box_row "$(fit_text "$label" $(( UI_WIDTH - 4 )))"
    done
    box_divider
    box_row "[A] All Tools  [R] Refresh  [0] Back"
    box_bottom
}

render_menu() {
    current_items
    if is_tty_input; then compute_menu_frame_layout; fi
    frame_begin
    render_status_strip
    local total="${#CURRENT_ITEMS[@]}"
    local pages=""
    pages="$(total_pages "$total")"
    if (( CUR_PAGE >= pages )); then
        CUR_PAGE=$(( pages - 1 ))
    fi
    if (( CUR_PAGE < 0 )); then
        CUR_PAGE=0
    fi
    local start=$(( CUR_PAGE * PAGE_SIZE ))
    local end=$(( start + PAGE_SIZE ))
    if (( end > total )); then
        end="$total"
    fi

    printf '\n'
    local title=""
    if [[ "$VIEW_MODE" == "all" ]]; then
        title="All Tools (page $(( CUR_PAGE + 1 ))/${pages})"
    else
        title="${CATEGORIES[$CUR_CAT]} (page $(( CUR_PAGE + 1 ))/${pages})"
    fi
    box_top "$title" ""

    local label_w=$(( UI_WIDTH - 19 ))
    if (( label_w < 8 )); then label_w=8; fi
    local idx=0 row_num=0
    for (( idx = start; idx < end; idx++ )); do
        local label="" path="" kind="" cat=""
        IFS='|' read -r label path kind cat <<<"${CURRENT_ITEMS[$idx]}"
        row_num=$(( idx - start + 1 ))
        local tag="" shown_label="$label"
        tag="$(item_tag "$path" "$kind")"
        if [[ "$VIEW_MODE" == "all" ]]; then
            shown_label="${label} (${cat})"
        fi
        printf '  %s│%s [%d] %s %s %s│%s\n' \
            "$C_BORDER" "$C_RESET" "$row_num" \
            "$(pad_text "$(fit_text "$shown_label" "$label_w")" "$label_w")" \
            "$tag" "$C_BORDER" "$C_RESET"
    done
    if (( total == 0 )); then
        box_row "(no tools in this view)"
    fi
    box_divider
    if (( pages > 1 )); then
        box_row "[C] Categories  [A] All Tools  [R] Refresh"
        box_row "[N] Next  [P] Prev  [0] Exit"
    else
        box_row "[C] Categories  [A] All Tools  [R] Refresh  [0] Exit"
    fi
    box_bottom
}

pause_return() {
    press_enter_to_continue "Press Enter to return to menu..."
}

invalid_selection() {
    # $1 = the (normalized) input that was rejected ("" for an empty line).
    # Shows the standard error, waits for Enter, then the caller re-displays
    # the menu/prompt so the user can try again.
    local input="${1:-}"
    FRAME_HEADER_STALE=1
    log_warn "Invalid selection: '${input}'. Please enter a valid option from the menu."
    press_enter_to_continue "Press Enter to return to the menu..."
}

# ---------------------------------------------------------------------------
# Built-in actions
# ---------------------------------------------------------------------------

action_redetect() {
    detect_system_summary
    log_ok "System detection refreshed."
    return 0
}

action_health() {
    log_step "Script health check (bash -n)"
    local fail=0 total=0
    local f=""
    local files=()
    files=("$TOOLKIT_ROOT/script.sh" "$TOOLKIT_ROOT/lib/ui.sh")
    local s=""
    for s in "$TOOLKIT_ROOT"/scripts/*.sh; do
        [[ -f "$s" ]] && files+=("$s")
    done
    for f in "${files[@]}"; do
        total=$(( total + 1 ))
        if bash -n "$f" 2>/dev/null; then
            printf '  %s %s\n' "$(badge_styled PASS)" "${f#"$TOOLKIT_ROOT"/}"
        else
            printf '  %s %s\n' "$(badge_styled FAIL)" "${f#"$TOOLKIT_ROOT"/}"
            fail=$(( fail + 1 ))
        fi
    done
    if (( fail == 0 )); then
        log_ok "Health check passed: ${total}/${total} scripts parse cleanly."
        return 0
    fi
    log_fail "Health check failed: ${fail}/${total} script(s) have syntax errors."
    return 1
}

action_diagnostics() {
    log_step "Service & network diagnostics"
    local line=""
    if command -v systemctl >/dev/null 2>&1; then
        log_info "${SERVICE_NAME}: enabled=$(systemctl is-enabled "$SERVICE_NAME" 2>/dev/null || echo unknown) active=$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || echo unknown)"
        if command -v timeout >/dev/null 2>&1; then
            timeout 5 systemctl status "$SERVICE_NAME" --no-pager -l 2>/dev/null | head -n 12 | while IFS= read -r line; do printf '    %s\n' "$line"; done || true
        fi
    else
        log_warn "systemctl not found; service state unavailable."
    fi
    if command -v journalctl >/dev/null 2>&1; then
        log_info "Recent journal (tail): journalctl -u ${SERVICE_NAME} -n 30 --no-pager"
        if command -v timeout >/dev/null 2>&1; then
            timeout 10 journalctl -u "$SERVICE_NAME" -n 30 --no-pager 2>/dev/null | tail -n 15 | while IFS= read -r line; do printf '    %s\n' "$line"; done || true
        fi
    fi
    if command -v waydroid >/dev/null 2>&1; then
        log_info "waydroid status:"
        if command -v timeout >/dev/null 2>&1; then
            timeout 5 waydroid status 2>&1 | while IFS= read -r line; do printf '    %s\n' "$line"; done || true
        fi
    fi
    log_info "Network helpers: dnsmasq=$(command -v dnsmasq 2>/dev/null || echo missing) · network_up=$([[ -f /run/waydroid-lxc/network_up ]] && echo yes || echo no)"
    if command -v ip >/dev/null 2>&1; then
        ip -brief addr show waydroid0 2>/dev/null | while IFS= read -r line; do printf '    %s\n' "$line"; done || true
    fi
    if command -v ss >/dev/null 2>&1; then
        log_info "DNS/DHCP listeners (ss -lntu, ports 53/67):"
        ss -lntu 2>/dev/null | grep -E ':(53|67)([[:space:]]|$)' | while IFS= read -r line; do printf '    %s\n' "$line"; done || true
    fi
    log_info "Retry networking manually if needed: sudo /usr/lib/waydroid/data/scripts/waydroid-net.sh stop; sudo /usr/lib/waydroid/data/scripts/waydroid-net.sh start"
    return 0
}

# ---------------------------------------------------------------------------
# Install & Repair: quick state/health scan + routed choices
#
# This is a FAST scan (sizes, magic bytes, dpkg audit, service/bridge/module
# presence). scripts/repair-waydroid.sh re-checks everything deeply
# (squashfs listing, e2fsck) before acting. Issue labels intentionally
# match repair-waydroid.sh wording.
# ---------------------------------------------------------------------------

wp_image_quick_ok() {
    # $1 = image file: present, >= 1 MiB, and squashfs/ext/f2fs magic.
    local f="$1" size=0 hex=""
    [[ -f "$f" ]] || return 1
    size="$(stat -c%s -- "$f" 2>/dev/null || echo 0)"
    (( size >= 1048576 )) || return 1
    hex="$(head -c 4 -- "$f" 2>/dev/null | od -An -v -tx1 | tr -d ' \n')"
    [[ "$hex" == "68737173" ]] && return 0    # squashfs "hsqs"
    hex="$(dd if="$f" bs=1 skip=1080 count=2 2>/dev/null | od -An -v -tx1 | tr -d ' \n')"
    [[ "$hex" == "53ef" ]] && return 0        # ext2/3/4 magic 0xEF53
    hex="$(dd if="$f" bs=1 skip=1024 count=4 2>/dev/null | od -An -v -tx1 | tr -d ' \n')"
    [[ "$hex" == "1020f5f2" ]]                # f2fs magic
}

wp_dropin_is_broken() {
    # $1 = drop-in file. True when empty/unreadable/malformed/conflicting.
    local f="$1" line="" trimmed="" vals=""
    [[ -s "$f" && -r "$f" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        trimmed="${line#"${line%%[![:space:]]*}"}"
        trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
        [[ -z "$trimmed" || "$trimmed" == \#* || "$trimmed" == \[*\] ]] && continue
        [[ "$trimmed" =~ ^[A-Za-z][A-Za-z0-9]*= ]] || return 0
    done < "$f"
    vals="$(grep -oE 'LXC_USE_NFT=(true|false)' "$f" 2>/dev/null | sort -u || true)"
    if [[ "$vals" == *"LXC_USE_NFT=true"* && "$vals" == *"LXC_USE_NFT=false"* ]]; then
        return 0
    fi
    return 1
}

wp_netscript_patched_no_backup() {
    # True when waydroid-net.sh differs from the packaged copy and no usable
    # .bak exists. Uses dpkg md5sums when available (Debian family).
    local bak="${WAYDROID_NET_SCRIPT}.bak" expected="" actual=""
    [[ -f "$WAYDROID_NET_SCRIPT" ]] || return 1
    if [[ -f "$bak" && -s "$bak" ]] && head -n 1 "$bak" 2>/dev/null | grep -q '^#!'; then
        return 1    # usable backup exists; patched-but-backed-up is fine
    fi
    if [[ -r "${DPKG_INFO_DIR}/waydroid.md5sums" ]] && command -v md5sum >/dev/null 2>&1; then
        expected="$(awk '$2 ~ /waydroid-net\.sh$/ {print $1; exit}' "${DPKG_INFO_DIR}/waydroid.md5sums" 2>/dev/null || true)"
        if [[ -n "$expected" ]]; then
            actual="$(md5sum -- "$WAYDROID_NET_SCRIPT" 2>/dev/null | awk '{print $1}')"
            [[ -n "$actual" && "$actual" != "$expected" ]]
            return $?
        fi
    fi
    return 1
}

wp_kernel_module_ok() {
    # Loaded, or built-in (=y). Loadable-but-unloaded counts as not ok here
    # (the network fix script loads + persists it).
    local mod="$1" key="$2" cfg=""
    [[ -d "${SYS_MODULE_DIR}/${mod}" ]] && return 0
    cfg="/boot/config-$(uname -r 2>/dev/null)"
    [[ -r "$cfg" ]] && grep -Eq "^${key}=y$" "$cfg" 2>/dev/null
}

wp_scan_state() {
    # Populates WP_INSTALLED / WP_STATE / WP_ISSUES / WP_SERVICE_STATE.
    WP_ISSUES=()
    WP_INSTALLED=0
    WP_BIN_OK=0
    WP_SERVICE_STATE="unknown"

    local bin="" pkg_ok=0 cfg=0 anyimg=0 status=""
    bin="$(command -v waydroid 2>/dev/null || true)"
    if [[ -n "$bin" && -x "$bin" ]]; then
        # Executable presence alone is not enough: it must actually run.
        if command -v timeout >/dev/null 2>&1; then
            timeout 5 "$bin" --version >/dev/null 2>&1 && WP_BIN_OK=1
        else
            WP_BIN_OK=1
        fi
    fi

    if command -v dpkg-query >/dev/null 2>&1; then
        status="$(dpkg-query -W -f='${Status}' waydroid 2>/dev/null || true)"
        [[ "$status" == "install ok installed" ]] && pkg_ok=1
    elif command -v pacman >/dev/null 2>&1; then
        pacman -Q waydroid >/dev/null 2>&1 && pkg_ok=1
    elif command -v rpm >/dev/null 2>&1; then
        rpm -q waydroid >/dev/null 2>&1 && pkg_ok=1
    fi

    [[ -f "$WAYDROID_CFG" ]] && cfg=1
    if [[ -f "${WAYDROID_IMAGES_DIR}/system.img" || -f "${WAYDROID_IMAGES_DIR}/vendor.img" ]]; then
        anyimg=1
    fi

    if (( WP_BIN_OK || pkg_ok || cfg || anyimg )); then
        WP_INSTALLED=1
    else
        WP_STATE="not-installed"
        return 0
    fi

    # Broken package-manager state.
    if command -v dpkg >/dev/null 2>&1 && command -v dpkg-query >/dev/null 2>&1; then
        local audit="" dstatus=""
        audit="$(dpkg --audit 2>/dev/null || true)"
        dstatus="$(dpkg-query -W -f='${db:Status-Status}' waydroid 2>/dev/null || true)"
        if [[ -n "$audit" || "$dstatus" == "unpacked" || "$dstatus" == "half-installed" \
            || "$dstatus" == "half-configured" || "$dstatus" == "triggers-awaited" \
            || "$dstatus" == "triggers-pending" ]]; then
            WP_ISSUES+=("Broken dpkg state")
        fi
    fi

    (( WP_BIN_OK )) || WP_ISSUES+=("Waydroid binary missing")

    # Images.
    if (( cfg )); then
        local img=""
        for img in system vendor; do
            if [[ ! -f "${WAYDROID_IMAGES_DIR}/${img}.img" ]]; then
                WP_ISSUES+=("Missing ${img} image")
            elif ! wp_image_quick_ok "${WAYDROID_IMAGES_DIR}/${img}.img"; then
                WP_ISSUES+=("Corrupt ${img} image")
            fi
        done
        [[ -d "$WAYDROID_ROOTFS_DIR" ]] || WP_ISSUES+=("Incomplete image: rootfs missing")
    elif (( pkg_ok )) && (( anyimg == 0 )); then
        WP_ISSUES+=("Waydroid config/images missing (partial install)")
    fi

    # Service + bridge.
    local svc_enabled=0 svc_active=0
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl is-enabled --quiet "$SERVICE_NAME" 2>/dev/null && svc_enabled=1
        systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null && svc_active=1
        WP_SERVICE_STATE="$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || echo unknown)"
        (( svc_enabled )) || WP_ISSUES+=("${SERVICE_NAME} not enabled")
        (( svc_active )) || WP_ISSUES+=("${SERVICE_NAME} not active")
    fi
    if (( svc_active )) && command -v ip >/dev/null 2>&1; then
        ip link show waydroid0 >/dev/null 2>&1 || WP_ISSUES+=("Missing/stale waydroid0 bridge")
    fi

    # systemd drop-ins + mismatch with the packaged network script.
    local f="" nft_true=0
    for f in "${DROPIN_DIR}"/*.conf; do
        [[ -f "$f" ]] || continue
        if wp_dropin_is_broken "$f"; then
            WP_ISSUES+=("Broken systemd drop-in: ${f##*/}")
        fi
        if grep -Eq '^[[:space:]]*Environment="?LXC_USE_NFT=true"?' "$f" 2>/dev/null; then
            nft_true=1
        fi
    done
    if (( nft_true )) && [[ -f "$WAYDROID_NET_SCRIPT" ]] \
        && grep -Eq '^[[:space:]]*LXC_USE_NFT="false"' "$WAYDROID_NET_SCRIPT" 2>/dev/null; then
        WP_ISSUES+=("Service/network drop-in mismatch")
    fi

    # Packaged network script.
    if (( pkg_ok )) && [[ ! -f "$WAYDROID_NET_SCRIPT" ]]; then
        WP_ISSUES+=("waydroid-net.sh missing")
    fi
    if wp_netscript_patched_no_backup; then
        WP_ISSUES+=("Patched waydroid-net.sh without clean backup")
    fi

    # Kernel network modules (full set is owned by fix-waydroid-net.sh).
    wp_kernel_module_ok nf_tables CONFIG_NF_TABLES || WP_ISSUES+=("Kernel network module not loaded: nf_tables")
    wp_kernel_module_ok ip_tables CONFIG_IP_NF_FILTER || WP_ISSUES+=("Kernel network module not loaded: ip_tables")
    wp_kernel_module_ok iptable_nat CONFIG_IP_NF_NAT || WP_ISSUES+=("Kernel network module not loaded: iptable_nat")

    if (( ${#WP_ISSUES[@]} > 0 )); then
        WP_STATE="issues"
    else
        WP_STATE="healthy"
    fi
    return 0
}

wp_print_scan() {
    box_top "Install & Repair — State Scan" ""
    case "$WP_STATE" in
        not-installed) box_row "State: not installed" ;;
        healthy)       box_row "State: installed, no issues detected" ;;
        *)             box_row "State: installed, ${#WP_ISSUES[@]} issue(s) detected" ;;
    esac
    box_row "$(fit_text "Waydroid: ${SYS_WAYDROID:-unknown}" $(( UI_WIDTH - 4 )))"
    box_row "$(fit_text "Image: ${SYS_IMAGE:-NONE}" $(( UI_WIDTH - 4 )))"
    box_row "$(fit_text "Service: ${WP_SERVICE_STATE}" $(( UI_WIDTH - 4 )))"
    box_divider
    if (( ${#WP_ISSUES[@]} > 0 )); then
        box_row "Detected problems:"
        local iss=""
        for iss in "${WP_ISSUES[@]}"; do
            box_row "$(fit_text "• ${iss}" $(( UI_WIDTH - 4 )))"
        done
    elif [[ "$WP_STATE" == "healthy" ]]; then
        box_row "No issues detected."
    else
        box_row "Nothing installed yet — fresh install recommended."
    fi
    box_bottom
    printf '\n'
}

wp_print_choices() {
    case "$WP_STATE" in
        not-installed)
            printf '  [1] Install Waydroid (fresh install)\n'
            ;;
        healthy)
            printf '  [1] Reinstall Waydroid (clean uninstall + fresh install)\n'
            printf '  [2] Repair Waydroid (full scan & targeted fixes)\n'
            ;;
        *)
            printf '  [1] Repair detected issues (recommended)\n'
            printf '  [2] Reinstall from scratch (clean uninstall + fresh install)\n'
            printf '  [3] Run Network/Kernel Fix (scripts/fix-waydroid-net.sh)\n'
            ;;
    esac
    printf '  [0] Cancel\n'
}

wp_launch_install() {
    collect_fwd "scripts/install-waydroid.sh"
    launch_tool "Install Waydroid" "scripts/install-waydroid.sh" "${FWD_ARGS[@]}"
}

wp_launch_repair() {
    collect_fwd "scripts/repair-waydroid.sh"
    launch_tool "Repair Waydroid" "scripts/repair-waydroid.sh" "${FWD_ARGS[@]}"
}

wp_launch_netfix() {
    collect_fwd "scripts/fix-waydroid-net.sh"
    launch_tool "Network/Kernel Fix" "scripts/fix-waydroid-net.sh" "${FWD_ARGS[@]}"
}

wp_launch_reinstall() {
    collect_fwd "scripts/uninstall-waydroid.sh"
    local rc=0
    launch_tool "Uninstall Waydroid (clean)" "scripts/uninstall-waydroid.sh" "${FWD_ARGS[@]}" || rc=$?
    if (( rc != 0 )); then
        log_warn "Uninstall exited with code ${rc}; aborting the fresh install step."
        return $rc
    fi
    wp_launch_install
}

action_install_repair() {
    # Smart Install & Repair flow. Caller has left the alternate screen.
    detect_system_summary
    wp_scan_state
    wp_print_scan

    if (( CHECK_ONLY )); then
        log_info "--check-only: state report only; nothing was launched."
        return 0
    fi

    local choice=""
    if (( ASSUME_YES )); then
        case "$WP_STATE" in
            not-installed) choice="1" ;;
            issues)        choice="1" ;;
            *)             choice="0" ;;   # healthy: nothing to fix by default
        esac
        log_info "--yes specified; proceeding with the recommended choice [${choice}]."
    else
        # Enter-confirmed line input with a validation loop: invalid/empty
        # input shows the standard error, waits for Enter, then re-displays
        # the choices. EOF cancels.
        local line=""
        while true; do
            wp_print_choices
            if ! read -r -p "  Select: " line; then
                choice="0"
                break
            fi
            line="$(printf '%s' "$line" | tr -d ' \t\r' | tr '[:upper:]' '[:lower:]')"
            case "$WP_STATE:$line" in
                not-installed:0|not-installed:1|healthy:0|healthy:1|healthy:2|issues:0|issues:1|issues:2|issues:3)
                    choice="$line"
                    break
                    ;;
                *)
                    log_warn "Invalid selection: '${line}'. Please enter a valid option from the menu."
                    press_enter_to_continue "Press Enter to return to the menu..."
                    ;;
            esac
        done
    fi

    case "$WP_STATE" in
        not-installed)
            case "$choice" in
                1) wp_launch_install ;;
                0|"") log_info "Cancelled; nothing was changed." ;;
                *) log_warn "Unknown choice '${choice}'. Cancelled; nothing was changed." ;;
            esac
            ;;
        healthy)
            case "$choice" in
                1) wp_launch_reinstall ;;
                2) wp_launch_repair ;;
                0|"") log_info "Cancelled; nothing was changed." ;;
                *) log_warn "Unknown choice '${choice}'. Cancelled; nothing was changed." ;;
            esac
            ;;
        *)
            case "$choice" in
                1) wp_launch_repair ;;
                2) wp_launch_reinstall ;;
                3) wp_launch_netfix ;;
                0|"") log_info "Cancelled; nothing was changed." ;;
                *) log_warn "Unknown choice '${choice}'. Cancelled; nothing was changed." ;;
            esac
            ;;
    esac
    return 0
}

# ---------------------------------------------------------------------------
# Tool execution
# ---------------------------------------------------------------------------

forward_args_for() {
    # Echo forwarded flags (one per line) for a tool path.
    local path="$1"
    (( NO_ANIM )) && printf '%s\n' "--no-anim"
    case "$path" in
        scripts/install-waydroid.sh)
            (( ASSUME_YES )) && printf '%s\n' "--yes"
            (( CHECK_ONLY )) && printf '%s\n' "--check-only"
            ;;
        scripts/repair-waydroid.sh)
            (( ASSUME_YES )) && printf '%s\n' "--yes"
            (( CHECK_ONLY )) && printf '%s\n' "--dry-run"
            ;;
        scripts/fix-waydroid-net.sh)
            (( ASSUME_YES )) && printf '%s\n' "--yes"
            (( CHECK_ONLY )) && printf '%s\n' "--dry-run"
            ;;
        scripts/install-gapps-image.sh)
            (( ASSUME_YES )) && printf '%s\n' "--yes"
            (( CHECK_ONLY )) && printf '%s\n' "--check-only"
            ;;
        scripts/debloat-waydroid.sh)
            (( ASSUME_YES )) && printf '%s\n' "--yes"
            (( CHECK_ONLY )) && printf '%s\n' "--list"
            ;;
        scripts/setup-wireless-adb.sh)
            (( ASSUME_YES )) && printf '%s\n' "--yes"
            (( CHECK_ONLY )) && printf '%s\n' "--diagnose"
            ;;
        scripts/root-waydroid.sh)
            (( ASSUME_YES )) && printf '%s\n' "--yes"
            (( CHECK_ONLY )) && printf '%s\n' "--diagnose"
            ;;
        scripts/waydroid-multiwindow.sh)
            (( ASSUME_YES )) && printf '%s\n' "--yes"
            (( CHECK_ONLY )) && printf '%s\n' "--diagnose"
            ;;
        scripts/clean-desktop-shortcuts.sh|scripts/setup-keymapper-rust.sh)
            (( ASSUME_YES )) && printf '%s\n' "--yes"
            (( CHECK_ONLY )) && printf '%s\n' "--diagnose"
            ;;
        scripts/fix-waydroid-input.sh)
            (( ASSUME_YES )) && printf '%s\n' "--yes"
            (( CHECK_ONLY )) && printf '%s\n' "--diagnose"
            ;;
        scripts/register-gapps.sh)
            (( ASSUME_YES )) && printf '%s\n' "--yes"
            (( CHECK_ONLY )) && printf '%s\n' "--check-only"
            ;;
        scripts/uninstall-waydroid.sh|scripts/install-libhoudini.sh)
            (( ASSUME_YES )) && printf '%s\n' "--yes"
            (( CHECK_ONLY )) && printf '%s\n' "--dry-run"
            ;;
        *)
            ;;
    esac
    return 0
}

FWD_ARGS=()

collect_fwd() {
    # Populate FWD_ARGS with the forwarded flags for a tool path.
    FWD_ARGS=()
    local f=""
    while IFS= read -r f; do
        [[ -n "$f" ]] && FWD_ARGS+=("$f")
    done < <(forward_args_for "$1")
}

launch_tool() {
    # $1 = label, $2 = relative path, rest = args. Assumes the alternate
    # screen has already been left (child owns the normal screen).
    # Returns the child exit code.
    local label="$1" path="$2"
    shift 2
    local abs="${TOOLKIT_ROOT}/${path}"
    if [[ ! -f "$abs" ]]; then
        log_warn "'${label}' is not available yet (${path} is planned; coming soon)."
        return 1
    fi
    log_step "Launching: ${label}"
    printf '  %s' "$path"
    if (( $# > 0 )); then
        printf ' %s' "$*"
    fi
    printf '\n'
    local rc=0
    bash "$abs" "$@" || rc=$?
    if (( rc == 0 )); then
        log_ok "'${label}' finished successfully."
    else
        log_warn "'${label}' exited with code ${rc}."
    fi
    post_run_cleanup "$path"
    return $rc
}

post_run_cleanup() {
    # Post-run hook: after any tool ran, back up and remove Waydroid-generated
    # desktop entries the session/installer may have (re)created. Skipped for
    # the cleaner itself (so --restore sticks), in check-only mode, when the
    # script is missing, or with WAYDROID_TOOLKIT_NO_POSTCLEAN=1.
    local ran="${1:-}" cleaner="${TOOLKIT_ROOT}/scripts/clean-desktop-shortcuts.sh" out="" rc=0
    [[ "$ran" == "scripts/clean-desktop-shortcuts.sh" ]] && return 0
    (( CHECK_ONLY )) && return 0
    [[ "${WAYDROID_TOOLKIT_NO_POSTCLEAN:-0}" == 1 ]] && return 0
    [[ -f "$cleaner" ]] || return 0
    out="$(bash "$cleaner" --sweep 2>&1)" || rc=$?
    if (( rc != 0 )); then
        log_warn "Post-run shortcut cleanup failed (run Clean Desktop Shortcuts --diagnose)."
    elif [[ "$out" == *"No Waydroid-generated entries"* ]]; then
        log_info "Post-run shortcut cleanup: nothing to remove."
    else
        log_ok "Post-run shortcut cleanup: $(grep -E '^Removed|^Backup' <<<"$out" | tr '\n' ' ')"
    fi
    return 0
}

run_selected() {
    # $1 = index into CURRENT_ITEMS
    local idx="$1"
    local label="" path="" kind="" cat=""
    IFS='|' read -r label path kind cat <<<"${CURRENT_ITEMS[$idx]}"

    if [[ "$kind" == "action" ]]; then
        case "$path" in
            install-repair)
                # Smart state-aware flow; runs on the normal screen so the
                # scan report and child tools scroll naturally.
                if declare -F ui_leave_alt_screen >/dev/null 2>&1; then ui_leave_alt_screen; fi
                local rc=0
                action_install_repair || rc=$?
                if (( rc != 0 )); then
                    log_warn "Install & Repair finished with issues (exit ${rc})."
                fi
                pause_return
                menu_enter_alt_screen
                detect_system_summary
                ;;
            redetect)
                action_redetect
                ;;
            health)
                # Scrolling output reads better on the normal screen.
                if declare -F ui_leave_alt_screen >/dev/null 2>&1; then ui_leave_alt_screen; fi
                local rc=0
                action_health || rc=$?
                if (( rc != 0 )); then
                    log_warn "Health check reported problems (exit ${rc})."
                fi
                pause_return
                menu_enter_alt_screen
                detect_system_summary
                ;;
            diagnostics)
                if declare -F ui_leave_alt_screen >/dev/null 2>&1; then ui_leave_alt_screen; fi
                local rc=0
                action_diagnostics || rc=$?
                if (( rc != 0 )); then
                    log_warn "Diagnostics finished with issues (exit ${rc})."
                fi
                pause_return
                menu_enter_alt_screen
                detect_system_summary
                ;;
        esac
        return 0
    fi

    local abs="${TOOLKIT_ROOT}/${path}"
    if [[ ! -f "$abs" ]]; then
        FRAME_HEADER_STALE=1
        printf '\n'
        log_warn "'${label}' is not available yet (${path} is planned; coming soon)."
        log_info "Pick another tool, or check the repository for updates."
        pause_return
        return 0
    fi

    collect_fwd "$path"

    # Clean handoff: leave the alternate screen so the child tool owns the
    # normal screen (its own wizard may enter alt-screen itself), then
    # re-enter and redraw the same category/page when it returns.
    if declare -F ui_leave_alt_screen >/dev/null 2>&1; then ui_leave_alt_screen; fi
    launch_tool "$label" "$path" "${FWD_ARGS[@]}" || true
    pause_return
    detect_system_summary
    menu_enter_alt_screen
    return 0
}

# ---------------------------------------------------------------------------
# Navigation
# ---------------------------------------------------------------------------

next_page() {
    current_items
    local pages=""
    pages="$(total_pages "${#CURRENT_ITEMS[@]}")"
    if (( CUR_PAGE + 1 < pages )); then
        CUR_PAGE=$(( CUR_PAGE + 1 ))
    else
        log_warn "Already on the last page."
    fi
}

prev_page() {
    if (( CUR_PAGE > 0 )); then
        CUR_PAGE=$(( CUR_PAGE - 1 ))
    else
        log_warn "Already on the first page."
    fi
}

handle_key() {
    # $1 = normalized lowercase key/token. Returns 1 to exit the menu.
    local key="$1"
    if [[ "$VIEW_MODE" == "cats" ]]; then
        case "$key" in
            [1-9])
                if (( key >= 1 && key <= ${#CATEGORIES[@]} )); then
                    CUR_CAT=$(( key - 1 ))
                    VIEW_MODE="cat"
                    CUR_PAGE=0
                else
                    invalid_selection "$key"
                fi
                ;;
            a)
                VIEW_MODE="all"
                CUR_PAGE=0
                ;;
            r)
                detect_system_summary
                ;;
            0|c|q)
                VIEW_MODE="cat"
                ;;
            *)
                invalid_selection "$key"
                ;;
        esac
        return 0
    fi

    case "$key" in
        0|q)
            return 1
            ;;
        c)
            VIEW_MODE="cats"
            ;;
        a)
            if [[ "$VIEW_MODE" != "all" ]]; then
                VIEW_MODE="all"
                CUR_PAGE=0
            else
                VIEW_MODE="cat"
                CUR_PAGE=0
            fi
            ;;
        n)
            next_page
            ;;
        r)
            detect_system_summary
            ;;
        p)
            prev_page
            ;;
        [1-9])
            current_items
            local idx=$(( CUR_PAGE * PAGE_SIZE + key - 1 ))
            if (( idx < ${#CURRENT_ITEMS[@]} )); then
                run_selected "$idx"
            else
                invalid_selection "$key"
            fi
            ;;
        "")
            ;;
        *)
            invalid_selection "$key"
            ;;
    esac
    return 0
}

menu_loop() {
    # Enter-confirmed line input for BOTH the full-screen TTY menu and the
    # piped/line menu: nothing executes on a raw keypress. Invalid or empty
    # input goes through invalid_selection() (error + Enter pause), then the
    # menu is re-displayed. EOF exits.
    local line="" key="" prompt="  Select: "
    if ! is_tty_input; then
        prompt="  Select [0-9/C/A/N/P/0]: "
    fi
    while true; do
        if [[ "$VIEW_MODE" == "cats" ]]; then
            render_categories
        else
            render_menu
        fi
        if ! read -r -p "$prompt" line; then
            printf '\n'
            return 0
        fi
        line="$(printf '%s' "$line" | tr -d ' \t\r' | tr '[:upper:]' '[:lower:]')"
        if [[ -z "$line" || ${#line} -gt 1 ]]; then
            invalid_selection "$line"
            continue
        fi
        key="$line"
        if ! handle_key "$key"; then
            return 0
        fi
    done
}

menu_loop_tty() { menu_loop; }
menu_loop_line() { menu_loop; }

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

main() {
    while (( $# > 0 )); do
        case "$1" in
            --no-anim)    NO_ANIM=1 ;;
            --yes|-y|--non-interactive) ASSUME_YES=1 ;;
            --check-only) CHECK_ONLY=1 ;;
            -h|--help)    usage; exit 0 ;;
            --)           shift; break ;;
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

    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        printf 'Do not run this script as root or with sudo (Waydroid sessions are per-user; tools prompt for sudo themselves).\n' >&2
        exit 1
    fi

    if (( ASSUME_YES )); then
        ASSUME_YES=1
    fi

    if declare -F setup_traps >/dev/null 2>&1; then
        setup_traps
    else
        trap cleanup EXIT
        trap on_interrupt INT TERM
    fi
    ui_init
    detect_system_summary

    if is_tty_input; then
        # Full-screen menu shell; lib gates this off for --no-anim/NO_COLOR.
        # Size the persistent frame (banner/status/page) before the intro so
        # a short/narrow terminal gets the compact header from the start.
        current_items
        compute_menu_frame_layout
        menu_enter_alt_screen
        play_intro_banner
        menu_loop_tty
        if declare -F ui_leave_alt_screen >/dev/null 2>&1; then ui_leave_alt_screen; fi
    else
        play_intro_banner
        menu_loop_line
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
