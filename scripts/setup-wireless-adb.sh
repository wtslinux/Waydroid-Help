#!/usr/bin/env bash
#
# setup-wireless-adb.sh - TCP ADB for Waydroid plus an ADB permission manager.
#
# 1. TCP ADB activation (classic `adb connect`, NOT Android's "Wireless
#    debugging" pairing): reads Waydroid's IP, backs up and sets
#    persist.adb.tcp.port / service.adb.tcp.port = 5555 through
#    `sudo waydroid shell`, restarts adbd and runs `adb connect <ip>:5555`.
#      Honest limit: AOSP's Developer Options -> Wireless debugging pairing UI
#      (and Developer Options screens that render blank/black) is part of the
#      Android image/graphics stack on Waydroid. No host shell script can patch
#      that; this script avoids it entirely by using plain TCP adb.
# 2. App permission manager: lists installed apps, parses `dumpsys package`
#    to show requested vs missing permissions (highlighting WRITE_SECURE_SETTINGS,
#    DUMP, PACKAGE_USAGE_STATS, SYSTEM_ALERT_WINDOW ...), separates what
#    `pm grant` can grant from what it cannot (appops / signature), and runs
#    `pm grant` only after an explicit confirmation.
# 3. Grants are logged outside the repo (grants-<pkg>.log); --verify-persist
#    re-checks port 5555 and the logged grants after a reboot and offers a
#    re-grant only for what is missing. Appops/special access and image wipes
#    may still need manual attention.
#
# State: ~/.local/state/waydroid-toolkit/adb/{props.prev,history.log,grants-<pkg>.log}
#
# Usage: ./scripts/setup-wireless-adb.sh [--diagnose] [--enable] [--apps]
#        [--app PKG] [--verify-persist] [--restore] [--dry-run] [--yes] [--no-anim]
#

set -Eeuo pipefail

SCRIPT_NAME="setup-wireless-adb.sh"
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

SUDO_REASON="run commands inside the Waydroid container (waydroid shell)"

ADB_PORT=5555
STATE_DIR="${WAYDROID_TOOLKIT_STATE_DIR:-${XDG_STATE_HOME:-${HOME:-/root}/.local/state}/waydroid-toolkit}/adb"
PREV_FILE="${STATE_DIR}/props.prev"
HISTORY_FILE="${STATE_DIR}/history.log"

ACTION=""            # menu|diagnose|enable|apps|app|verify|restore
APP_PKG=""
DRY_RUN=0
ASSUME_YES=0
NO_ANIM="${NO_ANIM:-0}"
UI_NO_ALT_SCREEN=1

HAVE_ROOT=0
WAYDROID_IP=""
SERIAL=""
SUMMARY_NOTE=""
LAST_PKG=""
PKG_FOR_HINT=""

# Permission knowledge (short names, without android.permission.)
HIGHLIGHT_PERMS=" WRITE_SECURE_SETTINGS DUMP PACKAGE_USAGE_STATS SYSTEM_ALERT_WINDOW READ_LOGS "
# Development-flag permissions: `pm grant` normally works.
DEV_PERMS=" WRITE_SECURE_SETTINGS DUMP READ_LOGS PACKAGE_USAGE_STATS CHANGE_CONFIGURATION SET_ANIMATION_SCALE "
# App-op / special-access permissions: `pm grant` cannot grant them.
APPOP_PERMS=" SYSTEM_ALERT_WINDOW WRITE_SETTINGS REQUEST_INSTALL_PACKAGES MANAGE_EXTERNAL_STORAGE SCHEDULE_EXACT_ALARM USE_FULL_SCREEN_INTENT "

usage() {
    cat <<EOF
${C_BOLD:-}Usage:${C_RESET:-} ./scripts/${SCRIPT_NAME} [OPTIONS]

TCP ADB for Waydroid (adb connect <ip>:${ADB_PORT}) and an ADB permission manager.
No option: interactive menu.

Options:
  --diagnose         Report Waydroid IP, adb props, adb connection, saved grants; change nothing
  --enable           Back up and set persist/service.adb.tcp.port=${ADB_PORT}, restart adbd, adb connect
  --apps             List installed third-party apps
  --app PKG          Inspect PKG's permissions and (after confirmation) pm grant the grantable ones
  --shizuku          Preset: detect Shizuku, verify TCP ADB, run its start script, report if manual launch is needed
  --verify-persist   After a reboot: check ${ADB_PORT}, reconnect adb, re-check logged grants, offer re-grant
  --restore          Put back the saved previous adb port properties and disconnect
  --dry-run          Show what would happen; change nothing
  --yes, -y          Auto-confirm prompts (never auto-selects permissions to grant)
  --no-anim          Static UI
  -h, --help         Show this help and exit

Wireless Debugging (Developer Options pairing UI) cannot be fixed by a shell
script on Waydroid; this tool uses classic TCP adb instead.
State: ${STATE_DIR}
Exit codes: 0 success, 1 failure, 2 usage error, 130 interrupted.
EOF
}

diag_line() { printf '  %s %s: %s\n' "$(badge_styled "$1")" "$2" "$3"; }

# ---------------------------------------------------------------------------
# Waydroid / adb helpers
# ---------------------------------------------------------------------------

status_field() {
    timeout 8 waydroid status 2>/dev/null | awk -F: -v k="$1" '$1==k {sub(/^[^:]*:[ \t]*/, ""); print; exit}' || true
}

container_running() { [[ "$(status_field Container)" == RUNNING ]]; }

root_ok() { sudo -n true 2>/dev/null; }

acquire_root() {
    # Never exits: lib/ui.sh's ensure_sudo calls `exit 1` on a cancelled/failed password
    # prompt (pressing Enter at it killed the whole menu). Root is optional for the
    # adb-only flows; only property changes need it.
    HAVE_ROOT=0
    command -v sudo >/dev/null 2>&1 || return 0
    if root_ok; then HAVE_ROOT=1; return 0; fi
    if [[ -t 0 && -t 1 ]]; then
        log_info "sudo is needed for this step (Enter at the password prompt cancels it)."
        if sudo -v; then HAVE_ROOT=1; else log_warn "sudo was not granted; continuing without root."; fi
    fi
    return 0
}

