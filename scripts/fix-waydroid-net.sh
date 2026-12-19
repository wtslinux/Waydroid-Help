#!/usr/bin/env bash
#
# fix-waydroid-net.sh - Waydroid network & kernel remediation (separate from
# the core installer). Diagnose and repair, in order:
#   * iptables backend (legacy default -> offer nft alternatives switch)
#   * kernel modules: nf_tables, ip_tables, iptable_nat, iptable_filter,
#     iptable_mangle, xt_CHECKSUM (load + persist autoload)
#   * /etc/systemd/system/waydroid-container.service.d/nft.conf
#     (Environment=LXC_USE_NFT=true) + daemon-reload/restart + one re-test
#   * waydroid-net.sh probe (stop -> start reset, journal capture)
#   * bridge/NAT verification (waydroid0, nft ruleset, DNS/DHCP listeners)
#   * waydroid-net.sh.bak backup/restore (--restore also removes the drop-in)
#
# Usage: ./scripts/fix-waydroid-net.sh [--dry-run] [--restore] [--verify-only]
#                                       [--yes] [--no-anim]
#
# Shared TUI helpers are sourced from ../lib/ui.sh (resolved from this
# script's own location). No alternate screen is used: this is a scrolling
# diagnostics/repair log.
#

set -Eeuo pipefail

SCRIPT_NAME="fix-waydroid-net.sh"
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
NFT_DROPIN_PATH="/etc/systemd/system/waydroid-container.service.d/nft.conf"
WAYDROID_BRIDGE="waydroid0"
MODULES_LOAD_CONF="/etc/modules-load.d/waydroid.conf"
IP_TABLES_MODULES=("nf_tables" "ip_tables" "iptable_nat" "iptable_filter" "iptable_mangle" "xt_CHECKSUM")

DRY_RUN=0
RESTORE_MODE=0
VERIFY_ONLY=0
ASSUME_YES=0
NO_ANIM="${NO_ANIM:-0}"
UI_NO_ALT_SCREEN=1

NETWORK_READY=0
NFT_DROPIN_TRIED=0
NET_FAILURE_REASON=""
NET_FAILURE_KIND=""
NET_MODULES_TO_LOAD=()
NET_MODULES_UNAVAILABLE=()
NET_MODULES_PERSIST=()
IPTABLES_BACKEND="unknown"
IPTABLES_SCRIPT_BACKEND="unknown"
LEGACY_TABLE_PATTERN="iptables.*\(legacy\): can't initialize iptables table"

module_loaded() {
    [[ -d "/sys/module/$1" ]]
}

module_available() {
    local mod="$1"
    local dir="/lib/modules/$(uname -r)"
    local match=""
    if command -v modinfo >/dev/null 2>&1 && modinfo "$mod" >/dev/null 2>&1; then
        return 0
    fi
    if [[ -d "$dir" ]]; then
        match="$(find "$dir" -type f \( \
            -name "${mod}.ko" -o -name "${mod}.ko.xz" \
            -o -name "${mod}.ko.zst" -o -name "${mod}.ko.gz" \
            \) -print -quit 2>/dev/null || true)"
    fi
    [[ -n "$match" ]]
}

