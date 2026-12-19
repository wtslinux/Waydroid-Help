#!/usr/bin/env bash
#
# fix-waydroid-input.sh - physical keyboard, clipboard and mouse integration for a
# Waydroid session on a Wayland (or X11) host.
#
#   * Hide the Android on-screen keyboard while a hardware keyboard is used
#     (settings secure show_ime_with_hard_keyboard=0), with a backup of the
#     previous value and --restore to put it back.
#   * Diagnose Wayland seat/input forwarding, the persist.waydroid.* input
#     properties (reported only, never changed) and compositor-specific
#     shortcut limitations (GNOME, KDE, Sway, Hyprland).
#   * Mouse: diagnose dropped clicks/drags/camera rotation (host grabs, stray daemons, multi_windows,
#     fake_touch, guest input devices, adb touch probe) and opt in to --mouse-fix (backed up, --restore undoes it).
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
#        [--disable-ime] [--mouse-fix] [--mouse-app PKG] [--paste] [--evdev-on] [--evdev-off] [--yes] [--no-anim]
#

set -Eeuo pipefail

SCRIPT_NAME="fix-waydroid-input.sh"
SCRIPT_VERSION="1.0.0"
SYSTEM_TYPE=""
MODE_DESCRIPTION=""
MOUSE_CHANGED=0
MOUSE_RESTORED=0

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
BACKUP_ROOT="${WAYDROID_TOOLKIT_STATE_DIR:-${XDG_STATE_HOME:-${HOME:-/root}/.local/state}/waydroid-toolkit}/input-fix"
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

Physical keyboard, clipboard and mouse integration for Waydroid.

With no mode flag you get diagnostics and a menu: hide the on-screen keyboard,
restore it, or type the host clipboard into Android.

Options:
  --diagnose     Read-only report: session/seat, IME, input props, shortcut
                 notes per compositor, clipboard sync status
  --dry-run      Show exactly what would change; change nothing
  --disable-ime  Hide the on-screen keyboard AND disable extra soft IMEs (the default
                 IME is kept); for apps/games where the keyboard still pops up
  --restore      Undo everything from the backups (keyboard setting, disabled IMEs,
                 fake_touch / multi_windows from --mouse-fix)
  --evdev-on     Opt-in: expose the host keyboard as /dev/input/event* inside Waydroid so raw-evdev key mappers
                 (K2er ...) can see keys. Temporary: undone by --evdev-off or a container restart
  --evdev-off    Remove the bridged keyboard nodes again
  --mouse-fix    Fix dropped mouse clicks/drags in touch-only apps: release a toolkit keymapper grab, add the Play Store
                 (and --mouse-app PKG) to persist.waydroid.fake_touch, optionally turn multi_windows off. Backed up, undone
                 by --restore; props apply after a session restart. --diagnose already reports mouse findings + an adb probe
  --mouse-app PKG  Extra package to treat the mouse as touch for (with --mouse-fix)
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
    log_warn "Games (FPS/battle-royale titles in particular):"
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

# ---------------------------------------------------------------------------
# Mouse: click / drag / camera-rotation diagnostics and opt-in fixes
#
# Waydroid hands the host mouse to Android as a *pointer* (or, for packages listed in
# persist.waydroid.fake_touch, as a fake touch). Apps and games that only handle touch
# (many Play Store screens, camera-rotation drags) then drop button presses and drags,
# while the home screen (a pointer-aware launcher) works. Separately, a host-side
# exclusive grab (a key mapper, remapper daemon, a stale evdev bridge) steals the mouse.
# ---------------------------------------------------------------------------

MOUSE_STATE=""
MOUSE_FIX=0
MOUSE_APP=""
PLAY_STORE_PKG="com.android.vending"
ADB_SERIAL="${WAYDROID_ADB_SERIAL:-192.168.240.112:5555}"
KEYMAPPER_BIN="${WAYDROID_TOOLKIT_STATE_DIR:-${XDG_STATE_HOME:-${HOME:-/root}/.local/state}/waydroid-toolkit}/keymapper-rust/bin/waydroid-keymapper"
CONFLICT_DAEMONS=(waydroid-keymapper input-remapper-service input-remapper-reader-service kmonad keyd xremap antimicrox evsieve interception)
MOUSE_FINDINGS=()

mouse_finding() { MOUSE_FINDINGS+=("$1"); }

prop_get() { timeout 8 waydroid prop get "$1" 2>/dev/null | tr -d '\r' | head -n 1 || true; }

