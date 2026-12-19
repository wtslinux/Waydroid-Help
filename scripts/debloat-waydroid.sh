#!/usr/bin/env bash
#
# debloat-waydroid.sh - interactively remove or disable unwanted apps in a
# running Waydroid container.
#
# Packages are discovered with `pm list packages` through `sudo waydroid shell`
# (it needs root) and matched against a built-in catalog:
#   REC   safe, recommended bloat      -> pre-selected
#   OPT   optional apps (YouTube, Maps, Gmail, ...) -> shown, not selected
#   CORE  Play Store / Google Play services / GSF / WebView / installer ...
#         -> shown with a warning, NOT selected, removable only after an
#            explicit typed confirmation
#   USER  apps you installed yourself -> shown, not selected (data is lost)
# Core Android system packages (android, systemui, settings, launcher, shell,
# providers, permission controller, keyboard, ...) are never listed.
#
# Removal is per-user and reversible: `pm uninstall --user 0` (the APK stays in
# the system image), falling back to `pm disable-user --user 0`. Nothing on the
# system partition or in /var/lib/waydroid/images/ is touched. Every target and
# result is logged to ~/.local/state/waydroid-toolkit/debloat/removed-<ts>.txt,
# which --restore reads to bring the apps back.
#
# Usage: ./scripts/debloat-waydroid.sh [--list] [--dry-run] [--restore [FILE]]
#        [--simple] [--yes] [--no-anim]
#

set -Eeuo pipefail

SCRIPT_NAME="debloat-waydroid.sh"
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

SUDO_REASON="list and remove apps inside the Waydroid container (waydroid shell needs root)"
STATE_DIR="${WAYDROID_TOOLKIT_STATE_DIR:-${XDG_STATE_HOME:-${HOME:-/root}/.local/state}/waydroid-toolkit}/debloat"
SESSION_WAIT_SECS=90

LIST_ONLY=0
DRY_RUN=0
RESTORE=0
RESTORE_FILE=""
SIMPLE=0
ASSUME_YES=0
NO_ANIM="${NO_ANIM:-0}"
UI_NO_ALT_SCREEN=1

