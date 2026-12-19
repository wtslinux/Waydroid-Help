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
# Usage: ./script.sh [--no-anim] [--yes] [--check-only]
#
# Shared TUI helpers live in lib/ui.sh (sourced via a path resolved from this
# script's own location). NO_COLOR, --no-anim, TERM=dumb, and non-TTY stdin /
# stdout all fall back to a plain static menu. Forwarded flags:
# --no-anim is forwarded to every tool; --yes/--check-only are forwarded only
# to tools that support them (installer: both; play-register: --check-only).
#

set -Eeuo pipefail

SCRIPT_NAME="script.sh"
SCRIPT_VERSION="1.0.0"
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
fi

# ---------------------------------------------------------------------------
# Options and menu data
# ---------------------------------------------------------------------------

CHECK_ONLY=0
ASSUME_YES=0
NO_ANIM="${NO_ANIM:-0}"

PAGE_SIZE=9
SERVICE_NAME="waydroid-container.service"
WAYDROID_CFG="${WAYDROID_CFG:-/var/lib/waydroid/waydroid.cfg}"

CATEGORIES=("Core Setup" "Google & Apps" "Desktop & Tweaks" "System & Repo")

# Items are stored as "label|path-or-action|kind" per category.
declare -A CAT_ITEMS=()
CAT_ITEMS["Core Setup"]=$'Install/Repair Waydroid|scripts/install-waydroid.sh|tool\nFix Network/Kernel|scripts/fix-waydroid-net.sh|tool\nGoogle Image/GApps Setup|scripts/install-gapps-image.sh|tool\nUninstall Waydroid|scripts/uninstall-waydroid.sh|tool\nService & Network Diagnostics|diagnostics|action'
CAT_ITEMS["Google & Apps"]=$'Google Play Certification / Android ID|scripts/play-register.sh|tool\nDebloat Unwanted Apps|scripts/debloat-gapps.sh|tool'
CAT_ITEMS["Desktop & Tweaks"]=$'Hide/Restore Desktop Shortcuts|scripts/hide-shortcuts.sh|tool\nARM Translator Guide|scripts/arm-translator.sh|tool'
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

usage() {
    cat <<EOF
${C_BOLD:-}Usage:${C_RESET:-} ./script.sh [OPTIONS]

Categorized, paginated TUI menu for the waydroid-toolkit scripts.

Options:
  --no-anim       Disable animations/cursor control (forwarded to tools)
  --yes, -y       Auto-confirm prompts (forwarded where supported)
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
    box_top "System" "v${SCRIPT_VERSION}"
    strip_row "Distro" "$SYS_DISTRO"
    strip_row "Kernel" "$SYS_KERNEL"
    strip_row "GPU" "$SYS_GPU"
    strip_row "Display" "$SYS_DISPLAY"
    strip_row "Waydroid" "$SYS_WAYDROID"
    strip_row "Image" "$SYS_IMAGE"
    strip_row "Service" "${SERVICE_NAME} · ${SYS_SERVICE}"
    box_bottom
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

clear_screen() {
    if declare -F ui_clear_screen >/dev/null 2>&1; then
        ui_clear_screen
    elif (( ANIM_ENABLED && COLOR_ENABLED )); then
        printf '\033[2J\033[H'
    fi
}

is_tty_input() {
    [[ -t 0 && -t 1 ]]
}

play_intro_banner() {
    # Played ONCE on entry (animated in TTY mode, static otherwise).
    # Redraws (category/page switches, child returns) never replay it;
    # use [R] to refresh the status strip on the current screen instead.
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
    clear_screen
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
    clear_screen
    render_status_strip
    current_items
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
            "$(pad_text "$(fit_text "$shown_label" 45)" 45)" \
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
    if is_tty_input; then
        printf '\n  Press Enter to return to menu...'
        # shellcheck disable=SC2034
        local _discard=""
        IFS= read -rsn1 _discard || true
        printf '\n'
    elif [[ -t 0 ]]; then
        read -r -p "  Press Enter to return to menu... " || true
    fi
    return 0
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
        scripts/fix-waydroid-net.sh)
            (( ASSUME_YES )) && printf '%s\n' "--yes"
            (( CHECK_ONLY )) && printf '%s\n' "--dry-run"
            ;;
        scripts/install-gapps-image.sh)
            (( ASSUME_YES )) && printf '%s\n' "--yes"
            (( CHECK_ONLY )) && printf '%s\n' "--check-only"
            ;;
        scripts/play-register.sh)
            (( CHECK_ONLY )) && printf '%s\n' "--check-only"
            ;;
        scripts/uninstall-waydroid.sh)
            (( ASSUME_YES )) && printf '%s\n' "--yes"
            (( CHECK_ONLY )) && printf '%s\n' "--dry-run"
            ;;
        *)
            ;;
    esac
    return 0
}