mouse_state_get() { awk -F= -v k="$1" '$1==k {sub(/^[^=]*=/, ""); print; exit}' "$MOUSE_STATE" 2>/dev/null || true; }

mouse_state_set() {
    local tmp="${MOUSE_STATE}.tmp"
    { grep -v "^${1}=" "$MOUSE_STATE" 2>/dev/null || true; printf '%s=%s\n' "$1" "$2"; } >"$tmp" && mv -f -- "$tmp" "$MOUSE_STATE"
}

valid_pkg() { [[ "$1" =~ ^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$ ]]; }

host_pointer_devices() {
    # prints "eventN<TAB>name" for every host device with a mouse handler
    awk '
        /^N: Name=/ { name=$0; sub(/^N: Name="/, "", name); sub(/"$/, "", name) }
        /^H: Handlers=/ { if ($0 ~ /mouse[0-9]+/) { for (i=1;i<=NF;i++) if ($i ~ /^event[0-9]+$/) { print $i "\t" name; break } } }
    ' "$PROC_INPUT_DEVICES" 2>/dev/null || true
}

keymapper_grab_active() {
    # 0 = the toolkit keymapper daemon is running with its keymap (exclusive grab) enabled
    [[ -x "$KEYMAPPER_BIN" ]] || return 1
    timeout 4 "$KEYMAPPER_BIN" ctl status 2>/dev/null | grep -Eq '"enabled":[[:space:]]*true'
}

mouse_adb_probe() {
    # Injects a harmless 1px corner tap + zero-length swipe through adb (the guest touch layer, bypassing the host).
    local rc=0 t0=0 t1=0
    if ! command -v adb >/dev/null 2>&1; then diag_line WARN "adb probe" "adb not installed; cannot separate guest touch layer from host translation"; return 0; fi
    timeout 8 adb connect "$ADB_SERIAL" >/dev/null 2>&1 || true
    if ! timeout 6 adb -s "$ADB_SERIAL" get-state >/dev/null 2>&1; then
        diag_line WARN "adb probe" "${ADB_SERIAL} not reachable (run setup-wireless-adb.sh --enable); guest-vs-host split not tested"
        return 0
    fi
    t0="$(date +%s%N)"
    timeout 8 adb -s "$ADB_SERIAL" shell input tap 1 1 >/dev/null 2>&1 || rc=$?
    timeout 8 adb -s "$ADB_SERIAL" shell input swipe 1 1 1 1 30 >/dev/null 2>&1 || rc=$(( rc | $? ))
    t1="$(date +%s%N)"
    if (( rc == 0 )); then
        diag_line PASS "adb touch probe" "tap + swipe accepted by the guest in $(( (t1 - t0) / 1000000 )) ms: the guest touch layer works"
        mouse_finding "adbok"
    else
        diag_line FAIL "adb touch probe" "the guest rejected injected touch (exit ${rc}): the problem is inside Android, not the host mouse"
        mouse_finding "adbfail"
    fi
}

