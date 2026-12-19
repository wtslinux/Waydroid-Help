#!/usr/bin/env bash
#
# fix-waydroid-input.sh - physical keyboard and clipboard integration for a
# Waydroid session on a Wayland (or X11) host.
#
#   * Hide the Android on-screen keyboard while a hardware keyboard is used
#     (settings secure show_ime_with_hard_keyboard=0), with a backup of the
#     previous value and --restore to put it back.
#   * Diagnose Wayland seat/input forwarding, the persist.waydroid.* input
#     properties (reported only, never changed) and compositor-specific
#     shortcut limitations (GNOME, KDE, Sway, Hyprland).
#   * Diagnose host <-> Android clipboard sync and offer a bridge for when the
#     compositor blocks it: --paste types the host clipboard into the focused
#     Android text field via `input text`.
#
# Everything in the guest goes through `sudo waydroid shell` (it needs root).
# Backups live in the user's state dir (never in the repo). This script never
# touches waydroid-net.sh, LXC_USE_NFT or /var/lib/waydroid/images/, and no
# binary is stored or downloaded.
#
# Usage: ./scripts/fix-waydroid-input.sh [--diagnose] [--dry-run] [--restore]
#        [--disable-ime] [--paste] [--evdev-on] [--evdev-off] [--yes] [--no-anim]
#

set -Eeuo pipefail

SCRIPT_NAME="fix-waydroid-input.sh"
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

SUDO_REASON="run settings/input commands inside the Waydroid container (waydroid shell needs root)"
BACKUP_ROOT="${WAYDROID_TOOLKIT_STATE_DIR:-${XDG_STATE_HOME:-${HOME:-/root}/.local/state}/waydroid-toolkit}/input"
SESSION_WAIT_SECS=90
PASTE_MAX_CHARS=2000
PROC_INPUT_DEVICES="${PROC_INPUT_DEVICES:-/proc/bus/input/devices}"
LXC_PATH="${WAYDROID_LXC_PATH:-/var/lib/waydroid/lxc}"
LXC_NAME="waydroid"
EVDEV_STATE="${BACKUP_ROOT}/evdev-bridge.nodes"
INPUT_PROPS=(persist.waydroid.uevent persist.waydroid.cursor_on_subsurface persist.waydroid.multi_windows persist.waydroid.fake_touch)

DIAGNOSE_ONLY=0
DISABLE_IME=0
DRY_RUN=0
RESTORE=0
PASTE=0
EVDEV_ON=0
EVDEV_OFF=0
ASSUME_YES=0
NO_ANIM="${NO_ANIM:-0}"
UI_NO_ALT_SCREEN=1

SESSION_RUNNING=0
HAVE_ROOT=0
CLIP_TOOL=""          # wl-paste | xclip | xsel | ""
CLIP_READ_OK=0
CHANGED_IME=0
DISABLED_IMES=0
RESTORED_IME=0
PASTED_CHARS=0
LAST_BACKUP=""

usage() {
    cat <<EOF
${C_BOLD:-}Usage:${C_RESET:-} ./scripts/${SCRIPT_NAME} [OPTIONS]

Physical keyboard + clipboard integration for Waydroid.

With no mode flag you get diagnostics and a menu: hide the on-screen keyboard,
restore it, or type the host clipboard into Android.

Options:
  --diagnose     Read-only report: session/seat, IME, input props, shortcut
                 notes per compositor, clipboard sync status
  --dry-run      Show exactly what would change; change nothing
  --disable-ime  Hide the on-screen keyboard AND disable extra soft IMEs (the default
                 IME is kept); for apps/games where the keyboard still pops up
  --restore      Undo everything from the original-state backup (keyboard setting,
                 disabled IMEs)
  --evdev-on     Opt-in: expose the host keyboard as /dev/input/event* inside Waydroid so raw-evdev key mappers
                 (K2er ...) can see keys. Temporary: undone by --evdev-off or a container restart
  --evdev-off    Remove the bridged keyboard nodes again
  --paste        Type the host clipboard into the focused Android text field
  --yes, -y, --non-interactive
                 Auto-confirm prompts (no mode flag: hides the on-screen keyboard)
  --no-anim      Disable animations/spinners (static UI)
  -h, --help     Show this help and exit

Exit codes: 0 success, 1 failure, 2 usage error, 130 interrupted.
EOF
}

diag_line() {
    printf '  %s %s: %s\n' "$(badge_styled "$1")" "$2" "$3"
}

# ---------------------------------------------------------------------------
# Session / privilege helpers
# ---------------------------------------------------------------------------

waydroid_status_text() { timeout 8 waydroid status 2>&1 || true; }

refresh_session_state() {
    SESSION_RUNNING=0
    local st=""
    st="$(waydroid_status_text)"
    if grep -Eq '^Session:[[:space:]]*RUNNING' <<<"$st" \
        && grep -Eq '^Container:[[:space:]]*RUNNING' <<<"$st"; then
        SESSION_RUNNING=1
    fi
}

start_session() {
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
    log_warn "The Waydroid session is not running."
    confirm "Start Waydroid (waydroid show-full-ui) now?" || return 1
    if run_with_spinner "Starting Waydroid session" start_session; then
        log_ok "Waydroid session is RUNNING."
        return 0
    fi
    log_fail "Could not start a session. Inspect: waydroid log"
    return 1
}

root_ok() { sudo -n true 2>/dev/null; }

acquire_root() {
    # Interactive: prompt for sudo. Non-interactive/no tty: continue without it.
    HAVE_ROOT=0
    if root_ok; then HAVE_ROOT=1; return 0; fi
    if [[ -t 0 ]]; then
        ensure_sudo && HAVE_ROOT=1
    fi
    return 0
}

