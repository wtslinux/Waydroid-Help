#!/usr/bin/env bash
#
# waydroid-multiwindow.sh - toggle and diagnose Waydroid multi-window mode
# (persist.waydroid.multi_windows): each Android app opens in its own floating
# desktop window instead of one full-screen Waydroid window.
#
# The property lives inside the Android data partition, so it can only be read
# or written through a RUNNING container (`waydroid prop get/set`); it is not a
# waydroid.cfg key. Before any change the previous value is saved outside the
# repo in ~/.local/state/waydroid-toolkit/display/. After a change the session
# and container are restarted so it takes effect; if the restart fails or the
# value does not read back, the previous value is put back automatically.
#
# Honest notes (also printed by --diagnose):
#   * Floating windows behave best on GNOME/Wayland when Waydroid's session is
#     already running before you launch apps; they are per-app windows, so the
#     "Waydroid" full-UI window is no longer the main surface.
#   * Multi-window mode can change full-screen behaviour of games (Free Fire
#     etc.: no immersive mode, window sizing/scaling), move keyboard focus
#     between windows (key-mapping tools only apply to the focused window) and
#     make clipboard sync depend on which window is focused.
#
# Usage: ./scripts/waydroid-multiwindow.sh [--diagnose] [--enable|--disable]
#        [--restore] [--no-restart] [--dry-run] [--yes] [--no-anim]
#

set -Eeuo pipefail

SCRIPT_NAME="waydroid-multiwindow.sh"
SCRIPT_VERSION="1.0.0"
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

SUDO_REASON="restart the Waydroid container service"

PROP="persist.waydroid.multi_windows"
SERVICE_NAME="waydroid-container.service"
STATE_DIR="${WAYDROID_TOOLKIT_STATE_DIR:-${XDG_STATE_HOME:-${HOME:-/root}/.local/state}/waydroid-toolkit}/display"
PREV_FILE="${STATE_DIR}/multi_windows.prev"
LOG_FILE="${STATE_DIR}/session-start.log"
RESTART_WAIT_SECS="${RESTART_WAIT_SECS:-60}"

ACTION=""            # menu|diagnose|enable|disable|restore
DO_RESTART=1
DRY_RUN=0
ASSUME_YES=0
NO_ANIM="${NO_ANIM:-0}"
UI_NO_ALT_SCREEN=1

CUR_VALUE=""         # true|false|unset|unknown
SUMMARY_NOTE=""
PREV_BEFORE=""
NEW_AFTER=""

usage() {
    cat <<EOF
${C_BOLD:-}Usage:${C_RESET:-} ./scripts/${SCRIPT_NAME} [OPTIONS]

Toggle Waydroid multi-window mode (${PROP}). No option: interactive menu.

Options:
  --diagnose     Report the current value, container/session state, compositor
                 and the known side effects; change nothing
  --enable       Set ${PROP}=true  (floating per-app windows)
  --disable      Set ${PROP}=false (single Waydroid window)
  --restore      Put back the value saved before the last change
  --no-restart   Set the property but do not restart the session/container
  --dry-run      Show what would happen; change nothing
  --yes, -y, --non-interactive
                 Auto-confirm prompts
  --no-anim      Static UI
  -h, --help     Show this help and exit

The property can only be read/written while the Waydroid container is RUNNING.
Previous value is saved to: ${PREV_FILE}
Exit codes: 0 success, 1 failure, 2 usage error, 130 interrupted.
EOF
}

diag_line() { printf '  %s %s: %s\n' "$(badge_styled "$1")" "$2" "$3"; }

# ---------------------------------------------------------------------------
# State helpers
# ---------------------------------------------------------------------------

status_field() {
    # $1 = Session|Container
    timeout 8 waydroid status 2>/dev/null | awk -F: -v k="$1" '$1==k {gsub(/[ \t]/, "", $2); print $2; exit}' || true
}

container_running() { [[ "$(status_field Container)" == RUNNING ]]; }
session_running()   { [[ "$(status_field Session)" == RUNNING ]]; }