# Catalog: package|label|level|group. Levels: rec, opt, core.
# Group names double as the display order.
G_REC="Recommended removals (safe)"
G_OPT="Optional Google & system apps"
G_CORE="PROTECTED: Play Store and core Google services"
G_USER="Apps you installed"
CATALOG=(
    "org.lineageos.jelly|Jelly browser|rec|$G_REC"
    "org.lineageos.recorder|Recorder|rec|$G_REC"
    "org.lineageos.eleven|Eleven music player|rec|$G_REC"
    "org.lineageos.etar|Etar calendar|rec|$G_REC"
    "ws.xsoh.etar|Etar calendar|rec|$G_REC"
    "org.lineageos.updater|Lineage Updater (unused in Waydroid)|rec|$G_REC"
    "org.lineageos.snap|Snap camera (no camera in Waydroid)|rec|$G_REC"
    "org.lineageos.aperture|Aperture camera (no camera in Waydroid)|rec|$G_REC"
    "com.android.camera2|Camera (no camera in Waydroid)|rec|$G_REC"
    "com.android.gallery3d|Gallery|rec|$G_REC"
    "com.android.soundrecorder|Sound recorder|rec|$G_REC"
    "com.android.stk|SIM Toolkit (no SIM)|rec|$G_REC"
    "com.android.egg|Android Easter egg|rec|$G_REC"
    "com.android.dreams.basic|Basic screensaver|rec|$G_REC"
    "com.android.dreams.phototable|Photo table screensaver|rec|$G_REC"
    "com.android.email|Email (AOSP)|rec|$G_REC"
    "com.android.music|Music (AOSP)|rec|$G_REC"
    "com.google.android.music|Google Play Music|rec|$G_REC"
    "com.google.android.apps.youtube.music|YouTube Music|rec|$G_REC"
    "com.google.android.videos|Google TV / Play Movies|rec|$G_REC"
    "com.google.android.apps.tachyon|Google Meet / Duo|rec|$G_REC"
    "com.google.android.apps.wellbeing|Digital Wellbeing|rec|$G_REC"
    "com.google.android.projection.gearhead|Android Auto|rec|$G_REC"
    "com.google.android.apps.nbu.files|Files by Google|rec|$G_REC"
    "com.android.deskclock|Clock|opt|$G_OPT"
    "com.android.calculator2|Calculator|opt|$G_OPT"
    "com.android.contacts|Contacts (AOSP)|opt|$G_OPT"
    "com.android.dialer|Phone (AOSP)|opt|$G_OPT"
    "com.android.messaging|Messaging (AOSP)|opt|$G_OPT"
    "org.lineageos.audiofx|AudioFX|opt|$G_OPT"
    "com.android.chrome|Chrome|opt|$G_OPT"
    "com.google.android.youtube|YouTube|opt|$G_OPT"
    "com.google.android.apps.maps|Google Maps|opt|$G_OPT"
    "com.google.android.apps.photos|Google Photos|opt|$G_OPT"
    "com.google.android.gm|Gmail|opt|$G_OPT"
    "com.google.android.apps.docs|Google Drive|opt|$G_OPT"
    "com.google.android.calendar|Google Calendar|opt|$G_OPT"
    "com.google.android.contacts|Google Contacts|opt|$G_OPT"
    "com.google.android.dialer|Google Phone|opt|$G_OPT"
    "com.google.android.apps.messaging|Google Messages|opt|$G_OPT"
    "com.google.android.googlequicksearchbox|Google app / Assistant|opt|$G_OPT"
    "com.android.vending|Google Play Store|core|$G_CORE"
    "com.google.android.gms|Google Play services (GMS)|core|$G_CORE"
    "com.google.android.gsf|Google Services Framework (Android ID)|core|$G_CORE"
    "com.google.android.gsf.login|Google login service|core|$G_CORE"
    "com.google.android.partnersetup|Google Partner Setup|core|$G_CORE"
    "com.google.android.syncadapters.contacts|Google contacts sync|core|$G_CORE"
    "com.google.android.syncadapters.calendar|Google calendar sync|core|$G_CORE"
    "com.google.android.webview|Android System WebView (Google)|core|$G_CORE"
    "com.google.android.packageinstaller|Package installer (Google)|core|$G_CORE"
    "com.android.packageinstaller|Package installer|core|$G_CORE"
)
# Never offered, never accepted (breaking these bricks the UI or Android itself).
NEVER_RE='^(android|com\.android\.(systemui|settings|shell|keychain|permissioncontroller|inputmethod\.[a-z]+|providers\..*|networkstack.*|webview|launcher3|se|bluetooth|nfc|server\.telecom|phone)|org\.lineageos\.(trebuchet|overlay.*)|com\.android\.(managedprovisioning|certinstaller|location|wifi.*|captiveportallogin))$'

USER_PKGS=()
IT_PKG=(); IT_LABEL=(); IT_LEVEL=(); IT_GROUP=(); IT_SEL=()
declare -A INSTALLED=()
VERIFIED_LIVE=0
SESSION_RUNNING=0
HAVE_ROOT=0
LOG_FILE=""
N_OK=0; N_FAIL=0; N_RESTORED=0

usage() {
    cat <<EOF
${C_BOLD:-}Usage:${C_RESET:-} ./scripts/${SCRIPT_NAME} [OPTIONS]

Interactive debloat for a running Waydroid container. Safe items are
pre-selected; Play Store / Google services are shown but unselected with a
warning. Removal uses 'pm uninstall --user 0' (reversible), falling back to
'pm disable-user --user 0'.

Options:
  --list            Print the grouped package list with default selections; change nothing
  --dry-run         Select as usual, then print the commands; change nothing
  --restore [FILE]  Bring back apps from a removed-<timestamp>.txt log (default: newest)
  --simple          Numbered line-based selection instead of the Spacebar UI
  --yes, -y, --non-interactive
                    Remove only the pre-selected recommended items, no prompts
  --no-anim         Disable animations/spinners (static UI)
  -h, --help        Show this help and exit

Spacebar UI keys: Up/Down or k/j move, Space toggles, a = recommended,
n = none, Enter confirms, q cancels. Without a TTY the numbered list is used.
Logs and restore lists: ${STATE_DIR}/removed-<timestamp>.txt

Exit codes: 0 success, 1 failure, 2 usage error, 130 interrupted.
EOF
}