module_autoload_configured() {
    local mod="$1"
    local f=""
    for f in /etc/modules-load.d/*.conf "$MODULES_LOAD_CONF"; do
        [[ -f "$f" ]] || continue
        if grep -Eq "^[[:space:]]*${mod}([[:space:]]|$)" "$f" 2>/dev/null; then
            return 0
        fi
    done
    return 1
}

kernel_config_has() {
    local pattern="$1"
    local cfg="/boot/config-$(uname -r)"
    local content=""
    if [[ -r "$cfg" ]] && grep -Eq -- "$pattern" "$cfg"; then
        return 0
    fi
    if [[ -r /proc/config.gz ]]; then
        content="$(gzip -dc /proc/config.gz 2>/dev/null || true)"
        if grep -Eq -- "$pattern" <<<"$content"; then
            return 0
        fi
    fi
    return 1
}

iptables_backend_probe() {
    IPTABLES_BACKEND="unknown"
    IPTABLES_SCRIPT_BACKEND="unknown"
    local ver=""
    if command -v iptables >/dev/null 2>&1; then
        ver="$(iptables --version 2>/dev/null | head -n 1 || true)"
        case "$ver" in
            *"(nf_tables)"*) IPTABLES_BACKEND="nft" ;;
            *"(legacy)"*)    IPTABLES_BACKEND="legacy" ;;
            *)               IPTABLES_BACKEND="unknown" ;;
        esac
    fi
    # waydroid-net.sh prefers iptables-legacy when present (LXC_USE_NFT=false),
    # so the legacy backend is what must actually work.
    if command -v iptables-legacy >/dev/null 2>&1; then
        IPTABLES_SCRIPT_BACKEND="iptables-legacy"
    elif command -v iptables >/dev/null 2>&1; then
        IPTABLES_SCRIPT_BACKEND="iptables"
    fi
}

iptables_needs_nft_switch() {
    # True when the default iptables backend is legacy but the nft binary is
    # available to switch to (modern Ubuntu kernels often lack legacy tables).
    if [[ "$IPTABLES_BACKEND" != "legacy" ]]; then
        return 1
    fi
    if [[ -x /usr/sbin/iptables-nft ]] || command -v iptables-nft >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

run_nft_alternatives_switch() {
    # Runs both alternatives switches whose nft entry is registered.
    # Designed for run_with_spinner (output captured, printed on failure).
    local failed=0
    if [[ -x /usr/sbin/iptables-nft ]] \
        && update-alternatives --display iptables 2>/dev/null | grep -Fq '/usr/sbin/iptables-nft'; then
        sudo update-alternatives --set iptables /usr/sbin/iptables-nft || failed=1
    else
        printf 'iptables-nft alternatives entry not found; skipping iptables switch.\n'
    fi
    if [[ -x /usr/sbin/ip6tables-nft ]] \
        && update-alternatives --display ip6tables 2>/dev/null | grep -Fq '/usr/sbin/ip6tables-nft'; then
        sudo update-alternatives --set ip6tables /usr/sbin/ip6tables-nft || failed=1
    else
        printf 'ip6tables-nft alternatives entry not found; skipping ip6tables switch.\n'
    fi
    return "$failed"
}

offer_nft_alternatives_switch() {
    iptables_backend_probe
    if ! iptables_needs_nft_switch; then
        return 0
    fi
    log_warn "iptables defaults to (legacy) while /usr/sbin/iptables-nft is available; on modern kernels this makes waydroid-net.sh fail with 'Table does not exist'."
    log_info "Switching the iptables/ip6tables alternatives to nft fixes the default backend (legacy kernel modules are still loaded during repair when needed)."
    if ! command -v update-alternatives >/dev/null 2>&1; then
        log_warn "update-alternatives not found; switch manually with: sudo update-alternatives --set iptables /usr/sbin/iptables-nft && sudo update-alternatives --set ip6tables /usr/sbin/ip6tables-nft"
        return 0
    fi
    if ! confirm "Switch iptables/ip6tables alternatives to nft now?"; then
        log_warn "Keeping the legacy iptables backend selection; continuing with module loading."
        return 0
    fi
    ensure_sudo
    if ! run_with_spinner "Switching iptables alternatives to nft" run_nft_alternatives_switch; then
        log_warn "Alternatives switch did not fully succeed; continuing (legacy modules will still be loaded)."
        log_info "Manual fix: sudo update-alternatives --set iptables /usr/sbin/iptables-nft && sudo update-alternatives --set ip6tables /usr/sbin/ip6tables-nft"
        return 0
    fi
    iptables_backend_probe
    log_ok "iptables backend after switch: ${IPTABLES_BACKEND} (waydroid-net.sh will use ${IPTABLES_SCRIPT_BACKEND})."
    return 0
}

net_module_state() {
    # Echo ready | needs-load | unavailable for one kernel module.
    local mod="$1" cfg_key=""
    case "$mod" in
        nf_tables)   cfg_key="^CONFIG_NF_TABLES=" ;;
        ip_tables)   cfg_key="^CONFIG_IP_NF_FILTER=" ;;
        iptable_nat) cfg_key="^CONFIG_IP_NF_NAT=" ;;
        iptable_filter) cfg_key="^CONFIG_IP_NF_FILTER=" ;;
        iptable_mangle) cfg_key="^CONFIG_IP_NF_MANGLE=" ;;
        xt_CHECKSUM) cfg_key="^CONFIG_NETFILTER_XT_TARGET_CHECKSUM=" ;;
        *)           cfg_key="" ;;
    esac
    if module_loaded "$mod"; then
        printf 'ready'
    elif module_available "$mod"; then
        printf 'needs-load'
    elif [[ -n "$cfg_key" ]] && kernel_config_has "${cfg_key}y$"; then
        printf 'ready'
    else
        printf 'unavailable'
    fi
}

network_modules_plan() {
    NET_MODULES_TO_LOAD=()
    NET_MODULES_UNAVAILABLE=()
    NET_MODULES_PERSIST=()
    local mod="" state=""
    for mod in nf_tables ip_tables iptable_nat iptable_filter iptable_mangle xt_CHECKSUM; do
        state="$(net_module_state "$mod")"
        case "$state" in
            needs-load)
                NET_MODULES_TO_LOAD+=("$mod")
                NET_MODULES_PERSIST+=("$mod")
                ;;
            ready)
                NET_MODULES_PERSIST+=("$mod")
                ;;
            *)
                NET_MODULES_UNAVAILABLE+=("$mod")
                ;;
        esac
    done
}

persist_kernel_modules() {
    # Append any not-yet-configured modules to MODULES_LOAD_CONF (with a backup).
    local -a missing=()
    local mod=""
    for mod in "$@"; do
        if ! module_autoload_configured "$mod"; then
            missing+=("$mod")
        fi
    done
    if (( ${#missing[@]} == 0 )); then
        log_ok "Kernel autoload already configured in ${MODULES_LOAD_CONF}."
        return 0
    fi
    ensure_sudo
    if [[ -f "$MODULES_LOAD_CONF" ]]; then
        local backup="${MODULES_LOAD_CONF}.bak.$(date +%Y%m%d-%H%M%S)"
        if ! sudo cp -a "$MODULES_LOAD_CONF" "$backup"; then
            log_fail "Failed to back up existing ${MODULES_LOAD_CONF}."
            return 1
        fi
        log_warn "Existing ${MODULES_LOAD_CONF} backed up to ${backup}"
    else
        if ! printf '%s\n' "# Added by install-waydroid.sh - load Android kernel modules for Waydroid" \
            | sudo tee "$MODULES_LOAD_CONF" >/dev/null; then
            log_fail "Failed to create ${MODULES_LOAD_CONF}."
            return 1
        fi
    fi
    for mod in "${missing[@]}"; do
        if ! printf '%s\n' "$mod" | sudo tee -a "$MODULES_LOAD_CONF" >/dev/null; then
            log_fail "Failed to append ${mod} to ${MODULES_LOAD_CONF}."
            return 1
        fi
    done
    sudo chmod 0644 "$MODULES_LOAD_CONF" || true
    log_ok "Persisted kernel autoload in ${MODULES_LOAD_CONF}: ${missing[*]}."
    return 0
}

ensure_sudo() {
    if ! command -v sudo >/dev/null 2>&1; then
        log_fail "sudo is required to install packages, load modules, and manage services."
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

service_is_enabled() {
    systemctl is-enabled --quiet "$SERVICE_NAME" 2>/dev/null
}

service_is_active() {
    systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null
}

nft_dropin_is_set() {
    [[ -f "$NFT_DROPIN_PATH" ]] \
        && grep -Eq '^[[:space:]]*Environment="?LXC_USE_NFT=true"?' "$NFT_DROPIN_PATH" 2>/dev/null
}

nft_ruleset_ok() {
    command -v nft >/dev/null 2>&1 && sudo nft list ruleset >/dev/null 2>&1
}

write_nft_dropin() {
    # Designed for run_with_spinner (output captured, printed on failure).
    local dir=""
    dir="$(dirname "$NFT_DROPIN_PATH")"
    sudo install -d -m 0755 "$dir" || return 1
    if [[ -f "$NFT_DROPIN_PATH" ]]; then
        local backup="${NFT_DROPIN_PATH}.bak.$(date +%Y%m%d-%H%M%S)"
        sudo cp -a "$NFT_DROPIN_PATH" "$backup" || return 1
        printf 'Backed up existing drop-in to %s\n' "$backup"
        if grep -Eq '^[[:space:]]*\[Service\]' "$NFT_DROPIN_PATH" 2>/dev/null; then
            printf '%s\n' 'Environment=LXC_USE_NFT=true' | sudo tee -a "$NFT_DROPIN_PATH" >/dev/null || return 1
        else
            printf '%s\n' '[Service]' 'Environment=LXC_USE_NFT=true' | sudo tee -a "$NFT_DROPIN_PATH" >/dev/null || return 1
        fi
    else
        printf '%s\n' '[Service]' 'Environment=LXC_USE_NFT=true' | sudo tee "$NFT_DROPIN_PATH" >/dev/null || return 1
    fi
    sudo chmod 0644 "$NFT_DROPIN_PATH" || true
    return 0
}

restart_waydroid_container_service() {
    sudo systemctl daemon-reload || return $?
    sudo systemctl restart "$SERVICE_NAME"
}

print_packaged_net_script_lines() {
    # Print the exact packaged-script lines that decide the iptables backend,
    # so an override (e.g. a hardcoded LXC_USE_NFT="false") is undeniable.
    log_info "Packaged script lines (grep -nE 'LXC_USE_NFT|iptables-legacy' ${WAYDROID_NET_SCRIPT}):"
    local line=""
    while IFS= read -r line; do
        [[ -n "$line" ]] && log_info "  ${line}"
    done < <(grep -nE 'LXC_USE_NFT|iptables-legacy' "$WAYDROID_NET_SCRIPT" 2>/dev/null || true)
}

offer_nft_dropin_retry() {
    # Legacy-table failure + working nft: offer the LXC_USE_NFT=true systemd
    # drop-in, restart the container service, and re-test waydroid-net.sh
    # exactly once. Returns 0 only when the re-test truly passes (no legacy
    # error in output); otherwise the caller keeps the failure path.
    if (( NFT_DROPIN_TRIED )); then
        return 1
    fi
    NFT_DROPIN_TRIED=1
    if [[ "$NET_FAILURE_KIND" != "legacy-table" ]]; then
        return 1
    fi
    ensure_sudo
    if ! nft_ruleset_ok; then
        log_info "'sudo nft list ruleset' did not succeed; the NFT drop-in retry is not applicable."
        return 1
    fi
    local dropin_prompt=""
    if nft_dropin_is_set; then
        log_warn "Drop-in already sets LXC_USE_NFT=true (${NFT_DROPIN_PATH}), but waydroid-net.sh still used iptables-legacy:"
        print_packaged_net_script_lines
        log_info "The packaged script hardcodes LXC_USE_NFT=\"false\" and/or prefers the iptables-legacy binary, overriding the service Environment=. Restart + one re-test will confirm ground truth (a packaged-script upgrade may be required for the drop-in to take effect)."
        dropin_prompt="Restart ${SERVICE_NAME} and re-test waydroid-net.sh once anyway?"
    else
        log_info "Detected: legacy iptables tables fail but nft works. ${NFT_DROPIN_PATH} does not set LXC_USE_NFT=true yet."
        dropin_prompt="Create the LXC_USE_NFT=true drop-in, run systemctl daemon-reload && systemctl restart ${SERVICE_NAME}, and re-test waydroid-net.sh once?"
    fi
    if ! confirm "$dropin_prompt"; then
        log_warn "NFT drop-in retry declined; network remains unverified."
        return 1
    fi
    ensure_sudo
    if ! nft_dropin_is_set; then
        if ! run_with_spinner "Creating NFT service drop-in (LXC_USE_NFT=true)" write_nft_dropin; then
            log_warn "Could not create ${NFT_DROPIN_PATH}; skipping the NFT retry."
            log_info "Manual fix: sudo install -d ${NET_DROPIN_DIR:-$(dirname "$NFT_DROPIN_PATH")} && printf '[Service]\\nEnvironment=LXC_USE_NFT=true\\n' | sudo tee ${NFT_DROPIN_PATH}"
            return 1
        fi
        log_ok "Wrote ${NFT_DROPIN_PATH} ([Service] Environment=LXC_USE_NFT=true)."
    fi
    if ! run_with_spinner "Reloading systemd and restarting ${SERVICE_NAME}" restart_waydroid_container_service; then
        log_warn "Service restart failed; cannot rely on the drop-in yet."
        log_info "Inspect: systemctl status ${SERVICE_NAME}; journalctl -u ${SERVICE_NAME} -n 50 --no-pager"
        return 1
    fi
    if ! service_is_active; then
        log_warn "${SERVICE_NAME} is not active after restart; skipping the re-test."
        return 1
    fi
    # Re-test exactly once (stop first so bridge state is clean).
    ensure_tmp_dir || return 1
    local retry_log="" rc=0 exact_cmd="sudo ${WAYDROID_NET_SCRIPT} start"
    retry_log="$(mktemp "${TMP_DIR}/waydroid-net-retry.XXXXXX")" || return 1
    sudo "$WAYDROID_NET_SCRIPT" stop >/dev/null 2>&1 || true
    sudo "$WAYDROID_NET_SCRIPT" start >"$retry_log" 2>&1 || rc=$?
    if (( rc == 0 )) && grep -Eq "$LEGACY_TABLE_PATTERN" "$retry_log" 2>/dev/null; then
        detect_legacy_table_error "$retry_log" || true
        rc=1
    fi
    if (( rc != 0 )); then
        log_warn "Re-test after NFT drop-in still failed: ${exact_cmd}"
        print_captured_log "$retry_log" 1
        rm -f -- "$retry_log" 2>/dev/null || true
        return 1
    fi
    rm -f -- "$retry_log" 2>/dev/null || true
    NETWORK_READY=1
    log_ok "Network recovered with LXC_USE_NFT=true drop-in (${exact_cmd})."
    return 0
}

detect_legacy_table_error() {
    # Sets NET_FAILURE_REASON/KIND when a log contains the legacy-table error.
    local file="$1" line=""
    [[ -f "$file" ]] || return 1
    line="$(grep -m1 -E "$LEGACY_TABLE_PATTERN" "$file" 2>/dev/null || true)"
    [[ -n "$line" ]] || return 1
    NET_FAILURE_REASON="${line%$'\r'}"
    NET_FAILURE_KIND="legacy-table"
    return 0
}

capture_service_diagnostics() {
    local out_file="$1"
    : > "$out_file" || true
    journalctl -u "$SERVICE_NAME" -n 50 --no-pager >>"$out_file" 2>&1 || true
    if [[ -r /var/lib/waydroid/waydroid.log ]]; then
        printf '\n--- tail -n 30 /var/lib/waydroid/waydroid.log ---\n' >>"$out_file"
        tail -n 30 /var/lib/waydroid/waydroid.log >>"$out_file" 2>/dev/null || true
    fi
}

waydroid_net_reset() {
    sudo "$WAYDROID_NET_SCRIPT" stop >/dev/null 2>&1 || true
    if ! ensure_tmp_dir; then
        sudo "$WAYDROID_NET_SCRIPT" start
        return $?
    fi
    local out="" rc=0
    out="$(mktemp "${TMP_DIR}/net-reset.XXXXXX")" || { sudo "$WAYDROID_NET_SCRIPT" start; return $?; }
    sudo "$WAYDROID_NET_SCRIPT" start >"$out" 2>&1 || rc=$?
    cat "$out" 2>/dev/null || true
    # Exit 0 is not success when the legacy-table error was printed.
    if (( rc == 0 )) && grep -Eq "$LEGACY_TABLE_PATTERN" "$out" 2>/dev/null; then
        detect_legacy_table_error "$out" || true
        rc=1
    fi
    rm -f -- "$out" 2>/dev/null || true
    return "$rc"
}

probe_waydroid_network() {
    # Returns 0 when `waydroid-net.sh start` succeeds (directly or after a
    # safe stop -> start reset). Prints diagnostics and returns 1 otherwise.
    if [[ ! -x "$WAYDROID_NET_SCRIPT" ]]; then
        log_fail "Waydroid network helper not found: ${WAYDROID_NET_SCRIPT}"
        log_info "Remediation: reinstall the Waydroid package, then re-run this installer."
        return 1
    fi
    ensure_tmp_dir || return 1
    local probe_log="" diag_log=""
    probe_log="$(mktemp "${TMP_DIR}/waydroid-net.XXXXXX")" || return 1
    diag_log="$(mktemp "${TMP_DIR}/service-diag.XXXXXX")" || return 1
    local exact_cmd="sudo ${WAYDROID_NET_SCRIPT} start"

    ensure_sudo
    local probe_rc=0
    sudo "$WAYDROID_NET_SCRIPT" start >"$probe_log" 2>&1 || probe_rc=$?
    # A 0 exit is not enough: some builds print legacy-table errors yet exit 0.
    # Detect the exact root cause even when `iptables --version` is (nf_tables),
    # because waydroid-net.sh may invoke iptables-legacy directly.
    if (( probe_rc == 0 )) && ! grep -Eq "$LEGACY_TABLE_PATTERN" "$probe_log" 2>/dev/null; then
        NETWORK_READY=1
        log_ok "Waydroid network probe passed (${exact_cmd})."
        return 0
    fi
    if (( probe_rc == 0 )); then
        log_warn "waydroid-net.sh exited 0 but printed a legacy iptables table error; treating the network as DOWN."
    fi

    log_fail "Waydroid network probe failed. Exact failing command: ${exact_cmd}"
    print_captured_log "$probe_log" 1
    capture_service_diagnostics "$diag_log"
    printf '  Captured: journalctl -u %s -n 50 --no-pager (+ waydroid.log tail)\n' "$SERVICE_NAME" >&2
    print_captured_log "$diag_log" 1
    detect_legacy_table_error "$probe_log" || detect_legacy_table_error "$diag_log" || true
    if [[ "$NET_FAILURE_KIND" == "legacy-table" ]]; then
        log_fail "Root cause: ${NET_FAILURE_REASON}"
    fi

    log_info "Retrying with a safe network reset: sudo ${WAYDROID_NET_SCRIPT} stop, then ${exact_cmd} ..."
    if run_with_spinner "Resetting Waydroid network (waydroid-net.sh stop -> start)" waydroid_net_reset; then
        NETWORK_READY=1
        log_ok "Waydroid network recovered after stop -> start reset (${exact_cmd})."
        return 0
    fi

    # Legacy tables broken but nft works: try the LXC_USE_NFT=true drop-in once.
    if [[ "$NET_FAILURE_KIND" == "legacy-table" ]] && offer_nft_dropin_retry; then
        return 0
    fi

    log_fail "Waydroid network is still down. Exact failing command: ${exact_cmd}"
    if [[ "$NET_FAILURE_KIND" == "legacy-table" ]]; then
        log_warn "Root cause: ${NET_FAILURE_REASON}"
        log_info "Note: 'iptables --version' may report (nf_tables), but waydroid-net.sh invokes iptables-legacy directly; on kernel 7.x legacy tables may be unavailable. Check the packaged script version and rules:"
        log_info "  grep -n iptables ${WAYDROID_NET_SCRIPT}"
        log_info "  sudo nft list ruleset"
    fi
    network_modules_plan
    if (( ${#NET_MODULES_TO_LOAD[@]} > 0 )); then
        local mod=""
        for mod in "${NET_MODULES_TO_LOAD[@]}"; do
            log_info "Remediation: sudo modprobe ${mod}"
        done
    fi
    if command -v ss >/dev/null 2>&1; then
        local line=""
        log_info "Listeners on DNS/DHCP ports (ss -lntu):"
        while IFS= read -r line; do
            [[ -n "$line" ]] && printf '    %s\n' "$line"
        done < <(ss -lntu 2>/dev/null | grep -E ':(53|67)([[:space:]]|$)' || true)
    fi
    log_info "Remediation hints:"
    log_info "  1. Load modules if needed: sudo modprobe nf_tables ip_tables iptable_nat iptable_filter iptable_mangle xt_CHECKSUM"
    log_info "  2. Ensure dnsmasq is installed and free the 192.168.240.1:53/67 ports if another DNS service conflicts."
    log_info "  3. Inspect: journalctl -u ${SERVICE_NAME} -n 50 --no-pager ; systemctl status ${SERVICE_NAME}"
    log_info "  4. Retry manually: sudo ${WAYDROID_NET_SCRIPT} stop; ${exact_cmd}"
    log_info "  5. Check packaged script/rules: grep -n iptables ${WAYDROID_NET_SCRIPT} ; sudo nft list ruleset"
    log_info "  6. Manual-network mode is opt-in only in the installer (--skip-net-check); this fix script always verifies for real."
    return 1
}

# ---------------------------------------------------------------------------
# Backup / restore and bridge verification
# ---------------------------------------------------------------------------

backup_net_script() {
    if [[ ! -f "$WAYDROID_NET_SCRIPT" ]]; then
        log_warn "Packaged script not found (${WAYDROID_NET_SCRIPT}); no backup created."
        return 0
    fi
    if [[ -f "$NET_SCRIPT_BAK" ]]; then
        log_info "Backup already exists: ${NET_SCRIPT_BAK}"
        return 0
    fi
    ensure_sudo
    if sudo cp -a "$WAYDROID_NET_SCRIPT" "$NET_SCRIPT_BAK"; then
        log_ok "Created backup ${NET_SCRIPT_BAK} (restore anytime with --restore)."
        return 0
    fi
    log_warn "Could not create ${NET_SCRIPT_BAK}."
    return 1
}

restore_net_script() {
    if [[ ! -f "$NET_SCRIPT_BAK" ]]; then
        log_warn "No backup found at ${NET_SCRIPT_BAK}; nothing to restore."
        return 0
    fi
    ensure_sudo
    sudo install -d -m 0755 "$(dirname "$WAYDROID_NET_SCRIPT")" || return 1
    if [[ -f "$WAYDROID_NET_SCRIPT" ]]; then
        sudo cp -a "$NET_SCRIPT_BAK" "$WAYDROID_NET_SCRIPT" || return 1
        sudo rm -f -- "$NET_SCRIPT_BAK" || return 1
    else
        sudo mv -- "$NET_SCRIPT_BAK" "$WAYDROID_NET_SCRIPT" || return 1
    fi
    log_ok "Restored ${WAYDROID_NET_SCRIPT} from backup."
    return 0
}

verify_bridge_nat() {
    log_step "Bridge and NAT verification"
    local line=""
    if command -v ip >/dev/null 2>&1; then
        if ip link show "$WAYDROID_BRIDGE" >/dev/null 2>&1; then
            printf '  %s %s
' "$(badge_styled PASS)" "bridge ${WAYDROID_BRIDGE} present"
            ip -brief addr show "$WAYDROID_BRIDGE" 2>/dev/null | while IFS= read -r line; do printf '    %s
' "$line"; done || true
        else
            printf '  %s %s
' "$(badge_styled FAIL)" "bridge ${WAYDROID_BRIDGE} missing"
            return 1
        fi
    else
        log_warn "'ip' command not found; cannot verify bridge."
        return 1
    fi
    if command -v nft >/dev/null 2>&1; then
        ensure_sudo
        if sudo nft list ruleset >/dev/null 2>&1; then
            printf '  %s %s
' "$(badge_styled PASS)" "sudo nft list ruleset succeeds"
            sudo nft list ruleset 2>/dev/null | head -n 30 | while IFS= read -r line; do printf '    %s
' "$line"; done || true
        else
            printf '  %s %s
' "$(badge_styled FAIL)" "sudo nft list ruleset failed"
            return 1
        fi
    fi
    if [[ -f /run/waydroid-lxc/network_up ]]; then
        printf '  %s %s
' "$(badge_styled PASS)" "waydroid-net runtime marker network_up present"
    else
        log_warn "waydroid-net runtime marker /run/waydroid-lxc/network_up absent."
    fi
    if command -v ss >/dev/null 2>&1; then
        log_info "DNS/DHCP listeners (ss -lntu, ports 53/67):"
        ss -lntu 2>/dev/null | grep -E ':(53|67)([[:space:]]|$)' | while IFS= read -r line; do printf '    %s
' "$line"; done || true
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Diagnose / repair / verify flow
# ---------------------------------------------------------------------------

diagnose_report() {
    log_step "Diagnosis"
    iptables_backend_probe
    log_info "iptables backend: ${IPTABLES_BACKEND} · waydroid-net.sh will use ${IPTABLES_SCRIPT_BACKEND}."
    log_info "dnsmasq: $(command -v dnsmasq 2>/dev/null || echo MISSING)"
    if nft_dropin_is_set; then
        log_ok "NFT drop-in active: ${NFT_DROPIN_PATH} (Environment=LXC_USE_NFT=true)"
    else
        log_info "NFT drop-in not set: ${NFT_DROPIN_PATH}"
    fi
    if [[ -f "$NET_SCRIPT_BAK" ]]; then
        log_info "Packaged-script backup present: ${NET_SCRIPT_BAK}"
    else
        log_info "No packaged-script backup yet (${NET_SCRIPT_BAK})."
    fi
    network_modules_plan
    local mod="" state=""
    for mod in "${IP_TABLES_MODULES[@]}"; do
        state="$(net_module_state "$mod")"
        case "$state" in
            ready)       printf '  %s module %s
' "$(badge_styled PASS)" "$mod" ;;
            needs-load)  printf '  %s module %s (loadable, not loaded)
' "$(badge_styled WARN)" "$mod" ;;
            *)           printf '  %s module %s (UNAVAILABLE)
' "$(badge_styled FAIL)" "$mod" ;;
        esac
    done
    if (( DRY_RUN )); then
        log_info "sudo nft list ruleset check skipped in dry-run (requires sudo)."
    else
        ensure_sudo
        if nft_ruleset_ok; then
            log_ok "sudo nft list ruleset succeeds."
        else
            log_warn "sudo nft list ruleset did not succeed."
        fi
    fi
    if [[ -r /var/lib/waydroid/waydroid.log ]]; then
        local legacy_line=""
        legacy_line="$(grep -m1 -E "$LEGACY_TABLE_PATTERN" /var/lib/waydroid/waydroid.log 2>/dev/null || true)"
        if [[ -n "$legacy_line" ]]; then
            log_warn "waydroid.log legacy error: ${legacy_line}"
        else
            log_info "waydroid.log: no legacy-table errors found."
        fi
    fi
}

load_and_persist_modules() {
    network_modules_plan
    if (( ${#NET_MODULES_UNAVAILABLE[@]} > 0 )); then
        log_fail "Kernel modules unavailable: ${NET_MODULES_UNAVAILABLE[*]}."
        log_info "Remediation: install/boot a kernel with those modules (Debian/Ubuntu: linux-modules-extra-\$(uname -r); Fedora: kernel-modules-extra), then reboot."
        return 1
    fi
    local mod="" state=""
    for mod in "${NET_MODULES_TO_LOAD[@]}"; do
        ensure_sudo
        if ! run_with_spinner "Loading kernel module: ${mod}" sudo modprobe "$mod"; then
            log_fail "modprobe ${mod} failed (Secure Boot may block unsigned modules)."
            log_info "Inspect: mokutil --sb-state; sudo dmesg | tail -n 30"
            return 1
        fi
        state="$(net_module_state "$mod")"
        if [[ "$state" != "ready" ]]; then
            log_fail "Module ${mod} still not ready after modprobe (${state})."
            return 1
        fi
    done
    if (( ${#NET_MODULES_PERSIST[@]} > 0 )); then
        persist_kernel_modules "${NET_MODULES_PERSIST[@]}" || return 1
    fi
    return 0
}

print_fix_summary() {
    # $1 = ok|dry-run|restored|failed
    press_enter_to_continue "Press Enter to view summary..."
    printf '\n'
    box_top "Fix Summary" "v${SCRIPT_VERSION}"
    case "$1" in
        ok)
            box_status_row "✔" "$C_GREEN" "Network probe passed; bridge/NAT verified."
            box_divider
            box_row "Launch Waydroid:  waydroid show-full-ui"
            ;;
        dry-run)
            box_status_row "✔" "$C_GREEN" "Dry run complete: nothing was changed."
            ;;
        restored)
            box_status_row "✔" "$C_GREEN" "Packaged script restored; NFT drop-in removed."
            box_row "Service was reloaded/restarted when applicable."
            ;;
        *)
            box_status_row "✖" "$C_RED" "Network repair incomplete; see diagnostics above."
            ;;
    esac
    box_bottom
}

usage() {
    cat <<EOF
${C_BOLD:-}Usage:${C_RESET:-} ./scripts/${SCRIPT_NAME} [OPTIONS]

Diagnose and repair Waydroid networking/kernel prerequisites separately
from the core installer: iptables backend, kernel modules
(nf_tables/ip_tables/iptable_nat/iptable_filter/iptable_mangle/xt_CHECKSUM),
the LXC_USE_NFT systemd drop-in, waydroid-net.sh probe, and bridge/NAT checks.

Options:
  --dry-run       Report diagnosis and planned repairs; change nothing
  --restore       Restore waydroid-net.sh from .bak and remove the NFT drop-in
  --verify-only   Diagnose + probe + bridge/NAT verification; make no repairs
  --yes, -y, --non-interactive
                  Auto-confirm repair prompts; skip Enter pauses
  --no-anim       Disable animations/spinners/cursor control (static UI)
  -h, --help      Show this help and exit

Exit codes: 0 success, 1 repair/verification failure, 2 usage error, 130 interrupted.
EOF
}

main() {
    while (( $# > 0 )); do
        case "$1" in
            --dry-run)     DRY_RUN=1 ;;
            --restore)     RESTORE_MODE=1 ;;
            --verify-only) VERIFY_ONLY=1 ;;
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
        MODE_DESCRIPTION="dry-run mode  ·  nothing will be changed"
    elif (( RESTORE_MODE )); then
        MODE_DESCRIPTION="restore mode  ·  packaged script + drop-in rollback"
    elif (( VERIFY_ONLY )); then
        MODE_DESCRIPTION="verify-only mode  ·  diagnose and probe, no repairs"
    elif (( ASSUME_YES )); then
        MODE_DESCRIPTION="non-interactive mode  ·  --yes"
    else
        MODE_DESCRIPTION="interactive mode  ·  you approve every repair"
    fi
    TOTAL_STEPS=3

    setup_traps
    ui_init
    ui_play_banner_animation
    printf '\n'
    box_top "Fix Waydroid Network & Kernel" "v${SCRIPT_VERSION}"
    box_row "${BOOT_OS:-Linux} · ${BOOT_DISPLAY:-No display} · ${MODE_DESCRIPTION}"
    box_bottom

    step_begin "Diagnosing network and kernel state"
    diagnose_report

    if (( RESTORE_MODE )); then
        step_begin "Restoring packaged script and drop-in"
        ensure_sudo
        if ! confirm "Restore waydroid-net.sh from backup and remove the NFT drop-in?"; then
            log_warn "Restore declined; nothing changed."
            return 0
        fi
        restore_net_script || exit 1
        if [[ -f "$NFT_DROPIN_PATH" ]]; then
            sudo rm -f -- "$NFT_DROPIN_PATH" || { log_fail "Could not remove ${NFT_DROPIN_PATH}."; exit 1; }
            log_ok "Removed NFT drop-in: ${NFT_DROPIN_PATH}"
        fi
        if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
            run_with_spinner "Reloading systemd and restarting ${SERVICE_NAME}" restart_waydroid_container_service || true
        fi
        step_begin "Summarizing restore"
        print_fix_summary "restored"
        return 0
    fi

    if (( VERIFY_ONLY )); then
        step_begin "Probing waydroid-net.sh"
        ensure_sudo
        if ! probe_waydroid_network; then
            step_begin "Summarizing verification"
            print_fix_summary "failed"
            exit 1
        fi
        verify_bridge_nat || { print_fix_summary "failed"; exit 1; }
        step_begin "Summarizing verification"
        print_fix_summary "ok"
        return 0
    fi

    if (( DRY_RUN )); then
        step_begin "Planning repairs"
        iptables_backend_probe
        network_modules_plan
        if iptables_needs_nft_switch; then
            log_info "[DRY-RUN] offer: sudo update-alternatives --set iptables /usr/sbin/iptables-nft && sudo update-alternatives --set ip6tables /usr/sbin/ip6tables-nft"
        fi
        if (( ${#NET_MODULES_TO_LOAD[@]} > 0 )); then
            log_info "[DRY-RUN] load modules: ${NET_MODULES_TO_LOAD[*]}"
        fi
        if (( ${#NET_MODULES_PERSIST[@]} > 4 )); then
            log_info "[DRY-RUN] persist autoload in ${MODULES_LOAD_CONF}: ${NET_MODULES_PERSIST[*]}"
        fi
        log_info "[DRY-RUN] create backup if missing: ${NET_SCRIPT_BAK}"
        log_info "[DRY-RUN] probe: sudo ${WAYDROID_NET_SCRIPT} start (with stop->start reset and NFT drop-in retry on legacy-table failure)"
        log_info "[DRY-RUN] verify bridge ${WAYDROID_BRIDGE} and NAT ruleset"
        step_begin "Summarizing dry run"
        print_fix_summary "dry-run"
        return 0
    fi

    step_begin "Repairing network prerequisites"
    if ! confirm "Apply network/kernel repairs (alternatives switch, module load/persist, backup, drop-in retry when needed)?"; then
        log_warn "Repairs declined; nothing was changed."
        return 0
    fi
    ensure_sudo
    offer_nft_alternatives_switch
    load_and_persist_modules || { print_fix_summary "failed"; exit 1; }
    backup_net_script || true
    step_begin "Verifying network"
    ensure_sudo
    if ! probe_waydroid_network; then
        print_fix_summary "failed"
        exit 1
    fi
    if ! verify_bridge_nat; then
        print_fix_summary "failed"
        exit 1
    fi
    print_fix_summary "ok"
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
