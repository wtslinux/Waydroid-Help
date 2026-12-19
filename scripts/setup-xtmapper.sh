#!/usr/bin/env bash
#
# setup-xtmapper.sh - install and start XtMapper (https://github.com/Xtr126/XtMapper, GPL-3.0),
# a free keyboard and mouse mapper, for Waydroid.
#
# This script does not contain or build any mapper code. It only
#   * downloads the APK from XtMapper's own GitHub release into a temp dir under /tmp,
#     verifies it (zip integrity, manifest, package name, SHA256 shown for you to confirm),
#   * installs it into Waydroid with adb and removes the download,
#   * runs the host-side launcher XtMapper generates (`sudo waydroid shell -- sh .../start-waydroid.sh`).
#
# Which build: native Waydroid capture (no nested Cage compositor) is only in builds that include upstream
# PR #237, i.e. the "nightly" pre-release (default here). Stable v2.6.1 predates it and needs the legacy
# cage-xtmapper setup, which upstream no longer maintains; it is available with --stable.
#
# Nothing here touches waydroid-net.sh, LXC_USE_NFT or /var/lib/waydroid/images/. State (what was installed)
# lives in ~/.local/state/waydroid-toolkit/xtmapper/, never in the repository.
#
# Usage: ./scripts/setup-xtmapper.sh [--diagnose] [--install] [--stable] [--start] [--open] [--uninstall]
#        [--dry-run] [--yes] [--no-anim]
#

set -Eeuo pipefail

SCRIPT_NAME="setup-xtmapper.sh"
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

SUDO_REASON="run XtMapper's start script inside the Waydroid container (waydroid shell needs root)"
XT_REPO="Xtr126/XtMapper"
XT_PKG_PREFIX="xtr.keymapper"
STATE_DIR="${WAYDROID_TOOLKIT_STATE_DIR:-${XDG_STATE_HOME:-${HOME:-/root}/.local/state}/waydroid-toolkit}/xtmapper"
INSTALL_LOG="${STATE_DIR}/installed.log"
ADB_SERIAL="${WAYDROID_ADB_SERIAL:-192.168.240.112:5555}"
UI_NO_ALT_SCREEN=1

ACTION=""
CHANNEL="nightly"
DRY_RUN=0
ASSUME_YES=0
NO_ANIM="${NO_ANIM:-0}"
SUMMARY_NOTE=""
HAVE_ROOT=0
WORK_DIR=""

usage() {
    cat <<EOF
${C_BOLD:-}Usage:${C_RESET:-} ./scripts/${SCRIPT_NAME} [OPTIONS]

Install and start XtMapper (keyboard/mouse mapper, ${XT_REPO}) for Waydroid. No option: interactive menu.

Options:
  --diagnose    Report Waydroid/adb state, whether XtMapper is installed, and whether its host launcher exists
  --install     Download the XtMapper nightly APK (native Waydroid capture) to /tmp, verify, adb install, delete it
  --stable      With --install: use the latest stable release instead (legacy Cage setup, no native capture)
  --start       Run XtMapper's host launcher in the foreground (keep the terminal open while playing)
  --open        Open XtMapper inside Waydroid (to pick Input Mode > Waydroid and create the launcher)
  --uninstall   Remove XtMapper from Waydroid
  --dry-run     Show what would happen; change nothing
  --yes, -y     Auto-confirm prompts (never skips the APK hash confirmation of --install)
  --no-anim     Static UI
  -h, --help    Show this help and exit

Docs: https://xtr126.github.io/XtMapper-docs/waydroid/1-overview/
State: ${STATE_DIR}
Exit codes: 0 success, 1 failure, 2 usage error, 130 interrupted.
EOF
}

diag_line() { printf '  %s %s: %s\n' "$(badge_styled "$1")" "$2" "$3"; }

sanitize_input() {
    local v="${1:-}"
    v="${v//$'\r'/}"
    v="$(printf '%s' "$v" | tr -d '[:cntrl:][:space:]')"
    printf '%s' "${v:0:80}"
}

have() { command -v "$1" >/dev/null 2>&1; }

cleanup_work() { [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]] && rm -rf -- "$WORK_DIR"; WORK_DIR=""; return 0; }

