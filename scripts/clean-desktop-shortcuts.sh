#!/usr/bin/env bash
#
# clean-desktop-shortcuts.sh - remove the host menu/desktop entries that Waydroid
# generates for every Android app, and keep them from coming back.
#
# How Waydroid creates them (read from /usr/lib/waydroid/tools/services/
# user_manager.py, there is no waydroid.cfg switch for it): the Waydroid
# *session* writes ~/.local/share/applications/waydroid.<package>.desktop
# (Exec=waydroid app launch <package>, Categories=X-WayDroid-App) every time
# Android reports the user unlocked (each session start) and whenever a package
# is installed or changed, and it deletes entries of removed apps. So simply
# deleting the files is undone at the next session start or app install.
#
# What this script does:
#   * backs up (outside the repo) and removes only user-owned
#     waydroid.*.desktop files whose Exec/Categories prove Waydroid made them;
#   * optionally installs a USER systemd path unit that re-runs this script in
#     --sweep mode whenever such a file appears, so they are removed (with a
#     backup) as soon as Waydroid recreates them;
#   * --restore puts a backup back. Package-owned entries (Waydroid.desktop,
#     waydroid.app.install.desktop, waydroid.market.desktop under /usr/share)
#     are never touched. `waydroid app launch <pkg>` keeps working without
#     the entries.
#
# Backups: ~/.local/state/waydroid-toolkit/desktop-shortcuts-backup/backup-<timestamp>/
# Units:   ~/.config/systemd/user/waydroid-toolkit-shortcuts.{path,service}
#
# Usage: ./scripts/clean-desktop-shortcuts.sh [--diagnose] [--clean] [--watch-on]
#        [--watch-off] [--watch] [--watch-stop] [--keep-main] [--restore [DIR]] [--sweep]
#        [--dry-run] [--yes] [--no-anim]
#

set -Eeuo pipefail

SCRIPT_NAME="clean-desktop-shortcuts.sh"
SCRIPT_VERSION="1.0.0"
SYSTEM_TYPE=""
MODE_DESCRIPTION=""

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TOOLKIT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
UI_LIB="${TOOLKIT_ROOT}/lib/ui.sh"
SELF="${SCRIPT_DIR}/${SCRIPT_NAME}"

if [[ ! -r "$UI_LIB" ]]; then
    printf 'Error: shared UI library not found: %s\n' "$UI_LIB" >&2
    exit 1
fi

# shellcheck source=../lib/ui.sh
source "$UI_LIB"

DATA_HOME="${XDG_DATA_HOME:-${HOME:-/root}/.local/share}"
CONFIG_HOME="${XDG_CONFIG_HOME:-${HOME:-/root}/.config}"
APPS_DIR="${WAYDROID_USER_APPS_DIR:-${DATA_HOME}/applications}"
LOCAL_APPS_DIR="${WAYDROID_LOCAL_APPS_DIR:-/usr/local/share/applications}"
SYSTEM_APPS_DIR="${WAYDROID_SYSTEM_APPS_DIR:-/usr/share/applications}"
BACKUP_ROOT="${WAYDROID_TOOLKIT_STATE_DIR:-${XDG_STATE_HOME:-${HOME:-/root}/.local/state}/waydroid-toolkit}/desktop-shortcuts-backup"
UNIT_DIR="${WAYDROID_USER_UNIT_DIR:-${CONFIG_HOME}/systemd/user}"
UNIT_BASE="waydroid-toolkit-shortcuts"
PATH_UNIT="${UNIT_BASE}.path"
SERVICE_UNIT="${UNIT_BASE}.service"

KEEP_MAIN=0
ACTION=""            # menu|diagnose|clean|watch-on|watch-off|restore|sweep
RESTORE_DIR=""
DRY_RUN=0
ASSUME_YES=0
NO_ANIM="${NO_ANIM:-0}"
UI_NO_ALT_SCREEN=1

MATCHES=()
N_REMOVED=0
LAST_BACKUP=""
SUMMARY_NOTE=""