gsh() { sudo timeout 25 waydroid shell -- sh -c "$1" 2>&1 | tr -d '\r' || true; }

detect_ip() {
    WAYDROID_IP="$(status_field 'IP address' | tr -d '[:space:]')"
    [[ "$WAYDROID_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || WAYDROID_IP=""
    if [[ -z "$WAYDROID_IP" ]] && (( HAVE_ROOT )); then
        WAYDROID_IP="$(gsh "ip -4 addr show eth0 2>/dev/null | sed -n 's/.*inet \\([0-9.]*\\)\\/.*/\\1/p' | head -n 1" | tr -d '[:space:]')"
        [[ "$WAYDROID_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || WAYDROID_IP=""
    fi
    SERIAL="${WAYDROID_IP:+${WAYDROID_IP}:${ADB_PORT}}"
    [[ -n "$WAYDROID_IP" ]]
}

adbs() { timeout 40 adb -s "$SERIAL" "$@" 2>&1 | tr -d '\r' || true; }
# Data-only variant: stderr (e.g. "error: device offline") must never be parsed as data.
adbq() { timeout 40 adb -s "$SERIAL" "$@" 2>/dev/null | tr -d '\r' || true; }

adb_state() {
    # prints device|unauthorized|offline|none
    local line=""
    line="$(timeout 10 adb devices 2>/dev/null | tr -d '\r' | awk -v s="$SERIAL" '$1==s {print $2; exit}' || true)"
    printf '%s' "${line:-none}"
}

port_open() {
    # Pure-bash TCP probe of ip:5555.
    [[ -n "$WAYDROID_IP" ]] || return 1
    timeout 3 bash -c "exec 3<>/dev/tcp/${WAYDROID_IP}/${ADB_PORT}" 2>/dev/null
}

get_gprop() {
    # getprop works for the adb shell user; fall back to waydroid shell when root is available.
    local v=""
    if [[ -n "$SERIAL" && "$(adb_state)" == device ]]; then
        v="$(adbq shell getprop "$1" | head -n 1 | tr -d '[:space:]')"
        printf '%s' "$v"; return 0
    fi
    if (( HAVE_ROOT )); then gsh "getprop $1" | head -n 1 | tr -d '[:space:]'; fi
}

adbd_state() {
    # init.svc.adbd can say "stopping" while adbd is alive (seen on Waydroid): trust the process list too.
    local svc="" n=""
    svc="$(get_gprop init.svc.adbd)"
    if [[ -n "$SERIAL" && "$(adb_state)" == device ]]; then
        n="$(adbq shell "ps -A 2>/dev/null | grep -c '[a]dbd'" | head -n 1 | tr -d '[:space:]')"
        [[ "${n:-0}" =~ ^[1-9][0-9]*$ ]] && { printf 'running'; return 0; }
    fi
    printf '%s' "${svc:-unknown}"
}
adbd_running() { [[ "$(adbd_state)" == running ]]; }

connect_adb() {
    command -v adb >/dev/null 2>&1 || { printf 'adb is not installed (sudo apt install adb).\n'; return 1; }
    [[ -n "$SERIAL" ]] || return 1
    local out="" i=0 st=""
    timeout 10 adb start-server >/dev/null 2>&1 || true
    st="$(adb_state)"
    if [[ "$st" == offline || "$st" == unauthorized ]]; then
        # Dead/stale target: drop it and connect afresh.
        timeout 8 adb disconnect "$SERIAL" >/dev/null 2>&1 || true
    fi
    if [[ "$(adb_state)" != device ]]; then
        out="$(timeout 15 adb connect "$SERIAL" 2>&1 | tr -d '\r' || true)"
        [[ -z "$out" ]] || printf '%s\n' "$out"
    fi
    while (( i < 12 )); do
        st="$(adb_state)"
        [[ "$st" == device ]] && return 0
        [[ "$st" == unauthorized ]] && break
        sleep 1; i=$(( i + 1 ))
    done
    st="$(adb_state)"
    case "$st" in
        device) return 0 ;;
        unauthorized) printf 'adb shows "unauthorized": accept the "Allow USB debugging?" prompt inside Waydroid (tick Always allow), then retry.\n' ;;
        offline) printf 'adb target %s is offline: run Enable TCP ADB again (or: adb disconnect %s).\n' "$SERIAL" "$SERIAL" ;;
        *) printf 'Could not connect to %s (port closed? run Enable TCP ADB).\n' "$SERIAL" ;;
    esac
    return 1
}

ensure_adb() {
    # Make sure SERIAL points at a live adb target; no root needed.
    detect_ip || { printf 'Waydroid IP not found (is the container running?).\n'; return 1; }
    [[ "$(adb_state)" == device ]] && return 0
    connect_adb
}

# ---------------------------------------------------------------------------
# TCP ADB enable / restore
# ---------------------------------------------------------------------------

save_previous_props() {
    # Keep the ORIGINAL values: do not overwrite them with our own 5555.
    local p="" s=""
    mkdir -p -- "$STATE_DIR" || return 1
    p="$(get_gprop persist.adb.tcp.port)"; s="$(get_gprop service.adb.tcp.port)"
    printf '%s %s persist=%s service=%s\n' "$(date +%Y%m%d-%H%M%S)" "before" "$p" "$s" >>"$HISTORY_FILE" || true
    if [[ -f "$PREV_FILE" ]] && [[ "$p" == "$ADB_PORT" || "$s" == "$ADB_PORT" ]]; then
        return 0
    fi
    printf 'persist.adb.tcp.port=%s\nservice.adb.tcp.port=%s\n' "$p" "$s" >"${PREV_FILE}.new" || return 1
    mv -- "${PREV_FILE}.new" "$PREV_FILE"
}

apply_props() {
    # apply_props <persist> <service>; restarts adbd.
    gsh "setprop persist.adb.tcp.port '$1'; setprop service.adb.tcp.port '$2'; setprop ctl.restart adbd" >/dev/null
    sleep 3
}

