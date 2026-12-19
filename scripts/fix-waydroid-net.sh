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

SUDO_REASON="install packages, load modules, and manage services"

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
DIAGNOSE_ONLY=0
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

# ---------------------------------------------------------------------------
# DNS port conflict (another resolver such as AdGuardHome/Pi-hole/unbound
# bound to *:53 prevents waydroid-net.sh's dnsmasq from binding 192.168.240.1)
# ---------------------------------------------------------------------------

DNS_CONFLICT_DESC=""
WAYDROID_LXC_ADDR="192.168.240.1"
DNS_PORT_PATCH_MARK="--port=0"

net_script_has_dns_patch() {
    [[ -r "$WAYDROID_NET_SCRIPT" ]] && grep -q -- "$DNS_PORT_PATCH_MARK" "$WAYDROID_NET_SCRIPT" 2>/dev/null
}

detect_dns_conflict() {
    # Sets DNS_CONFLICT_DESC and returns 0 when a non-waydroid process holds
    # port 53 on a wildcard address or on the Waydroid bridge address.
    DNS_CONFLICT_DESC=""
    command -v ss >/dev/null 2>&1 || return 1
    local out="" line="" local_addr="" proc="" wpid=""
    if sudo -n true 2>/dev/null; then
        out="$(sudo ss -H -lntup 2>/dev/null || true)"
    else
        out="$(ss -H -lntup 2>/dev/null || true)"
    fi
    wpid="$(cat /run/waydroid-lxc/dnsmasq.pid 2>/dev/null || true)"
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        local_addr="$(awk '{print $5}' <<<"$line")"
        case "$local_addr" in
            "*:53"|"0.0.0.0:53"|"[::]:53"|"${WAYDROID_LXC_ADDR}:53") ;;
            *) continue ;;
        esac
        if [[ -n "$wpid" && "$line" == *"pid=${wpid},"* ]]; then
            continue
        fi
        proc="$(grep -oE '\("[^"]+",pid=[0-9]+' <<<"$line" | head -n1 | sed -E 's/^\("//; s/",pid=/ pid=/' || true)"
        DNS_CONFLICT_DESC="${local_addr} held by ${proc:-an unknown process (run with sudo to identify)}"
        return 0
    done <<<"$out"
    return 1
}

apply_dns_port_workaround() {
    # Make the Waydroid dnsmasq DHCP-only (--port=0) and hand out
    # 192.168.240.1 as DNS. The conflicting wildcard-bound resolver already
    # answers on that address, so Android keeps working DNS.
    [[ -f "$WAYDROID_NET_SCRIPT" ]] || { log_fail "Packaged script missing: ${WAYDROID_NET_SCRIPT}"; return 1; }
    if net_script_has_dns_patch; then
        log_info "waydroid-net.sh already runs dnsmasq DHCP-only (${DNS_PORT_PATCH_MARK})."
        return 0
    fi
    if ! grep -q -- '--strict-order --bind-interfaces' "$WAYDROID_NET_SCRIPT"; then
        log_fail "Unexpected waydroid-net.sh layout (dnsmasq line not found); not patching."
        return 1
    fi
    ensure_sudo
    backup_net_script || true
    sudo sed -i 's|--strict-order --bind-interfaces|--strict-order --port=0 --dhcp-option=option:dns-server,${LXC_ADDR} --bind-interfaces|' \
        "$WAYDROID_NET_SCRIPT" || { log_fail "Could not patch ${WAYDROID_NET_SCRIPT}."; return 1; }
    if ! net_script_has_dns_patch; then
        log_fail "Patch did not apply to ${WAYDROID_NET_SCRIPT}."
        return 1
    fi
    log_ok "Patched ${WAYDROID_NET_SCRIPT}: dnsmasq is DHCP-only, DNS served by the existing resolver on ${WAYDROID_LXC_ADDR}."
    log_info "Undo anytime: ${SCRIPT_NAME} --restore (a package upgrade also resets it)."
    return 0
}

offer_dns_port_workaround() {
    # Returns 0 when the network came up after the workaround.
    detect_dns_conflict || return 1
    log_warn "DNS port conflict: ${DNS_CONFLICT_DESC}"
    log_info "Waydroid's dnsmasq cannot bind ${WAYDROID_LXC_ADDR}:53 while that service listens on all addresses."
    if net_script_has_dns_patch; then
        log_warn "Workaround already applied but port 53 is still contended; check the listener above."
        return 1
    fi
    if (( DRY_RUN )); then
        log_info "[DRY-RUN] would patch waydroid-net.sh to run dnsmasq with --port=0 (DHCP only)."
        return 1
    fi
    confirm "Patch waydroid-net.sh so dnsmasq only does DHCP and your existing resolver handles DNS (reversible via --restore)?" || return 1
    apply_dns_port_workaround || return 1
    if run_with_spinner "Resetting Waydroid network (waydroid-net.sh stop -> start)" waydroid_net_reset; then
        NETWORK_READY=1
        log_ok "Waydroid network is up with the DNS-port workaround."
        return 0
    fi
    return 1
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

    if grep -q 'Address already in use' "$probe_log" "$diag_log" 2>/dev/null; then
        if offer_dns_port_workaround; then
            return 0
        fi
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
            printf '  %s %s\n' "$(badge_styled PASS)" "bridge ${WAYDROID_BRIDGE} present"
            ip -brief addr show "$WAYDROID_BRIDGE" 2>/dev/null | while IFS= read -r line; do printf '    %s\n' "$line"; done || true
        else
            printf '  %s %s\n' "$(badge_styled FAIL)" "bridge ${WAYDROID_BRIDGE} missing"
            return 1
        fi
    else
        log_warn "'ip' command not found; cannot verify bridge."
        return 1
    fi
    if command -v nft >/dev/null 2>&1; then
        ensure_sudo
        if sudo nft list ruleset >/dev/null 2>&1; then
            printf '  %s %s\n' "$(badge_styled PASS)" "sudo nft list ruleset succeeds"
            sudo nft list ruleset 2>/dev/null | head -n 30 | while IFS= read -r line; do printf '    %s\n' "$line"; done || true
        else
            printf '  %s %s\n' "$(badge_styled FAIL)" "sudo nft list ruleset failed"
            return 1
        fi
    fi
    if [[ -f /run/waydroid-lxc/network_up ]]; then
        printf '  %s %s\n' "$(badge_styled PASS)" "waydroid-net runtime marker network_up present"
    else
        log_warn "waydroid-net runtime marker /run/waydroid-lxc/network_up absent."
    fi
    if command -v ss >/dev/null 2>&1; then
        log_info "DNS/DHCP listeners (ss -lntu, ports 53/67):"
        ss -lntu 2>/dev/null | grep -E ':(53|67)([[:space:]]|$)' | while IFS= read -r line; do printf '    %s\n' "$line"; done || true
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Guest internet: IP forwarding, NAT and firewall conflicts
# ---------------------------------------------------------------------------
# Typical symptom: Waydroid gets a DHCP lease and can ping the host, but
# Google Play hangs on "Checking info" / "Connect to a network". The usual
# cause is a firewall FORWARD policy of DROP (Docker, UFW) that never accepts
# traffic from waydroid0, or a missing MASQUERADE rule.

WAYDROID_SUBNET="192.168.240.0/24"
WAYDROID_ADDR="192.168.240.1"
NET_STATE_DIR="/var/lib/waydroid/.toolkit-net"
FWD_HELPER_DIR="/usr/local/lib/waydroid-toolkit"
FWD_HELPER="${FWD_HELPER_DIR}/waydroid-forward.sh"
FWD_DROPIN="/etc/systemd/system/${SERVICE_NAME}.d/toolkit-forward.conf"
SYSCTL_CONF="/etc/sysctl.d/99-waydroid-forward.conf"
UFW_MANIFEST="${NET_STATE_DIR}/ufw-rules"
DNS_FALLBACK_SERVERS="1.1.1.1,8.8.8.8"

NET_FINDINGS=()
UPLINK_IF=""
UPLINK_MTU=""
DOCKER_ACTIVE=0
FORWARD_DROP_CHAINS=""
GUEST_CHECKED=0
GUEST_IP=""
GUEST_PING_IP=0
GUEST_PING_DNS=0
GUEST_VALIDATED=0

diag_line() {
    printf '  %s %s: %s\n' "$(badge_styled "$1")" "$2" "$3"
}

net_add_finding() { NET_FINDINGS+=("$1"); }

net_has_finding() {
    local f=""
    for f in "${NET_FINDINGS[@]:-}"; do
        [[ "$f" == "$1" ]] && return 0
    done
    return 1
}

rsudo() { sudo -n "$@"; }

root_ok() { sudo -n true 2>/dev/null; }

guest_sh() {
    # Run a shell snippet inside the Android container (waydroid shell needs root).
    rsudo timeout 25 waydroid shell -- sh -c "$1" 2>&1 | tr -d '\r'
}

ping_ok() {
    # Reads ping output on stdin; succeeds when at least one reply arrived.
    grep -Eq '[1-9][0-9]* (packets )?received'
}

session_running() {
    local st=""
    st="$(timeout 8 waydroid status 2>&1 || true)"
    grep -Eq '^Session:[[:space:]]*RUNNING' <<<"$st" && grep -Eq '^Container:[[:space:]]*RUNNING' <<<"$st"
}

internet_diagnose_host() {
    log_step "Host: routing, forwarding, bridge, firewall"
    NET_FINDINGS=()
    UPLINK_IF="$(ip -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}' || true)"
    if [[ -n "$UPLINK_IF" ]]; then
        UPLINK_MTU="$(cat "/sys/class/net/${UPLINK_IF}/mtu" 2>/dev/null || true)"
        diag_line PASS "Default route" "via ${UPLINK_IF} (mtu ${UPLINK_MTU:-?})"
    else
        diag_line FAIL "Default route" "none: the host itself has no uplink"
        net_add_finding NO_UPLINK
    fi

    local fwd=""
    fwd="$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo "?")"
    if [[ "$fwd" == "1" ]]; then
        diag_line PASS "net.ipv4.ip_forward" "1"
    else
        diag_line FAIL "net.ipv4.ip_forward" "${fwd} (forwarding disabled)"
        net_add_finding IPFWD_OFF
    fi

    if ip link show "$WAYDROID_BRIDGE" >/dev/null 2>&1; then
        local state="" addr=""
        state="$(cat "/sys/class/net/${WAYDROID_BRIDGE}/operstate" 2>/dev/null || echo unknown)"
        addr="$(ip -4 -o addr show "$WAYDROID_BRIDGE" 2>/dev/null | awk '{print $4}' | head -n 1 || true)"
        if [[ "$addr" == "${WAYDROID_ADDR}/24" ]]; then
            diag_line PASS "${WAYDROID_BRIDGE}" "${addr}, state ${state}"
        else
            diag_line FAIL "${WAYDROID_BRIDGE}" "address '${addr:-none}' (expected ${WAYDROID_ADDR}/24), state ${state}"
            net_add_finding BRIDGE_BAD
        fi
    else
        diag_line FAIL "${WAYDROID_BRIDGE}" "bridge missing (start the container / run the network probe)"
        net_add_finding BRIDGE_BAD
    fi

    if service_is_active; then
        diag_line PASS "Service" "${SERVICE_NAME} active"
    else
        diag_line WARN "Service" "${SERVICE_NAME} not active"
    fi

    if (( UPLINK_MTU > 0 )) 2>/dev/null && (( UPLINK_MTU < 1500 )); then
        diag_line WARN "Uplink MTU" "${UPLINK_MTU} < 1500: TLS handshakes can stall unless the guest MTU matches"
        net_add_finding MTU_LOW
    fi
    if ip -br link 2>/dev/null | grep -Eq '^(tailscale|wg|tun|ppp|zt)[^ ]* '; then
        diag_line WARN "VPN interface" "present: policy routing may bypass waydroid NAT (check 'ip rule')"
    fi

    DOCKER_ACTIVE=0
    systemctl is-active --quiet docker 2>/dev/null && DOCKER_ACTIVE=1
    if ! root_ok; then
        diag_line WARN "Firewall" "sudo not available: NAT/forward rules not inspected (re-run from a terminal so sudo can prompt)"
        return 0
    fi

    local ruleset=""
    ruleset="$(rsudo nft list ruleset 2>/dev/null || true)"
    FORWARD_DROP_CHAINS="$(awk '
        /^table / { t = $2 " " $3 }
        /^[[:space:]]*chain / { c = $2 }
        /hook forward/ && /policy drop/ { printf "%s/%s ", t, c }' <<<"$ruleset" || true)"
    local legacy_fwd=""
    legacy_fwd="$(rsudo iptables-legacy -S FORWARD 2>/dev/null | head -n 1 || true)"
    [[ "$legacy_fwd" == "-P FORWARD DROP" ]] && FORWARD_DROP_CHAINS+="legacy/FORWARD "
    if [[ -n "${FORWARD_DROP_CHAINS// /}" ]]; then
        diag_line WARN "FORWARD policy" "DROP in: ${FORWARD_DROP_CHAINS}"
        net_add_finding FORWARD_DROP
    else
        diag_line PASS "FORWARD policy" "no chain drops forwarded traffic by default"
    fi

    local nat_hits=0
    grep -Eq "masquerade" <<<"$ruleset" && grep -q "${WAYDROID_SUBNET%/*}" <<<"$ruleset" && nat_hits=1
    rsudo iptables-legacy -t nat -S POSTROUTING 2>/dev/null | grep -q "${WAYDROID_SUBNET}.*MASQUERADE" && nat_hits=1
    rsudo iptables -t nat -S POSTROUTING 2>/dev/null | grep -q "${WAYDROID_SUBNET}.*MASQUERADE" && nat_hits=1
    if (( nat_hits )); then
        diag_line PASS "NAT" "MASQUERADE for ${WAYDROID_SUBNET} present"
    else
        diag_line FAIL "NAT" "no MASQUERADE rule for ${WAYDROID_SUBNET} (nft or iptables)"
        net_add_finding NO_NAT
    fi
    if (( DOCKER_ACTIVE )); then
        if rsudo iptables -S DOCKER-USER 2>/dev/null | grep -q "$WAYDROID_BRIDGE"; then
            diag_line PASS "Docker" "DOCKER-USER already accepts ${WAYDROID_BRIDGE}"
        else
            diag_line WARN "Docker" "running; its FORWARD policy blocks ${WAYDROID_BRIDGE} (no DOCKER-USER accept)"
            net_add_finding DOCKER_BLOCK
        fi
    fi
    if command -v ufw >/dev/null 2>&1; then
        local ufw_out=""
        ufw_out="$(rsudo ufw status verbose 2>/dev/null || true)"
        if grep -q '^Status: active' <<<"$ufw_out"; then
            if grep -q "$WAYDROID_BRIDGE" <<<"$ufw_out"; then
                diag_line PASS "UFW" "active, has ${WAYDROID_BRIDGE} rules"
            elif grep -Eq 'Default:.*(deny|disabled|reject) \(routed\)' <<<"$ufw_out"; then
                diag_line WARN "UFW" "active; routed (forwarded) traffic is denied by default"
                net_add_finding UFW_ROUTE_BLOCK
            else
                diag_line PASS "UFW" "active; routed traffic allowed"
            fi
        else
            diag_line PASS "UFW" "inactive"
        fi
    fi
}

internet_diagnose_guest() {
    log_step "Guest (waydroid shell): address, route, reachability, DNS"
    GUEST_CHECKED=0; GUEST_IP=""; GUEST_PING_IP=0; GUEST_PING_DNS=0; GUEST_VALIDATED=0
    if ! root_ok; then
        diag_line WARN "Guest" "sudo not available: guest checks skipped"
        return 0
    fi
    if ! session_running; then
        diag_line WARN "Guest" "no running Waydroid session: start it (waydroid show-full-ui) and re-run"
        net_add_finding NO_SESSION
        return 0
    fi
    GUEST_CHECKED=1
    local out=""
    out="$(guest_sh 'ip -4 -o addr show eth0' || true)"
    GUEST_IP="$(awk '/inet /{print $4; exit}' <<<"$out")"
    if [[ -n "$GUEST_IP" ]]; then
        diag_line PASS "Guest address" "eth0 ${GUEST_IP}"
    else
        diag_line FAIL "Guest address" "eth0 has no IPv4 address (DHCP not reaching the container)"
        net_add_finding GUEST_NO_IP
    fi
    out="$(guest_sh 'ip route' || true)"
    if grep -q '^default' <<<"$out"; then
        diag_line PASS "Guest route" "$(grep -m1 '^default' <<<"$out")"
    else
        diag_line FAIL "Guest route" "no default route"
        net_add_finding GUEST_NO_ROUTE
    fi
    if guest_sh 'ping -c 2 -W 3 1.1.1.1' | ping_ok; then
        GUEST_PING_IP=1
        diag_line PASS "Ping 1.1.1.1" "reachable"
    else
        diag_line FAIL "Ping 1.1.1.1" "no reply: guest traffic is not being forwarded/NATed"
        net_add_finding GUEST_NO_INTERNET
    fi
    if guest_sh 'ping -c 2 -W 3 8.8.8.8' | ping_ok; then
        diag_line PASS "Ping 8.8.8.8" "reachable"
    else
        diag_line FAIL "Ping 8.8.8.8" "no reply"
    fi
    if guest_sh 'ping -c 1 -W 4 google.com' | ping_ok; then
        GUEST_PING_DNS=1
        diag_line PASS "DNS (google.com)" "resolves and replies"
    else
        diag_line FAIL "DNS (google.com)" "name resolution or reply failed"
        (( GUEST_PING_IP )) && net_add_finding GUEST_DNS_FAIL
    fi
    out="$(guest_sh 'getprop net.dns1; getprop net.dns2; settings get global private_dns_mode; settings get global captive_portal_mode' || true)"
    diag_line PASS "Guest DNS props" "$(tr '\n' ' ' <<<"$out")(dns1 dns2 private_dns captive_portal)"
    out="$(guest_sh 'dumpsys connectivity' || true)"   # capture first: grep -q on a large pipe SIGPIPEs the producer under pipefail
    if grep -q 'VALIDATED' <<<"$out"; then
        GUEST_VALIDATED=1
        diag_line PASS "Android validation" "network VALIDATED (Google Play connectivity check passes)"
    else
        diag_line WARN "Android validation" "network not VALIDATED (Play shows 'Connect to a network')"
    fi
}

internet_diagnose_log() {
    # waydroid.log hints: did start_nftables/start_iptables run, any errors?
    log_step "Logs"
    if [[ -r /var/lib/waydroid/waydroid.log ]]; then
        local errs=""
        errs="$(grep -E -i 'iptables|nft|dnsmasq|Failed to setup|already in use' /var/lib/waydroid/waydroid.log 2>/dev/null | tail -n 3 || true)"
        if [[ -n "$errs" ]]; then
            diag_line WARN "waydroid.log" "recent network lines:"
            while IFS= read -r line; do printf '      %s\n' "$line"; done <<<"$errs"
        else
            diag_line PASS "waydroid.log" "no network errors logged"
        fi
    fi
    if [[ -r "$WAYDROID_NET_SCRIPT" ]]; then
        local backend="iptables-legacy (packaged default)"
        grep -q 'LXC_USE_NFT="true"' "$WAYDROID_NET_SCRIPT" 2>/dev/null && backend="nftables"
        nft_dropin_is_set && backend="nftables (drop-in LXC_USE_NFT=true)"
        diag_line PASS "waydroid-net.sh" "NAT backend: ${backend}"
    fi
}

internet_verdict() {
    log_step "Verdict"
    if (( GUEST_CHECKED )) && (( GUEST_PING_IP )) && (( GUEST_PING_DNS )); then
        log_ok "Guest has working internet and DNS; nothing to fix."
        return 0
    fi
    local shown=0 c=""
    for c in IPFWD_OFF BRIDGE_BAD NO_NAT FORWARD_DROP DOCKER_BLOCK UFW_ROUTE_BLOCK GUEST_NO_IP GUEST_NO_ROUTE GUEST_DNS_FAIL MTU_LOW; do
        net_has_finding "$c" || continue
        shown=1
        case "$c" in
            IPFWD_OFF)       log_warn "Cause: IPv4 forwarding is disabled." ;;
            BRIDGE_BAD)      log_warn "Cause: ${WAYDROID_BRIDGE} is missing or has the wrong address." ;;
            NO_NAT)          log_warn "Cause: no MASQUERADE rule for ${WAYDROID_SUBNET}." ;;
            FORWARD_DROP)    log_warn "Cause: a FORWARD chain drops by default (${FORWARD_DROP_CHAINS})." ;;
            DOCKER_BLOCK)    log_warn "Cause: Docker's FORWARD policy blocks ${WAYDROID_BRIDGE}; DOCKER-USER has no accept rule." ;;
            UFW_ROUTE_BLOCK) log_warn "Cause: UFW denies routed traffic and has no ${WAYDROID_BRIDGE} rule." ;;
            GUEST_NO_IP)     log_warn "Cause: the guest got no DHCP lease." ;;
            GUEST_NO_ROUTE)  log_warn "Cause: the guest has no default route." ;;
            GUEST_DNS_FAIL)  log_warn "Cause: IP works but DNS fails (resolver on ${WAYDROID_ADDR} unreachable/blocked)." ;;
            MTU_LOW)         log_warn "Possible cause: uplink MTU ${UPLINK_MTU} is below the guest MTU." ;;
        esac
    done
    (( shown )) || log_warn "No single cause identified; see the checks above."
    return 1
}