usage() {
    cat <<EOF
${C_BOLD:-}Usage:${C_RESET:-} ./scripts/${SCRIPT_NAME} [OPTIONS]

Remove Waydroid-generated host shortcuts (waydroid.<package>.desktop) and stop
them from reappearing. No option: interactive menu.

Options:
  --diagnose        Report existing entries, how Waydroid regenerates them and
                    the state of the auto-block watcher; change nothing
  --clean           Back up and remove the existing entries
  --watch-on        Install + enable a user systemd path unit that re-runs
                    --sweep whenever Waydroid recreates an entry
  --watch-off       Disable and remove that unit (backed up first)
  --watch           Start a lightweight background watcher (inotifywait if installed,
                    else a 5s polling loop; PID file, clean stop with --watch-stop)
  --watch-stop      Stop that watcher
  --keep-main       Keep the main Waydroid launcher; remove only per-app/game/browser entries
  --restore [DIR]   Put back a backup (default: newest); turn the watcher off first
  --sweep           Non-interactive removal used by the watcher (backs up first)
  --dry-run         Show what would happen; change nothing
  --yes, -y, --non-interactive
                    Auto-confirm prompts
  --no-anim         Static UI
  -h, --help        Show this help and exit

Backups: ${BACKUP_ROOT}/backup-<timestamp>/
Package-owned entries under ${SYSTEM_APPS_DIR} are never touched.
Exit codes: 0 success, 1 failure, 2 usage error, 130 interrupted.
EOF
}

diag_line() { printf '  %s %s: %s\n' "$(badge_styled "$1")" "$2" "$3"; }

# ---------------------------------------------------------------------------
# Matching
# ---------------------------------------------------------------------------

is_main_launcher() {
    # The main Waydroid launcher (full UI), not a per-app entry.
    grep -Eq '^Exec=waydroid[[:space:]]+(show-full-ui|first-launch)' "$1" 2>/dev/null
}

is_waydroid_entry() {
    # True only for regular, user-owned *.desktop files whose Exec/Icon/Categories
    # show Waydroid generated them (per-app launch/intent, X-WayDroid-App, or an
    # icon from Waydroid's data dir). With --keep-main the main launcher is spared.
    local f="$1"
    [[ -f "$f" && ! -L "$f" && -O "$f" ]] || return 1
    case "$f" in *.desktop) ;; *) return 1 ;; esac
    if (( KEEP_MAIN )) && is_main_launcher "$f"; then return 1; fi
    grep -Eq '^Exec=waydroid[[:space:]]+(app[[:space:]]+(launch|intent)|show-full-ui|first-launch)|^Categories=.*X-WayDroid-App|^Icon=.*/waydroid/data/icons/' "$f" 2>/dev/null
}