cmd_enable() {
    container_running || { printf 'The Waydroid container is not running (waydroid session start, or run repair-waydroid.sh).\n'; return 1; }
    detect_ip || { printf 'Could not detect the Waydroid IP address.\n'; return 1; }
    printf 'Waydroid IP: %s\n' "$WAYDROID_IP"
    if (( DRY_RUN )); then
        printf '[DRY-RUN] would save current adb port props to %s, set persist.adb.tcp.port=%s and service.adb.tcp.port=%s (needs sudo), restart adbd, then: adb connect %s\n' "$PREV_FILE" "$ADB_PORT" "$ADB_PORT" "$SERIAL"
        return 0
    fi
    acquire_root
    (( HAVE_ROOT )) || { printf 'Changing the adb port needs sudo (waydroid shell); nothing was changed.\n'; return 1; }
    save_previous_props || { printf 'Could not save previous props; nothing changed.\n'; return 1; }
    printf 'Saved previous values to %s\n' "$PREV_FILE"
    apply_props "$ADB_PORT" "$ADB_PORT"
    if ! adbd_running; then
        printf 'adbd is not running after the restart; rolling back.\n'
        restore_props || true
        return 1
    fi
    if ! port_open; then
        printf 'Port %s is not reachable at %s yet; retrying once...\n' "$ADB_PORT" "$WAYDROID_IP"
        sleep 4
        port_open || { printf 'Port %s still closed; rolling back.\n' "$ADB_PORT"; restore_props || true; return 1; }
    fi
    command -v adb >/dev/null 2>&1 || { printf 'Port is open, but adb is not installed on the host (sudo apt install adb).\n'; return 1; }
    connect_adb || return 1
    printf 'Connected: %s\n' "$SERIAL"
    return 0
}

restore_props() {
    local p="" s="" line=""
    [[ -f "$PREV_FILE" ]] || { printf 'No saved previous values in %s.\n' "$PREV_FILE"; return 1; }
    while IFS= read -r line; do
        case "$line" in
            persist.adb.tcp.port=*) p="${line#*=}" ;;
            service.adb.tcp.port=*) s="${line#*=}" ;;
        esac
    done <"$PREV_FILE"
    [[ "$p" =~ ^[0-9]*$ && "$s" =~ ^[0-9]*$ ]] || { printf 'Saved values look invalid; refusing.\n'; return 1; }
    printf 'Restoring persist.adb.tcp.port=%s service.adb.tcp.port=%s\n' "${p:-<empty>}" "${s:-<empty>}"
    if (( DRY_RUN )); then printf '[DRY-RUN] would restore and restart adbd (needs sudo).\n'; return 0; fi
    acquire_root
    (( HAVE_ROOT )) || { printf 'Restoring the adb props needs sudo; nothing was changed.\n'; return 1; }
    container_running || { printf 'The container is not running; cannot change properties now.\n'; return 1; }
    detect_ip || true
    apply_props "$p" "$s"
    command -v adb >/dev/null 2>&1 && [[ -n "$SERIAL" ]] && timeout 8 adb disconnect "$SERIAL" >/dev/null 2>&1 || true
    printf 'adb props restored and adbd restarted.\n'
}

# ---------------------------------------------------------------------------
# Permission inspection
# ---------------------------------------------------------------------------

declare -a P_REQ=() P_GRANTED=()
declare -A P_STATE=()      # perm -> granted|denied|unknown
declare -A P_SECTION=()    # perm -> runtime|install|none
declare -a G_RUNTIME=() G_DEV=() X_APPOP=() X_SIG=() OK_GRANTED=()

sanitize_input() {
    # Strip CR/control chars and whitespace, cap length: keeps odd pastes out of case/regex tests.
    local v="${1:-}"
    v="${v//$'\r'/}"
    v="$(printf '%s' "$v" | tr -d '[:cntrl:][:space:]')"
    printf '%s' "${v:0:80}"
}

valid_pkg() { [[ "${1:-}" =~ ^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$ ]]; }

installed_packages() {
    # Third-party package names, one per line, CRLF/blank/garbage lines removed.
    adbq shell pm list packages -3 | sed 's/^package://' | tr -d '\r' | { grep -E '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$' || true; } | sort -u
}

package_installed() {
    # package_installed <pkg>: exact match against the full package list.
    adbq shell pm list packages "$1" | tr -d '\r' | grep -qx "package:$1"
}

short_name() { printf '%s' "${1##*.}"; }
in_list()    { [[ "$2" == *" $1 "* ]]; }

parse_package() {
    # parse_package <pkg>: fills P_REQ / P_STATE / P_SECTION from dumpsys package.
    local pkg="$1" dump="" kind="" perm="" val=""
    P_REQ=(); P_STATE=(); P_SECTION=()
    dump="$(adbq shell dumpsys package "$pkg")"
    grep -q "Package \[${pkg}\]" <<<"$dump" || return 1
    while IFS='|' read -r kind perm val; do
        [[ -n "$perm" ]] || continue
        case "$kind" in
            REQ) P_REQ+=("$perm") ;;
            INST|RT)
                P_SECTION[$perm]="$([[ $kind == RT ]] && echo runtime || echo install)"
                [[ "$val" == true ]] && P_STATE[$perm]=granted || P_STATE[$perm]=denied ;;
        esac
    done < <(awk '
        function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
        {
            line = $0; t = trim(line)
            if (t ~ /^requested permissions:$/) { sec = "REQ"; next }
            if (t ~ /^install permissions:$/)   { sec = "INST"; next }
            if (t ~ /^runtime permissions:$/)   { sec = "RT"; next }
            if (sec != "") {
                if (t ~ /^[A-Za-z0-9_.]+\.[A-Za-z0-9_.]+(:|$)/) {
                    perm = t; sub(/:.*/, "", perm)
                    val = ""
                    if (sec != "REQ") { if (t ~ /granted=true/) val = "true"; else val = "false" }
                    print sec "|" perm "|" val
                } else if (t != "") { sec = "" }
            }
        }' <<<"$dump")
    return 0
}