internet_diagnose() {
    internet_diagnose_host
    internet_diagnose_guest
    internet_diagnose_log
    internet_verdict || true
}

# --- fixes -----------------------------------------------------------------

write_forward_helper() {
    # $1 = destination path, $2 = want_nat (0/1), $3 = want_docker (0/1)
    {
        printf '#!/bin/sh\n# Managed by waydroid-toolkit (fix-waydroid-net.sh). Undo: fix-waydroid-net.sh --restore\n'
        printf 'WANT_NAT=%s\nWANT_DOCKER=%s\nBR=%s\nNET=%s\n' "$2" "$3" "$WAYDROID_BRIDGE" "$WAYDROID_SUBNET"
        cat <<'BODY'
IPT="$(command -v iptables)"
apply() {
    sysctl -qw net.ipv4.ip_forward=1 2>/dev/null || true
    if [ "$WANT_NAT" = 1 ] && command -v nft >/dev/null 2>&1; then
        nft delete table ip waydroid_toolkit 2>/dev/null || true
        nft -f - <<NFT
table ip waydroid_toolkit {
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip saddr $NET oifname != "$BR" masquerade
    }
}
NFT
    fi
    if [ "$WANT_DOCKER" = 1 ] && [ -n "$IPT" ] && $IPT -n -L DOCKER-USER >/dev/null 2>&1; then
        $IPT -C DOCKER-USER -i "$BR" -j ACCEPT 2>/dev/null || $IPT -I DOCKER-USER 1 -i "$BR" -j ACCEPT
        $IPT -C DOCKER-USER -o "$BR" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null \
            || $IPT -I DOCKER-USER 1 -o "$BR" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
    fi
}
remove() {
    nft delete table ip waydroid_toolkit 2>/dev/null || true
    if [ -n "$IPT" ] && $IPT -n -L DOCKER-USER >/dev/null 2>&1; then
        while $IPT -D DOCKER-USER -i "$BR" -j ACCEPT 2>/dev/null; do :; done
        while $IPT -D DOCKER-USER -o "$BR" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null; do :; done
    fi
}
case "$1" in
    remove) remove ;;
    *) apply ;;