gsh() {
    # gsh <sh snippet>: run inside the Android container; waydroid shell needs root.
    sudo timeout 25 waydroid shell -- sh -c "$1" 2>&1 | tr -d '\r' || true
}

gsetting() {
    # gsetting <namespace> <key> -> value ("null" when unset)
    local out=""
    out="$(gsh "settings get $1 $2" | tail -n 1)"
    printf '%s' "${out:-null}"
}

# ---------------------------------------------------------------------------
# Diagnostics
# ---------------------------------------------------------------------------

detect_clip_tool() {
    CLIP_TOOL=""
    if [[ -n "${WAYLAND_DISPLAY:-}" ]] && command -v wl-paste >/dev/null 2>&1; then
        CLIP_TOOL="wl-paste"
    elif [[ -n "${DISPLAY:-}" ]] && command -v xclip >/dev/null 2>&1; then
        CLIP_TOOL="xclip"
    elif [[ -n "${DISPLAY:-}" ]] && command -v xsel >/dev/null 2>&1; then
        CLIP_TOOL="xsel"
    fi
}

host_clipboard_types() {
    case "$CLIP_TOOL" in
        wl-paste) timeout 4 wl-paste --list-types 2>/dev/null || true ;;
        xclip)    timeout 4 xclip -selection clipboard -t TARGETS -o 2>/dev/null || true ;;
        *)        return 0 ;;
    esac
}

host_clipboard_text() {
    # Plain text only, NUL bytes dropped, read capped (a copied image/file must not be slurped into a variable).
    local cap=$(( PASTE_MAX_CHARS * 4 + 1 ))
    case "$CLIP_TOOL" in
        wl-paste) { timeout 4 wl-paste --no-newline --type text/plain 2>/dev/null || true; } | head -c "$cap" | tr -d '\000' ;;
        xclip)    { timeout 4 xclip -selection clipboard -o 2>/dev/null || true; } | head -c "$cap" | tr -d '\000' ;;
        xsel)     { timeout 4 xsel --clipboard --output 2>/dev/null || true; } | head -c "$cap" | tr -d '\000' ;;
        *)        return 1 ;;
    esac
}

compositor_name() {
    local d="${XDG_CURRENT_DESKTOP:-}"
    d="${d,,}"
    if [[ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" || "$d" == *hyprland* ]]; then echo hyprland
    elif [[ -n "${SWAYSOCK:-}" || "$d" == *sway* ]]; then echo sway
    elif [[ "$d" == *gnome* ]]; then echo gnome
    elif [[ "$d" == *kde* || "$d" == *plasma* ]]; then echo kde
    else echo "${d:-unknown}"; fi
}

diagnose_host() {
    log_step "Host session, seat and shortcut handling"
    local stype="${XDG_SESSION_TYPE:-unknown}" wd="${WAYLAND_DISPLAY:-}" sock="" comp=""
    comp="$(compositor_name)"
    if [[ "$stype" == wayland ]]; then
        diag_line PASS "Session type" "wayland (${XDG_CURRENT_DESKTOP:-unknown desktop})"
    else
        diag_line WARN "Session type" "${stype} (Waydroid's full UI needs Wayland; X11 only works through a nested compositor such as weston/cage)"
    fi
    if [[ -n "$wd" ]]; then
        sock="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/${wd}"
        if [[ -S "$sock" ]]; then
            diag_line PASS "Wayland socket" "$sock"
        else
            diag_line FAIL "Wayland socket" "$sock missing: Waydroid cannot forward input to a display"
        fi
    else
        diag_line WARN "WAYLAND_DISPLAY" "not set in this shell"
    fi
    local st="" shown=""
    st="$(waydroid_status_text)"
    shown="$(awk -F'\t' '/^Wayland display:/ {print $2}' <<<"$st" | head -n 1)"
    [[ -n "$shown" ]] && diag_line PASS "Waydroid display" "$shown"
    if grep -Eq '^Session:[[:space:]]*RUNNING' <<<"$st"; then
        diag_line PASS "Waydroid session" "RUNNING"
    else
        diag_line WARN "Waydroid session" "not running: start it with waydroid show-full-ui"
    fi

    log_info "Compositor notes (${comp}): host shortcuts are handled before Android sees keys."
    case "$comp" in
        gnome)
            local rs=""
            rs="$(gsettings get org.gnome.mutter.wayland.keybindings restore-shortcuts 2>/dev/null || true)"
            log_info "  GNOME/mutter: Super, Alt+Tab, Alt+F4 and workspace keys stay with the shell. If a window inhibits shortcuts,"
            log_info "  Super+Esc ${rs:+(restore-shortcuts=${rs}) }toggles the inhibition. Rebind clashing keys in Settings > Keyboard > Shortcuts."
            ;;
        kde)
            log_info "  KDE/KWin: Meta, Alt+Tab and global shortcuts are taken by KWin. Free a key in System Settings > Shortcuts;"
            log_info "  a window rule (Window Management) can be set for the Waydroid window if a key must reach Android."
            ;;
        sway)
            log_info "  Sway: every bindsym wins over the client. Use a binding-free mode while in Android, e.g."
            log_info "  'mode passthrough { bindsym \$mod+Escape mode default }' and enter it with a key of your choice."
            ;;
        hyprland)
            log_info "  Hyprland: binds win over the client. Use an empty submap (submap = passthru ... submap = reset) to pass all keys,"
            log_info "  or the 'pass' dispatcher for specific keys to the Waydroid window."
            ;;
        *)
            log_info "  Unknown compositor: its global shortcuts are never forwarded; check its settings for shortcut passthrough."
            ;;
    esac
    log_info "  Android-side: Esc is mapped to Back, and Alt+Tab/Ctrl+Space style shortcuts only work if the host does not capture them first."
}

