#!/usr/bin/env bash
#
# repair-waydroid.sh - detect and repair broken Waydroid states.
#
# Detection (real issues, not just "restart the service"):
#   * missing/broken waydroid binary, broken/half-configured dpkg state
#     (dpkg --audit, package status)
#   * corrupt/truncated system/vendor images in /var/lib/waydroid/images/
#     (zero/tiny size, unknown magic, failed squashfs superblock/listing or
#     ext e2fsck checks when available; squashfs and ext2/3/4 are the known
#     formats) - corrupt images are quarantined (moved aside, never
#     silently reused or deleted) before re-download
#   * stale/broken systemd drop-ins and patched waydroid-net.sh without a
#     clean .bak backup
#   * missing waydroid0 bridge and kernel/nft problems - actual network
#     remediation is delegated to scripts/fix-waydroid-net.sh
#
# Usage: ./scripts/repair-waydroid.sh [--dry-run|--check-only] [--yes] [--no-anim]
#
# Nothing changes in --dry-run mode. Real repairs always require explicit
# confirmation (or --yes); image quarantine/re-download gets its own
# explicit confirmation. Delegates: install-waydroid.sh (package),
# install-gapps-image.sh (images), fix-waydroid-net.sh (network/kernel).
#
# Shared TUI helpers are sourced from ../lib/ui.sh (resolved from this
# script's own location). Paths can be overridden via environment for
# testing: WAYDROID_CFG, WAYDROID_DATA_DIR, WAYDROID_IMAGES_DIR,
# DROPIN_DIR, WAYDROID_NET_SCRIPT, DPKG_INFO_DIR, SYS_MODULE_DIR.
#

set -Eeuo pipefail

SCRIPT_NAME="repair-waydroid.sh"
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
WAYDROID_DATA_DIR="${WAYDROID_DATA_DIR:-/var/lib/waydroid}"
WAYDROID_CFG="${WAYDROID_CFG:-${WAYDROID_DATA_DIR}/waydroid.cfg}"
IMAGES_DIR="${WAYDROID_IMAGES_DIR:-${WAYDROID_DATA_DIR}/images}"
ROOTFS_DIR="${WAYDROID_ROOTFS_DIR:-${WAYDROID_DATA_DIR}/rootfs}"
DROPIN_DIR="${DROPIN_DIR:-/etc/systemd/system/waydroid-container.service.d}"
WAYDROID_NET_SCRIPT="${WAYDROID_NET_SCRIPT:-/usr/lib/waydroid/data/scripts/waydroid-net.sh}"
NET_SCRIPT_BAK="${WAYDROID_NET_SCRIPT}.bak"
DPKG_INFO_DIR="${DPKG_INFO_DIR:-/var/lib/dpkg/info}"
SYS_MODULE_DIR="${SYS_MODULE_DIR:-/sys/module}"
WAYDROID_BRIDGE="waydroid0"
# Real Waydroid images are hundreds of MiB; anything under 1 MiB is corrupt.
MIN_IMAGE_BYTES=1048576

DRY_RUN=0
ASSUME_YES=0
NO_ANIM="${NO_ANIM:-0}"
UI_NO_ALT_SCREEN=1

# Detection state (populated by detect_all).
ISSUE_CODES=()
ISSUE_LABELS=()
ISSUE_DETAILS=()
NOT_INSTALLED=0
BINARY_PATH=""
BINARY_OK=0
PKG_FAMILY=""
PKG_INSTALLED=0
PKG_BROKEN=0
IMAGE_TYPE="NONE"
CORRUPT_IMAGES=()
MISSING_IMAGES=()
ROOTFS_MISSING=0
BROKEN_DROPINS=()
DROPIN_MISMATCH=0
NFT_DROPIN_TRUE=0
NETSCRIPT_MISSING=0
NETSCRIPT_PATCHED=0
NETSCRIPT_PATCHED_NO_BAK=0
NETSCRIPT_BAK_BROKEN=0
SERVICE_ENABLED=0
SERVICE_ACTIVE=0
BRIDGE_MISSING=0
KERNEL_MODULES_MISSING=()
DROPINS_CHANGED=0