read_prop() {
    # Sets CUR_VALUE: true|false|unset|unknown (container not reachable).
    local v=""
    CUR_VALUE="unknown"
    command -v waydroid >/dev/null 2>&1 || return 0
    container_running || return 0
    v="$(timeout 10 waydroid prop get "$PROP" 2>/dev/null | tr -d '\r' | head -n 1 || true)"
    case "$v" in
        true|false) CUR_VALUE="$v" ;;
        "")         CUR_VALUE="unset" ;;   # Android default is false
        *)          CUR_VALUE="unknown" ;;
    esac
    return 0
}

effective() {
    # Human reading of CUR_VALUE.
    case "$1" in
        true) printf 'true (multi-window ON)' ;;
        false) printf 'false (single window)' ;;
        unset) printf 'unset (Android default: false)' ;;
        *) printf 'unknown (container not running)' ;;
    esac
}

compositor_name() {
    local d="${XDG_CURRENT_DESKTOP:-}${DESKTOP_SESSION:+ ${DESKTOP_SESSION}}"
    printf '%s / %s' "${XDG_SESSION_TYPE:-unknown}" "${d:-unknown}"
}

print_notes() {
    log_info "  GNOME/Wayland: floating windows work best when the Waydroid session is already running before apps are launched."
    log_warn "Multi-window mode can affect: full-screen games (Free Fire etc. lose immersive/full-screen behaviour and may rescale),"
    log_warn "  key-mapping tools and keyboard focus (focus follows the active window, so mappings can stop applying when you switch windows) and clipboard sync (follows the focused window)."
    log_info "  Switch back any time: ./scripts/${SCRIPT_NAME} --disable   or   --restore"
}

# ---------------------------------------------------------------------------
# Diagnose
# ---------------------------------------------------------------------------

cmd_diagnose() {
    log_step "Multi-window state"
    local sess="" cont="" fp=""
    command -v waydroid >/dev/null 2>&1 || { diag_line FAIL "waydroid" "not installed"; return 1; }
    sess="$(status_field Session)"; cont="$(status_field Container)"
    if [[ "$sess" == RUNNING && "$cont" == RUNNING ]]; then
        diag_line PASS "Waydroid" "session RUNNING, container RUNNING"
    else
        diag_line WARN "Waydroid" "session=${sess:-?} container=${cont:-?}; the property is only readable while the container runs"
    fi
    read_prop
    case "$CUR_VALUE" in
        true)  diag_line PASS "${PROP}" "$(effective true)" ;;
        false|unset) diag_line PASS "${PROP}" "$(effective "$CUR_VALUE")" ;;
        *)     diag_line WARN "${PROP}" "$(effective unknown)" ;;
    esac
    if [[ -f "$PREV_FILE" ]]; then
        diag_line PASS "Saved previous value" "$(head -n 1 "$PREV_FILE") (${PREV_FILE})"
    else
        diag_line WARN "Saved previous value" "none yet (saved automatically before the first change)"
    fi
    if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
        diag_line PASS "${SERVICE_NAME}" "active"
    else
        diag_line WARN "${SERVICE_NAME}" "not active"
    fi
    fp="$(compositor_name)"
    diag_line PASS "Compositor" "$fp"

    log_step "What to expect"
    print_notes
    if [[ "$cont" == STOPPED && "$sess" == RUNNING ]]; then
        log_warn "Session RUNNING but container STOPPED: run ./scripts/repair-waydroid.sh first (post-reboot binder fix)."
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Change + restart + rollback
# ---------------------------------------------------------------------------

save_previous() {
    # $1 = value to remember (true|false|unset)
    mkdir -p -- "$STATE_DIR" || return 1
    printf '%s\n' "$1" >"${PREV_FILE}.new" || return 1
    mv -- "${PREV_FILE}.new" "$PREV_FILE" || return 1
    printf '%s %s\n' "$(date +%Y%m%d-%H%M%S)" "$1" >>"${STATE_DIR}/history.log" || true
}

set_prop() {
    # $1 = true|false
    timeout 15 waydroid prop set "$PROP" "$1" >/dev/null 2>&1
}

wait_container_running() {
    local i=0
    while (( i < RESTART_WAIT_SECS )); do
        container_running && return 0
        sleep 2
        i=$(( i + 2 ))
    done
    return 1
}