esac
exit 0
BODY
    } >"$1"
}

install_forward_fix() {
    # $1 = want_nat, $2 = want_docker. Installs helper + systemd drop-in, applies now.
    local tmp="" stamp=""
    ensure_tmp_dir || return 1
    stamp="$(date +%Y%m%d-%H%M%S)"
    tmp="${TMP_DIR}/waydroid-forward.sh"
    write_forward_helper "$tmp" "$1" "$2" || return 1
    sudo install -d -m 0755 "$NET_STATE_DIR" "$FWD_HELPER_DIR" "$(dirname "$FWD_DROPIN")" || return 1
    sudo install -m 0755 -o root -g root -- "$tmp" "$FWD_HELPER" || return 1
    printf '[Unit]\nAfter=docker.service ufw.service\n\n[Service]\nExecStartPost=-%s apply\n' "$FWD_HELPER" >"${TMP_DIR}/forward.conf"
    sudo install -m 0644 -o root -g root -- "${TMP_DIR}/forward.conf" "$FWD_DROPIN" || return 1
    printf '%s helper installed (nat=%s docker=%s)\n' "$stamp" "$1" "$2" | sudo tee -a "${NET_STATE_DIR}/changes.log" >/dev/null || true
    sudo systemctl daemon-reload || return 1
    sudo "$FWD_HELPER" apply || return 1
    return 0
}