collect_matches() {
    local f="" d=""
    MATCHES=()
    for d in "$APPS_DIR" "$LOCAL_APPS_DIR"; do
        [[ -d "$d" ]] || continue
        for f in "$d"/*.desktop; do
            [[ -e "$f" ]] || continue
            if is_waydroid_entry "$f"; then
                if [[ -w "$d" ]]; then MATCHES+=("$f"); fi
            fi
        done
    done
    return 0
}

entry_name() { awk -F= '$1=="Name" {print $2; exit}' "$1" 2>/dev/null || true; }

# ---------------------------------------------------------------------------
# Backup / remove / restore
# ---------------------------------------------------------------------------

make_backup() {
    # make_backup <file>...: copy into a fresh backup dir with a manifest.
    local ts="" f="" n=0
    ts="$(date +%Y%m%d-%H%M%S-%N)"
    LAST_BACKUP="${BACKUP_ROOT}/backup-${ts}"
    mkdir -p -- "$LAST_BACKUP" || return 1
    : >"${LAST_BACKUP}/MANIFEST"
    for f in "$@"; do
        n=$(( n + 1 ))
        cp -p -- "$f" "${LAST_BACKUP}/${n}-$(basename -- "$f")" || return 1
        printf '%s\t%s\n' "${n}-$(basename -- "$f")" "$f" >>"${LAST_BACKUP}/MANIFEST"
    done
    printf 'Backup: %s (%d file(s))\n' "$LAST_BACKUP" "$n"
}

refresh_desktop_db() {
    command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$APPS_DIR" >/dev/null 2>&1 || true
    return 0
}

remove_matches() {
    # Backup first, then remove. If the backup fails nothing is removed.
    local f=""
    N_REMOVED=0
    collect_matches
    (( ${#MATCHES[@]} > 0 )) || { printf 'No Waydroid-generated entries found.\n'; return 0; }
    if (( DRY_RUN )); then
        for f in "${MATCHES[@]}"; do printf '[DRY-RUN] would back up and remove %s (%s)\n' "$f" "$(entry_name "$f")"; done
        return 0
    fi
    make_backup "${MATCHES[@]}" || { printf 'Backup failed; nothing was removed.\n'; return 1; }
    for f in "${MATCHES[@]}"; do
        if rm -f -- "$f"; then N_REMOVED=$(( N_REMOVED + 1 )); printf 'removed %s\n' "$f"
        else printf 'could not remove %s\n' "$f"; fi
    done
    refresh_desktop_db
    printf 'Removed %d of %d.\n' "$N_REMOVED" "${#MATCHES[@]}"
    (( N_REMOVED == ${#MATCHES[@]} ))
}

latest_backup() {
    local d=""
    for d in "$BACKUP_ROOT"/backup-*; do [[ -d "$d" ]] && printf '%s\n' "$d"; done | LC_ALL=C sort | tail -n 1
}

restore_backup() {
    local dir="${RESTORE_DIR}" name="" dest="" n=0 destdir=""
    [[ -n "$dir" ]] || dir="$(latest_backup || true)"
    [[ -n "$dir" && -f "${dir}/MANIFEST" ]] || { printf 'No backup found in %s.\n' "$BACKUP_ROOT"; return 1; }
    printf 'Restoring from %s\n' "$dir"
    if (( DRY_RUN )); then
        while IFS=$'\t' read -r name dest; do printf '[DRY-RUN] would restore %s\n' "$dest"; done <"${dir}/MANIFEST"
        return 0
    fi
    while IFS=$'\t' read -r name dest; do
        [[ -n "$name" && -f "${dir}/${name}" ]] || continue
        destdir="$(dirname -- "$dest")"
        # Only put files back into the directories this script manages.
        [[ "$destdir" == "$APPS_DIR" || "$destdir" == "$LOCAL_APPS_DIR" ]] || { printf 'skipping %s (unexpected location)\n' "$dest"; continue; }
        case "$dest" in *.desktop) ;; *) printf 'skipping %s (unexpected name)\n' "$dest"; continue ;; esac
        mkdir -p -- "$destdir" 2>/dev/null || true
        if cp -p -- "${dir}/${name}" "$dest"; then n=$(( n + 1 )); printf 'restored %s\n' "$dest"
        else printf 'could not restore %s\n' "$dest"; fi
    done <"${dir}/MANIFEST"
    refresh_desktop_db
    printf 'Restored %d file(s).\n' "$n"
    (( n > 0 ))
}

# ---------------------------------------------------------------------------
# Watcher (user systemd path unit)
# ---------------------------------------------------------------------------

watcher_state() {
    # Prints: absent | inactive | active
    if [[ ! -f "${UNIT_DIR}/${PATH_UNIT}" ]]; then echo absent; return 0; fi
    if systemctl --user is-active --quiet "$PATH_UNIT" 2>/dev/null; then echo active; else echo inactive; fi
}

write_units() {
    # write_units <dir>
    local d="$1"
    cat >"${d}/${PATH_UNIT}" <<EOF
[Unit]
Description=Remove Waydroid-generated desktop shortcuts when they appear (waydroid-toolkit)

[Path]
PathExistsGlob=${APPS_DIR}/waydroid.*.desktop
PathChanged=${APPS_DIR}
Unit=${SERVICE_UNIT}

[Install]
WantedBy=default.target
EOF
    cat >"${d}/${SERVICE_UNIT}" <<EOF
[Unit]
Description=Sweep Waydroid-generated desktop shortcuts (waydroid-toolkit)

[Service]
Type=oneshot
ExecStart=${SELF} --sweep --yes --no-anim
EOF
}

watch_on() {
    local tmp="" f="" ts=""
    [[ "$APPS_DIR" != *[[:space:]]* && "$SELF" != *[[:space:]]* ]] || { printf 'Paths with spaces are not supported in the unit files.\n'; return 1; }
    [[ -x "$SELF" ]] || { printf '%s is not executable.\n' "$SELF"; return 1; }
    command -v systemctl >/dev/null 2>&1 || { printf 'systemctl not found.\n'; return 1; }
    systemctl --user show-environment >/dev/null 2>&1 || { printf 'No user systemd instance is reachable.\n'; return 1; }
    if (( DRY_RUN )); then
        printf '[DRY-RUN] would write %s/{%s,%s} (watching %s) and run: systemctl --user enable --now %s\n' "$UNIT_DIR" "$PATH_UNIT" "$SERVICE_UNIT" "$APPS_DIR" "$PATH_UNIT"
        return 0
    fi
    ensure_tmp_dir || return 1
    tmp="${TMP_DIR}/units"; mkdir -p -- "$tmp" || return 1
    write_units "$tmp" || return 1
    if command -v systemd-analyze >/dev/null 2>&1; then
        systemd-analyze --user verify "${tmp}/${PATH_UNIT}" "${tmp}/${SERVICE_UNIT}" 2>&1 | grep -v -i 'not found\|No such' | head -n 5 || true
    fi
    mkdir -p -- "$UNIT_DIR" || return 1
    ts="$(date +%Y%m%d-%H%M%S-%N)"
    for f in "$PATH_UNIT" "$SERVICE_UNIT"; do
        if [[ -f "${UNIT_DIR}/${f}" ]]; then
            mkdir -p -- "${BACKUP_ROOT}/units-${ts}" && cp -p -- "${UNIT_DIR}/${f}" "${BACKUP_ROOT}/units-${ts}/${f}" || return 1
        fi
    done
    cp -- "${tmp}/${PATH_UNIT}" "${UNIT_DIR}/${PATH_UNIT}" && cp -- "${tmp}/${SERVICE_UNIT}" "${UNIT_DIR}/${SERVICE_UNIT}" || return 1
    if ! { systemctl --user daemon-reload && systemctl --user enable --now "$PATH_UNIT"; }; then
        printf 'systemctl failed; removing the new unit files again.\n'
        rm -f -- "${UNIT_DIR}/${PATH_UNIT}" "${UNIT_DIR}/${SERVICE_UNIT}"
        systemctl --user daemon-reload || true
        return 1
    fi
    printf 'Watcher enabled: %s (state: %s)\n' "$PATH_UNIT" "$(watcher_state)"
}

watch_off() {
    local ts="" f=""
    [[ -f "${UNIT_DIR}/${PATH_UNIT}" || -f "${UNIT_DIR}/${SERVICE_UNIT}" ]] || { printf 'The watcher is not installed.\n'; return 0; }
    if (( DRY_RUN )); then printf '[DRY-RUN] would disable %s and remove its unit files\n' "$PATH_UNIT"; return 0; fi
    ts="$(date +%Y%m%d-%H%M%S-%N)"
    mkdir -p -- "${BACKUP_ROOT}/units-${ts}" || return 1
    for f in "$PATH_UNIT" "$SERVICE_UNIT"; do
        [[ -f "${UNIT_DIR}/${f}" ]] && cp -p -- "${UNIT_DIR}/${f}" "${BACKUP_ROOT}/units-${ts}/${f}"
    done
    systemctl --user disable --now "$PATH_UNIT" >/dev/null 2>&1 || true
    systemctl --user stop "$SERVICE_UNIT" >/dev/null 2>&1 || true
    rm -f -- "${UNIT_DIR}/${PATH_UNIT}" "${UNIT_DIR}/${SERVICE_UNIT}"
    systemctl --user daemon-reload >/dev/null 2>&1 || true
    printf 'Watcher removed (unit copies kept in %s)\n' "${BACKUP_ROOT}/units-${ts}"
}

# ---------------------------------------------------------------------------
# Opt-in background watcher (no systemd needed): inotifywait or polling
# ---------------------------------------------------------------------------

WATCH_PIDFILE="${BACKUP_ROOT}/watch.pid"

watch_pid() {
    local p=""
    [[ -f "$WATCH_PIDFILE" ]] && p="$(cat "$WATCH_PIDFILE" 2>/dev/null || true)"
    if [[ "$p" =~ ^[0-9]+$ ]] && kill -0 "$p" 2>/dev/null && grep -q 'clean-desktop-shortcuts' "/proc/${p}/cmdline" 2>/dev/null; then
        printf '%s' "$p"
    fi
    return 0
}

watch_loop() {
    # Internal (--watch-run): runs detached; removes its PID file on exit.
    mkdir -p -- "$BACKUP_ROOT" "$APPS_DIR" || exit 1
    printf '%s\n' "$$" >"$WATCH_PIDFILE"
    trap 'rm -f -- "$WATCH_PIDFILE"; pkill -P "$$" 2>/dev/null || true; exit 0' INT TERM HUP
    local mode=poll
    command -v inotifywait >/dev/null 2>&1 && mode=inotify
    printf '[%s] watcher started (%s) on %s\n' "$(date +%T)" "$mode" "$APPS_DIR"
    while true; do
        remove_matches >/dev/null 2>&1 || true
        if [[ "$mode" == inotify ]]; then
            inotifywait -qq -t 60 -e create -e moved_to -e close_write "$APPS_DIR" 2>/dev/null || true
            sleep 1
        else
            sleep 5 &
            wait $! || true
        fi
    done
}

watch_start() {
    local p=""
    p="$(watch_pid)"
    [[ -z "$p" ]] || { printf 'Watcher already running (pid %s).\n' "$p"; return 0; }
    if (( DRY_RUN )); then printf '[DRY-RUN] would start a background watcher on %s (%s)\n' "$APPS_DIR" "$(command -v inotifywait >/dev/null 2>&1 && echo inotifywait || echo 'polling every 5s')"; return 0; fi
    mkdir -p -- "$BACKUP_ROOT" || return 1
    local args=(--watch-run); (( KEEP_MAIN )) && args+=(--keep-main)
    setsid -f "$SELF" "${args[@]}" >>"${BACKUP_ROOT}/watch.log" 2>&1 </dev/null
    sleep 1
    p="$(watch_pid)"
    [[ -n "$p" ]] || { printf 'Watcher did not start; see %s/watch.log\n' "$BACKUP_ROOT"; return 1; }
    printf 'Watcher running (pid %s, %s). Stop with --watch-stop.\n' "$p" "$(command -v inotifywait >/dev/null 2>&1 && echo inotifywait || echo polling)"
}

watch_stop() {
    local p=""
    p="$(watch_pid)"
    [[ -n "$p" ]] || { rm -f -- "$WATCH_PIDFILE"; printf 'No background watcher is running.\n'; return 0; }
    if (( DRY_RUN )); then printf '[DRY-RUN] would stop watcher pid %s\n' "$p"; return 0; fi
    kill "$p" 2>/dev/null || true
    sleep 1
    rm -f -- "$WATCH_PIDFILE"
    printf 'Watcher stopped (pid %s).\n' "$p"
}

run_watch_start() { run_with_spinner "Starting the background watcher" watch_start || return 1; SUMMARY_NOTE="background watcher running"; }
run_watch_stop()  { run_with_spinner "Stopping the background watcher" watch_stop || return 1; SUMMARY_NOTE="background watcher stopped"; }

# ---------------------------------------------------------------------------
# Diagnose
# ---------------------------------------------------------------------------

cmd_diagnose() {
    log_step "Existing Waydroid-generated entries"
    local f="" n=0 d="" st="" b=0 fav=""
    collect_matches
    for f in "${MATCHES[@]:-}"; do
        [[ -n "$f" ]] || continue
        n=$(( n + 1 ))
        diag_line WARN "Entry" "$(basename -- "$f")  [$(entry_name "$f")]"
    done
    (( n )) || diag_line PASS "User entries" "none in ${APPS_DIR}"
    [[ -d "$LOCAL_APPS_DIR" ]] && { ls "$LOCAL_APPS_DIR"/waydroid.*.desktop >/dev/null 2>&1 && diag_line WARN "${LOCAL_APPS_DIR}" "has waydroid.* entries (only user-owned writable ones are managed)" || diag_line PASS "${LOCAL_APPS_DIR}" "no waydroid.* entries"; }
    for d in "$SYSTEM_APPS_DIR"/[Ww]aydroid*.desktop; do
        [[ -e "$d" ]] && diag_line PASS "Package-owned (kept)" "$(basename -- "$d")"
    done

    log_step "Why they come back"
    log_info "  The Waydroid session rewrites ${APPS_DIR}/waydroid.<package>.desktop at every session start (user unlocked)"
    log_info "  and on every app install/update, and there is no waydroid.cfg option to disable it. Deleting the files alone"
    log_info "  is therefore temporary; the optional watcher below removes them again as soon as they reappear."
    if pgrep -u "$(id -u)" -f 'waydroid session' >/dev/null 2>&1; then
        diag_line WARN "Waydroid session" "running: new entries can appear on any app install"
    else
        diag_line PASS "Waydroid session" "not running"
    fi

    log_step "Auto-block watcher and backups"
    st="$(watcher_state)"
    case "$st" in
        active)   diag_line PASS "Watcher" "${PATH_UNIT} is active (entries are swept when they appear)" ;;
        inactive) diag_line WARN "Watcher" "unit files exist but ${PATH_UNIT} is not active" ;;
        *)        diag_line WARN "Watcher" "not installed: entries return at the next session start (--watch-on)" ;;
    esac
    st="$(watch_pid)"
    if [[ -n "$st" ]]; then diag_line PASS "Background watcher" "running (pid ${st})"; else diag_line WARN "Background watcher" "not running (--watch; $(command -v inotifywait >/dev/null 2>&1 && echo inotifywait || echo 'polling, inotifywait not installed'))"; fi
    for d in "$BACKUP_ROOT"/backup-*; do [[ -d "$d" ]] && b=$(( b + 1 )); done
    diag_line PASS "Backups" "${b} in ${BACKUP_ROOT}"
    if command -v gsettings >/dev/null 2>&1; then
        fav="$(gsettings get org.gnome.shell favorite-apps 2>/dev/null || true)"
        grep -q 'waydroid\.' <<<"$fav" && diag_line WARN "GNOME dash favorites" "contain waydroid.* entries (unpin them in the dash)"
    fi
    log_info "  waydroid-net.sh, LXC_USE_NFT and /var/lib/waydroid/images/ are not touched; 'waydroid app launch <pkg>' still works."
}

# ---------------------------------------------------------------------------
# Menu, summary, main
# ---------------------------------------------------------------------------

run_clean() {
    collect_matches
    if (( ${#MATCHES[@]} == 0 )); then log_ok "No Waydroid-generated entries to remove."; return 0; fi
    local f=""
    for f in "${MATCHES[@]}"; do printf '    - %s  [%s]\n' "$(basename -- "$f")" "$(entry_name "$f")"; done
    confirm "Back up and remove these ${#MATCHES[@]} entries? (undo with --restore)" || return 2
    run_with_spinner "Removing ${#MATCHES[@]} Waydroid shortcut(s)" remove_matches || return 1
    SUMMARY_NOTE="${N_REMOVED} entr$([[ $N_REMOVED == 1 ]] && echo y || echo ies) removed"
    if [[ "$(watcher_state)" != active ]]; then
        log_warn "Waydroid will recreate them at the next session start or app install unless the watcher is on."
    fi
    return 0
}

run_watch_on() {
    confirm "Install and enable the user systemd watcher (${PATH_UNIT}) that removes new Waydroid shortcuts automatically?" || return 2
    run_with_spinner "Installing the shortcut watcher" watch_on || return 1
    SUMMARY_NOTE="watcher enabled"
}

run_watch_off() {
    confirm "Disable and remove the shortcut watcher?" || return 2
    run_with_spinner "Removing the shortcut watcher" watch_off || return 1
    SUMMARY_NOTE="watcher removed"
}

run_restore() {
    local dir="${RESTORE_DIR}"
    [[ -n "$dir" ]] || dir="$(latest_backup || true)"
    [[ -n "$dir" ]] || { log_fail "No backup found in ${BACKUP_ROOT}."; return 1; }
    log_info "Backup to restore: ${dir}"
    if [[ "$(watcher_state)" == active ]]; then
        log_warn "The watcher is active and would remove restored entries again."
        if confirm "Turn the watcher off first?"; then run_with_spinner "Removing the shortcut watcher" watch_off || return 1; fi
    fi
    confirm "Restore the entries from this backup (existing files with the same name are overwritten)?" || return 2
    run_with_spinner "Restoring shortcuts" restore_backup || return 1
    SUMMARY_NOTE="entries restored"
}

run_menu() {
    local pick="" rc=0
    while true; do
        cat <<'EOF'

  [1] Diagnose                       [2] Remove existing shortcuts
  [3] Enable auto-block watcher      [4] Disable auto-block watcher
  [5] Restore from backup            [6] Start background watcher
  [7] Stop background watcher        [0] Done
EOF
        read -r -p "  Select an option [0-7]: " pick || return 0
        rc=0
        case "$pick" in
            1) cmd_diagnose ;;
            2) run_clean || rc=$? ;;
            3) run_watch_on || rc=$? ;;
            4) run_watch_off || rc=$? ;;
            5) run_restore || rc=$? ;;
            6) run_watch_start || rc=$? ;;
            7) run_watch_stop || rc=$? ;;
            0|q|Q) return 0 ;;
            *) printf "  Invalid selection '%s'. Enter a number from 0 to 7.\n" "$pick"; continue ;;
        esac
        (( rc == 0 || rc == 2 )) || log_warn "That action did not complete."
        press_enter_to_continue
    done
}

print_summary() {
    # $1 = ok|dry-run|cancelled|failed
    press_enter_to_continue "Press Enter to view summary..."
    printf '\n'
    box_top "Desktop Shortcuts Summary" "v${SCRIPT_VERSION}"
    case "$1" in
        ok)        box_status_row "✔" "$C_GREEN" "Done${SUMMARY_NOTE:+: ${SUMMARY_NOTE}}." ;;
        dry-run)   box_status_row "✔" "$C_GREEN" "Dry run complete: nothing was changed." ;;
        cancelled) box_status_row "!" "$C_YELLOW" "Cancelled; nothing was changed." ;;
        *)         box_status_row "✖" "$C_RED" "Not completed; see messages above." ;;
    esac
    box_divider
    [[ -n "$LAST_BACKUP" ]] && box_row "Backup:   ${LAST_BACKUP}"
    box_row "systemd watcher: $(watcher_state)"
    box_row "Undo:     ./scripts/${SCRIPT_NAME} --restore"
    box_bottom
}

main() {
    while (( $# > 0 )); do
        case "$1" in
            --diagnose)  ACTION=diagnose ;;
            --clean)     ACTION=clean ;;
            --watch-on)  ACTION=watch-on ;;
            --watch-off) ACTION=watch-off ;;
            --sweep)     ACTION=sweep ;;
            --watch)     ACTION=watch ;;
            --watch-stop) ACTION=watch-stop ;;
            --watch-run) ACTION=watch-run ;;
            --keep-main) KEEP_MAIN=1 ;;
            --restore)
                ACTION=restore
                if (( $# > 1 )) && [[ "$2" != -* ]]; then RESTORE_DIR="$2"; shift; fi ;;
            --dry-run)   DRY_RUN=1 ;;
            --yes|-y|--non-interactive) ASSUME_YES=1 ;;
            --no-anim)   NO_ANIM=1 ;;
            -h|--help)   usage; exit 0 ;;
            --)          shift; break ;;
            *) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
        esac
        shift
    done
    if (( $# > 0 )); then printf 'Unexpected argument: %s\n' "$1" >&2; usage >&2; exit 2; fi
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then printf 'Do not run this script as root or with sudo.\n' >&2; exit 1; fi
    if [[ -n "$RESTORE_DIR" && ! -f "${RESTORE_DIR}/MANIFEST" ]]; then
        printf "Not a backup directory (no MANIFEST): %s\n" "$RESTORE_DIR" >&2; exit 2
    fi

    # The watcher runs this without a terminal: no banner, minimal output.
    if [[ "$ACTION" == sweep ]]; then
        mkdir -p -- "$BACKUP_ROOT" || exit 1
        remove_matches || exit 1
        exit 0
    fi

    if [[ "$ACTION" == watch-run ]]; then watch_loop; fi

    [[ -n "$ACTION" ]] || ACTION=menu
    if (( DRY_RUN )); then MODE_DESCRIPTION="${ACTION} mode  ·  dry run"
    else MODE_DESCRIPTION="${ACTION} mode  ·  Waydroid desktop entries"; fi
    TOTAL_STEPS=3

    setup_traps
    ui_init
    ui_play_banner_animation
    printf '\n'
    box_top "Waydroid Desktop Shortcuts" "v${SCRIPT_VERSION}"
    box_row "${BOOT_OS:-Linux} · ${BOOT_DISPLAY:-No display} · ${MODE_DESCRIPTION}"
    box_bottom

    step_begin "Preparing"
    mkdir -p -- "$BACKUP_ROOT" 2>/dev/null || { log_fail "Cannot create ${BACKUP_ROOT}."; exit 1; }
    collect_matches
    log_info "Found ${#MATCHES[@]} Waydroid-generated entr$([[ ${#MATCHES[@]} == 1 ]] && echo y || echo ies) in ${APPS_DIR}."

    step_begin "Running ${ACTION}"
    local rc=0
    case "$ACTION" in
        diagnose)  cmd_diagnose ;;
        clean)     run_clean || rc=$? ;;
        watch-on)  run_watch_on || rc=$? ;;
        watch-off) run_watch_off || rc=$? ;;
        restore)   run_restore || rc=$? ;;
        watch)     run_watch_start || rc=$? ;;
        watch-stop) run_watch_stop || rc=$? ;;
        menu)      run_menu ;;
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