usage() {
    cat <<EOF
${C_BOLD:-}Usage:${C_RESET:-} ./scripts/${SCRIPT_NAME} [OPTIONS]

Detect and repair broken Waydroid states: missing/broken binary, broken
dpkg state, corrupt/truncated system/vendor images (quarantined, then
re-downloaded), stale systemd drop-ins, patched waydroid-net.sh without a
clean backup, missing bridge/kernel issues (delegated).

Options:
  --dry-run       Detect and print the targeted repair plan; change nothing
  --check-only    Alias for --dry-run
  --yes, -y, --non-interactive
                  Auto-confirm repair prompts (incl. image quarantine/download); skip Enter pauses
  --no-anim       Disable animations/spinners/cursor control (static UI)
  -h, --help      Show this help and exit

Exit codes: 0 healthy / dry-run plan printed / all issues repaired,
1 issues remain after repair (or a repair step failed), 2 usage error,
130 interrupted.
EOF
}

ensure_sudo() {
    if ! command -v sudo >/dev/null 2>&1; then
        log_fail "sudo is required for Waydroid repairs."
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

add_issue() {
    ISSUE_CODES+=("$1")
    ISSUE_LABELS+=("$2")
    ISSUE_DETAILS+=("${3:-}")
}

parse_image_type() {
    if [[ ! -f "$WAYDROID_CFG" ]]; then
        printf 'NONE'
        return 0
    fi
    local line="" value=""
    line="$(grep -E '^[[:space:]]*system_ota[[:space:]]*=' "$WAYDROID_CFG" 2>/dev/null | head -n 1 || true)"
    value="${line#*=}"
    value="$(printf '%s' "$value" | tr -d ' \t\r\"' || true)"
    value="${value^^}"
    case "$value" in
        *GAPPS*)   printf 'GAPPS' ;;
        *VANILLA*) printf 'VANILLA' ;;
        *FOSS*)    printf 'FOSS' ;;
        *)         printf 'UNKNOWN' ;;
    esac
}

detect_pkg_family() {
    PKG_FAMILY=""
    if [[ -r /etc/os-release ]]; then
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
    fi
    if [[ -z "$PKG_FAMILY" ]] && command -v dpkg-query >/dev/null 2>&1; then
        PKG_FAMILY="debian"
    fi
}

pkg_status_is_installed() {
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
            return 1
            ;;
    esac
}

module_loaded() {
    [[ -d "${SYS_MODULE_DIR}/$1" ]]
}

kernel_config_state() {
    # Echo y|m|missing for a CONFIG_ key in the running kernel config.
    local key="$1" cfg="/boot/config-$(uname -r)" hit=""
    if [[ -r "$cfg" ]]; then
        hit="$(grep -E "^${key}=" "$cfg" 2>/dev/null | head -n 1 || true)"
        case "$hit" in
            *"=y") printf 'y'; return 0 ;;
            *"=m") printf 'm'; return 0 ;;
        esac
    fi
    if [[ -r /proc/config.gz ]]; then
        hit="$(gzip -dc /proc/config.gz 2>/dev/null | grep -E "^${key}=" | head -n 1 || true)"
        case "$hit" in
            *"=y") printf 'y'; return 0 ;;
            *"=m") printf 'm'; return 0 ;;
        esac
    fi
    printf 'missing'
}