restart_waydroid() {
    # Stop session, restart the container service, start a new session, wait.
    timeout 30 waydroid session stop >/dev/null 2>&1 || true
    sudo systemctl restart "$SERVICE_NAME" || return 1
    mkdir -p -- "$STATE_DIR" || return 1
    setsid -f waydroid session start >"$LOG_FILE" 2>&1 </dev/null
    wait_container_running
}

apply_value() {
    # $1 = want (true|false). Saves previous, sets, restarts, verifies, rolls back.
    local want="$1" prev="" rc=0
    read_prop
    prev="$CUR_VALUE"
    PREV_BEFORE="$prev"
    if [[ "$prev" == unknown ]]; then
        log_fail "The container is not running, so ${PROP} cannot be read or set."
        log_info "  Start Waydroid first (waydroid session start), or run ./scripts/repair-waydroid.sh if it will not start."
        return 1
    fi
    if [[ "$prev" == "$want" || ( "$prev" == unset && "$want" == false ) ]]; then
        log_ok "${PROP} is already ${want}; nothing to change."
        NEW_AFTER="$prev"
        SUMMARY_NOTE="already ${want}"
        return 0
    fi
    print_notes
    if (( DRY_RUN )); then
        log_info "[DRY-RUN] would save previous value '${prev}' to ${PREV_FILE}"
        log_info "[DRY-RUN] would run: waydroid prop set ${PROP} ${want}$( (( DO_RESTART )) && printf '; restart session + %s' "$SERVICE_NAME")"
        return 0
    fi
    confirm "Set ${PROP}=${want} (was ${prev})$( (( DO_RESTART )) && printf ' and restart the Waydroid session/container (running apps close)')?" || return 2
    save_previous "$prev" || { log_fail "Could not save the previous value; nothing changed."; return 1; }
    log_info "Saved previous value '${prev}' -> ${PREV_FILE}"
    set_prop "$want" || { log_fail "waydroid prop set failed; nothing changed."; return 1; }
    if (( ! DO_RESTART )); then
        log_warn "Not restarting (--no-restart): restart the session for ${want} to take effect."
        NEW_AFTER="$want"; SUMMARY_NOTE="${PROP}=${want} (restart pending)"
        return 0
    fi
    ensure_sudo || { log_fail "sudo is required to restart the service; rolling back."; set_prop "${prev/unset/false}" || true; return 1; }
    if restart_waydroid; then
        read_prop
        if [[ "$CUR_VALUE" == "$want" ]]; then
            log_ok "${PROP}=${want} is active after the restart."
            NEW_AFTER="$want"; SUMMARY_NOTE="${PROP}: ${prev} -> ${want}"
            return 0
        fi
        log_warn "After the restart ${PROP} reads '${CUR_VALUE}', not '${want}'."
    else
        log_warn "Restart failed or the container did not come back within ${RESTART_WAIT_SECS}s."
    fi
    # Rollback
    log_warn "Rolling back to ${prev/unset/false}..."
    local back="${prev/unset/false}"
    # The property can only be written while the container runs: bring it up
    # first if the failed restart left it stopped, then set the old value and
    # restart once more so it takes effect.
    if ! container_running; then
        log_info "Container is down; starting it again to restore the previous value..."
        restart_waydroid || true
    fi
    if container_running && set_prop "$back" && restart_waydroid; then
        log_ok "Rolled back: ${PROP}=${back}."
    else
        log_fail "Automatic rollback did not complete: ${PROP} may still be '${want}' (saved previous: ${prev})."
        log_info "  Start Waydroid (./scripts/repair-waydroid.sh if it will not start), then run ./scripts/${SCRIPT_NAME} --restore"
    fi
    NEW_AFTER="$back"
    return 1
}

cmd_restore() {
    local prev=""
    [[ -f "$PREV_FILE" ]] || { log_fail "No saved previous value in ${PREV_FILE}; nothing to restore."; return 1; }
    prev="$(head -n 1 "$PREV_FILE" | tr -d '[:space:]')"
    case "$prev" in true|false|unset) ;; *) log_fail "Saved value '${prev}' is invalid."; return 1 ;; esac
    log_info "Previous value on file: ${prev}"
    [[ "$prev" == unset ]] && prev=false
    apply_value "$prev"
}

# ---------------------------------------------------------------------------
# Menu, summary, main
# ---------------------------------------------------------------------------