acquire_root() {
    # Never exits: ensure_sudo would end the whole menu on a cancelled prompt.
    HAVE_ROOT=0
    have sudo || return 0
    if sudo -n true 2>/dev/null; then HAVE_ROOT=1; return 0; fi
    if [[ -t 0 && -t 1 ]]; then
        log_info "sudo is needed for this step (Enter at the password prompt cancels it)."
        if sudo -v; then HAVE_ROOT=1; else log_warn "sudo was not granted."; fi
    fi
    return 0
}

adb_ready() {
    have adb || return 1
    timeout 8 adb connect "$ADB_SERIAL" >/dev/null 2>&1 || true
    timeout 6 adb -s "$ADB_SERIAL" get-state >/dev/null 2>&1
}

gadb() { timeout 20 adb -s "$ADB_SERIAL" shell "$@" 2>/dev/null | tr -d '\r' || true; }

xt_package() {
    # prints the installed XtMapper package id (release or debug suffix), empty when not installed
    gadb pm list packages | sed -n 's/^package://p' | grep -E "^${XT_PKG_PREFIX//./\\.}(\\.[a-z]+)?$" | head -n 1 || true
}

# ---------------------------------------------------------------------------
# Release lookup and download
# ---------------------------------------------------------------------------

asset_url() {
    # $1 = nightly | stable. No GitHub API (its unauthenticated rate limit returns 403): nightly has a fixed asset name;
    # for stable the latest tag is read from the /releases/latest redirect and the asset follows XtMapper's naming.
    local tag=""
    if [[ "$1" == nightly ]]; then
        printf 'https://github.com/%s/releases/download/nightly/XtMapper-nightly-debug.apk' "$XT_REPO"
        return 0
    fi
    tag="$(curl -fsSI --max-time 30 "https://github.com/${XT_REPO}/releases/latest" | tr -d '\r' | sed -n 's#^[Ll]ocation: .*/releases/tag/\(.*\)$#\1#p' | head -n 1)"
    [[ "$tag" =~ ^v[0-9][0-9A-Za-z._-]*$ ]] || return 1
    printf 'https://github.com/%s/releases/download/%s/XtMapper-release-%s.apk' "$XT_REPO" "$tag" "$tag"
}

cmd_diagnose() {
    local pkg="" ver="" st="" path=""
    printf '\n'
    diag_line INFO "Session" "${XDG_SESSION_TYPE:-unknown} / ${XDG_CURRENT_DESKTOP:-unknown} (native capture needs a Wayland compositor)"
    if [[ "${XDG_SESSION_TYPE:-}" != wayland ]]; then diag_line WARN "Wayland" "not a Wayland session; XtMapper's Waydroid capture attaches to the Wayland compositor"; fi
    if have waydroid; then
        st="$(timeout 8 waydroid status 2>/dev/null || true)"
        diag_line "$(grep -Eq '^Session:[[:space:]]*RUNNING' <<<"$st" && echo OK || echo WARN)" "Waydroid session" "$(awk -F: '$1=="Session"{gsub(/^[ \t]+/,"",$2); print $2}' <<<"$st")"
    else
        diag_line FAIL "waydroid" "not installed"
    fi
    if have adb; then
        if adb_ready; then diag_line OK "adb" "connected to ${ADB_SERIAL}"; else diag_line WARN "adb" "${ADB_SERIAL} not reachable (run scripts/setup-wireless-adb.sh --enable)"; fi
    else
        diag_line WARN "adb" "not installed (sudo apt install adb)"
    fi
    have curl && diag_line OK "curl" "available" || diag_line FAIL "curl" "missing"
    if adb_ready; then
        pkg="$(xt_package)"
        if [[ -n "$pkg" ]]; then
            ver="$(gadb dumpsys package "$pkg" | sed -n 's/^ *versionName=//p' | head -n 1)"
            diag_line OK "XtMapper" "${pkg} ${ver:+version ${ver}}"
            path="/data/data/${pkg}/files/start-waydroid.sh"
            if (( HAVE_ROOT )) || sudo -n true 2>/dev/null; then
                if sudo -n waydroid shell -- sh -c "test -f '${path}'" >/dev/null 2>&1; then diag_line OK "Launcher script" "${path}"; else diag_line WARN "Launcher script" "not generated yet: open XtMapper, Input Mode > Waydroid (--open)"; fi
            else
                diag_line INFO "Launcher script" "expected at ${path} (checked when sudo is available)"
            fi
        else
            diag_line INFO "XtMapper" "not installed (--install)"
        fi
    fi
    [[ -f "$INSTALL_LOG" ]] && diag_line INFO "Last install" "$(tail -n 1 "$INSTALL_LOG")"
    return 0
}