diagnose_props() {
    local p="" v=""
    for p in "${INPUT_PROPS[@]}"; do
        v="$(timeout 8 waydroid prop get "$p" 2>/dev/null | tr -d '\r' | head -n 1 || true)"
        diag_line PASS "$p" "${v:-<unset: Waydroid default>}"
    done
    log_info "  These properties are only reported. Change one deliberately with: waydroid prop set <name> <value> (then restart the session)."
}

diagnose_pointer() {
    # Read-only pointer/input settings.
    local v=""
    v="$(gsetting system pointer_speed)";   diag_line PASS "Android pointer_speed" "$v"
    v="$(gsetting system show_touches)";    diag_line PASS "Android show_touches" "$v"
    if command -v gsettings >/dev/null 2>&1 && [[ "$(compositor_name)" == gnome ]]; then
        v="$(gsettings get org.gnome.desktop.peripherals.mouse accel-profile 2>/dev/null || true)"
        [[ -n "$v" ]] && diag_line PASS "Host mouse accel-profile" "${v} (flat avoids acceleration in games)"
    fi
    v="$(timeout 8 waydroid prop get persist.waydroid.fake_touch 2>/dev/null | tr -d '\\r' | head -n 1 || true)"
    if [[ -z "$v" ]]; then
        log_info "  fake_touch is unset. For a game that ignores the mouse you can opt in per app, e.g."
        log_info "  waydroid prop set persist.waydroid.fake_touch <package> (then restart the session); this script never sets it."
    fi
}

print_game_notes() {
    log_warn "Games (Free Fire and other FPS/battle-royale titles):"
    log_info "  - Waydroid has no built-in game key-mapping and no FPS/BR mouse-look (pointer-lock) capture; the mouse arrives as a"
    log_info "    pointer or fake touch. Aim/look control needs an external mapper, a gamepad, or on-screen touch controls."
    log_info "  - Do not toggle IME settings (--disable-ime / --restore / the menu) while a match is running: it can change window"
    log_info "    focus and interrupt input. Apply them on the home screen, then start the game."
    log_info "  - Host compositor shortcuts (Super, Alt+Tab) still win over the game; see the compositor notes above."
}

diagnose_guest() {
    log_step "Guest input method and keyboard devices"
    CHANGED_IME=0
    diagnose_props
    if (( ! HAVE_ROOT )); then
        diag_line WARN "Guest" "sudo not available: IME and input-device checks skipped"
        print_game_notes
        return 0
    fi
    refresh_session_state
    if (( ! SESSION_RUNNING )); then
        diag_line WARN "Guest" "no running session: IME and input-device checks skipped"
        print_game_notes
        return 0
    fi
    local ime="" soft="" ids="" devs=""
    ids="$(gsh 'ime list -s')"
    ime="$(gsetting secure default_input_method)"
    soft="$(gsetting secure show_ime_with_hard_keyboard)"
    diag_line PASS "Enabled IMEs" "$(tr '\n' ' ' <<<"${ids:-<none reported>}")"
    diag_line PASS "default_input_method" "$ime"
    if [[ "$soft" == "0" ]]; then
        diag_line PASS "show_ime_with_hard_keyboard" "0 (on-screen keyboard hidden when a hardware keyboard is present)"
    else
        diag_line WARN "show_ime_with_hard_keyboard" "${soft} (on-screen keyboard may pop up even with a physical keyboard)"
    fi
    local n_ime=0
    n_ime="$(grep -c . <<<"$ids" || true)"
    if (( n_ime > 1 )); then
        diag_line WARN "Extra soft IMEs" "${n_ime} enabled; if the keyboard still pops up, --disable-ime disables all but the default"
    fi
    diagnose_pointer
    diagnose_evdev
    devs="$(gsh "dumpsys input" | sed -n 's/^  Device -\{0,1\}[0-9]*: //p' | sort -u)"
    if [[ -n "$devs" ]]; then
        diag_line PASS "Android input devices" "$(tr '\n' ' ' <<<"$devs")"
        if ! grep -qi 'keyboard' <<<"$devs"; then
            diag_line WARN "Keyboard device" "Android lists no keyboard device; keys will not arrive (restart the session)"
        fi
    else
        diag_line WARN "Android input devices" "could not read them from dumpsys input"
    fi
    print_game_notes
}

diagnose_evdev() {
    # Raw-evdev readers (key mappers such as K2er: they open /dev/input/event* and parse
    # `dumpsys input`) cannot work when the guest has no evdev nodes. Waydroid feeds Android
    # through FIFOs (wl_keyboard_events ...) into virtual "wayland_*" devices instead.
    local listing="" nodes=0 fifos="" focus=""
    listing="$(gsh 'ls -l /dev/input 2>&1')"
    nodes="$(grep -c -E ' event[0-9]+$' <<<"$listing" || true)"
    fifos="$(grep -o 'wl_[a-z]*_events' <<<"$listing" | tr '\n' ' ' || true)"
    if (( nodes > 0 )); then
        diag_line PASS "Guest evdev nodes" "${nodes} /dev/input/event* node(s): raw-evdev key mappers can read them"
        return 0
    fi
    diag_line WARN "Guest evdev nodes" "none in /dev/input (only: ${fifos:-nothing})"
    diag_line WARN "Raw-evdev key mappers" "apps that read /dev/input/event* (e.g. K2er keyboard capture) cannot see keys on Waydroid"
    focus="$(gsh "dumpsys window | grep mCurrentFocus" | head -n 1 | sed 's/^ *//')"
    [[ -z "$focus" ]] || diag_line PASS "Key focus" "$focus"
    log_info "  Keys do reach normal Android apps through the virtual wayland_keyboard device, but only the FOCUSED window gets them."
    log_info "  A mapper's overlay dialog is not focusable, so the app behind it receives the keys, not the mapper."
    log_info "  Opt-in fix: ./scripts/${SCRIPT_NAME} --evdev-on exposes the host keyboard as /dev/input/event* inside Waydroid"
    log_info "  (temporary). Side effect: Android also sees it as a 2nd keyboard (possible double typing; host keys reach the focused"
    log_info "  Android app), so use it while mapping/playing and run --evdev-off afterwards."
}