run_selected() {
    # $1 = index into CURRENT_ITEMS
    local idx="$1"
    local label="" path="" kind="" cat=""
    IFS='|' read -r label path kind cat <<<"${CURRENT_ITEMS[$idx]}"

    if [[ "$kind" == "action" ]]; then
        case "$path" in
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
                if declare -F ui_enter_alt_screen >/dev/null 2>&1; then ui_enter_alt_screen; fi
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
                if declare -F ui_enter_alt_screen >/dev/null 2>&1; then ui_enter_alt_screen; fi
                detect_system_summary
                ;;
        esac
        return 0
    fi

    local abs="${TOOLKIT_ROOT}/${path}"
    if [[ ! -f "$abs" ]]; then
        printf '\n'
        log_warn "'${label}' is not available yet (${path} is planned; coming soon)."
        log_info "Pick another tool, or check the repository for updates."
        pause_return
        return 0
    fi

    local -a fwd=()
    local f=""
    while IFS= read -r f; do
        [[ -n "$f" ]] && fwd+=("$f")
    done < <(forward_args_for "$path")

    # Clean handoff: leave the alternate screen so the child tool owns the
    # normal screen (its own wizard may enter alt-screen itself), then
    # re-enter and redraw the same category/page when it returns.
    if declare -F ui_leave_alt_screen >/dev/null 2>&1; then ui_leave_alt_screen; fi
    log_step "Launching: ${label}"
    printf '  %s' "$path"
    if (( ${#fwd[@]} > 0 )); then
        printf ' %s' "${fwd[*]}"
    fi
    printf '\n'
    local rc=0
    bash "$abs" "${fwd[@]}" || rc=$?
    if (( rc == 0 )); then
        log_ok "'${label}' finished successfully."
    else
        log_warn "'${label}' exited with code ${rc}."
    fi
    pause_return
    detect_system_summary
    if declare -F ui_enter_alt_screen >/dev/null 2>&1; then ui_enter_alt_screen; fi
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
            1|2|3|4)
                CUR_CAT=$(( key - 1 ))
                VIEW_MODE="cat"
                CUR_PAGE=0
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
                log_warn "Unknown key '${key}'. Use 1-4, A, or 0."
                pause_return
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
                log_warn "No item [${key}] on this page."
                pause_return
            fi
            ;;
        "")
            ;;
        *)
            log_warn "Unknown key '${key}'. Use 1-9, C, A, N/P, or 0."
            pause_return
            ;;
    esac
    return 0
}

menu_loop_tty() {
    local key=""
    while true; do
        if [[ "$VIEW_MODE" == "cats" ]]; then
            render_categories
        else
            render_menu
        fi
        printf '  Select: '
        IFS= read -rsn1 key || return 0
        key="${key,,}"
        if [[ -z "$key" ]]; then
            continue
        fi
        if ! handle_key "$key"; then
            return 0
        fi
    done
}

menu_loop_line() {
    local line="" key=""
    while true; do
        if [[ "$VIEW_MODE" == "cats" ]]; then
            render_categories
        else
            render_menu
        fi
        if ! read -r -p "  Select [0-9/C/A/N/P/0]: " line; then
            printf '\n'
            return 0
        fi
        # Accept a lone 1-9 / 10 line, or a single letter key token.
        line="$(printf '%s' "$line" | tr -d ' \t\r' | tr '[:upper:]' '[:lower:]')"
        if [[ -z "$line" ]]; then
            continue
        fi
        if [[ "$line" =~ ^[0-9]{2}$ ]]; then
            # Two-digit input (e.g. 10) is not a visible item (9 per page, 0=exit).
            log_warn "Items are numbered 1-9 per page; use N/P to page. Use 0 to exit/back."
            pause_return
            continue
        fi
        key="${line:0:1}"
        if ! handle_key "$key"; then
            return 0
        fi
    done
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

main() {
    while (( $# > 0 )); do
        case "$1" in
            --no-anim)    NO_ANIM=1 ;;
            --yes|-y)     ASSUME_YES=1 ;;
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
        if declare -F ui_enter_alt_screen >/dev/null 2>&1; then ui_enter_alt_screen; fi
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