cmd_install() {
    local url="" entries="" manifest="" apk="" sum="" size="" cert="" pkg="" reply="" label="nightly (native Waydroid capture)"
    [[ "$CHANNEL" == stable ]] && label="stable (legacy Cage setup, no native capture)"
    have curl || { log_fail "curl is required."; return 1; }
    have unzip || { log_fail "unzip is required."; return 1; }
    printf '  XtMapper %s\n  Source: https://github.com/%s/releases (upstream project, GPL-3.0)\n' "$label" "$XT_REPO"
    if [[ "$CHANNEL" == nightly ]]; then
        printf '  Note: the nightly is a moving pre-release debug build; the hash below identifies exactly what you get.\n'
    else
        printf '  Note: stable v2.6.1 predates native capture; Waydroid input then needs the discontinued cage-xtmapper setup.\n'
    fi
    if (( DRY_RUN )); then
        printf '  [DRY-RUN] download %s -> temp dir under /tmp\n' "$(asset_url "$CHANNEL" 2>/dev/null || echo "<${CHANNEL} release APK>")"
        printf '  [DRY-RUN] unzip -t, check AndroidManifest.xml and package name, show sha256 and size, confirm\n'
        printf '  [DRY-RUN] adb -s %s install -r <apk> ; delete the download\n' "$ADB_SERIAL"
        return 0
    fi
    url="$(asset_url "$CHANNEL")" || { log_fail "Could not determine the latest release from GitHub."; return 1; }
    [[ "$url" =~ ^https://github\.com/${XT_REPO}/releases/download/[A-Za-z0-9._/%-]+\.apk$ ]] || { log_fail "No suitable APK asset found in the release."; return 1; }
    printf '  APK: %s\n' "$url"
    adb_ready || { log_fail "Waydroid is not reachable over adb at ${ADB_SERIAL} (scripts/setup-wireless-adb.sh --enable)."; return 1; }
    WORK_DIR="$(mktemp -d /tmp/waydroid-xtmapper.XXXXXX)"
    apk="${WORK_DIR}/xtmapper.apk"
    log_info "Downloading into ${WORK_DIR} (removed afterwards)..."
    if ! curl -fSL --max-time 600 -o "$apk" "$url"; then log_fail "Download failed."; cleanup_work; return 1; fi
    # Capture listings first: `grep -q` closing the pipe early makes unzip fail under pipefail (SIGPIPE).
    entries="$(unzip -Z1 "$apk" 2>/dev/null || true)"
    if ! unzip -tq "$apk" >/dev/null 2>&1 || ! grep -qx 'AndroidManifest.xml' <<<"$entries"; then
        log_fail "The download is not a valid APK."; cleanup_work; return 1
    fi
    manifest="$(unzip -p "$apk" AndroidManifest.xml 2>/dev/null | tr -d '\000' || true)"
    if ! LC_ALL=C grep -aq "xtr.keymapper" <<<"$manifest"; then
        log_fail "The manifest does not mention the expected package (xtr.keymapper); refusing to install."; cleanup_work; return 1
    fi
    sum="$(sha256sum "$apk" | cut -d' ' -f1)"
    size="$(stat -c %s "$apk")"
    printf '  Size:   %s bytes\n  SHA256: %s\n' "$size" "$sum"
    if have keytool; then
        cert="$(keytool -printcert -jarfile "$apk" 2>/dev/null | sed -n 's/^ *SHA256: *//p' | head -n 1 || true)"
        [[ -n "$cert" ]] && printf '  Signing certificate SHA256: %s\n' "$cert"
    fi
    printf '  Compare with the project page if you want to be sure; this is third-party software that will run inside Waydroid.\n'
    # Always interactive: --yes never skips a hash confirmation of downloaded code.
    if [[ ! -t 0 ]]; then log_warn "No terminal: refusing to install downloaded code without confirming its hash."; cleanup_work; return 2; fi
    read -r -p "  Type the first 8 characters of the SHA256 to install (Enter cancels): " reply || reply=""
    reply="$(sanitize_input "$reply")"
    if [[ "${reply,,}" != "${sum:0:8}" ]]; then log_warn "Hash not confirmed; nothing installed."; cleanup_work; return 2; fi
    if ! adb -s "$ADB_SERIAL" install -r "$apk"; then log_fail "adb install failed."; cleanup_work; return 1; fi
    cleanup_work
    pkg="$(xt_package)"
    mkdir -p -- "$STATE_DIR"
    printf '%s %s %s sha256=%s package=%s\n' "$(date +%Y-%m-%dT%H:%M:%S)" "$CHANNEL" "$(basename "$url")" "$sum" "${pkg:-?}" >>"$INSTALL_LOG"
    log_ok "Installed ${pkg:-XtMapper} (download removed)."
    if [[ -n "$pkg" ]] && confirm "Allow 'display over other apps' for XtMapper now (its overlay needs it)?"; then
        adb -s "$ADB_SERIAL" shell appops set "$pkg" SYSTEM_ALERT_WINDOW allow >/dev/null 2>&1 && log_ok "Overlay permission granted." || log_warn "Could not grant it; XtMapper will ask inside Android."
    fi
    printf '\n  Next:\n    1. ./scripts/%s --open     (in XtMapper: Input Mode > Waydroid; this creates its launcher script)\n    2. ./scripts/%s --start    (keep that terminal open while playing)\n' "$SCRIPT_NAME" "$SCRIPT_NAME"
    SUMMARY_NOTE="XtMapper ${CHANNEL} installed"
}

cmd_open() {
    local pkg=""
    adb_ready || { log_fail "Waydroid is not reachable over adb at ${ADB_SERIAL}."; return 1; }
    pkg="$(xt_package)"
    [[ -n "$pkg" ]] || { log_fail "XtMapper is not installed (--install)."; return 1; }
    if (( DRY_RUN )); then printf '  [DRY-RUN] adb shell monkey -p %s -c android.intent.category.LAUNCHER 1\n' "$pkg"; return 0; fi
    adb -s "$ADB_SERIAL" shell monkey -p "$pkg" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 || { log_fail "Could not launch ${pkg}."; return 1; }
    log_ok "Opened ${pkg}. Tap Input Mode and choose Waydroid; the app then shows the startup command (this script's --start runs it for you)."
}

cmd_start() {
    local pkg="" path=""
    adb_ready || { log_fail "Waydroid is not reachable over adb at ${ADB_SERIAL}."; return 1; }
    pkg="$(xt_package)"
    [[ -n "$pkg" ]] || { log_fail "XtMapper is not installed (--install)."; return 1; }
    path="/data/data/${pkg}/files/start-waydroid.sh"
    if (( DRY_RUN )); then printf '  [DRY-RUN] sudo waydroid shell -- sh %s   (stays in the foreground)\n' "$path"; return 0; fi
    acquire_root
    (( HAVE_ROOT )) || { log_fail "Root is required (waydroid shell)."; return 1; }
    if ! sudo waydroid shell -- sh -c "test -f '${path}'" >/dev/null 2>&1; then
        log_fail "XtMapper has not generated its launcher yet. Run --open, choose Input Mode > Waydroid in the app, then retry."
        return 1
    fi
    printf '  Running XtMapper'"'"'s host launcher. Keep this terminal open while playing; Ctrl+C stops capture.\n'
    printf '  (With polkit instead of sudo, run: pkexec /usr/bin/waydroid shell -- sh %s)\n' "$path"
    sudo waydroid shell -- sh "$path" || { log_warn "The launcher exited with an error (see its output above; docs: capture-diagnostics)."; return 1; }
}

cmd_uninstall() {
    local pkg=""
    adb_ready || { log_fail "Waydroid is not reachable over adb at ${ADB_SERIAL}."; return 1; }
    pkg="$(xt_package)"
    [[ -n "$pkg" ]] || { log_info "XtMapper is not installed."; return 0; }
    if (( DRY_RUN )); then printf '  [DRY-RUN] adb uninstall %s\n' "$pkg"; return 0; fi
    confirm "Remove ${pkg} (and its profiles inside Android) from Waydroid?" || return 2
    adb -s "$ADB_SERIAL" uninstall "$pkg" >/dev/null 2>&1 || adb -s "$ADB_SERIAL" shell pm uninstall --user 0 "$pkg" >/dev/null 2>&1 || { log_fail "Uninstall failed."; return 1; }
    log_ok "Removed ${pkg}."
    SUMMARY_NOTE="XtMapper removed"
}

# ---------------------------------------------------------------------------
# Menu and entry point
# ---------------------------------------------------------------------------

run_menu() {
    local pick="" rc=0
    while true; do
        cat <<'EOF'

  [1] Diagnose
  [2] Install XtMapper nightly (native Waydroid capture)
  [3] Install XtMapper stable v2.6.1 (legacy Cage setup)
  [4] Open XtMapper in Waydroid (choose Input Mode > Waydroid)
  [5] Start the host launcher (keep terminal open)
  [6] Uninstall XtMapper
  [0] Done
EOF
        read -r -p "  Select an option [0-6]: " pick || return 0
        pick="$(sanitize_input "$pick")"
        rc=0; SUMMARY_NOTE=""
        case "$pick" in
            1) cmd_diagnose || rc=$? ;;
            2) CHANNEL=nightly; cmd_install || rc=$? ;;
            3) CHANNEL=stable; cmd_install || rc=$? ;;
            4) cmd_open || rc=$? ;;
            5) cmd_start || rc=$? ;;
            6) cmd_uninstall || rc=$? ;;
            0|q|Q) return 0 ;;
            *) printf "  Invalid selection '%s'. Enter a number from 0 to 6.\n" "$pick"; continue ;;
        esac
        (( rc == 0 || rc == 2 )) || log_warn "That action did not complete."
        press_enter_to_continue
    done
}