# ---------------------------------------------------------------------------
# Container access
# ---------------------------------------------------------------------------

waydroid_status_text() { timeout 8 waydroid status 2>&1 || true; }

refresh_session_state() {
    SESSION_RUNNING=0
    local st=""
    st="$(waydroid_status_text)"
    if grep -Eq '^Session:[[:space:]]*RUNNING' <<<"$st" && grep -Eq '^Container:[[:space:]]*RUNNING' <<<"$st"; then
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

root_ok() { sudo -n true 2>/dev/null; }

gsh() {
    # gsh <sh snippet>: run inside the Android container (needs root).
    sudo timeout 40 waydroid shell -- sh -c "$1" 2>&1 | tr -d '\r' || true
}

safe_pkg() { [[ "$1" =~ ^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$ ]]; }

# ---------------------------------------------------------------------------
# Package discovery and item model
# ---------------------------------------------------------------------------

add_item() { # pkg label level group
    IT_PKG+=("$1"); IT_LABEL+=("$2"); IT_LEVEL+=("$3"); IT_GROUP+=("$4")
    [[ "$3" == rec ]] && IT_SEL+=(1) || IT_SEL+=(0)
}

query_packages() {
    # Fills INSTALLED[] (all) and USER_PKGS[] (third party). Runs under
    # run_with_spinner, so every failure is explicit.
    local line="" out=""
    INSTALLED=(); USER_PKGS=()
    out="$(gsh 'pm list packages')"
    while IFS= read -r line; do
        [[ "$line" == package:* ]] && INSTALLED["${line#package:}"]=1
    done <<<"$out"
    if (( ${#INSTALLED[@]} == 0 )); then
        printf 'pm list packages returned nothing (is Android fully booted?). Output: %s\n' "$(head -c 300 <<<"$out")"
        return 1
    fi
    out="$(gsh 'pm list packages -3')"
    while IFS= read -r line; do
        [[ "$line" == package:* ]] && USER_PKGS+=("${line#package:}")
    done <<<"$out"
    VERIFIED_LIVE=1
    printf 'Found %d packages (%d user-installed).\n' "${#INSTALLED[@]}" "${#USER_PKGS[@]}"
    return 0
}

build_items() {
    local entry="" pkg="" label="" level="" group="" g="" seen=" "
    IT_PKG=(); IT_LABEL=(); IT_LEVEL=(); IT_GROUP=(); IT_SEL=()
    for g in "$G_REC" "$G_OPT" "$G_CORE"; do
        for entry in "${CATALOG[@]}"; do
            IFS='|' read -r pkg label level group <<<"$entry"
            [[ "$group" == "$g" ]] || continue
            [[ "$seen" == *" $pkg "* ]] && continue
            if (( VERIFIED_LIVE )) && [[ -z "${INSTALLED[$pkg]:-}" ]]; then continue; fi
            seen+="$pkg "
            add_item "$pkg" "$label" "$level" "$group"
        done
    done
    for pkg in "${USER_PKGS[@]:-}"; do
        [[ -n "$pkg" ]] || continue
        [[ "$seen" == *" $pkg "* ]] && continue
        [[ "$pkg" =~ $NEVER_RE ]] && continue
        add_item "$pkg" "$pkg" user "$G_USER"
    done
}

badge_for() {
    case "$1" in
        rec)  printf '%s[REC]%s ' "$C_GREEN" "$C_RESET" ;;
        opt)  printf '%s[OPT]%s ' "$C_CYAN" "$C_RESET" ;;
        core) printf '%s[CORE !]%s' "$C_RED" "$C_RESET" ;;
        *)    printf '%s[USER]%s' "$C_YELLOW" "$C_RESET" ;;
    esac
}

print_list() {
    local i=0 last="" mark=""
    for i in "${!IT_PKG[@]}"; do
        if [[ "${IT_GROUP[$i]}" != "$last" ]]; then
            last="${IT_GROUP[$i]}"
            printf '\n  %s%s%s\n' "$C_BOLD" "$last" "$C_RESET"
        fi
        mark=" "; (( IT_SEL[i] )) && mark="x"
        printf '   [%s] %s %-38s %s%s%s\n' "$mark" "$(badge_for "${IT_LEVEL[$i]}")" "${IT_LABEL[$i]:0:38}" "$C_DIM" "${IT_PKG[$i]}" "$C_RESET"
    done
    printf '\n'
}