apply_ufw_rules() {
    local rule="" added=0
    ensure_sudo
    sudo install -d -m 0755 "$NET_STATE_DIR" || return 1
    for rule in "route allow in on ${WAYDROID_BRIDGE}" "route allow out on ${WAYDROID_BRIDGE}" "allow in on ${WAYDROID_BRIDGE}"; do
        # shellcheck disable=SC2086
        if sudo ufw $rule >/dev/null 2>&1; then
            grep -qxF "$rule" "$UFW_MANIFEST" 2>/dev/null || printf '%s\n' "$rule" | sudo tee -a "$UFW_MANIFEST" >/dev/null
            added=$(( added + 1 ))
        else
            log_warn "ufw ${rule} failed"
        fi
    done
    (( added > 0 ))
}

enable_ip_forward() {
    sudo sysctl -w net.ipv4.ip_forward=1 >/dev/null || return 1
    if ! grep -rqsE '^[[:space:]]*net\.ipv4\.ip_forward[[:space:]]*=[[:space:]]*1' /etc/sysctl.conf /etc/sysctl.d /usr/lib/sysctl.d 2>/dev/null; then
        if confirm "Persist net.ipv4.ip_forward=1 in ${SYSCTL_CONF}?"; then
            printf 'net.ipv4.ip_forward = 1\n' | sudo tee "$SYSCTL_CONF" >/dev/null || return 1
            log_ok "Persisted in ${SYSCTL_CONF}."
        fi
    fi
    return 0
}

