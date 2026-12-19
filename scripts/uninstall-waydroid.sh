#!/usr/bin/env bash
#
# uninstall-waydroid.sh - safe, complete Waydroid removal for this toolkit.
#
# Discovery first: lists the package, service/session, systemd drop-ins,
# data/config/cache artifacts, network bridge, and any packaged-script
# backup (.bak) found on the host. Nothing is deleted until you confirm
# (or pass --yes); --dry-run only prints the plan.
#
# Safety:
#   * Refuses to run as root (sudo is requested per-phase instead).
#   * Never deletes this toolkit repository (paths are validated against
#     TOOLKIT_ROOT before every removal).
#   * Restores waydroid-net.sh.bak over waydroid-net.sh (when present)
#     before purging, so package removal is clean.
#   * Requires interactive confirmation (or --yes) before destructive steps.
#
# Usage: ./scripts/uninstall-waydroid.sh [--dry-run] [--yes] [--no-anim]
#
# Shared TUI helpers are sourced from ../lib/ui.sh (resolved from this
# script's own location, so any working directory works).
#

set -Eeuo pipefail

SCRIPT_NAME="uninstall-waydroid.sh"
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

SERVICE_NAME="waydroid-container.service"
WAYDROID_NET_SCRIPT="/usr/lib/waydroid/data/scripts/waydroid-net.sh"
NET_SCRIPT_BAK="${WAYDROID_NET_SCRIPT}.bak"
DROPIN_DIR="/etc/systemd/system/waydroid-container.service.d"
WAYDROID_BRIDGE="waydroid0"

DRY_RUN=0
ASSUME_YES=0
NO_ANIM="${NO_ANIM:-0}"

PKG_FAMILY=""
PKG_INSTALLED=0
PKG_VERSION="unknown"
SERVICE_ENABLED="unknown"
SERVICE_ACTIVE="unknown"
SESSION_STATE="unknown"
SESSION_RUNNING=0
BRIDGE_PRESENT=0
BAK_PRESENT=0
ANY_FOUND=0

declare -a DIR_TARGETS=()
declare -a FILE_TARGETS=()

usage() {
    cat <<EOF
${C_BOLD:-}Usage:${C_RESET:-} ./scripts/${SCRIPT_NAME} [OPTIONS]

Remove Waydroid completely: session/service, package purge, data/config
directories, systemd drop-ins, module configs, APT repo files, network bridge.

Options:
  --dry-run       Print everything that would be removed; change nothing
  --yes, -y, --non-interactive
                  Auto-confirm the destructive deletion prompt; skip Enter pauses
  --no-anim       Disable animations/spinners/cursor control (static UI)
  -h, --help      Show this help and exit

Safety: the toolkit repository itself is never deleted. A local waydroid-net.sh
backup (.bak), if present, is restored before the package purge.

Exit codes: 0 success (or clean dry run), 1 refusal/failure, 2 usage error, 130 interrupted.
EOF
}