classify_package() {
    G_RUNTIME=(); G_DEV=(); X_APPOP=(); X_SIG=(); OK_GRANTED=()
    local perm="" sn="" st="" sec=""
    declare -A seen=()
    for perm in "${P_REQ[@]}"; do
        [[ -n "${seen[$perm]:-}" ]] && continue
        seen[$perm]=1
        sn="$(short_name "$perm")"
        st="${P_STATE[$perm]:-unknown}"
        sec="${P_SECTION[$perm]:-none}"
        if [[ "$st" == granted ]]; then OK_GRANTED+=("$perm"); continue; fi
        if in_list "$sn" "$APPOP_PERMS"; then X_APPOP+=("$perm")
        elif [[ "$sec" == runtime ]]; then G_RUNTIME+=("$perm")
        elif in_list "$sn" "$DEV_PERMS"; then G_DEV+=("$perm")
        else X_SIG+=("$perm"); fi
    done
}

mark() { if in_list "$(short_name "$1")" "$HIGHLIGHT_PERMS"; then printf '%s %s' "★" "$1"; else printf '  %s' "$1"; fi; }

appop_state() {
    # appop_state <pkg> <perm> -> allow|ignore|deny|default|unknown
    local op="" out=""
    op="$(short_name "$2")"
    out="$(adbq shell appops get "$1" "$op" | head -n 1)"
    if [[ "$out" =~ :[[:space:]]*([a-z_]+) ]]; then printf '%s' "${BASH_REMATCH[1]}"; else printf 'unknown'; fi
}