patch_net_script_dhcp_option() {
    # $1 = marker that proves the option is already present, $2 = sed program
    [[ -f "$WAYDROID_NET_SCRIPT" ]] || return 1
    grep -q -- "$1" "$WAYDROID_NET_SCRIPT" 2>/dev/null && return 0
    backup_net_script || true
    sudo sed -i "$2" "$WAYDROID_NET_SCRIPT" || return 1
    grep -q -- "$1" "$WAYDROID_NET_SCRIPT"
}

apply_dns_fallback() {
    # Keep the host resolver first; append public resolvers for when it is unreachable.
    if grep -q 'option:dns-server,' "$WAYDROID_NET_SCRIPT" 2>/dev/null; then
        patch_net_script_dhcp_option "dns-server,\${LXC_ADDR},${DNS_FALLBACK_SERVERS}" \
            "s|option:dns-server,\${LXC_ADDR}\([^,]\)|option:dns-server,\${LXC_ADDR},${DNS_FALLBACK_SERVERS}\1|"
    else
        patch_net_script_dhcp_option "dns-server,\${LXC_ADDR},${DNS_FALLBACK_SERVERS}" \
            "s|--bind-interfaces|--dhcp-option=option:dns-server,\${LXC_ADDR},${DNS_FALLBACK_SERVERS} --bind-interfaces|"
    fi
}