# ---------------------------------------------------------------------------
# Selection UIs
# ---------------------------------------------------------------------------

select_numbered() {
    # Line-based fallback: type numbers to toggle, a/n/d.
    local reply="" tok="" i=0 n=${#IT_PKG[@]}
    while true; do
        printf '\n'
        local last=""
        for i in "${!IT_PKG[@]}"; do
            if [[ "${IT_GROUP[$i]}" != "$last" ]]; then
                last="${IT_GROUP[$i]}"; printf '  %s%s%s\n' "$C_BOLD" "$last" "$C_RESET"
            fi
            printf '   %3d) [%s] %s %-36s %s\n' "$(( i + 1 ))" "$( (( IT_SEL[i] )) && echo x || echo ' ')" "$(badge_for "${IT_LEVEL[$i]}")" "${IT_LABEL[$i]:0:36}" "${IT_PKG[$i]}"
        done
        printf '\n  Type numbers to toggle (e.g. "1 4 7"), [a] recommended, [n] none, [d] done, [q] cancel.\n'
        read -r -p "  Selection: " reply || return 1
        case "${reply,,}" in
            d|done) return 0 ;;
            q|quit|0) return 1 ;;
            a) for i in "${!IT_PKG[@]}"; do [[ "${IT_LEVEL[$i]}" == rec ]] && IT_SEL[i]=1 || IT_SEL[i]=0; done; continue ;;
            n) for i in "${!IT_PKG[@]}"; do IT_SEL[i]=0; done; continue ;;
            "") printf '  Please enter numbers, a, n, d or q.\n'; continue ;;
        esac
        local bad=0
        for tok in ${reply//,/ }; do
            if [[ "$tok" =~ ^[0-9]+$ ]] && (( tok >= 1 && tok <= n )); then
                IT_SEL[tok-1]=$(( 1 - IT_SEL[tok-1] ))
            else
                printf "  Invalid entry '%s'. Use numbers 1-%d, a, n, d or q.\\n" "$tok" "$n"; bad=1
            fi
        done
        (( bad )) || true
    done
}

# Spacebar UI state
UI_CUR=0; UI_TOP=0; UI_DRAWN=0
UI_ROWS=()        # rendered row descriptors: "H|group" or "I|index"

build_rows() {
    local i=0 last=""
    UI_ROWS=()
    for i in "${!IT_PKG[@]}"; do
        if [[ "${IT_GROUP[$i]}" != "$last" ]]; then last="${IT_GROUP[$i]}"; UI_ROWS+=("H|$last"); fi
        UI_ROWS+=("I|$i")
    done
}

row_of_item() { # item index -> row index
    local r=0
    for r in "${!UI_ROWS[@]}"; do [[ "${UI_ROWS[$r]}" == "I|$1" ]] && { echo "$r"; return; }; done
    echo 0
}