diagnose_mouse() {
    log_step "Mouse (click, drag, camera rotation)"
    MOUSE_FINDINGS=()
    local d="" n=0 line="" v="" mw="" ft="" cap="" devs="" p="" found=""
    diag_line PASS "Host session" "${XDG_SESSION_TYPE:-unknown} / ${XDG_CURRENT_DESKTOP:-unknown desktop} (WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-unset})"
    log_info "  Pointer focus cannot be queried generically from a script: click once inside the Waydroid window, and in multi-window mode each app has its own host window."

    while IFS=$'\t' read -r d line; do
        [[ -n "$d" ]] || continue
        n=$(( n + 1 ))
        diag_line PASS "Host pointer" "/dev/input/${d}  ${line}"
    done < <(host_pointer_devices)
    if (( n == 0 )); then diag_line WARN "Host pointer" "no mouse found in ${PROC_INPUT_DEVICES}"; fi

    for p in "${CONFLICT_DAEMONS[@]}"; do
        if pgrep -x "$p" >/dev/null 2>&1; then found+="${p} "; fi
    done
    if [[ -n "$found" ]]; then
        diag_line WARN "Input daemons running" "${found}(these can grab or rewrite the mouse; stop them while testing)"
        mouse_finding "daemon"
    else
        diag_line PASS "Input daemons" "no known remapper/grab daemon running"
    fi
    if keymapper_grab_active; then
        diag_line FAIL "Toolkit keymapper" "keymap is ON: it holds an exclusive grab on keyboard+mouse (F12 or --mouse-fix releases it)"
        mouse_finding "grab"
    fi
    if [[ -s "$EVDEV_STATE" ]]; then
        diag_line WARN "evdev bridge" "host nodes bridged into Waydroid: $(tr '\n' ' ' <"$EVDEV_STATE")(--evdev-off removes them; a stale bridge can duplicate or steal input)"
        mouse_finding "bridge"
    fi
    log_info "  Exclusive grabs by other programs cannot be listed from userspace; if clicks still vanish, close mappers/remappers and retest."

    mw="$(prop_get persist.waydroid.multi_windows)"
    ft="$(prop_get persist.waydroid.fake_touch)"
    diag_line PASS "multi_windows" "${mw:-<unset: false>}"
    diag_line PASS "fake_touch" "${ft:-<unset>}"
    if [[ "$mw" == "true" ]]; then
        diag_line WARN "multi_windows" "true: floating windows are a known source of wrong pointer focus and dropped drags; test with it off"
        mouse_finding "multiwin"
    fi
    if [[ ",${ft}," != *",${PLAY_STORE_PKG},"* ]]; then
        diag_line WARN "Play Store pointer mode" "${PLAY_STORE_PKG} gets a plain pointer; touch-only screens drop right-click and drag (--mouse-fix adds it to fake_touch, undo with --restore)"
        mouse_finding "faketouch"
    fi

    if (( ! HAVE_ROOT )); then
        diag_line WARN "Guest input" "sudo not available: /dev/input and dumpsys checks skipped"
    else
        refresh_session_state
        if (( ! SESSION_RUNNING )); then
            diag_line WARN "Guest input" "no running session/container: guest checks skipped"
        else
            v="$(gsh 'ls /dev/input 2>/dev/null' | grep -Ec '^event[0-9]+$' || true)"
            diag_line PASS "Guest /dev/input" "${v:-0} event nodes"
            devs="$(gsh 'dumpsys input' | sed -n 's/^  Device -\{0,1\}[0-9]*: //p' | sort -u)"
            if [[ -n "$devs" ]]; then
                diag_line PASS "Android input devices" "$(tr '\n' ',' <<<"$devs")"
                if ! grep -Eqi 'mouse|pointer|touch' <<<"$devs"; then
                    diag_line WARN "Pointer/touch device" "Android lists no mouse, pointer or touch device; restart the session"
                    mouse_finding "nopointer"
                fi
            fi
            cap="$(gsh 'dumpsys input' | grep -i 'PointerCapture' | head -n 3 | tr -s ' ' | tr '\n' ';' || true)"
            if grep -Eqi 'true|enabled|requested' <<<"$cap"; then
                diag_line WARN "Pointer capture" "an app requested relative-mouse capture (${cap}); Waydroid delivers an absolute pointer, so camera rotation by mouse look cannot work there: use touch-drag mapping or a mapper"
                mouse_finding "capture"
            elif [[ -n "$cap" ]]; then
                diag_line PASS "Pointer capture" "not requested (${cap})"
            fi
        fi
    fi
    mouse_adb_probe

    if [[ " ${MOUSE_FINDINGS[*]:-} " == *" adbok "* && " ${MOUSE_FINDINGS[*]:-} " == *" faketouch "* ]]; then
        log_info "  Reading: the guest accepts touch, so a mouse failing only in touch-only apps points at the host pointer -> touch translation (fake_touch), not at Android."
    fi
    if (( ${#MOUSE_FINDINGS[@]} == 0 )); then log_ok "  No mouse problem detected by these checks."; fi
}

release_toolkit_grab() {
    keymapper_grab_active || return 0
    if (( DRY_RUN )); then printf '  [DRY-RUN] %s ctl panic (releases the exclusive grab and every touch)\n' "$KEYMAPPER_BIN"; return 0; fi
    if confirm "The toolkit keymapper holds an exclusive grab on your mouse. Switch it off now?"; then
        timeout 4 "$KEYMAPPER_BIN" ctl panic >/dev/null 2>&1 && log_ok "Keymap switched off; the mouse is released." || log_warn "Could not reach the daemon; press F12 or stop it."
    fi
}

run_mouse_fix() {
    local ft="" mw="" new="" want="" item="" prev_ft="" ft_now=""
    release_toolkit_grab
    refresh_session_state
    if (( ! SESSION_RUNNING )) && (( ! DRY_RUN )); then
        ensure_session || return 1
    fi
    ft="$(prop_get persist.waydroid.fake_touch)"
    mw="$(prop_get persist.waydroid.multi_windows)"
    want="$PLAY_STORE_PKG"
    [[ -n "$MOUSE_APP" ]] && want+=",${MOUSE_APP}"
    new="$ft"
    local IFS=,
    for item in $want; do
        [[ ",${new}," == *",${item},"* ]] || new="${new:+${new},}${item}"
    done
    unset IFS
    printf '  fake_touch: "%s" -> "%s"   (mouse clicks/drags are delivered as touch for these packages)\n' "$ft" "$new"
    [[ "$mw" == "true" ]] && printf '  multi_windows: true -> false (optional, asked separately)\n'
    printf '  Assumption: the property takes a comma-separated package list; the read-back below confirms what was stored.\n'
    if (( DRY_RUN )); then
        printf '  [DRY-RUN] back up current values to %s\n' "${BACKUP_ROOT}/mouse.env"
        printf '  [DRY-RUN] waydroid prop set persist.waydroid.fake_touch "%s"\n' "$new"
        [[ "$mw" == "true" ]] && printf '  [DRY-RUN] waydroid prop set persist.waydroid.multi_windows false (if you agree)\n'
        printf '  [DRY-RUN] then: waydroid session stop and reopen Waydroid for the props to apply\n'
        return 0
    fi
    if [[ "$new" != "$ft" ]]; then
        confirm "Apply the fake_touch list above? (backup is saved; undo with --restore)" || { log_warn "Declined."; return 2; }
        mkdir -p -- "$BACKUP_ROOT" || return 1
        MOUSE_STATE="${BACKUP_ROOT}/mouse.env"
        if [[ ! -f "$MOUSE_STATE" ]]; then
            { printf '# waydroid-toolkit mouse backup %s\n' "$(date +%Y%m%d-%H%M%S)"; printf 'fake_touch=%s\n' "$ft"; printf 'multi_windows=%s\n' "$mw"; } >"$MOUSE_STATE" || return 1
            printf 'Backup written: %s\n' "$MOUSE_STATE"
        else
            printf 'Keeping the earlier backup as the restore point: %s\n' "$MOUSE_STATE"
        fi
        LAST_BACKUP="$MOUSE_STATE"
        if ! timeout 15 waydroid prop set persist.waydroid.fake_touch "$new" >/dev/null 2>&1; then log_fail "waydroid prop set failed."; return 1; fi
        ft_now="$(prop_get persist.waydroid.fake_touch)"
        if [[ "$ft_now" == "$new" ]]; then log_ok "fake_touch is now: ${ft_now}"; MOUSE_CHANGED=1; else log_fail "Read-back mismatch: '${ft_now}'"; return 1; fi
    else
        log_info "fake_touch already contains the packages."
    fi
    if [[ "$mw" == "true" ]]; then
        if confirm "Also turn multi_windows off while you test? (undo with --restore)"; then
            mkdir -p -- "$BACKUP_ROOT"; MOUSE_STATE="${BACKUP_ROOT}/mouse.env"
            if [[ ! -f "$MOUSE_STATE" ]]; then { printf 'fake_touch=%s\n' "$ft"; printf 'multi_windows=%s\n' "$mw"; } >"$MOUSE_STATE"; fi
            timeout 15 waydroid prop set persist.waydroid.multi_windows false >/dev/null 2>&1 && { log_ok "multi_windows is now false"; MOUSE_CHANGED=1; } || log_warn "Could not set multi_windows."
        fi
    fi
    log_info "Props apply after a session restart: run 'waydroid session stop', then open Waydroid again. Do it on the home screen, not during a match."
    return 0
}

restore_mouse() {
    # Put persist.waydroid.fake_touch / multi_windows back from mouse.env.
    local prev_ft="" prev_mw=""
    MOUSE_STATE="${BACKUP_ROOT}/mouse.env"
    [[ -f "$MOUSE_STATE" ]] || return 3
    prev_ft="$(mouse_state_get fake_touch)"; prev_mw="$(mouse_state_get multi_windows)"
    printf 'Restoring mouse props from %s (fake_touch="%s", multi_windows="%s")\n' "$MOUSE_STATE" "$prev_ft" "$prev_mw"
    timeout 15 waydroid prop set persist.waydroid.fake_touch "$prev_ft" >/dev/null 2>&1 || { printf 'Could not restore fake_touch.\n'; return 1; }
    if [[ "$prev_mw" == "true" || "$prev_mw" == "false" ]]; then
        timeout 15 waydroid prop set persist.waydroid.multi_windows "$prev_mw" >/dev/null 2>&1 || { printf 'Could not restore multi_windows.\n'; return 1; }
    fi
    printf 'Read-back: fake_touch="%s" multi_windows="%s"\n' "$(prop_get persist.waydroid.fake_touch)" "$(prop_get persist.waydroid.multi_windows)"
    mv -f -- "$MOUSE_STATE" "${BACKUP_ROOT}/restored-mouse-$(date +%Y%m%d-%H%M%S).env" || true
    MOUSE_RESTORED=1
    return 0
}

print_plan() {
    log_info "Plan (nothing is changed in this mode):"
    log_info "  1. Back up the current values once to ${BACKUP_ROOT}/original.env (plus a timestamped copy)"
    log_info "  2. sudo waydroid shell -- settings put secure show_ime_with_hard_keyboard 0, then read the value back"
    log_info "  3. --disable-ime: sudo waydroid shell -- ime disable <id> for every enabled soft IME except default_input_method"
    log_info "  4. --restore re-applies the backed-up value (or deletes the key if it was unset) and runs ime enable for IMEs disabled here."
    log_info "  --mouse-fix: backup fake_touch/multi_windows to ${BACKUP_ROOT}/mouse.env, add ${PLAY_STORE_PKG}${MOUSE_APP:+,${MOUSE_APP}} to persist.waydroid.fake_touch, optionally multi_windows=false, release a toolkit keymapper grab. --restore reverts."
    log_info "  persist.waydroid.* props (other than the --mouse-fix ones), default_input_method, waydroid-net.sh, LXC_USE_NFT and /var/lib/waydroid/images/ are not touched."
    log_info "  --paste: sudo waydroid shell -- input text '<host clipboard>' (ASCII only, max ${PASTE_MAX_CHARS} chars)."
}
menu_choice() {
    # Prints one of: hide disable restore paste diagnose evdev-on evdev-off mouse-fix quit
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
            printf '  [8] Fix mouse clicks/drags (Play Store, games)\n'
            printf '  [0] Done\n'
        } >&2
        read -r -p "  Select an option [0-8]: " reply || { echo quit; return 0; }
        case "$reply" in
            1) echo hide; return 0 ;;
            2) echo disable; return 0 ;;
            3) echo restore; return 0 ;;
            4) echo paste; return 0 ;;
            5) echo diagnose; return 0 ;;
            6) echo evdev-on; return 0 ;;
            7) echo evdev-off; return 0 ;;
            8) echo mouse-fix; return 0 ;;
            0|q|Q) echo quit; return 0 ;;
            *) printf "  Invalid selection: '%s'. Please enter a number from 0 to 8.\n" "$reply" >&2 ;;
        esac
    done
}