# ---------------------------------------------------------------------------
# Raw-evdev key bridge (opt-in, temporary) for key mappers such as K2er
# ---------------------------------------------------------------------------

host_keyboard_nodes() {
    # Prints "eventN<TAB>name" for real keyboards: kbd handler + an eventN node + key-repeat capability
    # (EV_REP, bit 20 of the EV mask: excludes power buttons, media/consumer-control interfaces and mice).
    local line="" name="" hand="" ev="" node=""
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            "N: Name="*) name="${line#N: Name=\"}"; name="${name%\"}"; hand=""; ev="" ;;
            "H: Handlers="*) hand="$line" ;;
            "B: EV="*) ev="${line#B: EV=}" ;;
            "")
                if [[ "$hand" == *kbd* && "$ev" =~ ^[0-9a-fA-F]+$ && "$hand" =~ (event[0-9]+) ]]; then
                    node="${BASH_REMATCH[1]}"
                    if (( (16#$ev >> 20) & 1 )) && [[ "$name" != *"Power Button"* && "$name" != *"Sleep Button"* && "$name" != *"Video Bus"* ]]; then
                        printf '%s\t%s\n' "$node" "$name"
                    fi
                fi
                name=""; hand=""; ev="" ;;
        esac
    done < <(cat "$PROC_INPUT_DEVICES" 2>/dev/null; printf '\n')
}

evdev_guest_nodes() { gsh 'ls /dev/input 2>/dev/null' | grep -E '^event[0-9]+$' || true; }

run_evdev_on() {
    local nodes="" node="" name="" ok=0 fail=0
    command -v lxc-device >/dev/null 2>&1 || { printf 'lxc-device not found (package lxc).\n'; return 1; }
    need_guest || return 1
    nodes="$(host_keyboard_nodes)"
    [[ -n "$nodes" ]] || { printf 'No host keyboard device found in %s.\n' "$PROC_INPUT_DEVICES"; return 1; }
    printf 'Host keyboards to expose inside Waydroid:\n'
    while IFS=$'\t' read -r node name; do printf '  /dev/input/%s  %s\n' "$node" "$name"; done <<<"$nodes"
    printf '\nWhat this does (temporary; gone after --evdev-off or a Waydroid restart):\n'
    printf '  - raw-evdev key mappers (K2er) can read the keyboard, so key capture works.\n'
    printf '  - Android also sees it as a second keyboard: keys may be typed twice while no mapper has grabbed it,\n'
    printf '    and host keystrokes typed in OTHER windows also reach the focused Android app. Turn it off when done.\n'
    if (( DRY_RUN )); then
        while IFS=$'\t' read -r node name; do printf '[DRY-RUN] sudo lxc-device -P %s -n %s add /dev/input/%s ; chmod 660 + chown 0:1004 inside the guest\n' "$LXC_PATH" "$LXC_NAME" "$node"; done <<<"$nodes"
        return 0
    fi
    confirm "Expose these keyboards to Waydroid now?" || return 2
    mkdir -p -- "$BACKUP_ROOT"
    while IFS=$'\t' read -r node name; do
        if sudo lxc-device -P "$LXC_PATH" -n "$LXC_NAME" add "/dev/input/${node}" >/dev/null 2>&1; then
            gsh "chmod 0660 /dev/input/${node}; chown 0:1004 /dev/input/${node}" >/dev/null
            if grep -qx "$node" < <(evdev_guest_nodes); then
                printf '  added /dev/input/%s (%s)\n' "$node" "$name"; ok=$(( ok + 1 ))
                grep -qx "$node" "$EVDEV_STATE" 2>/dev/null || printf '%s\n' "$node" >>"$EVDEV_STATE"
            else
                printf '  %s was added but is not visible in the guest; removing it again.\n' "$node"
                sudo lxc-device -P "$LXC_PATH" -n "$LXC_NAME" del "/dev/input/${node}" >/dev/null 2>&1 || true
                fail=$(( fail + 1 ))
            fi
        else
            printf '  lxc-device could not add /dev/input/%s\n' "$node"; fail=$(( fail + 1 ))
        fi
    done <<<"$nodes"
    (( ok > 0 )) || return 1
    printf '\nDone. In K2er close and reopen the "Waiting for input" dialog and press a key.\n'
    printf 'If it still reports nothing, restart the K2er service/daemon from its own settings.\n'
    printf 'Undo with: ./scripts/%s --evdev-off\n' "$SCRIPT_NAME"
    (( fail == 0 ))
}

run_evdev_off() {
    local node="" n=0
    local -a nodes=()
    command -v lxc-device >/dev/null 2>&1 || { printf 'lxc-device not found (package lxc).\n'; return 1; }
    need_guest || return 1
    mapfile -t nodes < <({ cat "$EVDEV_STATE" 2>/dev/null || true; evdev_guest_nodes; } | grep -E '^event[0-9]+$' | sort -u)
    (( ${#nodes[@]} > 0 )) || { printf 'No bridged keyboard nodes found; nothing to remove.\n'; rm -f -- "$EVDEV_STATE"; return 0; }
    if (( DRY_RUN )); then
        for node in "${nodes[@]}"; do printf '[DRY-RUN] sudo lxc-device -P %s -n %s del /dev/input/%s\n' "$LXC_PATH" "$LXC_NAME" "$node"; done
        return 0
    fi
    for node in "${nodes[@]}"; do
        if sudo lxc-device -P "$LXC_PATH" -n "$LXC_NAME" del "/dev/input/${node}" >/dev/null 2>&1; then
            printf '  removed /dev/input/%s\n' "$node"; n=$(( n + 1 ))
        else
            printf '  could not remove /dev/input/%s (a Waydroid restart also clears it)\n' "$node"
        fi
    done
    rm -f -- "$EVDEV_STATE"
    printf 'Removed %d node(s).\n' "$n"
}

diagnose_clipboard() {
    log_step "Clipboard sync"
    detect_clip_tool
    CLIP_READ_OK=0
    local t=""
    for t in wl-copy wl-paste xclip xsel; do
        if command -v "$t" >/dev/null 2>&1; then
            diag_line PASS "Host tool" "$t ($(command -v "$t"))"
        else
            diag_line WARN "Host tool" "$t not installed"
        fi
    done
    if [[ -z "$CLIP_TOOL" ]]; then
        diag_line FAIL "Host clipboard access" "no usable tool (install wl-clipboard on Wayland, or xclip/xsel on X11)"
    elif timeout 4 wl-paste --list-types >/dev/null 2>&1 && [[ "$CLIP_TOOL" == wl-paste ]]; then
        CLIP_READ_OK=1
        diag_line PASS "Host clipboard access" "readable via wl-paste"
    elif [[ "$CLIP_TOOL" != wl-paste ]] && host_clipboard_text >/dev/null 2>&1; then
        CLIP_READ_OK=1
        diag_line PASS "Host clipboard access" "readable via ${CLIP_TOOL}"
    else
        diag_line WARN "Host clipboard access" "${CLIP_TOOL} could not read (clipboard empty, or the compositor limits background access)"
    fi
    local log="/var/lib/waydroid/waydroid.log" hits=""
    if [[ -r "$log" ]]; then
        hits="$(grep -i -E 'clipboard' "$log" 2>/dev/null | tail -n 2 || true)"
        if [[ -n "$hits" ]]; then
            diag_line WARN "waydroid.log" "clipboard messages (inspect if sync fails):"
            while IFS= read -r l; do printf '      %s\n' "$l"; done <<<"$hits"
        else
            diag_line PASS "waydroid.log" "no clipboard errors logged"
        fi
    fi
    if (( HAVE_ROOT && SESSION_RUNNING )); then
        if gsh 'service list' | grep -qi clipboard; then
            diag_line PASS "Android clipboard service" "registered"
        else
            diag_line WARN "Android clipboard service" "not listed by 'service list'"
        fi
    fi
    log_info "Native sync: Waydroid's session mirrors the clipboard only while its window has keyboard focus (Wayland blocks"
    log_info "  background clipboard access). Test: copy text on the host, click into the Waydroid window, paste in an Android field;"
    log_info "  then copy in Android, click back to a host window and paste. GNOME/KDE sync on focus change; some compositors never do."
    log_info "Fallback bridge: ./scripts/${SCRIPT_NAME} --paste types the host clipboard into the focused Android text field (ASCII only)."
    log_info "  Android -> host has no safe non-interactive path; select the text, use Android's Share/Copy, and paste after refocusing."
}

# ---------------------------------------------------------------------------
# Changes: on-screen keyboard setting (with backup/restore)
# ---------------------------------------------------------------------------

STATE_FILE=""

state_get() { awk -F= -v k="$1" '$1==k {sub(/^[^=]*=/, ""); print; exit}' "$STATE_FILE" 2>/dev/null || true; }

state_set() {
    # state_set <key> <value>: replace or append a key in the original-state file.
    local tmp="${STATE_FILE}.tmp"
    { grep -v "^${1}=" "$STATE_FILE" 2>/dev/null || true; printf '%s=%s\n' "$1" "$2"; } >"$tmp" && mv -f -- "$tmp" "$STATE_FILE"
}

safe_ime_id() { [[ "$1" =~ ^[A-Za-z0-9._/\$-]+$ ]]; }

enabled_imes() { gsh 'ime list -s' | grep -E '^[A-Za-z0-9._/$-]+$' || true; }

ensure_original_state() {
    # Records the pre-change values once (first change wins). A timestamped copy
    # is kept for history. Undo reads original.env.
    local stamp="" ids=""
    mkdir -p -- "$BACKUP_ROOT" || return 1
    STATE_FILE="${BACKUP_ROOT}/original.env"
    if [[ -f "$STATE_FILE" ]]; then
        LAST_BACKUP="$STATE_FILE"
        printf 'Keeping the earlier backup as the restore point: %s\n' "$STATE_FILE"
        return 0
    fi
    stamp="$(date +%Y%m%d-%H%M%S)"
    ids="$(enabled_imes | paste -sd, -)"
    {
        printf '# waydroid-toolkit input backup %s\n' "$stamp"
        printf 'show_ime_with_hard_keyboard=%s\n' "$(gsetting secure show_ime_with_hard_keyboard)"
        printf 'default_input_method=%s\n' "$(gsetting secure default_input_method)"
        printf 'enabled_imes=%s\n' "$ids"
        printf 'disabled_imes=\n'
    } >"$STATE_FILE" || return 1
    cp -- "$STATE_FILE" "${BACKUP_ROOT}/backup-${stamp}.env" || true
    LAST_BACKUP="$STATE_FILE"
    printf 'Backup written: %s\n' "$STATE_FILE"
}

hide_virtual_keyboard() {
    # Backup, set, verify. Runs under run_with_spinner (errexit suppressed).
    local now=""
    ensure_original_state || return 1
    printf 'Previous show_ime_with_hard_keyboard: %s\n' "$(state_get show_ime_with_hard_keyboard)"
    gsh 'settings put secure show_ime_with_hard_keyboard 0' >/dev/null
    now="$(gsetting secure show_ime_with_hard_keyboard)"
    printf 'Read-back: show_ime_with_hard_keyboard=%s\n' "$now"
    if [[ "$now" != "0" ]]; then
        printf "settings put did not stick (value is '%s').\n" "$now"
        return 1
    fi
    CHANGED_IME=1
    return 0
}

disable_extra_imes() {
    # Disables enabled soft IMEs other than the default one (never the last
    # usable IME, so text input keeps working). Runs under run_with_spinner.
    local def="" id="" ids="" done_list="" cur="" extras=() still=""
    def="$(gsetting secure default_input_method)"
    ids="$(enabled_imes)"
    if [[ "$def" == null || -z "$def" ]] || ! grep -qxF -- "$def" <<<"$ids"; then
        printf "default_input_method '%s' is not among the enabled IMEs; refusing to disable anything.\n" "$def"
        return 1
    fi
    while IFS= read -r id; do
        [[ -n "$id" && "$id" != "$def" ]] && extras+=("$id")
    done <<<"$ids"
    if (( ${#extras[@]} == 0 )); then
        printf 'Only the default IME (%s) is enabled; nothing to disable.\n' "$def"
        return 0
    fi
    ensure_original_state || return 1
    cur="$(state_get disabled_imes)"
    for id in "${extras[@]}"; do
        safe_ime_id "$id" || { printf "Skipping unexpected IME id '%s'.\n" "$id"; continue; }
        gsh "ime disable '${id}'" >/dev/null
        done_list+="${done_list:+,}${id}"
        printf 'Disabled IME: %s\n' "$id"
    done
    still="$(enabled_imes)"
    for id in "${extras[@]}"; do
        if grep -qxF -- "$id" <<<"$still"; then
            printf 'IME %s is still enabled after ime disable.\n' "$id"
            state_set disabled_imes "${cur:+${cur},}${done_list}"
            return 1
        fi
    done
    state_set disabled_imes "${cur:+${cur},}${done_list}"
    printf 'Kept default IME: %s\n' "$def"
    DISABLED_IMES=1
    return 0
}

restore_virtual_keyboard() {
    # Undo everything this script changed, from the original-state backup.
    local prev="" now="" id="" ok=1 dis="" back=""
    STATE_FILE="${BACKUP_ROOT}/original.env"
    if [[ ! -f "$STATE_FILE" ]]; then
        printf 'No backup found in %s; nothing to restore.\n' "$BACKUP_ROOT"
        return 1
    fi
    prev="$(state_get show_ime_with_hard_keyboard)"
    dis="$(state_get disabled_imes)"
    printf 'Restoring from %s (show_ime_with_hard_keyboard was %s)\n' "$STATE_FILE" "${prev:-null}"
    if [[ -z "$prev" || "$prev" == "null" ]]; then
        gsh 'settings delete secure show_ime_with_hard_keyboard' >/dev/null
    elif [[ "$prev" =~ ^[0-9]+$ ]]; then
        gsh "settings put secure show_ime_with_hard_keyboard ${prev}" >/dev/null
    else
        printf "Backup value '%s' is not numeric; refusing to apply it.\n" "$prev"
        return 1
    fi
    now="$(gsetting secure show_ime_with_hard_keyboard)"
    printf 'Read-back: show_ime_with_hard_keyboard=%s\n' "$now"
    if [[ -z "$prev" || "$prev" == "null" ]]; then [[ "$now" == "null" ]] || ok=0
    else [[ "$now" == "$prev" ]] || ok=0; fi
    if [[ -n "$dis" ]]; then
        local IFS=,
        for id in $dis; do
            safe_ime_id "$id" || continue
            gsh "ime enable '${id}'" >/dev/null
            printf 'Re-enabled IME: %s\n' "$id"
        done
    fi
    if (( ok )); then
        back="${BACKUP_ROOT}/restored-$(date +%Y%m%d-%H%M%S).env"
        mv -f -- "$STATE_FILE" "$back" || true
        RESTORED_IME=1
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# Clipboard bridge: host clipboard -> Android via `input text`
# ---------------------------------------------------------------------------

build_input_script() {
    # build_input_script <text>: prints a sh snippet that types the text.
    local txt="$1" line="" esc="" out="" first=1
    while IFS= read -r line || [[ -n "$line" ]]; do
        (( first )) || out+="input keyevent 66; "
        first=0
        line="${line//$'\t'/    }"
        esc="${line// /%s}"
        esc="${esc//\'/\'\\\'\'}"
        [[ -n "$esc" ]] && out+="input text '${esc}'; "
    done <<<"$txt"
    printf '%s' "$out"
}

paste_host_clipboard() {
    local txt="" script=""
    detect_clip_tool
    [[ -n "$CLIP_TOOL" ]] || { printf 'No host clipboard tool (install wl-clipboard or xclip).\n'; return 1; }
    txt="$(host_clipboard_text)" || true
    if [[ -z "$txt" ]]; then
        local types=""
        types="$(host_clipboard_types | tr '\n' ' ')"
        if [[ -n "$types" && "$types" != *text* && "$types" != *STRING* && "$types" != *UTF8* ]]; then
            printf 'The host clipboard holds no text (types: %s). Copy some text first.\n' "$types"
        else
            printf 'The host clipboard is empty or could not be read.\n'
        fi
        return 1
    fi
    if (( ${#txt} > PASTE_MAX_CHARS )); then
        printf 'Clipboard text is longer than %d characters (the typing limit). Copy a shorter selection and try again.\n' "$PASTE_MAX_CHARS"
        return 1
    fi
    if ( export LC_ALL=C; [[ "$txt" =~ [^[:print:]$'\t'$'\n'] ]] ); then
        printf 'Clipboard contains non-ASCII or control characters; `input text` supports plain ASCII only.\n'
        return 1
    fi
    script="$(build_input_script "$txt")"
    [[ -n "$script" ]] || { printf 'Nothing to type.\n'; return 1; }
    printf 'Typing %d characters into the focused Android text field...\n' "${#txt}"
    sleep 1
    gsh "$script" >/dev/null
    PASTED_CHARS="${#txt}"
    return 0
}

# ---------------------------------------------------------------------------
# Plan, menu and summary
# ---------------------------------------------------------------------------

print_plan() {
    log_info "Plan (nothing is changed in this mode):"
    log_info "  1. Back up the current values once to ${BACKUP_ROOT}/original.env (plus a timestamped copy)"
    log_info "  2. sudo waydroid shell -- settings put secure show_ime_with_hard_keyboard 0, then read the value back"
    log_info "  3. --disable-ime: sudo waydroid shell -- ime disable <id> for every enabled soft IME except default_input_method"
    log_info "  4. --restore re-applies the backed-up value (or deletes the key if it was unset) and runs ime enable for IMEs disabled here."
    log_info "  persist.waydroid.* props, default_input_method, waydroid-net.sh, LXC_USE_NFT and /var/lib/waydroid/images/ are not touched."
    log_info "  --paste: sudo waydroid shell -- input text '<host clipboard>' (ASCII only, max ${PASTE_MAX_CHARS} chars)."
}
menu_choice() {
    # Prints one of: hide disable restore paste diagnose quit
    local reply=""
    while true; do
        {
            printf '\n'
            printf '  [1] Hide the on-screen keyboard (show_ime_with_hard_keyboard=0)\n'
            printf '  [2] Also disable extra soft IMEs (keeps the default IME)\n'
            printf '  [3] Restore keyboard/IME settings from backup\n'
            printf '  [4] Type the host clipboard into the focused Android field\n'
            printf '  [5] Show diagnostics again\n'
            printf '  [6] Bridge host keyboard for key mappers like K2er (temporary)\n'
            printf '  [7] Remove the keyboard bridge\n'
            printf '  [0] Done\n'
        } >&2
        read -r -p "  Select an option [0-7]: " reply || { echo quit; return 0; }
        case "$reply" in
            1) echo hide; return 0 ;;
            2) echo disable; return 0 ;;
            3) echo restore; return 0 ;;
            4) echo paste; return 0 ;;
            5) echo diagnose; return 0 ;;
            6) echo evdev-on; return 0 ;;
            7) echo evdev-off; return 0 ;;
            0|q|Q) echo quit; return 0 ;;
            *) printf "  Invalid selection: '%s'. Please enter a number from 0 to 7.\n" "$reply" >&2 ;;
        esac
    done
}

print_summary() {
    # $1 = diagnosed|dry-run|applied|restored|pasted|nothing|failed
    press_enter_to_continue "Press Enter to view summary..."
    printf '\n'
    box_top "Keyboard & Clipboard Summary" "v${SCRIPT_VERSION}"
    case "$1" in
        diagnosed) box_status_row "✔" "$C_GREEN" "Diagnosis complete: nothing was changed." ;;
        dry-run)   box_status_row "✔" "$C_GREEN" "Dry run complete: nothing was changed." ;;
        applied)   box_status_row "✔" "$C_GREEN" "Keyboard settings applied and verified by read-back." ;;
        restored)  box_status_row "✔" "$C_GREEN" "On-screen keyboard setting restored from backup." ;;
        pasted)    box_status_row "✔" "$C_GREEN" "Host clipboard typed into Android (${PASTED_CHARS} chars)." ;;
        nothing)   box_status_row "!" "$C_YELLOW" "No change made." ;;
        *)         box_status_row "✖" "$C_RED" "Not completed; see messages above." ;;
    esac
    box_divider
    [[ -n "$LAST_BACKUP" ]] && box_row "Backup:   ${LAST_BACKUP}"
    box_row "Verify:   sudo waydroid shell -- settings get secure show_ime_with_hard_keyboard"
    box_row "          sudo waydroid shell -- ime list -s"
    box_row "Undo:     ./scripts/${SCRIPT_NAME} --restore"
    box_row "Clipboard: ./scripts/${SCRIPT_NAME} --paste"
    box_bottom
}