ensure_sudo() {
    if ! command -v sudo >/dev/null 2>&1; then
        log_fail "sudo is required to stop services, purge packages, and remove system files."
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

# ---------------------------------------------------------------------------
# Safety guard
# ---------------------------------------------------------------------------

assert_safe_target() {
    # Refuse empty/root targets and anything at/above/below the toolkit repo.
    local target="${1:-}" resolved=""
    if [[ -z "$target" || "$target" == "/" ]]; then
        log_fail "Refusing unsafe removal target: '${target:-<empty>}'"
        return 1
    fi
    resolved="$(readlink -f -- "$target" 2>/dev/null || printf '%s' "$target")"
    if [[ "$resolved" == "$TOOLKIT_ROOT" \
        || "$TOOLKIT_ROOT" == "$resolved"/* \
        || "$resolved" == "$TOOLKIT_ROOT"/* ]]; then
        log_fail "Refusing to remove toolkit-protected path: ${target} (resolved: ${resolved}; toolkit: ${TOOLKIT_ROOT})"
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Package helpers (mirrors install-waydroid.sh)
# ---------------------------------------------------------------------------

detect_pkg_family() {
    PKG_FAMILY=""
    [[ -r /etc/os-release ]] || return 0
    local os_id="" os_like=""
    # shellcheck disable=SC1091
    . /etc/os-release
    os_id="${ID:-}"
    os_like=" ${ID_LIKE:-} "
    if [[ "$os_id" == "ubuntu" || "$os_id" == "debian" \
        || "$os_like" == *" ubuntu "* || "$os_like" == *" debian "* ]]; then
        PKG_FAMILY="debian"
    elif [[ "$os_id" == "arch" || "$os_id" == "manjaro" || "$os_like" == *" arch "* ]]; then
        PKG_FAMILY="arch"
    elif [[ "$os_id" == "fedora" ]]; then
        PKG_FAMILY="fedora"
    fi
}

package_installed() {
    case "${PKG_FAMILY:-}" in
        debian)
            [[ "$(dpkg-query -W -f='${Status}' waydroid 2>/dev/null || true)" == "install ok installed" ]]
            ;;
        arch)
            pacman -Q waydroid >/dev/null 2>&1
            ;;
        fedora)
            rpm -q waydroid >/dev/null 2>&1
            ;;
        *)
            command -v waydroid >/dev/null 2>&1
            ;;
    esac
}

package_version() {
    local ver=""
    case "${PKG_FAMILY:-}" in
        debian)
            ver="$(dpkg-query -W -f='${Version}' waydroid 2>/dev/null || true)"
            ;;
        arch)
            ver="$(pacman -Q waydroid 2>/dev/null | awk 'NR==1{print $2}' || true)"
            ;;
        fedora)
            ver="$(rpm -q --qf '%{VERSION}' waydroid 2>/dev/null || true)"
            ;;
    esac
    printf '%s' "${ver:-unknown}"
}

# ---------------------------------------------------------------------------
# Discovery
# ---------------------------------------------------------------------------

add_dir_target() {
    local path="$1" label="$2"
    if [[ -e "$path" ]]; then
        DIR_TARGETS+=("${path}|${label}")
        ANY_FOUND=1
    fi
}

add_file_target() {
    local path="$1" label="$2"
    if [[ -e "$path" ]]; then
        FILE_TARGETS+=("${path}|${label}")
        ANY_FOUND=1
    fi
}

dir_size() {
    du -sh -- "$1" 2>/dev/null | awk '{print $1}' || printf '?'
}

discover_all() {
    DIR_TARGETS=()
    FILE_TARGETS=()
    ANY_FOUND=0
    detect_pkg_family

    local data_home="${XDG_DATA_HOME:-${HOME:-/root}/.local/share}"
    local cache_home="${XDG_CACHE_HOME:-${HOME:-/root}/.cache}"

    # Data / config / cache directories.
    add_dir_target "/var/lib/waydroid" "Waydroid data (images, rootfs, config)"
    add_dir_target "/etc/waydroid-extra" "Preinstalled Waydroid images (system)" 
    add_dir_target "/etc/waydroid-Extra" "Preinstalled Waydroid images (capitalized variant)"
    add_dir_target "/usr/share/waydroid-extra" "Preinstalled Waydroid images (usr share)"
    add_dir_target "${data_home}/waydroid" "Per-user Waydroid data"
    add_dir_target "${cache_home}/waydroid" "Per-user Waydroid cache"
    add_dir_target "${DROPIN_DIR}" "Systemd service drop-ins"

    # Files.
    add_file_target "/etc/modules-load.d/waydroid.conf" "Kernel module autoload (binder/network)"
    add_file_target "/etc/modules-load.d/waydroid-legacy.conf" "Kernel module autoload (legacy)"
    add_file_target "/etc/apt/sources.list.d/waydroid.list" "Waydroid APT repository source"
    add_file_target "/etc/apt/keyrings/waydroid.gpg" "Waydroid APT signing key"
    local f=""
    for f in "${data_home}"/applications/waydroid.*.desktop; do
        [[ -e "$f" ]] && FILE_TARGETS+=("${f}|Desktop shortcut")
    done
    if (( ${#FILE_TARGETS[@]} > 0 )); then
        ANY_FOUND=1
    fi

    # Packaged-script backup.
    BAK_PRESENT=0
    if [[ -f "$NET_SCRIPT_BAK" ]]; then
        BAK_PRESENT=1
        ANY_FOUND=1
    fi

    # Package.
    PKG_INSTALLED=0
    PKG_VERSION="unknown"
    if package_installed; then
        PKG_INSTALLED=1
        PKG_VERSION="$(package_version)"
        ANY_FOUND=1
    fi

    # Service.
    SERVICE_ENABLED="unknown"
    SERVICE_ACTIVE="unknown"
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        SERVICE_ENABLED="$(systemctl is-enabled "$SERVICE_NAME" 2>/dev/null || true)"
        SERVICE_ACTIVE="$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)"
        [[ -n "$SERVICE_ENABLED" ]] || SERVICE_ENABLED="unknown"
        [[ -n "$SERVICE_ACTIVE" ]] || SERVICE_ACTIVE="unknown"
        if [[ "$SERVICE_ENABLED" == "enabled" || "$SERVICE_ACTIVE" == "active" ]]; then
            ANY_FOUND=1
        fi
    fi

    # Session + processes.
    SESSION_STATE="unknown"
    SESSION_RUNNING=0
    if command -v waydroid >/dev/null 2>&1; then
        local st=""
        if command -v timeout >/dev/null 2>&1; then
            st="$(timeout 5 waydroid status 2>&1 || true)"
        else
            st="$(waydroid status 2>&1 || true)"
        fi
        if grep -Eq '^Session:[[:space:]]*RUNNING' <<<"$st"; then
            SESSION_STATE="RUNNING"
            SESSION_RUNNING=1
            ANY_FOUND=1
        elif grep -Eq '^Session:' <<<"$st"; then
            SESSION_STATE="STOPPED"
        fi
    fi

    # Network bridge.
    BRIDGE_PRESENT=0
    if command -v ip >/dev/null 2>&1 && ip link show "$WAYDROID_BRIDGE" >/dev/null 2>&1; then
        BRIDGE_PRESENT=1
        ANY_FOUND=1
    fi
}

found_tag() {
    if (( COLOR_ENABLED )); then
        printf '%s[FOUND]%s' "$C_YELLOW" "$C_RESET"
    else
        printf '[FOUND]'
    fi
}

print_discovery_report() {
    log_step "Waydroid discovery report"

    local entry="" path="" label=""
    for entry in "${DIR_TARGETS[@]}"; do
        IFS='|' read -r path label <<<"$entry"
        printf '  %s %s (%s) — %s\n' "$(found_tag)" "$path" "$(dir_size "$path")" "$label"
    done
    for entry in "${FILE_TARGETS[@]}"; do
        IFS='|' read -r path label <<<"$entry"
        printf '  %s %s — %s\n' "$(found_tag)" "$path" "$label"
    done
    if (( ${#DIR_TARGETS[@]} == 0 && ${#FILE_TARGETS[@]} == 0 )); then
        log_info "No Waydroid data/config artifacts found on disk."
    fi

    if (( BAK_PRESENT )); then
        printf '  %s %s (backup of packaged script — will be restored before purge)\n' "$(found_tag)" "$NET_SCRIPT_BAK"
    fi

    if (( PKG_INSTALLED )); then
        printf '  %s waydroid package (%s) — %s\n' "$(found_tag)" "$PKG_VERSION" "${PKG_FAMILY:-unknown package manager}"
    else
        log_info "Package 'waydroid': not installed."
    fi

    log_info "Service ${SERVICE_NAME}: enabled=${SERVICE_ENABLED} active=${SERVICE_ACTIVE}"
    log_info "Session: ${SESSION_STATE}"
    if command -v pgrep >/dev/null 2>&1; then
        local procs=""
        procs="$(pgrep -af 'waydroid' 2>/dev/null | grep -v 'uninstall-waydroid' | head -n 5 || true)"
        if [[ -n "$procs" ]]; then
            local pline=""
            printf '  %s Running waydroid processes:\n' "$(found_tag)"
            while IFS= read -r pline; do
                [[ -n "$pline" ]] && printf '    %s\n' "$pline"
            done <<<"$procs"
            ANY_FOUND=1
        fi
    fi
    if (( BRIDGE_PRESENT )); then
        printf '  %s network interface %s\n' "$(found_tag)" "$WAYDROID_BRIDGE"
    else
        log_info "Network interface ${WAYDROID_BRIDGE}: absent."
    fi

    printf '\n'
    log_ok "Toolkit repository (never removed): ${TOOLKIT_ROOT}"
}

print_dry_run_plan() {
    log_step "Dry run — would remove (nothing changed)"
    local entry="" path=""
    if (( SESSION_RUNNING )); then
        printf '  [DRY-RUN] waydroid session stop\n'
    fi
    printf '  [DRY-RUN] sudo systemctl stop %s; sudo systemctl disable %s\n' "$SERVICE_NAME" "$SERVICE_NAME"
    if (( BAK_PRESENT )); then
        printf '  [DRY-RUN] restore backup: sudo cp -a %s %s; sudo rm -f %s\n' "$NET_SCRIPT_BAK" "$WAYDROID_NET_SCRIPT" "$NET_SCRIPT_BAK"
    fi
    if (( PKG_INSTALLED )); then
        case "${PKG_FAMILY:-}" in
            debian) printf '  [DRY-RUN] sudo apt-get purge -y waydroid && sudo apt-get autoremove -y\n' ;;
            arch)   printf '  [DRY-RUN] sudo pacman -Rns waydroid\n' ;;
            fedora) printf '  [DRY-RUN] sudo dnf remove -y waydroid\n' ;;
            *)      printf '  [DRY-RUN] remove package via %s\n' "${PKG_FAMILY:-unknown}" ;;
        esac
    fi
    for entry in "${DIR_TARGETS[@]}"; do
        IFS='|' read -r path _ <<<"$entry"
        printf '  [DRY-RUN] sudo rm -rf -- %s\n' "$path"
    done
    for entry in "${FILE_TARGETS[@]}"; do
        IFS='|' read -r path _ <<<"$entry"
        printf '  [DRY-RUN] sudo rm -f -- %s\n' "$path"
    done
    printf '  [DRY-RUN] sudo systemctl daemon-reload\n'
    if (( BRIDGE_PRESENT )); then
        printf '  [DRY-RUN] sudo ip link delete %s\n' "$WAYDROID_BRIDGE"
    fi
}

# ---------------------------------------------------------------------------
# Removal steps
# ---------------------------------------------------------------------------

stop_session_and_service() {
    if (( SESSION_RUNNING )) && command -v waydroid >/dev/null 2>&1; then
        log_info "Stopping Waydroid session..."
        timeout 10 waydroid session stop >/dev/null 2>&1 || true
    fi
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        if ! sudo systemctl stop "$SERVICE_NAME" >/dev/null 2>&1; then
            log_warn "Could not stop ${SERVICE_NAME} (continuing; purge will handle the unit)."
        fi
        sudo systemctl disable "$SERVICE_NAME" >/dev/null 2>&1 || true
    fi
    if [[ -x "$WAYDROID_NET_SCRIPT" ]]; then
        sudo "$WAYDROID_NET_SCRIPT" stop >/dev/null 2>&1 || true
    fi
    return 0
}

restore_net_script_backup() {
    if (( BAK_PRESENT == 0 )); then
        return 0
    fi
    log_info "Restoring packaged script backup: ${NET_SCRIPT_BAK} -> ${WAYDROID_NET_SCRIPT}"
    if [[ -f "$WAYDROID_NET_SCRIPT" ]]; then
        sudo cp -a "$NET_SCRIPT_BAK" "$WAYDROID_NET_SCRIPT" || return 1
        sudo rm -f -- "$NET_SCRIPT_BAK" || return 1
    else
        sudo install -d -m 0755 "$(dirname "$WAYDROID_NET_SCRIPT")" || return 1
        sudo mv -- "$NET_SCRIPT_BAK" "$WAYDROID_NET_SCRIPT" || return 1
    fi
    log_ok "Restored original waydroid-net.sh from backup."
    return 0
}

purge_package() {
    if (( PKG_INSTALLED == 0 )); then
        log_info "Waydroid package is not installed; skipping purge."
        return 0
    fi
    case "${PKG_FAMILY:-}" in
        debian)
            run_with_spinner "Purging waydroid package (apt)" \
                sudo env DEBIAN_FRONTEND=noninteractive apt-get purge -y waydroid || return 1
            run_with_spinner "Autoremoving unused dependencies (apt)" \
                sudo env DEBIAN_FRONTEND=noninteractive apt-get autoremove -y || return 1
            ;;
        arch)
            run_with_spinner "Removing waydroid package (pacman)" \
                sudo pacman -Rns --noconfirm waydroid || return 1
            ;;
        fedora)
            run_with_spinner "Removing waydroid package (dnf)" \
                sudo dnf remove -y waydroid || return 1
            ;;
        *)
            log_warn "Unknown package family; cannot purge automatically. Remove 'waydroid' with your package manager."
            return 1
            ;;
    esac
    return 0
}

remove_artifacts() {
    # Designed for run_with_spinner (output captured, printed on failure).
    local entry="" path=""
    for entry in "${DIR_TARGETS[@]}"; do
        IFS='|' read -r path _ <<<"$entry"
        assert_safe_target "$path" || return 1
    done
    for entry in "${FILE_TARGETS[@]}"; do
        IFS='|' read -r path _ <<<"$entry"
        assert_safe_target "$path" || return 1
    done
    for entry in "${DIR_TARGETS[@]}"; do
        IFS='|' read -r path _ <<<"$entry"
        printf 'Removing directory %s\n' "$path"
        sudo rm -rf -- "$path" || return 1
    done
    for entry in "${FILE_TARGETS[@]}"; do
        IFS='|' read -r path _ <<<"$entry"
        printf 'Removing file %s\n' "$path"
        sudo rm -f -- "$path" || return 1
    done
    return 0
}

remove_bridge() {
    if (( BRIDGE_PRESENT == 0 )); then
        return 0
    fi
    if command -v ip >/dev/null 2>&1 && ip link show "$WAYDROID_BRIDGE" >/dev/null 2>&1; then
        if sudo ip link delete "$WAYDROID_BRIDGE" >/dev/null 2>&1; then
            log_ok "Removed network interface ${WAYDROID_BRIDGE}."
        else
            log_warn "Could not delete ${WAYDROID_BRIDGE} (it may be in use); delete manually: sudo ip link delete ${WAYDROID_BRIDGE}"
        fi
    fi
    return 0
}

verify_removal() {
    # Returns 0 only when binary, active service, and /var/lib/waydroid are gone.
    local failures=0
    printf '\n'
    box_top "Removal Verification" "v${SCRIPT_VERSION}"
    if command -v waydroid >/dev/null 2>&1; then
        box_status_row "✖" "$C_RED" "Binary still present: $(command -v waydroid)"
        failures=$(( failures + 1 ))
    else
        box_status_row "✔" "$C_GREEN" "No waydroid binary on PATH"
    fi
    local active="inactive"
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        active="$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)"
    fi
    if [[ "$active" == "active" ]]; then
        box_status_row "✖" "$C_RED" "Service still active: ${SERVICE_NAME}"
        failures=$(( failures + 1 ))
    else
        box_status_row "✔" "$C_GREEN" "Service not active (${active:-inactive})"
    fi
    if [[ -e /var/lib/waydroid ]]; then
        box_status_row "✖" "$C_RED" "Still present: /var/lib/waydroid"
        failures=$(( failures + 1 ))
    else
        box_status_row "✔" "$C_GREEN" "No /var/lib/waydroid data remains"
    fi
    if [[ -e "$DROPIN_DIR" ]]; then
        box_status_row "!" "$C_YELLOW" "Drop-in dir remains: ${DROPIN_DIR}"
    else
        box_status_row "✔" "$C_GREEN" "No systemd drop-ins remain"
    fi
    box_bottom
    return "$failures"
}

print_summary() {
    # $1 = ok|dry-run|clean|failed
    local mode="$1"
    press_enter_to_continue "Press Enter to view summary..."
    printf '\n'
    box_top "Uninstall Summary" "v${SCRIPT_VERSION}"
    case "$mode" in
        ok)
            box_status_row "✔" "$C_GREEN" "Waydroid removal complete."
            box_divider
            box_row "Toolkit kept intact: ${TOOLKIT_ROOT}"
            box_divider
            box_row "Fresh install anytime with:"
            box_row "    ./scripts/install-waydroid.sh"
            ;;
        dry-run)
            box_status_row "✔" "$C_GREEN" "Dry run complete: nothing was changed."
            box_divider
            box_row "Re-run without --dry-run to remove the items above."
            ;;
        clean)
            box_status_row "✔" "$C_GREEN" "Nothing to remove: Waydroid is already absent."
            box_divider
            box_row "Fresh install anytime with:"
            box_row "    ./scripts/install-waydroid.sh"
            ;;
        *)
            box_status_row "✖" "$C_RED" "Removal incomplete; see errors above."
            ;;
    esac
    box_bottom
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

main() {
    while (( $# > 0 )); do
        case "$1" in
            --dry-run)     DRY_RUN=1 ;;
            --yes|-y|--non-interactive) ASSUME_YES=1 ;;
            --no-anim)     NO_ANIM=1 ;;
            -h|--help)     usage; exit 0 ;;
            --)            shift; break ;;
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
        printf 'Do not run this script as root or with sudo (Waydroid sessions are per-user; sudo is requested per-step).\n' >&2
        exit 1
    fi

    if (( DRY_RUN )); then
        MODE_DESCRIPTION="dry-run mode  ·  nothing will be removed"
        UI_NO_ALT_SCREEN=1
    elif (( ASSUME_YES )); then
        MODE_DESCRIPTION="non-interactive mode  ·  --yes"
    else
        MODE_DESCRIPTION="interactive mode  ·  you confirm before deletion"
    fi

    setup_traps
    ui_init

    printf '  %sUninstall Waydroid%s\n' "$C_BOLD" "$C_RESET"
    log_info "v${SCRIPT_VERSION} · ${BOOT_OS:-Linux} · ${BOOT_DISPLAY:-No display} · ${MODE_DESCRIPTION}"

    discover_all
    print_discovery_report

    if (( DRY_RUN )); then
        print_dry_run_plan
        if (( ANY_FOUND )); then
            print_summary "dry-run"
        else
            print_summary "clean"
        fi
        return 0
    fi

    if (( ANY_FOUND == 0 )); then
        print_summary "clean"
        return 0
    fi

    if ! confirm "Permanently remove Waydroid (package, service, data, drop-ins, network bridge)?"; then
        log_warn "Declined. Nothing was removed. Use --dry-run to preview, or --yes to confirm non-interactively."
        return 0
    fi

    ensure_sudo

    stop_session_and_service

    if ! restore_net_script_backup; then
        log_fail "Failed to restore ${NET_SCRIPT_BAK}; aborting before purge."
        exit 1
    fi

    if ! purge_package; then
        log_fail "Package purge failed; aborting artifact removal."
        exit 1
    fi

    if ! run_with_spinner "Removing Waydroid files and directories" remove_artifacts; then
        log_fail "Artifact removal failed (see captured output above)."
        exit 1
    fi

    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        if ! run_with_spinner "Reloading systemd (daemon-reload)" sudo systemctl daemon-reload; then
            log_warn "systemctl daemon-reload failed; run it manually: sudo systemctl daemon-reload"
        fi
    fi

    remove_bridge

    local verify_rc=0
    verify_removal || verify_rc=$?
    if (( verify_rc != 0 )); then
        print_summary "failed"
        exit 1
    fi

    print_summary "ok"
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