image_integrity_ok() {
    # $1 = image file. Returns 0 when it looks like a complete squashfs.
    # Sets IMAGE_BAD_REASON on failure.
    local f="$1" size=0 magic_hex=""
    IMAGE_BAD_REASON=""
    size="$(stat -c%s -- "$f" 2>/dev/null || echo 0)"
    if (( size < MIN_IMAGE_BYTES )); then
        IMAGE_BAD_REASON="suspiciously small (${size} bytes)"
        return 1
    fi
    # Squashfs magic "hsqs" as hex (avoids null bytes in command substitution).
    magic_hex="$(head -c 4 -- "$f" 2>/dev/null | od -An -v -tx1 | tr -d ' \n')"
    if [[ "$magic_hex" == "68737173" ]]; then
        # Squashfs image: superblock + listing must parse, and the file must
        # be at least the size the superblock declares (truncation check).
        if command -v unsquashfs >/dev/null 2>&1; then
            local info="" used=""
            if ! info="$(timeout 15 unsquashfs -s "$f" 2>/dev/null)"; then
                IMAGE_BAD_REASON="squashfs superblock check failed"
                return 1
            fi
            used="$(printf '%s\n' "$info" | awk '/Filesystem size/{print $3; exit}')"
            if [[ "$used" =~ ^[0-9]+$ ]] && (( size < used )); then
                IMAGE_BAD_REASON="truncated (file ${size} bytes < squashfs size ${used} bytes)"
                return 1
            fi
            if ! timeout 20 unsquashfs -ls "$f" >/dev/null 2>&1; then
                IMAGE_BAD_REASON="squashfs listing failed (truncated or corrupt metadata)"
                return 1
            fi
        fi
        return 0
    fi
    # ext2/3/4 image (current Waydroid builds): magic 0xEF53 at offset 1080.
    local ext_hex=""
    ext_hex="$(dd if="$f" bs=1 skip=1080 count=2 2>/dev/null | od -An -v -tx1 | tr -d ' \n')"
    if [[ "$ext_hex" == "53ef" ]]; then
        if command -v e2fsck >/dev/null 2>&1 && ! grep -Fqs -- "$f" /proc/mounts 2>/dev/null; then
            if ! timeout 60 e2fsck -fn "$f" >/dev/null 2>&1; then
                IMAGE_BAD_REASON="ext filesystem check failed (e2fsck)"
                return 1
            fi
        fi
        return 0
    fi
    # f2fs image: magic 0xF2F52010 at offset 1024 (accepted on magic alone).
    local f2fs_hex=""
    f2fs_hex="$(dd if="$f" bs=1 skip=1024 count=4 2>/dev/null | od -An -v -tx1 | tr -d ' \n')"
    if [[ "$f2fs_hex" == "1020f5f2" ]]; then
        return 0
    fi
    IMAGE_BAD_REASON="unknown image format (bad magic)"
    return 1
}
IMAGE_BAD_REASON=""

# ---------------------------------------------------------------------------
# Detection
# ---------------------------------------------------------------------------

detect_package() {
    detect_pkg_family
    PKG_INSTALLED=0
    if pkg_status_is_installed; then
        PKG_INSTALLED=1
    fi

    BINARY_PATH="$(command -v waydroid 2>/dev/null || true)"
    BINARY_OK=0
    if [[ -n "$BINARY_PATH" && -x "$BINARY_PATH" ]]; then
        if command -v timeout >/dev/null 2>&1; then
            if timeout 5 "$BINARY_PATH" --version >/dev/null 2>&1; then
                BINARY_OK=1
            fi
        else
            BINARY_OK=1
        fi
    fi

    PKG_BROKEN=0
    if [[ "$PKG_FAMILY" == "debian" ]] && command -v dpkg >/dev/null 2>&1; then
        local audit="" status=""
        audit="$(dpkg --audit 2>/dev/null || true)"
        status="$(dpkg-query -W -f='${db:Status-Status}' waydroid 2>/dev/null || true)"
        if [[ -n "$audit" || "$status" == "unpacked" || "$status" == "half-installed" \
            || "$status" == "half-configured" || "$status" == "triggers-awaited" \
            || "$status" == "triggers-pending" ]]; then
            PKG_BROKEN=1
            add_issue "PKG_BROKEN" "Broken dpkg state" "${audit:-package status: ${status:-unknown}}"
        fi
    fi
}

detect_images() {
    IMAGE_TYPE="$(parse_image_type)"
    CORRUPT_IMAGES=()
    MISSING_IMAGES=()
    ROOTFS_MISSING=0
    local img="" f=""
    for img in system vendor; do
        f="${IMAGES_DIR}/${img}.img"
        if [[ ! -f "$f" ]]; then
            MISSING_IMAGES+=("$img")
            add_issue "IMAGE_MISSING_${img^^}" "Missing ${img} image" "${f}"
        elif ! image_integrity_ok "$f"; then
            CORRUPT_IMAGES+=("$img")
            add_issue "IMAGE_CORRUPT_${img^^}" "Corrupt ${img} image" "${IMAGE_BAD_REASON} (${f})"
        fi
    done
    if [[ ! -d "$ROOTFS_DIR" ]]; then
        ROOTFS_MISSING=1
        add_issue "IMAGE_ROOTFS_MISSING" "Incomplete image: rootfs missing" "${ROOTFS_DIR}"
    fi
}