need_guest() {
    # Session + root, or explain why not.
    ensure_session || return 1
    if (( ! HAVE_ROOT )); then
        ensure_sudo || return 1
        HAVE_ROOT=1
    fi
    return 0
}

run_hide() {
    if ! need_guest; then return 1; fi
    confirm "Hide the Android on-screen keyboard while a physical keyboard is used? (backup is saved; undo with --restore)" || { log_warn "Declined."; return 2; }
    run_with_spinner "Setting show_ime_with_hard_keyboard=0" hide_virtual_keyboard || return 1
    log_info "Still seeing the on-screen keyboard in an app or game? Run --disable-ime (keeps your default IME), then reopen the app."
    return 0
}

run_disable_ime() {
    need_guest || return 1
    log_warn "This disables every enabled soft IME except the default one. Do it on the home screen, not during a match."
    confirm "Disable the extra soft IMEs now? (the default IME stays; undo with --restore)" || { log_warn "Declined."; return 2; }
    run_with_spinner "Hiding the on-screen keyboard setting" hide_virtual_keyboard || return 1
    run_with_spinner "Disabling extra soft IMEs" disable_extra_imes
}
run_restore() {
    need_guest || return 1
    confirm "Restore the on-screen keyboard setting from the latest backup?" || { log_warn "Declined."; return 2; }
    run_with_spinner "Restoring show_ime_with_hard_keyboard" restore_virtual_keyboard
}