draw_ui() {
    local lines="" win=0 r=0 end=0 cur_row=0 cols="${UI_COLS:-80}" nsel=0 i=0 row="" idx=0 mark="" line="" pre=""
    lines="$(tput lines 2>/dev/null || echo 24)"
    win=$(( lines - 9 )); (( win < 5 )) && win=5
    (( win > ${#UI_ROWS[@]} )) && win=${#UI_ROWS[@]}
    cur_row="$(row_of_item "$UI_CUR")"
    (( cur_row < UI_TOP )) && UI_TOP=$cur_row
    (( cur_row == UI_TOP && cur_row > 0 )) && [[ "${UI_ROWS[$((cur_row-1))]}" == H\|* ]] && UI_TOP=$(( cur_row - 1 ))
    (( cur_row >= UI_TOP + win )) && UI_TOP=$(( cur_row - win + 1 ))
    end=$(( UI_TOP + win )); (( end > ${#UI_ROWS[@]} )) && end=${#UI_ROWS[@]}
    for i in "${!IT_SEL[@]}"; do (( nsel += IT_SEL[i] )) || true; done
    if (( UI_DRAWN )); then printf '\033[%dA\033[J' "$UI_DRAWN"; fi
    local out=0
    printf '  %sSpace%s toggle  %s↑↓/jk%s move  %sa%s recommended  %sn%s none  %sEnter%s confirm  %sq%s cancel   (%d selected)\n' \
        "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$nsel"
    out=$(( out + 1 ))
    for (( r = UI_TOP; r < end; r++ )); do
        row="${UI_ROWS[$r]}"
        if [[ "$row" == H\|* ]]; then
            printf '  %s%s%s\n' "$C_BOLD" "${row#H|}" "$C_RESET"
        else
            idx="${row#I|}"
            mark=" "; (( IT_SEL[idx] )) && mark="x"
            pre="  "; (( idx == UI_CUR )) && pre="${C_BOLD}▸ ${C_RESET}"
            line="$(printf '[%s] %s %-34s %s%s%s' "$mark" "$(badge_for "${IT_LEVEL[$idx]}")" "${IT_LABEL[$idx]:0:34}" "$C_DIM" "${IT_PKG[$idx]}" "$C_RESET")"
            printf '%s%s\n' "$pre" "$line"
        fi
        out=$(( out + 1 ))
    done
    local lvl="${IT_LEVEL[$UI_CUR]}"
    case "$lvl" in
        core) printf '  %s! %s is a core Google component: removing it can break sign-in, Play and the Android ID.%s\n' "$C_RED" "${IT_LABEL[$UI_CUR]}" "$C_RESET" ;;
        user) printf '  %sUser app: removal deletes its data for user 0.%s\n' "$C_YELLOW" "$C_RESET" ;;
        *)    printf '\n' ;;
    esac
    out=$(( out + 1 ))
    UI_DRAWN=$out
}

read_key() {
    # Prints: up down space enter a n q other
    local k="" rest=""
    IFS= read -rsn1 k || { echo q; return; }
    case "$k" in
        "")    echo enter ;;
        " ")   echo space ;;
        k|K)   echo up ;;
        j|J)   echo down ;;
        a|A)   echo a ;;
        n|N)   echo n ;;
        q|Q)   echo q ;;
        $'\e')
            IFS= read -rsn2 -t 0.05 rest || true
            case "$rest" in
                '[A'|'OA') echo up ;;
                '[B'|'OB') echo down ;;
                *) echo other ;;
            esac ;;
        *) echo other ;;
    esac
}

select_spacebar() {
    local n=${#IT_PKG[@]} key="" i=0
    (( n > 0 )) || return 1
    build_rows
    UI_CUR=0; UI_TOP=0; UI_DRAWN=0
    printf '\n'
    cursor_hide
    while true; do
        draw_ui
        key="$(read_key)"
        case "$key" in
            up)    (( UI_CUR > 0 )) && UI_CUR=$(( UI_CUR - 1 )) ;;
            down)  (( UI_CUR < n - 1 )) && UI_CUR=$(( UI_CUR + 1 )) ;;
            space) IT_SEL[UI_CUR]=$(( 1 - IT_SEL[UI_CUR] )) ;;
            a)     for i in "${!IT_PKG[@]}"; do [[ "${IT_LEVEL[$i]}" == rec ]] && IT_SEL[i]=1 || IT_SEL[i]=0; done ;;
            n)     for i in "${!IT_PKG[@]}"; do IT_SEL[i]=0; done ;;
            enter) cursor_show; printf '\n'; return 0 ;;
            q)     cursor_show; printf '\n'; return 1 ;;
        esac
    done
}

can_raw_keys() {
    (( SIMPLE )) && return 1
    [[ -t 0 && -t 1 ]] || return 1
    [[ "${TERM:-dumb}" != dumb ]] || return 1
    (( INTERACTIVE )) || return 1
    return 0
}

# ---------------------------------------------------------------------------
# Confirmation, apply, restore
# ---------------------------------------------------------------------------

selected_indexes() {
    local i=0
    for i in "${!IT_PKG[@]}"; do (( IT_SEL[i] )) && printf '%s\n' "$i"; done
    return 0
}