dropin_file_broken_reason() {
    # $1 = drop-in file; echoes a reason when broken, empty when clean.
    local f="$1" line="" trimmed="" lxc_values=""
    if [[ ! -s "$f" ]]; then
        printf 'empty drop-in'
        return 0
    fi
    if [[ ! -r "$f" ]]; then
        printf 'unreadable drop-in'
        return 0
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        trimmed="${line#"${line%%[![:space:]]*}"}"
        trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
        [[ -z "$trimmed" || "$trimmed" == \#* || "$trimmed" == \[*\] ]] && continue
        if [[ ! "$trimmed" =~ ^[A-Za-z][A-Za-z0-9]*= ]]; then
            printf 'malformed line: %s' "$trimmed"
            return 0
        fi
    done < "$f"
    lxc_values="$(grep -oE 'LXC_USE_NFT=(true|false)' "$f" 2>/dev/null | sort -u || true)"
    if [[ "$lxc_values" == *"LXC_USE_NFT=true"* && "$lxc_values" == *"LXC_USE_NFT=false"* ]]; then
        printf 'conflicting LXC_USE_NFT values'
        return 0
    fi
    printf ''
}

detect_dropins() {
    BROKEN_DROPINS=()
    DROPIN_MISMATCH=0
    NFT_DROPIN_TRUE=0
    local f="" reason=""
    shopt -s nullglob
    for f in "${DROPIN_DIR}"/*.conf; do
        reason="$(dropin_file_broken_reason "$f")"
        if [[ -n "$reason" ]]; then
            BROKEN_DROPINS+=("$f")
            add_issue "DROPIN_BROKEN" "Broken systemd drop-in: ${f##*/}" "${reason} (${f})"
        fi
        if grep -Eq '^[[:space:]]*Environment="?LXC_USE_NFT=true"?' "$f" 2>/dev/null; then
            NFT_DROPIN_TRUE=1
        fi
    done
    shopt -u nullglob
    # A true drop-in that the packaged script overrides is a mismatch the
    # network fix script owns; surface it here so routing is correct.
    if (( NFT_DROPIN_TRUE )) && [[ -f "$WAYDROID_NET_SCRIPT" ]] \
        && grep -Eq '^[[:space:]]*LXC_USE_NFT="false"' "$WAYDROID_NET_SCRIPT" 2>/dev/null; then
        DROPIN_MISMATCH=1
        add_issue "DROPIN_MISMATCH" "Service/network drop-in mismatch" \
            "LXC_USE_NFT=true drop-in is overridden by packaged waydroid-net.sh (grep -n LXC_USE_NFT ${WAYDROID_NET_SCRIPT})"
    fi
}

net_script_bak_usable() {
    [[ -f "$NET_SCRIPT_BAK" && -s "$NET_SCRIPT_BAK" ]] \
        && head -n 1 "$NET_SCRIPT_BAK" 2>/dev/null | grep -q '^#!'
}

net_script_is_patched() {
    # True when the packaged script differs from the dpkg-shipped copy.
    [[ -f "$WAYDROID_NET_SCRIPT" ]] || return 1
    if [[ "$PKG_FAMILY" == "debian" && -r "${DPKG_INFO_DIR}/waydroid.md5sums" ]]; then
        local expected="" actual=""
        expected="$(awk '$2 ~ /waydroid-net\.sh$/ {print $1; exit}' "${DPKG_INFO_DIR}/waydroid.md5sums" 2>/dev/null || true)"
        if [[ -n "$expected" ]] && command -v md5sum >/dev/null 2>&1; then
            actual="$(md5sum -- "$WAYDROID_NET_SCRIPT" 2>/dev/null | awk '{print $1}')"
            [[ -n "$actual" && "$actual" != "$expected" ]]
            return $?
        fi
    fi
    # Fallback without package metadata: a usable .bak that differs means
    # the live script was patched (and backed up, so not an issue).
    if net_script_bak_usable && ! cmp -s -- "$WAYDROID_NET_SCRIPT" "$NET_SCRIPT_BAK" 2>/dev/null; then
        return 0
    fi
    return 1
}

detect_net_script() {
    NETSCRIPT_MISSING=0
    NETSCRIPT_PATCHED=0
    NETSCRIPT_PATCHED_NO_BAK=0
    NETSCRIPT_BAK_BROKEN=0
    if [[ ! -f "$WAYDROID_NET_SCRIPT" ]]; then
        NETSCRIPT_MISSING=1
        add_issue "NETSCRIPT_MISSING" "waydroid-net.sh missing (package broken)" "${WAYDROID_NET_SCRIPT}"
        return 0
    fi
    if [[ -e "$NET_SCRIPT_BAK" ]] && ! net_script_bak_usable; then
        NETSCRIPT_BAK_BROKEN=1
    fi
    if net_script_is_patched; then
        NETSCRIPT_PATCHED=1
        if ! net_script_bak_usable; then
            NETSCRIPT_PATCHED_NO_BAK=1
            add_issue "NETSCRIPT_PATCHED_NO_BAK" "Patched waydroid-net.sh without clean backup" \
                "live script differs from packaged copy and ${NET_SCRIPT_BAK} is missing or unusable"
        fi
    elif (( NETSCRIPT_BAK_BROKEN )); then
        add_issue "NETSCRIPT_BAK_BROKEN" "waydroid-net.sh backup is empty or broken" "${NET_SCRIPT_BAK}"
    fi
    return 0
}

detect_service_and_network() {
    SERVICE_ENABLED=0
    SERVICE_ACTIVE=0
    BRIDGE_MISSING=0
    KERNEL_MODULES_MISSING=()

    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        if systemctl is-enabled --quiet "$SERVICE_NAME" 2>/dev/null; then
            SERVICE_ENABLED=1
        else
            add_issue "SERVICE_DISABLED" "${SERVICE_NAME} not enabled" "will not start on boot"
        fi
        if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
            SERVICE_ACTIVE=1
        else
            add_issue "SERVICE_INACTIVE" "${SERVICE_NAME} not active" "inspect: journalctl -u ${SERVICE_NAME} -n 50 --no-pager"
        fi
    fi

    if (( SERVICE_ACTIVE )) && command -v ip >/dev/null 2>&1; then
        if ! ip link show "$WAYDROID_BRIDGE" >/dev/null 2>&1; then
            BRIDGE_MISSING=1
            add_issue "BRIDGE_MISSING" "Missing/stale ${WAYDROID_BRIDGE} bridge" \
                "service is active but the bridge interface is absent"
        fi
    fi

    local mod="" key="" state=""
    declare -A MOD_KEYS=( [nf_tables]=CONFIG_NF_TABLES [ip_tables]=CONFIG_IP_NF_FILTER [iptable_nat]=CONFIG_IP_NF_NAT )
    for mod in nf_tables ip_tables iptable_nat; do
        key="${MOD_KEYS[$mod]}"
        if module_loaded "$mod"; then
            continue
        fi
        state="$(kernel_config_state "$key")"
        if [[ "$state" == "y" ]]; then
            continue
        fi
        KERNEL_MODULES_MISSING+=("$mod")
        add_issue "KERNEL_MODULE_${mod^^}" "Kernel network module not loaded: ${mod}" \
            "state=${state}; remediation lives in scripts/fix-waydroid-net.sh"
    done
}

detect_all() {
    ISSUE_CODES=()
    ISSUE_LABELS=()
    ISSUE_DETAILS=()
    NOT_INSTALLED=0
    DROPINS_CHANGED=0

    detect_package

    local cfg_exists=0 any_image=0
    [[ -f "$WAYDROID_CFG" ]] && cfg_exists=1
    [[ -f "${IMAGES_DIR}/system.img" || -f "${IMAGES_DIR}/vendor.img" ]] && any_image=1

    if (( BINARY_OK == 0 && PKG_INSTALLED == 0 && cfg_exists == 0 && any_image == 0 && PKG_BROKEN == 0 )); then
        NOT_INSTALLED=1
        add_issue "NOT_INSTALLED" "Waydroid is not installed" "binary and package not found; fresh install recommended"
        return 0
    fi

    if (( BINARY_OK == 0 )); then
        add_issue "BINARY_MISSING" "Waydroid binary missing or broken" \
            "${BINARY_PATH:-not found in PATH}"
    fi
    detect_images
    detect_dropins
    detect_net_script
    detect_service_and_network
    return 0
}

needs_network_fix() {
    (( BRIDGE_MISSING || DROPIN_MISMATCH )) && return 0
    (( ${#KERNEL_MODULES_MISSING[@]} > 0 )) && return 0
    return 1
}

issue_count() {
    printf '%s' "${#ISSUE_CODES[@]}"
}

print_detection_report() {
    local i=0 n=""
    n="$(issue_count)"
    if (( n == 0 )); then
        printf '  %s %s\n' "$(badge_styled PASS)" "No issues detected. Waydroid looks healthy."
        return 0
    fi
    log_warn "Detected ${n} issue(s):"
    for (( i = 0; i < n; i++ )); do
        printf '  %s %s' "$(badge_styled FAIL)" "${ISSUE_LABELS[$i]}"
        if [[ -n "${ISSUE_DETAILS[$i]:-}" ]]; then
            printf ' — %s' "$(fit_text "${ISSUE_DETAILS[$i]}" 110)"
        fi
        printf '\n'
    done
    return 0
}

# ---------------------------------------------------------------------------
# Repair plan and actions
# ---------------------------------------------------------------------------

forward_child_flags() {
    (( NO_ANIM )) && printf '%s\n' "--no-anim"
    (( ASSUME_YES )) && printf '%s\n' "--yes"
    return 0
}

print_repair_plan() {
    local prefix="[PLAN]"
    (( DRY_RUN )) && prefix="[DRY-RUN]"
    if (( NOT_INSTALLED )); then
        log_info "${prefix} install: scripts/install-waydroid.sh (core package + service), then offer image download"
        return 0
    fi
    (( PKG_BROKEN )) && log_info "${prefix} dpkg repair: sudo dpkg --configure -a; sudo apt-get -y -f install (if needed)"
    (( BINARY_OK == 0 )) && log_info "${prefix} package reinstall via: scripts/install-waydroid.sh"
    (( ${#BROKEN_DROPINS[@]} > 0 )) && log_info "${prefix} quarantine broken drop-in(s) to *.broken-<timestamp>, daemon-reload, restart service: ${BROKEN_DROPINS[*]}"
    (( NETSCRIPT_PATCHED_NO_BAK || NETSCRIPT_BAK_BROKEN )) \
        && log_info "${prefix} back up patched waydroid-net.sh to ${NET_SCRIPT_BAK} before any network fix"
    (( ${#CORRUPT_IMAGES[@]} > 0 )) && log_info "${prefix} quarantine corrupt image(s) to ${IMAGES_DIR}/.quarantine-<timestamp>/ (moved, not deleted), then re-download via scripts/install-gapps-image.sh --download --force-reinit"
    if (( ${#CORRUPT_IMAGES[@]} == 0 && ${#MISSING_IMAGES[@]} > 0 )); then
        log_info "${prefix} download missing image(s) via scripts/install-gapps-image.sh --download: ${MISSING_IMAGES[*]}"
    fi
    (( ROOTFS_MISSING )) && log_info "${prefix} rootfs will be recreated by the image download"
    (( SERVICE_ENABLED == 0 || SERVICE_ACTIVE == 0 )) \
        && log_info "${prefix} service: sudo systemctl enable --now ${SERVICE_NAME}"
    if needs_network_fix; then
        log_info "${prefix} network/kernel delegation: scripts/fix-waydroid-net.sh (bridge/modules/drop-in mismatch)"
    fi
    return 0
}

service_is_active_for_repair() {
    [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1 \
        && systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null
}

daemon_reload_and_maybe_restart() {
    run_with_spinner "Reloading systemd" sudo systemctl daemon-reload || return 1
    if service_is_active_for_repair; then
        run_with_spinner "Restarting ${SERVICE_NAME}" sudo systemctl restart "$SERVICE_NAME" || return 1
    fi
    return 0
}

repair_dpkg() {
    ensure_sudo
    local rc=0
    if ! run_with_spinner "Repairing dpkg state (dpkg --configure -a)" sudo dpkg --configure -a; then
        log_warn "dpkg --configure -a reported problems; continuing to apt fix."
    fi
    if command -v apt-get >/dev/null 2>&1; then
        if ! apt-get check >/dev/null 2>&1; then
            run_with_spinner "Fixing broken dependencies (apt-get -y -f install)" \
                sudo apt-get -y -f install || rc=$?
        fi
    fi
    return $rc
}

run_child_script() {
    # $1 = relative script path under scripts/, rest = args.
    local rel="$1"; shift
    local abs="${TOOLKIT_ROOT}/scripts/${rel}"
    if [[ ! -f "$abs" ]]; then
        log_fail "Helper script not found: ${abs}"
        return 1
    fi
    log_info "Running: scripts/${rel} $*"
    bash "$abs" "$@"
}

repair_package() {
    local -a flags=()
    local f=""
    while IFS= read -r f; do
        [[ -n "$f" ]] && flags+=("$f")
    done < <(forward_child_flags)
    run_child_script "install-waydroid.sh" "${flags[@]}"
}

repair_dropins() {
    ensure_sudo
    local f="" backup=""
    for f in "${BROKEN_DROPINS[@]}"; do
        backup="${f}.broken-$(date +%Y%m%d-%H%M%S)"
        if ! sudo cp -a -- "$f" "$backup"; then
            log_fail "Could not back up broken drop-in ${f}; leaving it in place."
            continue
        fi
        if sudo rm -f -- "$f"; then
            DROPINS_CHANGED=1
            log_ok "Quarantined broken drop-in: ${f} -> ${backup}"
        else
            log_fail "Could not remove broken drop-in ${f}."
        fi
    done
    if (( DROPINS_CHANGED )) && [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        daemon_reload_and_maybe_restart || true
    fi
    return 0
}

repair_net_script_backup() {
    ensure_sudo
    if (( NETSCRIPT_BAK_BROKEN )) && [[ -e "$NET_SCRIPT_BAK" ]]; then
        if ! sudo rm -f -- "$NET_SCRIPT_BAK"; then
            log_fail "Could not remove broken backup ${NET_SCRIPT_BAK}."
            return 1
        fi
    fi
    if sudo cp -a -- "$WAYDROID_NET_SCRIPT" "$NET_SCRIPT_BAK"; then
        log_ok "Backed up waydroid-net.sh to ${NET_SCRIPT_BAK} (rollback point for the network fix script)."
        return 0
    fi
    log_fail "Could not back up ${WAYDROID_NET_SCRIPT}."
    return 1
}

repair_images() {
    # Quarantine corrupt images (never delete), then re-download via the
    # Google-image script. Caller owns the explicit confirmation.
    ensure_sudo
    local img="" f="" type="${IMAGE_TYPE:-GAPPS}"
    case "$type" in
        GAPPS|VANILLA) ;;
        *)
            log_warn "Configured image type is '${type}'; re-downloading GAPPS (adjust with scripts/install-gapps-image.sh --system if needed)."
            type="GAPPS"
            ;;
    esac
    if (( ${#CORRUPT_IMAGES[@]} > 0 )); then
        local qdir="${IMAGES_DIR}/.quarantine-$(date +%Y%m%d-%H%M%S)"
        if ! sudo install -d -m 0755 "$qdir"; then
            log_fail "Could not create quarantine directory ${qdir}; image repair aborted."
            return 1
        fi
        for img in "${CORRUPT_IMAGES[@]}"; do
            f="${IMAGES_DIR}/${img}.img"
            if sudo mv -- "$f" "${qdir}/${img}.img"; then
                log_ok "Quarantined corrupt ${img} image: ${f} -> ${qdir}/${img}.img"
            else
                log_fail "Could not quarantine ${f}."
                return 1
            fi
        done
        log_info "Quarantined images are preserved for inspection; delete ${qdir} manually once the fresh download is verified."
    fi
    local -a flags=()
    local fl=""
    while IFS= read -r fl; do
        [[ -n "$fl" ]] && flags+=("$fl")
    done < <(forward_child_flags)
    run_child_script "install-gapps-image.sh" --download --system "$type" --force-reinit "${flags[@]}"
}

repair_service() {
    ensure_sudo
    run_with_spinner "Enabling and starting ${SERVICE_NAME}" \
        sudo systemctl enable --now "$SERVICE_NAME"
}

run_network_fix() {
    local -a flags=()
    local f=""
    while IFS= read -r f; do
        [[ -n "$f" ]] && flags+=("$f")
    done < <(forward_child_flags)
    run_child_script "fix-waydroid-net.sh" "${flags[@]}"
}

apply_repairs() {
    local rc=0

    if (( PKG_BROKEN )); then
        repair_dpkg || rc=$?
    fi

    if (( NOT_INSTALLED || BINARY_OK == 0 )); then
        repair_package || rc=$?
        # Refresh detection: a fresh package may reveal image/service state.
        detect_all
    fi

    if (( ${#BROKEN_DROPINS[@]} > 0 )); then
        repair_dropins || rc=$?
    fi

    if (( NETSCRIPT_PATCHED_NO_BAK || NETSCRIPT_BAK_BROKEN )); then
        repair_net_script_backup || rc=$?
    fi

    local needs_image=0
    (( ${#CORRUPT_IMAGES[@]} > 0 || ${#MISSING_IMAGES[@]} > 0 || ROOTFS_MISSING )) && needs_image=1
    if (( needs_image )); then
        local prompt=""
        if (( ${#CORRUPT_IMAGES[@]} > 0 )); then
            prompt="Quarantine corrupt image(s) (${CORRUPT_IMAGES[*]}) — moved aside, not deleted — and re-download the official image (~1+ GB; Android app data may be reset)?"
        else
            prompt="Download the official Waydroid image now (~1+ GB)?"
        fi
        if confirm "$prompt"; then
            repair_images || rc=$?
        else
            log_warn "Image repair declined; corrupt/missing images were left untouched."
        fi
    fi

    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1 \
        && { (( SERVICE_ENABLED == 0 || SERVICE_ACTIVE == 0 )); }; then
        repair_service || rc=$?
    fi

    if needs_network_fix; then
        if confirm "Run scripts/fix-waydroid-net.sh now for bridge/kernel/drop-in issues?"; then
            run_network_fix || rc=$?
        else
            log_warn "Network fix delegation declined; bridge/kernel issues remain (run scripts/fix-waydroid-net.sh anytime)."
        fi
    fi
    return $rc
}

print_repair_summary() {
    # $1 = ok|dry-run|healthy|failed
    press_enter_to_continue "Press Enter to view summary..."
    printf '\n'
    box_top "Repair Summary" "v${SCRIPT_VERSION}"
    case "$1" in
        healthy)
            box_status_row "✔" "$C_GREEN" "No issues detected; nothing was changed."
            ;;
        dry-run)
            box_status_row "✔" "$C_GREEN" "Dry run complete: nothing was changed."
            box_divider
            box_row "Re-run without --dry-run to apply the targeted repairs."
            ;;
        ok)
            box_status_row "✔" "$C_GREEN" "All detected issues repaired."
            box_divider
            box_row "Launch Waydroid:  waydroid show-full-ui"
            ;;
        *)
            box_status_row "✖" "$C_RED" "Repairs incomplete; see remaining issues above."
            box_divider
            box_row "Network: scripts/fix-waydroid-net.sh · Images: scripts/install-gapps-image.sh"
            ;;
    esac
    box_bottom
}

main() {
    while (( $# > 0 )); do
        case "$1" in
            --dry-run|--check-only) DRY_RUN=1 ;;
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
        printf 'Do not run this script as root or with sudo.\n' >&2
        exit 1
    fi

    if (( DRY_RUN )); then
        MODE_DESCRIPTION="dry-run mode  ·  detection and plan only"
    elif (( ASSUME_YES )); then
        MODE_DESCRIPTION="non-interactive mode  ·  --yes"
    else
        MODE_DESCRIPTION="interactive mode  ·  you approve every repair"
    fi
    TOTAL_STEPS=4

    setup_traps
    ui_init
    ui_play_banner_animation
    printf '\n'
    box_top "Repair Waydroid" "v${SCRIPT_VERSION}"
    box_row "${BOOT_OS:-Linux} · ${BOOT_DISPLAY:-No display} · ${MODE_DESCRIPTION}"
    box_bottom

    step_begin "Scanning for broken Waydroid state"
    detect_all
    print_detection_report

    if (( $(issue_count) == 0 )); then
        step_begin "Summarizing scan"
        print_repair_summary "healthy"
        return 0
    fi

    step_begin "Planning targeted repairs"
    print_repair_plan

    if (( DRY_RUN )); then
        step_begin "Summarizing dry run"
        print_repair_summary "dry-run"
        return 0
    fi

    step_begin "Applying repairs"
    if ! confirm "Apply targeted repairs for $(issue_count) detected issue(s)?"; then
        log_warn "Repairs declined; nothing was changed."
        return 0
    fi
    local apply_rc=0
    apply_repairs || apply_rc=$?

    step_begin "Verifying repairs"
    detect_all
    print_detection_report
    if (( $(issue_count) == 0 )); then
        print_repair_summary "ok"
        return 0
    fi
    print_repair_summary "failed"
    return 1
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