run_paste() {
    need_guest || return 1
    confirm "Type the host clipboard into the focused Android text field? (focus the field inside Waydroid first)" || { log_warn "Declined."; return 2; }
    run_with_spinner "Typing host clipboard into Android" paste_host_clipboard
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

main() {
    while (( $# > 0 )); do
        case "$1" in
            --diagnose)   DIAGNOSE_ONLY=1 ;;
            --dry-run)    DRY_RUN=1 ;;
            --restore)    RESTORE=1 ;;
            --disable-ime) DISABLE_IME=1 ;;
            --paste)      PASTE=1 ;;
            --evdev-on)   EVDEV_ON=1 ;;
            --evdev-off)  EVDEV_OFF=1 ;;
            --yes|-y|--non-interactive) ASSUME_YES=1 ;;
            --no-anim)    NO_ANIM=1 ;;
            -h|--help)    usage; exit 0 ;;
            --)           shift; break ;;
            *) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
        esac
        shift
    done
    if (( $# > 0 )); then printf 'Unexpected argument: %s\n' "$1" >&2; usage >&2; exit 2; fi
    if (( DIAGNOSE_ONLY + RESTORE + PASTE + DISABLE_IME + EVDEV_ON + EVDEV_OFF > 1 )); then
        printf 'Choose only one of --diagnose, --restore, --paste, --disable-ime, --evdev-on, --evdev-off.\n' >&2; exit 2
    fi
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        printf 'Do not run this script as root or with sudo.\n' >&2
        exit 1
    fi
    command -v waydroid >/dev/null 2>&1 || { printf 'waydroid is not installed.\n' >&2; exit 1; }

    local mode="menu"
    if (( DIAGNOSE_ONLY )); then mode="diagnose"; MODE_DESCRIPTION="diagnose mode  ·  read-only"
    elif (( RESTORE )); then mode="restore"; MODE_DESCRIPTION="restore mode  ·  re-enable the on-screen keyboard"
    elif (( PASTE )); then mode="paste"; MODE_DESCRIPTION="paste mode  ·  host clipboard -> Android"
    elif (( EVDEV_ON )); then mode="evdev-on"; MODE_DESCRIPTION="evdev-on mode  ·  expose host keyboard to key mappers"
    elif (( EVDEV_OFF )); then mode="evdev-off"; MODE_DESCRIPTION="evdev-off mode  ·  remove keyboard bridge"
    elif (( DISABLE_IME )); then mode="disable-ime"; MODE_DESCRIPTION="disable-ime mode  ·  hide keyboard + extra soft IMEs"
    elif (( DRY_RUN )); then mode="dry-run"; MODE_DESCRIPTION="dry-run mode  ·  nothing will be changed"
    else MODE_DESCRIPTION="keyboard & clipboard integration"; fi
    TOTAL_STEPS=4

    setup_traps
    ui_init
    ui_play_banner_animation
    printf '\n'
    box_top "Waydroid Keyboard & Clipboard" "v${SCRIPT_VERSION}"
    box_row "${BOOT_OS:-Linux} · ${BOOT_DISPLAY:-No display} · ${MODE_DESCRIPTION}"
    box_bottom

    step_begin "Checking host session and shortcuts"
    diagnose_host

    step_begin "Checking guest input and clipboard"
    if (( ! DRY_RUN )); then acquire_root; fi
    diagnose_guest
    diagnose_clipboard

    local rc=0 pick=""
    case "$mode" in
        diagnose)
            step_begin "Summarizing"
            print_summary "diagnosed"
            return 0
            ;;
        dry-run)
            step_begin "Planning"
            print_plan
            step_begin "Summarizing"
            print_summary "dry-run"
            return 0
            ;;
        restore)
            step_begin "Restoring"
            run_restore || rc=$?
            ;;
        paste)
            step_begin "Pasting"
            run_paste || rc=$?
            ;;
        evdev-on)
            step_begin "Bridging keyboard"
            run_evdev_on || rc=$?
            ;;
        evdev-off)
            step_begin "Removing keyboard bridge"
            run_evdev_off || rc=$?
            ;;
        disable-ime)
            step_begin "Disabling extra soft IMEs"
            run_disable_ime || rc=$?
            ;;
        menu)
            step_begin "Applying"
            if (( ASSUME_YES )); then
                run_hide || rc=$?
            elif [[ ! -t 0 ]]; then
                log_warn "No interactive terminal: diagnostics only. Re-run with --yes to hide the on-screen keyboard."
                step_begin "Summarizing"
                print_summary "diagnosed"
                return 0
            else
                while true; do
                    pick="$(menu_choice)"
                    case "$pick" in
                        hide)     run_hide || rc=$?; [[ $rc -eq 0 ]] && break ;;
                        disable)  run_disable_ime || rc=$?; [[ $rc -eq 0 ]] && break ;;
                        restore)  run_restore || rc=$?; [[ $rc -eq 0 ]] && break ;;
                        paste)    run_paste || rc=$?; [[ $rc -eq 0 ]] && break ;;
                        diagnose) diagnose_guest; diagnose_clipboard ;;
                        evdev-on)  run_evdev_on || rc=$?; [[ $rc -eq 0 ]] && break ;;
                        evdev-off) run_evdev_off || rc=$?; [[ $rc -eq 0 ]] && break ;;
                        quit)     rc=2; break ;;
                    esac
                    rc=0
                done
            fi
            ;;
    esac

    step_begin "Summarizing"
    if (( rc == 2 )); then print_summary "nothing"; return 0; fi
    if (( rc != 0 )); then print_summary "failed"; exit 1; fi
    if (( CHANGED_IME || DISABLED_IMES )); then print_summary "applied"
    elif (( RESTORED_IME )); then print_summary "restored"
    elif (( PASTED_CHARS > 0 )); then print_summary "pasted"
    else print_summary "nothing"; fi
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