confirm_core() {
    # Explicit typed confirmation for protected packages. Loops until valid.
    local reply="" i=0 names=""
    for i in $(selected_indexes); do
        [[ "${IT_LEVEL[$i]}" == core ]] && names+="${IT_LABEL[$i]}; "
    done
    [[ -z "$names" ]] && return 0
    log_warn "You selected protected components: ${names%; }"
    log_warn "Removing Play Store / Google Play services / GSF can break Google sign-in, Play and GSF Android ID registration."
    log_info "Restore later with: ./scripts/${SCRIPT_NAME} --restore (an uninstall --user 0 keeps the APK in the image)."
    while true; do
        read -r -p "  Type REMOVE to include them, or SKIP to drop them from this run: " reply || return 1
        case "$reply" in
            REMOVE) return 0 ;;
            SKIP|skip)
                for i in $(selected_indexes); do [[ "${IT_LEVEL[$i]}" == core ]] && IT_SEL[i]=0; done
                return 0 ;;
            *) printf "  Invalid input '%s'. Type REMOVE or SKIP.\n" "$reply" ;;
        esac
    done
}

log_line() { [[ -n "$LOG_FILE" ]] && printf '%s\n' "$1" >>"$LOG_FILE"; return 0; }

remove_one() {
    # remove_one <pkg>: uninstall for user 0, else disable for user 0.
    local pkg="$1" out=""
    safe_pkg "$pkg" || { log_line "failed $pkg (invalid name)"; return 1; }
    [[ "$pkg" =~ $NEVER_RE ]] && { log_line "failed $pkg (protected system package)"; return 1; }
    out="$(gsh "pm uninstall --user 0 '${pkg}'")"
    if grep -q 'Success' <<<"$out"; then log_line "uninstalled $pkg"; printf 'uninstalled %s\n' "$pkg"; return 0; fi
    out="$(gsh "pm disable-user --user 0 '${pkg}'")"
    if grep -qi 'disabled-user\|new state: disabled' <<<"$out"; then log_line "disabled $pkg"; printf 'disabled %s\n' "$pkg"; return 0; fi
    log_line "failed $pkg"
    printf 'failed %s: %s\n' "$pkg" "$(head -c 160 <<<"$out" | tr '\n' ' ')"
    return 1
}

apply_removals() {
    local i=0 ts=""
    ts="$(date +%Y%m%d-%H%M%S)"
    mkdir -p -- "$STATE_DIR" || return 1
    LOG_FILE="${STATE_DIR}/removed-${ts}.txt"
    {
        printf '# waydroid-toolkit debloat log %s\n' "$ts"
        printf '# lines: uninstalled|disabled|failed <package>; --restore reads this file\n'
        for i in $(selected_indexes); do printf 'target %s\n' "${IT_PKG[$i]}"; done
    } >"$LOG_FILE" || return 1
    printf 'Log: %s\n' "$LOG_FILE"
    N_OK=0; N_FAIL=0
    for i in $(selected_indexes); do
        if remove_one "${IT_PKG[$i]}"; then N_OK=$(( N_OK + 1 )); else N_FAIL=$(( N_FAIL + 1 )); fi
    done
    printf 'Done: %d removed/disabled, %d failed.\n' "$N_OK" "$N_FAIL"
    (( N_FAIL == 0 ))
}

restore_from_log() {
    local f="$RESTORE_FILE" line="" verb="" pkg="" out=""
    if [[ -z "$f" ]]; then
        f="$(ls -1 "$STATE_DIR"/removed-*.txt 2>/dev/null | LC_ALL=C sort | tail -n 1 || true)"
    fi
    [[ -n "$f" && -r "$f" ]] || { printf 'No removal log found in %s.\n' "$STATE_DIR"; return 1; }
    printf 'Restoring from %s\n' "$f"
    N_RESTORED=0; N_FAIL=0
    while read -r verb pkg; do
        [[ "$verb" == uninstalled || "$verb" == disabled ]] || continue
        safe_pkg "$pkg" || continue
        if [[ "$verb" == uninstalled ]]; then
            out="$(gsh "cmd package install-existing --user 0 '${pkg}'")"
            grep -qi 'installed for user' <<<"$out" || out="$(gsh "pm install-existing --user 0 '${pkg}'")"
            if grep -qi 'installed for user' <<<"$out"; then N_RESTORED=$(( N_RESTORED + 1 )); printf 'restored %s\n' "$pkg"
            else N_FAIL=$(( N_FAIL + 1 )); printf 'could not restore %s (user apps need reinstalling): %s\n' "$pkg" "$(head -c 120 <<<"$out" | tr '\n' ' ')"; fi
        else
            out="$(gsh "pm enable --user 0 '${pkg}'")"
            if grep -qi 'enabled' <<<"$out"; then N_RESTORED=$(( N_RESTORED + 1 )); printf 'enabled %s\n' "$pkg"
            else N_FAIL=$(( N_FAIL + 1 )); printf 'could not enable %s\n' "$pkg"; fi
        fi
    done <"$f"
    printf 'Restored %d, %d problem(s).\n' "$N_RESTORED" "$N_FAIL"
    (( N_FAIL == 0 ))
}