print_summary() {
    # $1 = diagnosed|dry-run|applied|restored|pasted|mouse|nothing|failed
    press_enter_to_continue "Press Enter to view summary..."
    printf '\n'
    box_top "Keyboard, Clipboard & Mouse Summary" "v${SCRIPT_VERSION}"
    case "$1" in
        diagnosed) box_status_row "✔" "$C_GREEN" "Diagnosis complete: nothing was changed." ;;
        dry-run)   box_status_row "✔" "$C_GREEN" "Dry run complete: nothing was changed." ;;
        applied)   box_status_row "✔" "$C_GREEN" "Keyboard settings applied and verified by read-back." ;;
        restored)  box_status_row "✔" "$C_GREEN" "On-screen keyboard setting restored from backup." ;;
        mouse)     box_status_row "✔" "$C_GREEN" "Mouse props updated; restart the Waydroid session to apply them." ;;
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
    box_row "Mouse:    ./scripts/${SCRIPT_NAME} --diagnose  |  --mouse-fix"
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
    local kb=0 ms=0 rc=0
    [[ -f "${BACKUP_ROOT}/original.env" ]] && kb=1
    [[ -f "${BACKUP_ROOT}/mouse.env" ]] && ms=1
    if (( ! kb && ! ms )); then log_info "No backups in ${BACKUP_ROOT}; nothing to restore."; return 2; fi
    need_guest || return 1
    confirm "Restore keyboard/IME and mouse settings from the latest backups?" || { log_warn "Declined."; return 2; }
    if (( kb )); then run_with_spinner "Restoring show_ime_with_hard_keyboard" restore_virtual_keyboard || rc=1; fi
    if (( ms )); then run_with_spinner "Restoring mouse props" restore_mouse || rc=1; fi
    return "$rc"
}

