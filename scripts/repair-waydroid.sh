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
# Usage: ./scripts/repair-waydroid.sh [--diagnose] [--dry-run|--check-only] [--restore] [--yes] [--no-anim]
#
# Nothing changes in --dry-run mode. Real repairs always require explicit
# confirmation (or --yes); image quarantine/re-download gets its own
# explicit confirmation. Delegates: install-waydroid.sh (package),
# install-gapps-image.sh (images), fix-waydroid-net.sh (network/kernel).
#
# Shared TUI helpers are sourced from ../lib/ui.sh (resolved from this
# script's own location). Paths can be overridden via environment for
# testing: WAYDROID_CFG, WAYDROID_DATA_DIR, WAYDROID_IMAGES_DIR,
# DROPIN_DIR, WAYDROID_NET_SCRIPT, DPKG_INFO_DIR, SYS_MODULE_DIR, WAYDROID_DEV_DIR,
# PROC_FILESYSTEMS, IP_FORWARD_FILE, BINDER_SYNC_SCRIPT.
#
# Post-reboot recovery: after a reboot the host can expose binder nodes under
# different names than waydroid.cfg records (binderfs mounted by systemd gives
# anbox-binder, the cfg says binder), which leaves the container stopped with
# 'Can't open /dev/binder'. This script detects that, a stale session, a
# broken waydroid.cfg/overlay and disabled forwarding, backs up the cfg, fixes it,
# and installs a small ExecStartPre sync so it cannot recur. --restore undoes it.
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

SUDO_REASON="apply Waydroid repairs"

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
DEV_DIR="${WAYDROID_DEV_DIR:-/dev}"
PROC_FILESYSTEMS="${PROC_FILESYSTEMS:-/proc/filesystems}"
IP_FORWARD_FILE="${IP_FORWARD_FILE:-/proc/sys/net/ipv4/ip_forward}"
BINDER_STATE_DIR="${WAYDROID_DATA_DIR}/.toolkit-binder"
BINDER_SYNC_SCRIPT="${BINDER_SYNC_SCRIPT:-/usr/local/lib/waydroid-toolkit/waydroid-binder-sync.sh}"
BINDER_SYNC_DIR="$(dirname -- "$BINDER_SYNC_SCRIPT")"
BINDER_DROPIN="${DROPIN_DIR}/toolkit-binder.conf"
LXC_NODES="${LXC_NODES:-${WAYDROID_DATA_DIR}/lxc/waydroid/config_nodes}"
WAYDROID_BRIDGE="waydroid0"
# Real Waydroid images are hundreds of MiB; anything under 1 MiB is corrupt.
MIN_IMAGE_BYTES=1048576

DRY_RUN=0
DO_DIAGNOSE=0
DO_RESTORE=0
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
BINDER_MISMATCH=()
CFG_BROKEN=0
SESSION_STALE=0
OVERLAY_BAD=()
FORWARD_OFF=0
LXC_NODES_STALE=0
SERVICE_RESTART_NEEDED=0