print_package_report() {
    local pkg="$1" p=""
    printf '\n  Package: %s\n' "$pkg"
    printf '  Requested: %d   already granted: %d   missing: %d   (★ = ADB/privileged-relevant)\n' \
        "${#P_REQ[@]}" "${#OK_GRANTED[@]}" "$(( ${#G_RUNTIME[@]} + ${#G_DEV[@]} + ${#X_APPOP[@]} + ${#X_SIG[@]} ))"
    if (( ${#OK_GRANTED[@]} > 0 )); then
        local hl=0
        for p in "${OK_GRANTED[@]}"; do in_list "$(short_name "$p")" "$HIGHLIGHT_PERMS" && hl=$(( hl + 1 )); done
        if (( hl > 0 )); then
            printf '  %s Already granted (ADB/privileged-relevant ones):\n' "$(badge_styled PASS)"
            for p in "${OK_GRANTED[@]}"; do in_list "$(short_name "$p")" "$HIGHLIGHT_PERMS" && printf '      %s\n' "$(mark "$p")"; done
        else
            printf '  %s %d permission(s) already granted (none of the ADB/privileged ones).\n' "$(badge_styled PASS)" "${#OK_GRANTED[@]}"
        fi
    fi
    printf '  %s Grantable with `pm grant` (runtime + development permissions):\n' "$(badge_styled PASS)"
    (( ${#G_RUNTIME[@]} + ${#G_DEV[@]} > 0 )) || printf '      (none)\n'
    for p in "${G_RUNTIME[@]}" "${G_DEV[@]}"; do [[ -n "$p" ]] && printf '      %s\n' "$(mark "$p")"; done
    printf '  %s CANNOT be granted with `pm grant` (special access / app-ops; shown with current app-op state):\n' "$(badge_styled WARN)"
    (( ${#X_APPOP[@]} > 0 )) || printf '      (none)\n'
    for p in "${X_APPOP[@]}"; do
        [[ -n "$p" ]] && printf '      %s   app-op now: %s\n' "$(mark "$p")" "$(appop_state "$PKG_FOR_HINT" "$p")"
    done
    printf '  %s not grantable (signature/privileged, or not defined on this Android version; nothing to do):\n' "$(badge_styled WARN)"
    (( ${#X_SIG[@]} > 0 )) || printf '      (none)\n'
    for p in "${X_SIG[@]}"; do [[ -n "$p" ]] && printf '      %s\n' "$(mark "$p")"; done
    if in_list PACKAGE_USAGE_STATS "$(printf ' %s ' "$(for p in "${G_DEV[@]}"; do short_name "$p"; done | tr '\n' ' ')")"; then
        printf '  Note: PACKAGE_USAGE_STATS may also need: appops set %s GET_USAGE_STATS allow (usage-access toggle).\n' "$PKG_FOR_HINT"
    fi
}

# ---------------------------------------------------------------------------
# Grant logging and apply
# ---------------------------------------------------------------------------

grants_log() { printf '%s/grants-%s.log' "$STATE_DIR" "$1"; }

log_grant() {
    # log_grant <pkg> <GRANTED|FAILED> <perm> <note>
    mkdir -p -- "$STATE_DIR" || return 1
    printf '%s\t%s\t%s\t%s\n' "$(date +%Y-%m-%dT%H:%M:%S)" "$2" "$3" "${4:-}" >>"$(grants_log "$1")"
}

do_grant() {
    # do_grant <pkg> <perm>; returns 0 on success.
    local out=""
    out="$(adbs shell pm grant "$1" "$2")"
    if [[ -z "$out" ]] || ! grep -q -i -E 'exception|error|not allowed|unknown permission|denied|not a changeable|requested' <<<"$out"; then
        log_grant "$1" GRANTED "$2" "pm grant ok"
        return 0
    fi
    log_grant "$1" FAILED "$2" "$(head -n 1 <<<"$out" | cut -c1-120)"
    printf '      %s: %s\n' "$2" "$(head -n 1 <<<"$out" | cut -c1-110)"
    return 1
}

select_grants() {
    # Prints chosen permissions (one per line) from the grantable set.
    local -a opts=("${G_RUNTIME[@]}" "${G_DEV[@]}")
    local pick="" i=0 tok="" n=0
    local -a chosen=()
    (( ${#opts[@]} > 0 )) || return 0
    while true; do
        printf '\n  Select permissions to grant:\n' >&2
        for i in "${!opts[@]}"; do printf '    [%d] %s\n' "$(( i + 1 ))" "$(mark "${opts[$i]}")" >&2; done
        printf '    [a] all grantable   [0] cancel\n' >&2
        read -r -p "  Choice (e.g. 1,3 or a): " pick || { printf '\n' >&2; return 0; }
        pick="$(sanitize_input "$pick")"
        chosen=()
        if [[ "$pick" == 0 || "$pick" == q ]]; then return 0; fi
        if [[ "$pick" == a || "$pick" == A ]]; then chosen=("${opts[@]}")
        else
            local ok=1
            IFS=',' read -r -a toks <<<"$pick"
            for tok in "${toks[@]}"; do
                if [[ "$tok" =~ ^[0-9]+$ ]] && (( tok >= 1 && tok <= ${#opts[@]} )); then chosen+=("${opts[tok-1]}")
                else ok=0; fi
            done
            (( ok && ${#chosen[@]} > 0 )) || { printf "  Invalid selection '%s'. Use numbers from the list, a, or 0.\n" "$pick" >&2; continue; }
        fi
        printf '%s\n' "${chosen[@]}"
        return 0
    done
}

grant_flow() {
    # Interactive pm grant for the grantable set. rc: 0 ok/nothing, 1 failures, 2 cancelled.
    local pkg="$1" p="" chosen="" ok=0 fail=0
    local -a picks=()
    (( ${#G_RUNTIME[@]} + ${#G_DEV[@]} > 0 )) || { printf '\n  Nothing grantable with pm grant is missing.\n'; return 0; }
    if (( DRY_RUN )); then printf '\n[DRY-RUN] would offer to run: adb shell pm grant %s <permission> for the grantable set above.\n' "$pkg"; return 0; fi
    if [[ ! -t 0 ]]; then printf '\n  Granting needs an interactive selection (nothing is auto-granted).\n'; return 0; fi
    chosen="$(select_grants)" || chosen=""
    [[ -n "$chosen" ]] || { printf '  Cancelled; nothing granted.\n'; return 2; }
    mapfile -t picks <<<"$chosen"
    printf '\n  About to run, for %s:\n' "$pkg"
    for p in "${picks[@]}"; do printf '    adb shell pm grant %s %s\n' "$pkg" "$p"; done
    confirm "Apply these ${#picks[@]} grant(s)?" || return 2
    for p in "${picks[@]}"; do
        if do_grant "$pkg" "$p"; then ok=$(( ok + 1 )); printf '    granted %s\n' "$p"; else fail=$(( fail + 1 )); fi
    done
    printf '  Granted %d, failed %d. Log: %s\n' "$ok" "$fail" "$(grants_log "$pkg")"
    SUMMARY_NOTE="${ok} permission(s) granted for ${pkg}"
    (( fail == 0 ))
}

appop_flow() {
    # Offer `appops set <pkg> <OP> allow` for special-access permissions that are not yet allowed.
    local pkg="$1" p="" st="" op="" out=""
    local -a todo=()
    for p in "${X_APPOP[@]}"; do
        [[ -n "$p" ]] || continue
        st="$(appop_state "$pkg" "$p")"
        [[ "$st" == allow ]] || todo+=("$p")
    done
    (( ${#todo[@]} > 0 )) || return 0
    if (( DRY_RUN )); then printf '\n[DRY-RUN] would offer: adb shell appops set %s <OP> allow for: %s\n' "$pkg" "$(for p in "${todo[@]}"; do short_name "$p"; done | tr '\n' ' ')"; return 0; fi
    [[ -t 0 ]] || return 0
    printf '\n  App-op (special access) permissions not yet allowed:\n'
    for p in "${todo[@]}"; do printf '    %s (now: %s)\n' "$(short_name "$p")" "$(appop_state "$pkg" "$p")"; done
    for p in "${todo[@]}"; do
        op="$(short_name "$p")"
        confirm "Run: adb shell appops set ${pkg} ${op} allow ?" || continue
        out="$(adbs shell appops set "$pkg" "$op" allow)"
        if [[ "$(appop_state "$pkg" "$p")" == allow ]]; then
            printf '    %s -> allow\n' "$op"; log_grant "$pkg" APPOP "$p" "appops set allow"
        else
            printf '    %s: not applied (%s)\n' "$op" "${out:-no change}"; log_grant "$pkg" FAILED "$p" "appops: ${out:-no change}"
        fi
    done
    return 0
}

cmd_app() {
    local pkg="$1" rc=0
    valid_pkg "$pkg" || { printf "Invalid package name '%s'.\n" "$pkg"; return 1; }
    ensure_adb || return 1
    package_installed "$pkg" || { printf "Package '%s' is not installed in Waydroid.\n" "$pkg"; return 1; }
    parse_package "$pkg" || { printf "Could not read permissions of '%s' (dumpsys package returned nothing usable).\n" "$pkg"; return 1; }
    PKG_FOR_HINT="$pkg"; LAST_PKG="$pkg"
    classify_package
    print_package_report "$pkg"
    grant_flow "$pkg" || rc=$?
    (( rc == 2 )) && return 2
    appop_flow "$pkg" || true
    return $rc
}

list_apps() {
    local out=""
    ensure_adb || return 1
    out="$(installed_packages)"
    [[ -n "$out" ]] || { printf '  (no third-party apps found)\n'; return 0; }
    printf '%s\n' "$out" | nl -ba -w3 -s'. ' | sed 's/^/  /'
}

pick_app_menu() {
    # Interactive app picker -> sets APP_PKG. Return 2 = cancelled.
    local pick="" n=0 i=0 typed=""
    local -a pkgs=()
    [[ -t 0 ]] || { printf 'The app picker needs an interactive terminal; use --app PKG instead.\n'; return 1; }
    ensure_adb || return 1
    mapfile -t pkgs < <(installed_packages)
    n=${#pkgs[@]}
    (( n > 0 )) || { printf '  No third-party apps found.\n'; return 1; }
    while true; do
        printf '\n  Installed apps:\n'
        for i in "${!pkgs[@]}"; do printf '    [%d] %s\n' "$(( i + 1 ))" "${pkgs[$i]}"; done
        printf '    [p] type a package name   [0] cancel\n'
        read -r -p "  Select an app [1-${n}]: " pick || { printf '\n'; return 2; }
        pick="$(sanitize_input "$pick")"
        case "$pick" in
            0|q|Q) return 2 ;;
            p|P)
                read -r -p "  Package name: " typed || { printf '\n'; return 2; }
                typed="$(sanitize_input "$typed")"
                if valid_pkg "$typed"; then APP_PKG="$typed"; return 0; fi
                printf "  Invalid package name '%s'.\n" "$typed" ;;
            *)
                if [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= n )); then APP_PKG="${pkgs[pick-1]}"; return 0; fi
                printf "  Invalid selection '%s'. Enter 1-%d, p or 0.\n" "$pick" "$n" ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# Preset: Shizuku
# ---------------------------------------------------------------------------

SHIZUKU_PKG="moe.shizuku.privileged.api"

shizuku_running() {
    local n=""
    n="$(adbq shell "ps -A 2>/dev/null | grep -c '[s]hizuku_server'" | head -n 1 | tr -d '[:space:]')"
    [[ "${n:-0}" =~ ^[0-9]+$ ]] && (( n > 0 ))
}

preset_log() {
    # preset_log <name> <message>
    mkdir -p -- "$STATE_DIR" || return 1
    printf '%s\t%s\n' "$(date +%Y-%m-%dT%H:%M:%S)" "$2" >>"${STATE_DIR}/preset-$1.log"
}

cmd_shizuku() {
    local start_sh="/sdcard/Android/data/${SHIZUKU_PKG}/start.sh" have="" out="" i=0
    ensure_adb || { printf 'TCP ADB %s is not connected: run "Enable TCP ADB" first.\n' "$ADB_PORT"; return 1; }
    printf 'adb target: %s (connected)\n' "$SERIAL"
    if ! package_installed "$SHIZUKU_PKG"; then
        printf 'Shizuku (%s) is not installed in Waydroid. Install it, open it once, then re-run.\n' "$SHIZUKU_PKG"
        return 1
    fi
    printf 'Shizuku package found: %s\n' "$SHIZUKU_PKG"
    if shizuku_running; then
        printf 'Shizuku server is already running; nothing to do.\n'
        preset_log shizuku "already running"
        SUMMARY_NOTE="Shizuku already running"
        return 0
    fi
    have="$(adbq shell "[ -f '${start_sh}' ] && echo yes" | tr -d '[:space:]')"
    local cmd_desc="sh ${start_sh}" libpath="" apkdir=""
    if [[ "$have" != yes ]]; then
        # Fallback: Shizuku's own native starter inside the installed package (no manual launch needed).
        apkdir="$(adbq shell pm path "$SHIZUKU_PKG" | head -n 1 | sed 's/^package://; s#/base\.apk.*$##' | tr -d '[:space:]')"
        if [[ -n "$apkdir" ]]; then
            libpath="$(adbq shell "ls ${apkdir}/lib/*/libshizuku.so 2>/dev/null" | head -n 1 | tr -d '[:space:]')"
        fi
        if [[ "$libpath" =~ ^/data/app/[^[:space:]]+/libshizuku\.so$ ]]; then
            printf 'start.sh not exported yet; using the starter inside the package: %s\n' "$libpath"
            cmd_desc="$libpath"
        else
            printf 'Shizuku start script not found (%s) and no libshizuku.so was located.\n' "$start_sh"
            printf 'Manual step required: open the Shizuku app once inside Waydroid (it exports start.sh), then run this preset again.\n'
            printf 'Its "Start via Wireless debugging" button uses the AOSP pairing UI, which may not work on Waydroid.\n'
            preset_log shizuku "no start.sh and no libshizuku.so; manual launch needed"
            return 1
        fi
    fi
    printf 'Activation command: adb -s %s shell %s\n' "$SERIAL" "$cmd_desc"
    if (( DRY_RUN )); then printf '[DRY-RUN] would run the command above.\n'; return 0; fi
    confirm "Run Shizuku's start command over ADB now?" || return 2
    out="$(adbs shell "${cmd_desc}")"
    [[ -z "$out" ]] || printf '%s\n' "$out" | tail -n 8 | sed 's/^/    /'
    while (( i < 10 )); do shizuku_running && break; sleep 1; i=$(( i + 1 )); done
    if shizuku_running; then
        printf 'Shizuku server is running. It stops when Waydroid restarts: re-run this preset after a reboot.\n'
        preset_log shizuku "started via ${cmd_desc}"
        SUMMARY_NOTE="Shizuku started"
        return 0
    fi
    printf 'The start script ran, but no shizuku_server process appeared. Open the Shizuku app in Waydroid to see its status (manual launch may still be required).\n'
    preset_log shizuku "start.sh ran; server not detected"
    return 1
}

# ---------------------------------------------------------------------------
# Verify after reboot
# ---------------------------------------------------------------------------

cmd_verify() {
    local f="" pkg="" perm="" missing=0 total=0 rc=0
    local -a logged=() miss=()
    container_running || { printf 'The Waydroid container is not running yet (start Waydroid, then re-run).\n'; return 1; }
    detect_ip || { printf 'Waydroid IP not found.\n'; return 1; }
    printf 'Waydroid IP: %s\n' "$WAYDROID_IP"
    local pp="" sp=""
    pp="$(get_gprop persist.adb.tcp.port)"; sp="$(get_gprop service.adb.tcp.port)"
    printf 'persist.adb.tcp.port=%s service.adb.tcp.port=%s adbd=%s\n' "${pp:-<empty>}" "${sp:-<empty>}" "$(adbd_state)"
    if ! port_open; then
        printf 'Port %s is closed after the reboot.\n' "$ADB_PORT"
        if (( DRY_RUN )); then printf '[DRY-RUN] would re-apply the port props (option --enable).\n'; return 1; fi
        if confirm "Re-apply TCP ADB (set ${ADB_PORT}, restart adbd, connect)?"; then cmd_enable || return 1; else return 1; fi
    else
        printf 'Port %s is open.\n' "$ADB_PORT"
        (( DRY_RUN )) || ensure_adb >/dev/null || { printf 'adb reconnect failed.\n'; return 1; }
    fi
    [[ "$(adb_state)" == device ]] || { printf 'adb is not in "device" state; permissions cannot be checked.\n'; return 1; }
    shopt -s nullglob
    local -a logs=("${STATE_DIR}"/grants-*.log)
    shopt -u nullglob
    if [[ -n "$APP_PKG" ]]; then logs=("$(grants_log "$APP_PKG")"); fi
    (( ${#logs[@]} > 0 )) && [[ -f "${logs[0]}" ]] || { printf 'No grant logs yet (%s).\n' "$STATE_DIR"; return 0; }
    for f in "${logs[@]}"; do
        pkg="${f##*/grants-}"; pkg="${pkg%.log}"
        mapfile -t logged < <(awk -F'\t' '$2=="GRANTED" {print $3}' "$f" | sort -u)
        local -a ops=()
        mapfile -t ops < <(awk -F'\t' '$2=="APPOP" {print $3}' "$f" | sort -u)
        parse_package "$pkg" || { printf '  %s: no longer installed (skipped).\n' "$pkg"; continue; }
        miss=()
        for perm in "${logged[@]}"; do
            total=$(( total + 1 ))
            [[ "${P_STATE[$perm]:-unknown}" == granted ]] || miss+=("$perm")
        done
        for perm in "${ops[@]}"; do
            [[ -n "$perm" ]] || continue
            total=$(( total + 1 ))
            if [[ "$(appop_state "$pkg" "$perm")" != allow ]]; then
                missing=$(( missing + 1 ))
                printf '  %s %s: app-op %s no longer allowed.\n' "$(badge_styled WARN)" "$pkg" "$(short_name "$perm")"
                if (( ! DRY_RUN )) && confirm "Re-run: appops set ${pkg} $(short_name "$perm") allow ?"; then
                    adbs shell appops set "$pkg" "$(short_name "$perm")" allow >/dev/null
                    [[ "$(appop_state "$pkg" "$perm")" == allow ]] && printf '    re-allowed\n' || rc=1
                fi
            fi
        done
        if (( ${#miss[@]} == 0 )); then printf '  %s %s: all %d logged permission(s) still granted.\n' "$(badge_styled PASS)" "$pkg" "${#logged[@]}"; continue; fi
        missing=$(( missing + ${#miss[@]} ))
        printf '  %s %s: missing after reboot: %s\n' "$(badge_styled WARN)" "$pkg" "${miss[*]##*.}"
        if (( DRY_RUN )); then printf '[DRY-RUN] would offer to re-grant them.\n'; continue; fi
        if confirm "Re-grant ${#miss[@]} permission(s) for ${pkg}?"; then
            for perm in "${miss[@]}"; do do_grant "$pkg" "$perm" && printf '    re-granted %s\n' "$perm" || rc=1; done
        fi
    done
    printf '\n  Checked %d logged grant(s); %d were missing. App-ops/special access and image wipes may still need manual attention.\n' "$total" "$missing"
    SUMMARY_NOTE="verified ${total} grant(s), ${missing} missing"
    return $rc
}

# ---------------------------------------------------------------------------
# Diagnose
# ---------------------------------------------------------------------------

cmd_diagnose() {
    local st="" pp="" sp="" n=0 f=""
    log_step "Waydroid and adb"
    command -v adb >/dev/null 2>&1 && diag_line PASS "adb" "$(adb version 2>/dev/null | head -n 1)" || diag_line FAIL "adb" "not installed (sudo apt install adb)"
    if container_running; then diag_line PASS "Container" "RUNNING"; else diag_line WARN "Container" "not running (props/adb need a running container)"; fi
    root_ok && HAVE_ROOT=1 || HAVE_ROOT=0
    if detect_ip; then diag_line PASS "Waydroid IP" "$WAYDROID_IP"; else diag_line WARN "Waydroid IP" "not found"; fi
    if container_running && [[ -n "$SERIAL" && "$(adb_state)" == device || $HAVE_ROOT == 1 ]]; then
        pp="$(get_gprop persist.adb.tcp.port)"; sp="$(get_gprop service.adb.tcp.port)"
        diag_line PASS "persist.adb.tcp.port" "${pp:-<empty>}"
        if [[ "$sp" == "$ADB_PORT" ]]; then diag_line PASS "service.adb.tcp.port" "$sp"; else diag_line WARN "service.adb.tcp.port" "${sp:-<empty>} (not ${ADB_PORT}: use --enable)"; fi
        st="$(adbd_state)"
        if [[ "$st" == running ]]; then diag_line PASS "adbd" "running"; else diag_line WARN "adbd" "$st"; fi
    else
        diag_line WARN "adb props" "need a running container and either a connected adb or sudo"
    fi
    if [[ -n "$WAYDROID_IP" ]]; then
        if port_open; then diag_line PASS "TCP ${ADB_PORT}" "open on ${WAYDROID_IP}"; else diag_line WARN "TCP ${ADB_PORT}" "closed on ${WAYDROID_IP}"; fi
        st="$(adb_state)"
        case "$st" in device) diag_line PASS "adb state" "device (${SERIAL})" ;; none) diag_line WARN "adb state" "not connected" ;; *) diag_line WARN "adb state" "$st" ;; esac
    fi
    if [[ -n "$WAYDROID_IP" ]] && port_open && [[ "${sp:-}" != "$ADB_PORT" ]]; then
        diag_line PASS "Note" "5555 is open although the props are empty (Waydroid default); --enable only makes it explicit/persistent"
    fi
    [[ -f "$PREV_FILE" ]] && diag_line PASS "Saved previous props" "$(tr '\n' ' ' <"$PREV_FILE")" || diag_line WARN "Saved previous props" "none yet"
    shopt -s nullglob
    for f in "$STATE_DIR"/grants-*.log; do n=$(( n + 1 )); done
    shopt -u nullglob
    diag_line PASS "Grant logs" "${n} in ${STATE_DIR}"
    log_step "Honest limits"
    log_warn "Android's Developer Options -> Wireless debugging pairing UI (and blank/black Developer Options screens) cannot be patched by a shell script on Waydroid."
    log_info "  This tool uses classic TCP adb (adb connect ${WAYDROID_IP:-<ip>}:${ADB_PORT}); the first connection may need an 'Allow debugging' tap inside Waydroid."
    log_info "  pm grant cannot grant app-op/special-access permissions (SYSTEM_ALERT_WINDOW, ...) or signature permissions."
    return 0
}

# ---------------------------------------------------------------------------
# Menu, summary, main
# ---------------------------------------------------------------------------

run_enable() {
    confirm "Enable TCP ADB on port ${ADB_PORT} (restarts adbd inside Waydroid)?" || return 2
    cmd_enable
}

run_app_flow() {
    local rc=0
    if [[ -z "$APP_PKG" ]]; then pick_app_menu || return $?; fi
    cmd_app "$APP_PKG" || rc=$?
    APP_PKG=""
    return $rc
}

run_menu() {
    local pick="" rc=0
    while true; do
        cat <<'EOF'

  [1] Diagnose                        [2] Enable TCP ADB and connect
  [3] Manage app permissions          [4] Verify after reboot (re-check grants)
  [5] Restore previous adb props      [6] Preset: Shizuku
  [0] Done
EOF
        read -r -p "  Select an option [0-6]: " pick || return 0
        pick="$(sanitize_input "$pick")"
        rc=0; SUMMARY_NOTE=""
        case "$pick" in
            1) cmd_diagnose || rc=$? ;;
            2) run_enable || rc=$? ;;
            3) run_app_flow || rc=$? ;;
            4) cmd_verify || rc=$? ;;
            5) confirm "Restore the saved previous adb port properties?" && { restore_props || rc=$?; } || rc=2 ;;
            6) cmd_shizuku || rc=$? ;;
            0|q|Q) return 0 ;;
            *) printf "  Invalid selection '%s'. Enter a number from 0 to 6.\n" "$pick"; continue ;;
        esac
        (( rc == 0 || rc == 2 )) || log_warn "That action did not complete."
        press_enter_to_continue
    done
}

print_summary() {
    # $1 = ok|dry-run|cancelled|failed
    press_enter_to_continue "Press Enter to view summary..."
    printf '\n'
    box_top "Wireless ADB Summary" "v${SCRIPT_VERSION}"
    case "$1" in
        ok)        box_status_row "✔" "$C_GREEN" "Done${SUMMARY_NOTE:+: ${SUMMARY_NOTE}}." ;;
        dry-run)   box_status_row "✔" "$C_GREEN" "Dry run complete: nothing was changed." ;;
        cancelled) box_status_row "!" "$C_YELLOW" "Cancelled; nothing was changed." ;;
        *)         box_status_row "✖" "$C_RED" "Not completed; see messages above." ;;
    esac
    box_divider
    [[ -n "$SERIAL" ]] && box_row "adb:      ${SERIAL}"
    box_row "State:    ${STATE_DIR}"
    box_row "Undo:     ./scripts/${SCRIPT_NAME} --restore"
    box_bottom
}

main() {
    while (( $# > 0 )); do
        case "$1" in
            --diagnose) ACTION=diagnose ;;
            --enable)   ACTION=enable ;;
            --apps)     ACTION=apps ;;
            --app)      (( $# >= 2 )) || { printf 'Option --app requires a package name.\n' >&2; exit 2; }
                        ACTION=app; APP_PKG="$2"; shift ;;
            --shizuku) ACTION=shizuku ;;
            --verify-persist) ACTION=verify ;;
            --restore)  ACTION=restore ;;
            --dry-run|--check-only) DRY_RUN=1 ;;
            --yes|-y|--non-interactive) ASSUME_YES=1 ;;
            --no-anim)  NO_ANIM=1 ;;
            -h|--help)  usage; exit 0 ;;
            --)         shift; break ;;
            *) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
        esac
        shift
    done
    if (( $# > 0 )); then printf 'Unexpected argument: %s\n' "$1" >&2; usage >&2; exit 2; fi
    if [[ -n "$APP_PKG" && ! "$APP_PKG" =~ ^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$ ]]; then
        printf "Invalid package name '%s'.\n" "$APP_PKG" >&2; exit 2
    fi
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then printf 'Do not run this script as root or with sudo.\n' >&2; exit 1; fi
    [[ -n "$ACTION" ]] || ACTION=menu
    if (( DRY_RUN )); then MODE_DESCRIPTION="${ACTION} mode  ·  dry run"
    else MODE_DESCRIPTION="${ACTION} mode  ·  TCP adb ${ADB_PORT}"; fi
    TOTAL_STEPS=3

    setup_traps
    ui_init
    ui_play_banner_animation
    printf '\n'
    box_top "Waydroid Wireless ADB" "v${SCRIPT_VERSION}"
    box_row "${BOOT_OS:-Linux} · ${BOOT_DISPLAY:-No display} · ${MODE_DESCRIPTION}"
    box_bottom

    step_begin "Preparing"
    command -v waydroid >/dev/null 2>&1 || { log_fail "waydroid is not installed."; exit 1; }
    mkdir -p -- "$STATE_DIR" 2>/dev/null || { log_fail "Cannot create ${STATE_DIR}."; exit 1; }
    if ! command -v adb >/dev/null 2>&1; then log_warn "adb is not installed on the host (sudo apt install adb); only diagnose/restore of props work."; fi

    step_begin "Running ${ACTION}"
    local rc=0
    case "$ACTION" in
        diagnose) cmd_diagnose || rc=$? ;;
        enable)   run_enable || rc=$? ;;
        apps)     list_apps || rc=$? ;;
        app)      cmd_app "$APP_PKG" || rc=$? ;;
        shizuku)  cmd_shizuku || rc=$? ;;
        verify)   cmd_verify || rc=$? ;;
        restore)  confirm "Restore the saved previous adb port properties?" && { restore_props || rc=$?; } || rc=2 ;;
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