print_dry_plan() {
    local i=0
    log_info "Dry run: these commands would run inside the container (nothing is executed):"
    for i in $(selected_indexes); do
        printf '    sudo waydroid shell -- pm uninstall --user 0 %s   (fallback: pm disable-user --user 0)\n' "${IT_PKG[$i]}"
    done
    log_info "A log would be saved to ${STATE_DIR}/removed-<timestamp>.txt"
}

print_summary() {
    # $1 = listed|dry-run|removed|restored|cancelled|none|failed
    press_enter_to_continue "Press Enter to view summary..."
    printf '\n'
    box_top "Debloat Summary" "v${SCRIPT_VERSION}"
    case "$1" in
        listed)    box_status_row "✔" "$C_GREEN" "Listing complete: nothing was changed." ;;
        dry-run)   box_status_row "✔" "$C_GREEN" "Dry run complete: nothing was changed." ;;
        removed)   box_status_row "✔" "$C_GREEN" "${N_OK} app(s) removed/disabled for user 0." ;;
        restored)  box_status_row "✔" "$C_GREEN" "${N_RESTORED} app(s) restored." ;;
        cancelled) box_status_row "!" "$C_YELLOW" "Cancelled; nothing was changed." ;;
        none)      box_status_row "!" "$C_YELLOW" "Nothing selected; nothing was changed." ;;
        *)         box_status_row "✖" "$C_RED" "Not completed (${N_FAIL} failure(s)); see messages above." ;;
    esac
    box_divider
    [[ -n "$LOG_FILE" ]] && box_row "Log:     ${LOG_FILE}"
    box_row "Undo:    ./scripts/${SCRIPT_NAME} --restore"
    box_row "Verify:  sudo waydroid shell -- pm list packages | grep <pkg>"
    box_bottom
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