print_summary() {
    press_enter_to_continue "Press Enter to view summary..."
    printf '\n'
    box_top "XtMapper Summary" "v${SCRIPT_VERSION}"
    case "$1" in
        ok)        box_status_row "✔" "$C_GREEN" "Done${SUMMARY_NOTE:+: ${SUMMARY_NOTE}}." ;;
        dry-run)   box_status_row "✔" "$C_GREEN" "Dry run complete: nothing was changed." ;;
        cancelled) box_status_row "!" "$C_YELLOW" "Cancelled; nothing was changed." ;;
        *)         box_status_row "✖" "$C_RED" "Not completed; see messages above." ;;
    esac
    box_divider
    box_row "Project:  github.com/${XT_REPO}"
    box_row "Docs:     xtr126.github.io/XtMapper-docs"
    box_row "Remove:   ./scripts/${SCRIPT_NAME} --uninstall"
    box_bottom
}

main() {
    trap cleanup_work EXIT
    while (( $# > 0 )); do
        case "$1" in
            --diagnose) ACTION=diagnose ;;
            --install) ACTION=install ;;
            --stable) CHANNEL=stable ;;
            --start) ACTION=start ;;
            --open) ACTION=open ;;
            --uninstall) ACTION=uninstall ;;
            --dry-run|--check-only) DRY_RUN=1 ;;
            --yes|-y|--non-interactive) ASSUME_YES=1 ;;
            --no-anim) NO_ANIM=1 ;;
            -h|--help) usage; exit 0 ;;
            --) shift; break ;;
            *) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
        esac
        shift
    done
    if (( $# > 0 )); then printf 'Unexpected argument: %s\n' "$1" >&2; usage >&2; exit 2; fi
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then printf 'Do not run this script as root or with sudo.\n' >&2; exit 1; fi
    [[ -n "$ACTION" ]] || ACTION=menu
    if (( DRY_RUN )); then MODE_DESCRIPTION="${ACTION} mode  ·  dry run"; else MODE_DESCRIPTION="${ACTION} mode"; fi
    TOTAL_STEPS=3

    setup_traps
    ui_init
    ui_play_banner_animation
    printf '\n'
    box_top "Waydroid XtMapper Setup" "v${SCRIPT_VERSION}"
    box_row "${BOOT_OS:-Linux} · ${BOOT_DISPLAY:-No display} · ${MODE_DESCRIPTION}"
    box_bottom

    step_begin "Preparing"
    have waydroid || { log_fail "waydroid is not installed."; exit 1; }

    step_begin "Running ${ACTION}"
    local rc=0
    case "$ACTION" in
        diagnose)  cmd_diagnose || rc=$? ;;
        install)   cmd_install || rc=$? ;;
        start)     cmd_start || rc=$? ;;
        open)      cmd_open || rc=$? ;;
        uninstall) cmd_uninstall || rc=$? ;;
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