run_menu() {
    local pick="" rc=0
    while true; do
        read_prop
        printf '\n  Current: %s\n' "$(effective "$CUR_VALUE")"
        cat <<'EOF'

  [1] Diagnose                 [2] Enable multi-window (floating)
  [3] Disable multi-window     [4] Restore previously saved value
  [0] Done
EOF
        read -r -p "  Select an option [0-4]: " pick || return 0
        rc=0
        case "$pick" in
            1) cmd_diagnose || rc=$? ;;
            2) apply_value true || rc=$? ;;
            3) apply_value false || rc=$? ;;
            4) cmd_restore || rc=$? ;;
            0|q|Q) return 0 ;;
            *) printf "  Invalid selection '%s'. Enter a number from 0 to 4.\n" "$pick"; continue ;;
        esac
        (( rc == 0 || rc == 2 )) || log_warn "That action did not complete."
        press_enter_to_continue
    done
}

print_summary() {
    # $1 = ok|dry-run|cancelled|failed
    press_enter_to_continue "Press Enter to view summary..."
    printf '\n'
    box_top "Multi-Window Summary" "v${SCRIPT_VERSION}"
    case "$1" in
        ok)        box_status_row "✔" "$C_GREEN" "Done${SUMMARY_NOTE:+: ${SUMMARY_NOTE}}." ;;
        dry-run)   box_status_row "✔" "$C_GREEN" "Dry run complete: nothing was changed." ;;
        cancelled) box_status_row "!" "$C_YELLOW" "Cancelled; nothing was changed." ;;
        *)         box_status_row "✖" "$C_RED" "Not completed; see messages above." ;;
    esac
    box_divider
    [[ -n "$PREV_BEFORE" ]] && box_row "Previous: ${PREV_BEFORE}   Now: ${NEW_AFTER:-${PREV_BEFORE}}"
    box_row "Saved:    ${PREV_FILE}"
    box_row "Undo:     ./scripts/${SCRIPT_NAME} --restore"
    box_bottom
}

main() {
    while (( $# > 0 )); do
        case "$1" in
            --diagnose)   ACTION=diagnose ;;
            --enable)     ACTION=enable ;;
            --disable)    ACTION=disable ;;
            --restore)    ACTION=restore ;;
            --no-restart) DO_RESTART=0 ;;
            --dry-run|--check-only) DRY_RUN=1 ;;
            --yes|-y|--non-interactive) ASSUME_YES=1 ;;
            --no-anim)    NO_ANIM=1 ;;
            -h|--help)    usage; exit 0 ;;
            --)           shift; break ;;
            *) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
        esac
        shift
    done
    if (( $# > 0 )); then printf 'Unexpected argument: %s\n' "$1" >&2; usage >&2; exit 2; fi
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then printf 'Do not run this script as root or with sudo.\n' >&2; exit 1; fi
    [[ -n "$ACTION" ]] || ACTION=menu
    if (( DRY_RUN )); then MODE_DESCRIPTION="${ACTION} mode  ·  dry run"
    else MODE_DESCRIPTION="${ACTION} mode  ·  ${PROP}"; fi
    TOTAL_STEPS=3

    setup_traps
    ui_init
    ui_play_banner_animation
    printf '\n'
    box_top "Waydroid Multi-Window" "v${SCRIPT_VERSION}"
    box_row "${BOOT_OS:-Linux} · ${BOOT_DISPLAY:-No display} · ${MODE_DESCRIPTION}"
    box_bottom

    step_begin "Reading current state"
    command -v waydroid >/dev/null 2>&1 || { log_fail "waydroid is not installed."; exit 1; }
    read_prop
    log_info "${PROP}: $(effective "$CUR_VALUE")"

    step_begin "Running ${ACTION}"
    local rc=0
    case "$ACTION" in
        diagnose) cmd_diagnose || rc=$? ;;
        enable)   apply_value true || rc=$? ;;
        disable)  apply_value false || rc=$? ;;
        restore)  cmd_restore || rc=$? ;;
        menu)     run_menu ;;
    esac

    step_begin "Summarizing"
    if (( rc == 2 )); then print_summary cancelled; return 0; fi
    if (( rc != 0 )); then print_summary failed; exit 1; fi
    if (( DRY_RUN )); then print_summary dry-run; else print_summary ok; fi
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