main() {
    while (( $# > 0 )); do
        case "$1" in
            --list)       LIST_ONLY=1 ;;
            --dry-run)    DRY_RUN=1 ;;
            --simple)     SIMPLE=1 ;;
            --restore)
                RESTORE=1
                if (( $# > 1 )) && [[ "$2" != -* ]]; then RESTORE_FILE="$2"; shift; fi
                ;;
            --yes|-y|--non-interactive) ASSUME_YES=1 ;;
            --no-anim)    NO_ANIM=1 ;;
            -h|--help)    usage; exit 0 ;;
            --)           shift; break ;;
            *) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
        esac
        shift
    done
    if (( $# > 0 )); then printf 'Unexpected argument: %s\n' "$1" >&2; usage >&2; exit 2; fi
    if (( RESTORE && (LIST_ONLY || DRY_RUN) )); then
        printf -- '--restore cannot be combined with --list or --dry-run.\n' >&2; exit 2
    fi
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        printf 'Do not run this script as root or with sudo.\n' >&2
        exit 1
    fi
    command -v waydroid >/dev/null 2>&1 || { printf 'waydroid is not installed.\n' >&2; exit 1; }

    if (( LIST_ONLY )); then MODE_DESCRIPTION="list mode  ·  nothing will be changed"; TOTAL_STEPS=3
    elif (( DRY_RUN )); then MODE_DESCRIPTION="dry-run mode  ·  nothing will be changed"; TOTAL_STEPS=4
    elif (( RESTORE )); then MODE_DESCRIPTION="restore mode  ·  bring removed apps back"; TOTAL_STEPS=3
    else MODE_DESCRIPTION="debloat mode  ·  per-user, reversible"; TOTAL_STEPS=5; fi

    setup_traps
    ui_init
    ui_play_banner_animation
    printf '\n'
    box_top "Waydroid Debloat" "v${SCRIPT_VERSION}"
    box_row "${BOOT_OS:-Linux} · ${BOOT_DISPLAY:-No display} · ${MODE_DESCRIPTION}"
    box_bottom

    step_begin "Checking the Waydroid session"
    refresh_session_state
    local want_live=1
    (( LIST_ONLY || DRY_RUN )) && want_live=0
    if (( SESSION_RUNNING )); then
        log_ok "Waydroid session is RUNNING."
    elif (( want_live || RESTORE )); then
        log_warn "The Waydroid session is not running."
        if confirm "Start Waydroid (waydroid show-full-ui) now?"; then
            run_with_spinner "Starting Waydroid session" start_session || { log_fail "Could not start a session."; print_summary failed; exit 1; }
        else
            print_summary cancelled; return 0
        fi
    else
        log_warn "Session not running: showing the built-in catalog only."
    fi
    if root_ok; then HAVE_ROOT=1
    elif (( (want_live || RESTORE) )) || { [[ -t 0 ]] && (( SESSION_RUNNING )); }; then
        ensure_sudo && HAVE_ROOT=1
    fi

    if (( RESTORE )); then
        step_begin "Restoring apps"
        (( HAVE_ROOT )) || { log_fail "sudo is required to restore."; print_summary failed; exit 1; }
        confirm "Restore the apps listed in the newest removal log?" || { print_summary cancelled; return 0; }
        if run_with_spinner "Restoring apps" restore_from_log; then print_summary restored; return 0; fi
        print_summary failed; exit 1
    fi

    step_begin "Querying installed packages"
    if (( HAVE_ROOT && SESSION_RUNNING )); then
        if ! run_with_spinner "Reading pm list packages" query_packages; then
            log_fail "Could not read the package list."; print_summary failed; exit 1
        fi
    else
        log_warn "No live package query (no running session or sudo): listing the built-in catalog, not verified against your container."
    fi
    build_items
    if (( ${#IT_PKG[@]} == 0 )); then
        log_ok "No removable candidates found; the container is already clean."
        print_summary none; return 0
    fi

    if (( LIST_ONLY )); then
        step_begin "Listing"
        print_list
        print_summary listed; return 0
    fi

    if (( ! VERIFIED_LIVE )); then
        if (( DRY_RUN )); then
            log_info "Dry run uses the built-in catalog (no live query)."
        else
            log_fail "A live package list is required to remove anything."; print_summary failed; exit 1
        fi
    fi

    step_begin "Choosing apps"
    if (( ASSUME_YES )); then
        log_info "--yes: using the pre-selected recommended items only."
    elif can_raw_keys; then
        select_spacebar || { log_warn "Selection cancelled."; print_summary cancelled; return 0; }
    elif [[ -t 0 ]]; then
        log_info "Raw key input unavailable: using the numbered list."
        select_numbered || { log_warn "Selection cancelled."; print_summary cancelled; return 0; }
    else
        log_info "No interactive terminal: using the pre-selected recommended items (use --list to inspect)."
        if (( ! DRY_RUN )); then print_summary cancelled; return 0; fi
    fi

    if [[ -z "$(selected_indexes)" ]]; then print_summary none; return 0; fi
    if (( DRY_RUN )); then
        step_begin "Planning"
        print_dry_plan
        print_summary dry-run; return 0
    fi

    confirm_core || { print_summary cancelled; return 0; }
    if [[ -z "$(selected_indexes)" ]]; then print_summary none; return 0; fi
    local n=0 i=0
    for i in $(selected_indexes); do n=$(( n + 1 )); printf '    - %s (%s)\n' "${IT_LABEL[$i]}" "${IT_PKG[$i]}"; done
    step_begin "Removing apps"
    confirm "Remove/disable these ${n} app(s) for user 0? (logged; --restore brings them back)" || { print_summary cancelled; return 0; }
    if run_with_spinner "Removing ${n} app(s)" apply_removals; then
        print_summary removed
    else
        print_summary failed; exit 1
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