usage() {
    cat <<EOF
${C_BOLD:-}Usage:${C_RESET:-} ./scripts/${SCRIPT_NAME} [OPTIONS]

Detect and repair broken Waydroid states: missing/broken binary, broken
dpkg state, corrupt/truncated system/vendor images (quarantined, then
re-downloaded), stale systemd drop-ins, patched waydroid-net.sh without a
clean backup, missing bridge/kernel issues (delegated).

Options:
  --diagnose      Print post-reboot evidence (service, journal, binder nodes, cfg,
                  bridge, forwarding, session, overlay) and the detected issues; change nothing
  --restore       Undo this script's post-reboot changes: restore the latest
                  waydroid.cfg backup and remove the binder-sync drop-in/script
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
            if command -v ss >/dev/null 2>&1 \
                && ss -H -lnu 2>/dev/null | awk '{print $4}' | grep -Eq '^(\*|0\.0\.0\.0|\[::\]|192\.168\.240\.1):53$'; then
                add_issue "DNS_PORT_CONFLICT" "Another service holds DNS port 53 on all addresses" \
                    "blocks waydroid dnsmasq (e.g. AdGuardHome/Pi-hole); fix-waydroid-net.sh can switch it to DHCP-only"
            fi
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

# ---------------------------------------------------------------------------
# Post-reboot detection: binder node names, stale session, cfg/overlay, forwarding
# ---------------------------------------------------------------------------

cfg_value() {
    # $1 = key in waydroid.cfg (exact key, so binder never matches binder_protocol)
    sed -n "s/^${1}[[:space:]]*=[[:space:]]*//p" "$WAYDROID_CFG" 2>/dev/null | head -n 1 | tr -d '\r' || true
}

binderfs_loaded() {
    grep -qw binder "$PROC_FILESYSTEMS" 2>/dev/null
}

binder_expected() {
    # Node name Waydroid will actually use for a kind (binder|vndbinder|hwbinder):
    # an existing plain node wins, then anbox-*, and with binderfs loaded
    # Waydroid allocates anbox-* nodes itself.
    local k="$1"
    if [[ -e "${DEV_DIR}/${k}" ]]; then printf '%s' "$k"
    elif [[ -e "${DEV_DIR}/anbox-${k}" ]]; then printf 'anbox-%s' "$k"
    elif binderfs_loaded; then printf 'anbox-%s' "$k"
    else printf '%s' "$k"; fi
}

waydroid_status_field() {
    # $1 = field name (Session|Container); prints the value or nothing.
    timeout 8 waydroid status 2>/dev/null | awk -F: -v k="$1" '$1==k {gsub(/[ \t]/, "", $2); print $2; exit}' || true
}

detect_post_reboot() {
    BINDER_MISMATCH=()
    CFG_BROKEN=0
    SESSION_STALE=0
    OVERLAY_BAD=()
    FORWARD_OFF=0
    LXC_NODES_STALE=0
    local k="" cur="" exp="" d="" sess="" cont=""

    if [[ -f "$WAYDROID_CFG" ]]; then
        if [[ ! -s "$WAYDROID_CFG" ]] || ! grep -q '^\[waydroid\]' "$WAYDROID_CFG" 2>/dev/null; then
            CFG_BROKEN=1
            add_issue "CFG_BROKEN" "waydroid.cfg is empty or malformed" \
                "${WAYDROID_CFG}; latest backup in ${BINDER_STATE_DIR} will be restored if one exists"
        else
            for k in binder vndbinder hwbinder; do
                cur="$(cfg_value "$k")"
                [[ -n "$cur" ]] || continue
                [[ -e "${DEV_DIR}/${cur}" ]] && continue
                exp="$(binder_expected "$k")"
                [[ "$cur" == "$exp" ]] && continue
                BINDER_MISMATCH+=("${k}:${cur}:${exp}")
            done
            if (( ${#BINDER_MISMATCH[@]} > 0 )); then
                local BINDER_DETAIL="" m="" mk="" mc="" me=""
                for m in "${BINDER_MISMATCH[@]}"; do
                    IFS=: read -r mk mc me <<<"$m"
                    BINDER_DETAIL+="${mk}: cfg=${mc} host=${me}; "
                done
                add_issue "BINDER_CFG_MISMATCH" "waydroid.cfg binder nodes do not exist after reboot" \
                    "${BINDER_DETAIL} (container cannot start: Can't open /dev/binder)"
            fi
        fi
    fi

    if [[ -f "$WAYDROID_CFG" && -f "$LXC_NODES" ]] && (( CFG_BROKEN == 0 )); then
        local have="" nodes_stale=""
        for k in binder vndbinder hwbinder; do
            cur="$(cfg_value "$k")"
            [[ -n "$cur" ]] || continue
            have="$(sed -n "s|^lxc.mount.entry = /dev/\([^ ]*\) dev/${k} none.*|\1|p" "$LXC_NODES" 2>/dev/null | head -n 1 || true)"
            [[ -n "$have" && "$have" != "$cur" ]] && nodes_stale+="dev/${k}: binds /dev/${have}, cfg says ${cur}; "
        done
        if [[ -n "$nodes_stale" ]]; then
            LXC_NODES_STALE=1
            add_issue "LXC_NODES_STALE" "LXC node config binds binder nodes that differ from waydroid.cfg" \
                "${nodes_stale}(${LXC_NODES}; container starts without binder: Failed to mount /dev/binder)"
        fi
    fi

    for d in overlay overlay_rw overlay_work; do
        if [[ -e "${WAYDROID_DATA_DIR}/${d}" && ! -d "${WAYDROID_DATA_DIR}/${d}" ]]; then
            OVERLAY_BAD+=("${WAYDROID_DATA_DIR}/${d}")
            add_issue "OVERLAY_BROKEN" "Overlay path is not a directory: ${d}" "${WAYDROID_DATA_DIR}/${d}"
        fi
    done

    if (( SERVICE_ACTIVE )) && (( BINARY_OK )); then
        sess="$(waydroid_status_field Session)"
        cont="$(waydroid_status_field Container)"
        if [[ "$sess" == RUNNING && "$cont" == STOPPED ]]; then
            SESSION_STALE=1
            add_issue "SESSION_STALE" "Stale session: session RUNNING but container STOPPED" \
                "the UI cannot open; the session must be stopped and the container restarted"
        fi
        if [[ -r "$IP_FORWARD_FILE" && "$(cat "$IP_FORWARD_FILE" 2>/dev/null || echo 1)" != 1 ]]; then
            FORWARD_OFF=1
            add_issue "FORWARD_OFF" "net.ipv4.ip_forward is 0 after reboot" "guest internet will not work; fix-waydroid-net.sh makes it persistent"
        fi
    fi
    return 0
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
    detect_post_reboot
    return 0
}

needs_network_fix() {
    (( BRIDGE_MISSING || DROPIN_MISMATCH || FORWARD_OFF )) && return 0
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
    (( CFG_BROKEN )) && log_info "${prefix} waydroid.cfg: keep the broken file as .broken-<ts>, roll back to the latest backup in ${BINDER_STATE_DIR}"
    (( LXC_NODES_STALE )) && log_info "${prefix} lxc: rewrite stale binder bind-mounts in ${LXC_NODES} (backed up first)"
    (( ${#BINDER_MISMATCH[@]} > 0 )) && log_info "${prefix} binder: back up waydroid.cfg to ${BINDER_STATE_DIR}, set node names (name:cfg:host = ${BINDER_MISMATCH[*]}), install ${BINDER_SYNC_SCRIPT} + ${BINDER_DROPIN} (ExecStartPre), restart the service"
    (( ${#OVERLAY_BAD[@]} > 0 )) && log_info "${prefix} overlay: move non-directory path(s) aside as *.broken-<ts>: ${OVERLAY_BAD[*]}"
    (( SESSION_STALE )) && log_info "${prefix} session: waydroid session stop, restart ${SERVICE_NAME}"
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

# ---------------------------------------------------------------------------
# Post-reboot repairs (backup first, roll back on failure)
# ---------------------------------------------------------------------------

latest_cfg_backup() {
    local f=""
    for f in "${BINDER_STATE_DIR}"/waydroid.cfg.*; do
        [[ -f "$f" && "$f" != *.broken-* ]] && printf '%s\n' "$f"
    done 2>/dev/null | LC_ALL=C sort | tail -n 1
}

backup_cfg() {
    # Sets CFG_BACKUP_PATH. Backup lives beside the data dir, outside the repo.
    CFG_BACKUP_PATH="${BINDER_STATE_DIR}/waydroid.cfg.$(date +%Y%m%d-%H%M%S)"
    sudo mkdir -p -- "$BINDER_STATE_DIR" || return 1
    if [[ -f "$WAYDROID_CFG" ]]; then
        sudo cp -p -- "$WAYDROID_CFG" "$CFG_BACKUP_PATH" || return 1
    else
        CFG_BACKUP_PATH=""
    fi
    return 0
}

write_binder_sync_script() {
    # $1 = destination path (plain POSIX sh; runs as root from ExecStartPre)
    cat >"$1" <<'SYNC'
#!/bin/sh
# Managed by waydroid-toolkit (repair-waydroid.sh). Undo: repair-waydroid.sh --restore
# Keeps the binder/vndbinder/hwbinder names in waydroid.cfg equal to the nodes the
# host really exposes this boot (binderfs gives anbox-*, a module with devices= gives
# plain names). A mismatch leaves the container without binder.
CFG="${WAYDROID_CFG:-/var/lib/waydroid/waydroid.cfg}"
DEVD="${WAYDROID_DEV_DIR:-/dev}"
PROCFS="${PROC_FILESYSTEMS:-/proc/filesystems}"
STATE="$(dirname "$CFG")/.toolkit-binder"
[ -s "$CFG" ] || exit 0
grep -q '^\[waydroid\]' "$CFG" || exit 0
changed=0
for k in binder vndbinder hwbinder; do
    cur="$(sed -n "s/^$k[[:space:]]*=[[:space:]]*//p" "$CFG" | head -n 1)"
    [ -n "$cur" ] || continue
    [ -e "$DEVD/$cur" ] && continue
    if [ -e "$DEVD/$k" ]; then want="$k"
    elif [ -e "$DEVD/anbox-$k" ]; then want="anbox-$k"
    elif grep -qw binder "$PROCFS" 2>/dev/null; then want="anbox-$k"
    else want="$k"; fi
    [ "$cur" = "$want" ] && continue
    if [ "$changed" = 0 ]; then
        mkdir -p "$STATE" && cp -p "$CFG" "$STATE/waydroid.cfg.$(date +%Y%m%d-%H%M%S)-boot" || exit 0
        changed=1
    fi
    sed -i "s|^$k[[:space:]]*=.*|$k = $want|" "$CFG"
    echo "waydroid-binder-sync: $k $cur -> $want"
done
# The LXC node bind-mounts are generated from the cfg only by `waydroid upgrade`;
# keep them pointing at the cfg's node names (a stale /dev/binder bind leaves the
# container without binder: "Failed to mount /dev/binder").
NODES="$(dirname "$CFG")/lxc/waydroid/config_nodes"
if [ -f "$NODES" ]; then
    nchanged=0
    for k in binder vndbinder hwbinder; do
        cur="$(sed -n "s/^$k[[:space:]]*=[[:space:]]*//p" "$CFG" | head -n 1)"
        [ -n "$cur" ] || continue
        have="$(sed -n "s|^lxc.mount.entry = /dev/\([^ ]*\) dev/$k none.*|\1|p" "$NODES" | head -n 1)"
        [ -n "$have" ] && [ "$have" != "$cur" ] || continue
        if [ "$nchanged" = 0 ]; then
            mkdir -p "$STATE" && cp -p "$NODES" "$STATE/config_nodes.$(date +%Y%m%d-%H%M%S)-boot" || exit 0
            nchanged=1
        fi
        sed -i "s|^\(lxc.mount.entry = \)/dev/[^ ]* \(dev/$k none\)|\1/dev/$cur \2|" "$NODES"
        echo "waydroid-binder-sync: config_nodes dev/$k /dev/$have -> /dev/$cur"
    done
fi
exit 0
SYNC
}

repair_cfg_rollback() {
    ensure_sudo
    local b="" broken=""
    b="$(latest_cfg_backup || true)"
    if [[ -z "$b" ]] || ! grep -q '^\[waydroid\]' "$b" 2>/dev/null; then
        log_fail "No usable waydroid.cfg backup in ${BINDER_STATE_DIR}; re-initialize with: sudo waydroid init -f"
        return 1
    fi
    broken="${WAYDROID_CFG}.broken-$(date +%Y%m%d-%H%M%S)"
    sudo cp -p -- "$WAYDROID_CFG" "$broken" 2>/dev/null || true
    if sudo cp -p -- "$b" "$WAYDROID_CFG"; then
        log_ok "Rolled waydroid.cfg back to ${b} (broken copy kept: ${broken})"
        SERVICE_RESTART_NEEDED=1
        return 0
    fi
    log_fail "Could not restore ${b}."
    return 1
}

repair_binder() {
    ensure_sudo
    local tmp="" rc=0 backup=""
    ensure_tmp_dir || return 1
    tmp="${TMP_DIR}/binder-sync.sh"
    write_binder_sync_script "$tmp" || return 1
    backup_cfg || { log_fail "Could not back up waydroid.cfg; nothing was changed."; return 1; }
    backup="$CFG_BACKUP_PATH"
    [[ -n "$backup" ]] && log_info "Backed up waydroid.cfg -> ${backup}"
    sudo mkdir -p -- "$BINDER_SYNC_DIR" "$DROPIN_DIR" || rc=1
    (( rc == 0 )) && sudo install -m 0755 -- "$tmp" "$BINDER_SYNC_SCRIPT" || rc=1
    if (( rc == 0 )); then
        printf '[Service]\nExecStartPre=-%s\n' "$BINDER_SYNC_SCRIPT" | sudo tee "$BINDER_DROPIN" >/dev/null || rc=1
    fi
    # Apply the sync now (it only edits names that do not exist on this host).
    if (( rc == 0 )); then
        sudo env WAYDROID_CFG="$WAYDROID_CFG" WAYDROID_DEV_DIR="$DEV_DIR" PROC_FILESYSTEMS="$PROC_FILESYSTEMS" \
            "$BINDER_SYNC_SCRIPT" || rc=1
    fi
    if (( rc != 0 )); then
        log_fail "Binder sync failed; rolling back."
        [[ -n "$backup" ]] && sudo cp -p -- "$backup" "$WAYDROID_CFG" || true
        sudo rm -f -- "$BINDER_DROPIN" "$BINDER_SYNC_SCRIPT"
        return 1
    fi
    log_ok "waydroid.cfg binder names synced; ${BINDER_DROPIN} keeps them in sync on every start."
    DROPINS_CHANGED=1
    SERVICE_RESTART_NEEDED=1
    return 0
}

repair_overlay() {
    ensure_sudo
    local p="" ts=""
    ts="$(date +%Y%m%d-%H%M%S)"
    for p in "${OVERLAY_BAD[@]}"; do
        if sudo mv -- "$p" "${p}.broken-${ts}"; then
            log_ok "Moved aside: ${p} -> ${p}.broken-${ts} (Waydroid recreates the layer)"
            SERVICE_RESTART_NEEDED=1
        else
            log_fail "Could not move ${p}."
        fi
    done
    return 0
}

repair_session_and_restart() {
    # Stop the stale user session, then restart the container service so the
    # (now consistent) config is read. Start the UI again afterwards.
    ensure_sudo
    if (( SESSION_STALE )) || [[ "$(waydroid_status_field Session)" == RUNNING ]]; then
        run_with_spinner "Stopping stale Waydroid session" bash -c 'timeout 25 waydroid session stop >/dev/null 2>&1 || true' || true
    fi
    run_with_spinner "Reloading systemd" sudo systemctl daemon-reload || return 1
    run_with_spinner "Restarting ${SERVICE_NAME}" sudo systemctl restart "$SERVICE_NAME" || return 1
    start_session_and_wait
}

start_session_and_wait() {
    # The container is only created when a session starts: start one and wait
    # until Container reports RUNNING, so the verification below is meaningful.
    command -v waydroid >/dev/null 2>&1 || return 0
    mkdir -p -- "${HOME:-/tmp}/.local/state/waydroid-toolkit/repair" 2>/dev/null || true
    run_with_spinner "Starting a fresh Waydroid session" bash -c \
        'setsid -f waydroid session start >"${HOME}/.local/state/waydroid-toolkit/repair/session-start.log" 2>&1 </dev/null' || true
    local i=0 wait="${RESTART_WAIT_SECS:-60}"
    while (( i < wait )); do
        [[ "$(waydroid_status_field Container)" == RUNNING ]] && { log_ok "Container is RUNNING."; return 0; }
        sleep 2
        i=$(( i + 2 ))
    done
    log_warn "Container did not reach RUNNING within ${wait}s; check: journalctl -u ${SERVICE_NAME} -b | grep -v presence | tail, ${HOME}/.local/state/waydroid-toolkit/repair/session-start.log"
    return 1
}

restore_post_reboot() {
    # --restore: undo what repair_binder installed and roll back waydroid.cfg.
    local b="" rc=0
    b="$(latest_cfg_backup || true)"
    if [[ -z "$b" && ! -f "$BINDER_DROPIN" && ! -f "$BINDER_SYNC_SCRIPT" ]]; then
        log_info "Nothing to restore: no binder-sync files and no waydroid.cfg backup in ${BINDER_STATE_DIR}."
        return 0
    fi
    [[ -n "$b" ]] && log_info "Latest waydroid.cfg backup: ${b}"
    [[ -f "$BINDER_DROPIN" ]] && log_info "Will remove: ${BINDER_DROPIN}"
    [[ -f "$BINDER_SYNC_SCRIPT" ]] && log_info "Will remove: ${BINDER_SYNC_SCRIPT}"
    if (( DRY_RUN )); then
        log_info "[DRY-RUN] would restore waydroid.cfg from the backup and remove the sync files; nothing changed."
        return 0
    fi
    confirm "Restore waydroid.cfg from the latest backup and remove the binder-sync drop-in/script?" || return 2
    ensure_sudo
    sudo rm -f -- "$BINDER_DROPIN" "$BINDER_SYNC_SCRIPT" || rc=1
    if [[ -n "$b" ]] && grep -q '^\[waydroid\]' "$b"; then
        sudo cp -p -- "$b" "$WAYDROID_CFG" || rc=1
    fi
    run_with_spinner "Reloading systemd" sudo systemctl daemon-reload || true
    (( rc == 0 )) && log_ok "Restored. Restart with: sudo systemctl restart ${SERVICE_NAME}" || log_fail "Restore incomplete."
    return $rc
}

print_boot_evidence() {
    log_step "Post-reboot evidence"
    local k="" cur="" st="" n=0 fwd=""
    if command -v systemctl >/dev/null 2>&1; then
        diag_row "Service" "enabled=$(systemctl is-enabled "$SERVICE_NAME" 2>/dev/null || echo ?) active=$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || echo ?)"
        n="$(journalctl -u "$SERVICE_NAME" -b --no-pager 2>/dev/null | grep -c "Can't open /dev/binder" || true)"
        diag_row "Journal (this boot)" "${n:-0} \"Can't open /dev/binder\" errors"
        journalctl -u "$SERVICE_NAME" -b --no-pager 2>/dev/null | grep -v -E "presence handler|Can't open /dev/binder|^[a-z ]*$" | grep -i -E 'error|fail|denied' | tail -n 3 | cut -c1-160 | sed 's/^/      /' || true
    fi
    diag_row "Kernel" "$(uname -r); binder_linux $(grep -q '^binder_linux' /proc/modules 2>/dev/null && echo loaded || echo 'not loaded'); binderfs $(binderfs_loaded && echo yes || echo no)"
    for k in binder vndbinder hwbinder; do
        cur="$(cfg_value "$k")"
        st="missing"; [[ -e "${DEV_DIR}/${cur:-?}" ]] && st="present"
        diag_row "cfg ${k}" "${cur:-unset} (/dev node ${st}; host would use $(binder_expected "$k"))"
    done
    diag_row "Nodes" "$( { ls "${DEV_DIR}" 2>/dev/null || true; } | { grep -E 'binder' || true; } | tr '\n' ' ')"
    diag_row "waydroid status" "Session=$(waydroid_status_field Session) Container=$(waydroid_status_field Container)"
    fwd="$(cat "$IP_FORWARD_FILE" 2>/dev/null || echo ?)"
    diag_row "Network" "ip_forward=${fwd}; ${WAYDROID_BRIDGE}: $(ip -br link show "$WAYDROID_BRIDGE" 2>/dev/null | awk '{print $2}' || true)"
    if command -v nft >/dev/null 2>&1 && nft list ruleset >/dev/null 2>&1; then
        diag_row "nft" "$(nft list ruleset 2>/dev/null | grep -c 'chain' || true) chains"
    else
        diag_row "nft" "not readable without sudo (run fix-waydroid-net.sh --diagnose)"
    fi
    diag_row "Overlay" "$(ls "${WAYDROID_DATA_DIR}/overlay" 2>/dev/null | tr '\n' ' ')"
    diag_row "Backups" "$( { ls "${BINDER_STATE_DIR}" 2>/dev/null || true; } | wc -l) cfg backup(s) in ${BINDER_STATE_DIR}"
}

diag_row() { printf '  %s: %s\n' "$1" "$2"; }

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

    if (( CFG_BROKEN )); then
        repair_cfg_rollback || rc=$?
    fi
    if (( ${#BINDER_MISMATCH[@]} > 0 || LXC_NODES_STALE )); then
        repair_binder || rc=$?
    fi
    if (( ${#OVERLAY_BAD[@]} > 0 )); then
        repair_overlay || rc=$?
    fi
    if (( SERVICE_RESTART_NEEDED || SESSION_STALE )); then
        repair_session_and_restart || rc=$?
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
            --diagnose)    DO_DIAGNOSE=1 ;;
            --restore)     DO_RESTORE=1 ;;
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

    if (( DO_RESTORE )); then
        step_begin "Restoring post-reboot changes"
        local rrc=0
        restore_post_reboot || rrc=$?
        if (( rrc == 2 )); then log_warn "Cancelled; nothing was changed."; fi
        press_enter_to_continue "Press Enter to return..."
        return $(( rrc == 2 ? 0 : rrc ))
    fi

    step_begin "Scanning for broken Waydroid state"
    detect_all
    if (( DO_DIAGNOSE )); then
        print_boot_evidence
        print_detection_report
        press_enter_to_continue "Press Enter to return..."
        return 0
    fi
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