apply_mtu_option() {
    patch_net_script_dhcp_option "option:mtu,${UPLINK_MTU}" \
        "s|--bind-interfaces|--dhcp-option=option:mtu,${UPLINK_MTU} --bind-interfaces|"
}

remove_internet_fix() {
    # Undo everything internet_fix installed (used by --restore).
    local changed=0 rule=""
    if [[ -x "$FWD_HELPER" ]]; then
        sudo "$FWD_HELPER" remove >/dev/null 2>&1 || true
        sudo rm -f -- "$FWD_HELPER" && changed=1
        sudo rmdir --ignore-fail-on-non-empty "$FWD_HELPER_DIR" 2>/dev/null || true
    fi
    if [[ -f "$FWD_DROPIN" ]]; then
        sudo rm -f -- "$FWD_DROPIN" && changed=1
    fi
    if [[ -f "$SYSCTL_CONF" ]]; then
        sudo rm -f -- "$SYSCTL_CONF" && changed=1
    fi
    if sudo test -f "$UFW_MANIFEST" 2>/dev/null; then
        while IFS= read -r rule; do
            [[ -n "$rule" ]] || continue
            # shellcheck disable=SC2086
            sudo ufw delete $rule >/dev/null 2>&1 || true
        done < <(sudo cat "$UFW_MANIFEST")
        sudo rm -f -- "$UFW_MANIFEST" && changed=1
    fi
    (( changed )) && log_ok "Removed forwarding helper, drop-in, sysctl file and UFW rules added by this toolkit."
    return 0
}