run_mouse() {
    run_mouse_fix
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
            --mouse-fix)  MOUSE_FIX=1 ;;
            --mouse-app)  (( $# >= 2 )) || { printf 'Option --mouse-app requires a package name.\n' >&2; exit 2; }
                          MOUSE_APP="$2"; shift ;;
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
    if (( DIAGNOSE_ONLY + RESTORE + PASTE + DISABLE_IME + EVDEV_ON + EVDEV_OFF + MOUSE_FIX > 1 )); then
        printf 'Choose only one of --diagnose, --restore, --paste, --disable-ime, --evdev-on, --evdev-off, --mouse-fix.\n' >&2; exit 2
    fi
    if [[ -n "$MOUSE_APP" ]] && ! valid_pkg "$MOUSE_APP"; then printf "Invalid package name '%s'.\n" "$MOUSE_APP" >&2; exit 2; fi
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        printf 'Do not run this script as root or with sudo.\n' >&2
        exit 1
    fi
    command -v waydroid >/dev/null 2>&1 || { printf 'waydroid is not installed.\n' >&2; exit 1; }
    # Earlier versions kept state in .../input; carry it over once (the old copy is left in place).
    local old_state="${BACKUP_ROOT%/input-fix}/input"
    if (( ! DRY_RUN && ! DIAGNOSE_ONLY )) && [[ -d "$old_state" && ! -e "$BACKUP_ROOT" ]]; then cp -a -- "$old_state" "$BACKUP_ROOT" 2>/dev/null || true; fi

    local mode="menu"
    if (( DIAGNOSE_ONLY )); then mode="diagnose"; MODE_DESCRIPTION="diagnose mode  ·  read-only"
    elif (( RESTORE )); then mode="restore"; MODE_DESCRIPTION="restore mode  ·  re-enable the on-screen keyboard"
    elif (( PASTE )); then mode="paste"; MODE_DESCRIPTION="paste mode  ·  host clipboard -> Android"
    elif (( EVDEV_ON )); then mode="evdev-on"; MODE_DESCRIPTION="evdev-on mode  ·  expose host keyboard to key mappers"
    elif (( EVDEV_OFF )); then mode="evdev-off"; MODE_DESCRIPTION="evdev-off mode  ·  remove keyboard bridge"
    elif (( DISABLE_IME )); then mode="disable-ime"; MODE_DESCRIPTION="disable-ime mode  ·  hide keyboard + extra soft IMEs"
    elif (( MOUSE_FIX )); then mode="mouse-fix"; MODE_DESCRIPTION="mouse-fix mode  ·  fake_touch for touch-only apps"; (( DRY_RUN )) && MODE_DESCRIPTION+="  ·  dry run"
    elif (( DRY_RUN )); then mode="dry-run"; MODE_DESCRIPTION="dry-run mode  ·  nothing will be changed"
    else MODE_DESCRIPTION="keyboard, clipboard & mouse integration"; fi
    TOTAL_STEPS=4

    setup_traps
    ui_init
    ui_play_banner_animation
    printf '\n'
    box_top "Waydroid Keyboard, Clipboard & Mouse" "v${SCRIPT_VERSION}"
    box_row "${BOOT_OS:-Linux} · ${BOOT_DISPLAY:-No display} · ${MODE_DESCRIPTION}"
    box_bottom

    step_begin "Checking host session and shortcuts"
    diagnose_host

    step_begin "Checking guest input and clipboard"
    if (( ! DRY_RUN )); then acquire_root; fi
    diagnose_guest
    diagnose_clipboard
    diagnose_mouse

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
        mouse-fix)
            step_begin "Fixing mouse"
            run_mouse || rc=$?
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
                        diagnose) diagnose_guest; diagnose_clipboard; diagnose_mouse ;;
                        mouse-fix) run_mouse || rc=$?; [[ $rc -eq 0 ]] && break ;;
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
    if (( DRY_RUN )); then print_summary "dry-run"; return 0; fi
    if (( CHANGED_IME || DISABLED_IMES )); then print_summary "applied"
    elif (( MOUSE_CHANGED )); then print_summary "mouse"
    elif (( RESTORED_IME || MOUSE_RESTORED )); then print_summary "restored"
    elif (( PASTED_CHARS > 0 )); then print_summary "pasted"
    else print_summary "nothing"; fi
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