internet_fix() {
    # Applies fixes for the diagnosed findings, each behind a confirmation.
    local want_nat=0 want_docker=0 restart_needed=0 did=0
    ensure_sudo
    net_has_finding IPFWD_OFF && {
        if confirm "Enable IPv4 forwarding now (sysctl -w net.ipv4.ip_forward=1)?"; then
            enable_ip_forward && did=1 || log_fail "Could not enable forwarding."
        fi
    }
    net_has_finding NO_NAT && want_nat=1
    net_has_finding DOCKER_BLOCK && want_docker=1
    if (( want_nat || want_docker )); then
        local what=""
        (( want_nat )) && what+="a MASQUERADE rule (nft table 'waydroid_toolkit'), "
        (( want_docker )) && what+="DOCKER-USER accept rules for ${WAYDROID_BRIDGE}, "
        log_info "Plan: install ${what%, } via ${FWD_HELPER} and a drop-in (${FWD_DROPIN}) so they re-apply on every container start."
        if confirm "Apply this forwarding/NAT fix? (undo: --restore)"; then
            run_with_spinner "Installing forwarding/NAT fix" install_forward_fix "$want_nat" "$want_docker" && did=1 \
                || log_fail "Forwarding fix failed."
        fi
    elif net_has_finding FORWARD_DROP && ! net_has_finding UFW_ROUTE_BLOCK && (( GUEST_CHECKED )) && ! (( GUEST_PING_IP )); then
        if confirm "A FORWARD chain drops by default and the guest has no internet. Install accept rules for ${WAYDROID_BRIDGE} (Docker chain if present)?"; then
            run_with_spinner "Installing forwarding fix" install_forward_fix 0 1 && did=1 || log_fail "Forwarding fix failed."
        fi
    fi
    if net_has_finding UFW_ROUTE_BLOCK; then
        if confirm "UFW denies routed traffic. Add 'ufw route allow in/out on ${WAYDROID_BRIDGE}' and 'ufw allow in on ${WAYDROID_BRIDGE}'?"; then
            run_with_spinner "Adding UFW rules for ${WAYDROID_BRIDGE}" apply_ufw_rules && did=1 || log_fail "UFW rules failed."
        fi
    fi
    if net_has_finding GUEST_DNS_FAIL; then
        if confirm "Hand out ${DNS_FALLBACK_SERVERS} as fallback DNS after the host resolver (patches waydroid-net.sh; needs a container restart)?"; then
            apply_dns_fallback && restart_needed=1 && did=1 || log_fail "Could not patch DNS options."
        fi
    fi
    if net_has_finding MTU_LOW; then
        if confirm "Advertise MTU ${UPLINK_MTU} to the guest (patches waydroid-net.sh; needs a container restart)?"; then
            apply_mtu_option && restart_needed=1 && did=1 || log_fail "Could not patch MTU option."
        fi
    fi
    if (( restart_needed )); then
        if confirm "Restart ${SERVICE_NAME} now to apply the DHCP option changes? (stops the Waydroid session)"; then
            timeout 20 waydroid session stop >/dev/null 2>&1 || true
            run_with_spinner "Restarting ${SERVICE_NAME}" restart_waydroid_container_service || log_fail "Restart failed."
        fi
    fi
    (( did )) || log_info "No fix was applied."
    return 0
}

internet_verify_after_fix() {
    log_step "Re-testing guest internet"
    if ! session_running; then
        log_warn "Start Waydroid (waydroid show-full-ui), wait ~30 s, then run: ./scripts/${SCRIPT_NAME} --diagnose"
        return 0
    fi
    internet_diagnose_guest
    (( GUEST_PING_IP && GUEST_PING_DNS ))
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
            ready)       printf '  %s module %s\n' "$(badge_styled PASS)" "$mod" ;;
            needs-load)  printf '  %s module %s (loadable, not loaded)\n' "$(badge_styled WARN)" "$mod" ;;
            *)           printf '  %s module %s (UNAVAILABLE)\n' "$(badge_styled FAIL)" "$mod" ;;
        esac
    done
    if (( DRY_RUN )); then
        log_info "sudo nft list ruleset check skipped in dry-run (requires sudo)."
    elif (( DIAGNOSE_ONLY )) && ! root_ok && [[ ! -t 0 ]]; then
        log_info "sudo nft list ruleset check skipped (no terminal for a sudo prompt)."
    else
        ensure_sudo
        if nft_ruleset_ok; then
            log_ok "sudo nft list ruleset succeeds."
        else
            log_warn "sudo nft list ruleset did not succeed."
        fi
    fi
    if (( ! DRY_RUN )) && detect_dns_conflict; then
        if net_script_has_dns_patch; then
            log_info "DNS port 53 contended (${DNS_CONFLICT_DESC}); DHCP-only workaround already applied."
        else
            log_warn "DNS port conflict: ${DNS_CONFLICT_DESC} — blocks waydroid-net.sh's dnsmasq."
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
        diagnosed)
            box_status_row "✔" "$C_GREEN" "Diagnosis complete: nothing was changed."
            box_row "Fix:  ./scripts/${SCRIPT_NAME}"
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
  --diagnose      Read-only report of why the guest has no internet: host
                  routing/forwarding/NAT/firewall and guest (waydroid shell)
                  address, route, ping, DNS; prints the root cause
  --dry-run       Report diagnosis and planned repairs; change nothing
  --restore       Restore waydroid-net.sh from .bak; remove the NFT drop-in,
                  forwarding helper/drop-in, sysctl file and UFW rules added
                  by this script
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
            --diagnose)    DIAGNOSE_ONLY=1 ;;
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
    elif (( DIAGNOSE_ONLY )); then
        MODE_DESCRIPTION="diagnose mode  ·  read-only internet root-cause report"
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

    if (( DIAGNOSE_ONLY )); then
        step_begin "Checking guest internet"
        # Firewall rules and `waydroid shell` need root. Ask for it on a real
        # terminal; otherwise carry on and report which checks were skipped.
        if ! root_ok && [[ -t 0 ]]; then ensure_sudo; fi
        internet_diagnose
        step_begin "Summarizing diagnosis"
        print_fix_summary "diagnosed"
        return 0
    fi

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
        remove_internet_fix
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
        if detect_dns_conflict && ! net_script_has_dns_patch; then
            log_info "[DRY-RUN] DNS conflict (${DNS_CONFLICT_DESC}): offer to patch waydroid-net.sh with dnsmasq --port=0"
        fi
        log_info "[DRY-RUN] create backup if missing: ${NET_SCRIPT_BAK}"
        log_info "[DRY-RUN] probe: sudo ${WAYDROID_NET_SCRIPT} start (with stop->start reset and NFT drop-in retry on legacy-table failure)"
        log_info "[DRY-RUN] verify bridge ${WAYDROID_BRIDGE} and NAT ruleset"
        log_info "[DRY-RUN] then check guest internet (--diagnose) and offer: ip_forward, NAT, Docker/UFW forward accept rules, DNS fallback, MTU"
        internet_diagnose_host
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
    if detect_dns_conflict && ! net_script_has_dns_patch; then
        offer_dns_port_workaround || true
    fi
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
    internet_diagnose
    if ! internet_verdict >/dev/null 2>&1; then
        internet_fix
        if ! internet_verify_after_fix; then
            log_warn "Guest internet is still not confirmed; see the checks above."
        fi
    fi
    print_fix_summary "ok"
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
