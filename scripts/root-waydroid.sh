#!/usr/bin/env bash
#
# root-waydroid.sh - Tiered, reversible root for Waydroid (overlay-only).
#
# Tier 1  Root shell check: `sudo waydroid shell -- id` is already uid 0 on the HOST side.
#         That is NOT a Magisk/su for apps. Also reports / toggles persist.waydroid.root_mode
#         when the image reports it (many images do not).
# Tier 2  Opt-in runtime Magisk via Waydroid's writable overlay (never /var/lib/waydroid/images/):
#         the archive is fetched ONLY into a /tmp working dir (removed on exit), checksum-confirmed,
#         sanity-checked, installed under <overlay>/system/etc/init/{magisk/,magisk.rc}, the session
#         is restarted and `su` is verified. Any failure rolls back from the backup automatically.
# Tier 3  If the machine/image/archive is incompatible: abort cleanly, change nothing, explain.
#
# Honest limits: this is a community-style "Magisk without a boot image" layout, not an officially supported
# Waydroid install. It needs a release that ships split libmagisk64.so + libmagiskinit.so + libbusybox.so under
# lib/x86_64 (official v26.x does; v27+ ships one libmagisk.so and is refused). Whether the standalone setup
# works with an official build on your image is untested; the rollback exists for that. Root hides poorly: games with
# anti-cheat and banking apps can detect it and refuse to run. A bad overlay can leave the container
# unable to start; the rollback and --restore exist for that.
#
# State and backups: ~/.local/state/waydroid-toolkit/root/ (outside the repo).
#
# Usage: ./scripts/root-waydroid.sh [--diagnose] [--root-shell] [--magisk]
#        [--magisk-url URL] [--magisk-file PATH] [--magisk-sha256 HEX]
#        [--restore] [--dry-run] [--yes] [--no-anim]
#

set -Eeuo pipefail

SCRIPT_NAME="root-waydroid.sh"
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

SUDO_REASON="change the Waydroid overlay and run commands inside the container"

WAYDROID_DATA_DIR="${WAYDROID_DATA_DIR:-/var/lib/waydroid}"
CFG_FILE="${WAYDROID_CFG:-${WAYDROID_DATA_DIR}/waydroid.cfg}"
OVERLAY_DIR="${WAYDROID_OVERLAY_DIR:-${WAYDROID_DATA_DIR}/overlay}"
IMAGES_DIR="${WAYDROID_IMAGES_DIR:-${WAYDROID_DATA_DIR}/images}"   # read-only: never written to
SERVICE_NAME="waydroid-container.service"
PROC_FILESYSTEMS="${PROC_FILESYSTEMS:-/proc/filesystems}"
RESTART_WAIT_SECS="${RESTART_WAIT_SECS:-90}"
BOOT_WAIT_SECS="${BOOT_WAIT_SECS:-150}"

STATE_DIR="${WAYDROID_TOOLKIT_STATE_DIR:-${XDG_STATE_HOME:-${HOME:-/root}/.local/state}/waydroid-toolkit}/root"
BACKUP_ROOT="${STATE_DIR}/backups"
LATEST_FILE="${STATE_DIR}/LATEST"
ROOT_MODE_PREV="${STATE_DIR}/root_mode.prev"

ROOT_MODE_PROP="persist.waydroid.root_mode"

# Official Magisk release (https://github.com/topjohnwu/Magisk/releases). v26.4 is the last release that still
# ships split libmagisk32/64.so; v27+ ships a single libmagisk.so and is refused by the layout check.
# Compare the printed SHA256 with the one shown on the release page; override with --magisk-url / --magisk-file.
MAGISK_RELEASES_PAGE="https://github.com/topjohnwu/Magisk/releases"
MAGISK_DEFAULT_URL="${MAGISK_RELEASES_PAGE}/download/v26.4/Magisk-v26.4.apk"
MAGISK_MAX_BYTES=157286400

# Overlay paths this script owns (relative to the overlay dir).
OV_MAGISK_DIR="system/etc/init/magisk"
OV_MAGISK_RC="system/etc/init/magisk.rc"
OV_TARGETS=("$OV_MAGISK_DIR" "$OV_MAGISK_RC")
REQUIRED_ENTRIES=(lib/x86_64/libmagisk64.so lib/x86_64/libmagiskinit.so lib/x86_64/libbusybox.so)

ACTION=""
DRY_RUN=0
ASSUME_YES=0
NO_ANIM="${NO_ANIM:-0}"
UI_NO_ALT_SCREEN=1
OPT_URL=""
OPT_FILE=""
OPT_SHA=""

HAVE_ROOT=0
BACKUP_DIR=""
SUMMARY_NOTE=""
INSTALLED=0

usage() {
    cat <<EOF
${C_BOLD:-}Usage:${C_RESET:-} ./scripts/${SCRIPT_NAME} [OPTIONS]

Tiered, reversible root for Waydroid. No option: interactive menu.

Options:
  --diagnose              Read-only compatibility report (service, session, arch, kernel, SELinux,
                          overlay, root_mode prop, su/Magisk in the guest)
  --root-shell            Tier 1: verify the host-to-guest root shell; show/toggle ${ROOT_MODE_PROP} if supported
  --magisk                Tier 2: opt-in Magisk via the overlay (fetch to /tmp only, verify, restart, verify su)
  --magisk-url URL        https URL of the Magisk archive (default: official v26.4 from github.com/topjohnwu/Magisk/releases)
  --magisk-file PATH      Use a local archive instead of downloading
  --magisk-sha256 HEX     Expected SHA256 (required with --yes; otherwise you confirm the printed hash)
  --restore               Undo: put back waydroid.cfg and the overlay from the latest backup, restart
  --dry-run               Show what would happen; change nothing
  --yes, -y               Auto-confirm prompts (Tier 2 additionally needs --magisk-sha256)
  --no-anim               Static UI
  -h, --help              Show this help and exit

State and backups: ${STATE_DIR}
Never touched: waydroid-net.sh, LXC_USE_NFT, ${IMAGES_DIR}/ (read-only check).
Exit codes: 0 success, 1 failure, 2 usage error, 130 interrupted.
EOF
}

diag_line() { printf '  %s %s: %s\n' "$(badge_styled "$1")" "$2" "$3"; }

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

status_field() {
    timeout 8 waydroid status 2>/dev/null | awk -F: -v k="$1" '$1==k {gsub(/[ \t]/, "", $2); print $2; exit}' || true
}
container_running() { [[ "$(status_field Container)" == RUNNING ]]; }
session_running()   { [[ "$(status_field Session)" == RUNNING ]]; }

root_ok() { sudo -n true 2>/dev/null; }

acquire_root() {
    # Never exits (lib/ui.sh ensure_sudo does): a cancelled prompt just means "no root".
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

sanitize_input() {
    local v="${1:-}"
    v="${v//$'\r'/}"
    v="$(printf '%s' "$v" | tr -d '[:cntrl:][:space:]')"
    printf '%s' "${v:0:200}"
}

cfg_has_overlay_ro() { [[ -r "$CFG_FILE" ]]; }

kernel_ok() {
    local k="" maj="" min=""
    k="$(uname -r)"; maj="${k%%.*}"; min="${k#*.}"; min="${min%%.*}"
    [[ "$maj" =~ ^[0-9]+$ && "$min" =~ ^[0-9]+$ ]] && (( maj > 5 || (maj == 5 && min >= 10) ))
}

overlay_supported() { grep -qw overlay "$PROC_FILESYSTEMS" 2>/dev/null; }

selinux_host() {
    if command -v getenforce >/dev/null 2>&1; then getenforce 2>/dev/null || printf 'unknown'
    elif [[ -d /sys/fs/selinux ]]; then printf 'present'
    else printf 'not present'; fi
}

# ---------------------------------------------------------------------------
# Diagnose
# ---------------------------------------------------------------------------

COMPAT_BLOCKERS=()

compat_check() {
    # Fills COMPAT_BLOCKERS with reasons Tier 2 cannot work on this machine.
    COMPAT_BLOCKERS=()
    [[ "$(uname -m)" == x86_64 ]] || COMPAT_BLOCKERS+=("CPU architecture is $(uname -m), not x86_64")
    kernel_ok || COMPAT_BLOCKERS+=("kernel $(uname -r) is too old (need >= 5.10)")
    overlay_supported || COMPAT_BLOCKERS+=("kernel has no overlay filesystem support")
    [[ -d "$OVERLAY_DIR" ]] || COMPAT_BLOCKERS+=("overlay directory ${OVERLAY_DIR} does not exist (run waydroid init / install first)")
    [[ -r "$CFG_FILE" ]] || COMPAT_BLOCKERS+=("${CFG_FILE} is missing or unreadable")
    [[ -e "${IMAGES_DIR}/system.img" ]] || COMPAT_BLOCKERS+=("no system image found in ${IMAGES_DIR} (read-only check)")
    command -v systemctl >/dev/null 2>&1 || COMPAT_BLOCKERS+=("systemctl not found")
    return 0
}

cmd_diagnose() {
    local st="" mode="" idout="" sufound="" mg="" selg=""
    log_step "Host"
    if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then diag_line PASS "$SERVICE_NAME" "active"; else diag_line WARN "$SERVICE_NAME" "not active ($(systemctl is-active "$SERVICE_NAME" 2>/dev/null || echo unknown))"; fi
    if [[ "$(uname -m)" == x86_64 ]]; then diag_line PASS "CPU architecture" "x86_64"; else diag_line FAIL "CPU architecture" "$(uname -m) (Magisk overlay path needs x86_64)"; fi
    if kernel_ok; then diag_line PASS "Kernel" "$(uname -r)"; else diag_line FAIL "Kernel" "$(uname -r) (need >= 5.10)"; fi
    diag_line PASS "Host SELinux" "$(selinux_host)"
    if overlay_supported; then diag_line PASS "overlayfs" "supported by the kernel"; else diag_line FAIL "overlayfs" "not in ${PROC_FILESYSTEMS}"; fi
    if [[ -d "$OVERLAY_DIR" ]]; then
        local n=0
        n="$(find "$OVERLAY_DIR" -type f 2>/dev/null | wc -l | tr -d '[:space:]')"
        diag_line PASS "Overlay dir" "${OVERLAY_DIR} (${n} file(s); root-owned, written via sudo)"
        [[ -d "${OVERLAY_DIR}/${OV_MAGISK_DIR}" ]] && diag_line WARN "Magisk files in overlay" "present: ${OVERLAY_DIR}/${OV_MAGISK_DIR}" || diag_line PASS "Magisk files in overlay" "none"
    else
        diag_line FAIL "Overlay dir" "${OVERLAY_DIR} missing"
    fi
    [[ -r "$CFG_FILE" ]] && diag_line PASS "waydroid.cfg" "$CFG_FILE" || diag_line FAIL "waydroid.cfg" "missing: $CFG_FILE"
    if [[ -e "${IMAGES_DIR}/system.img" ]]; then diag_line PASS "System image" "${IMAGES_DIR}/system.img (read-only, never modified)"; else diag_line WARN "System image" "not found in ${IMAGES_DIR}"; fi
    [[ -f "${STATE_DIR}/installed.manifest" ]] && diag_line WARN "Toolkit root install" "recorded in ${STATE_DIR}/installed.manifest (use --restore to undo)" || diag_line PASS "Toolkit root install" "none recorded"

    log_step "Waydroid session and guest"
    st="$(status_field Session)"; [[ "$st" == RUNNING ]] && diag_line PASS "Session" "RUNNING" || diag_line WARN "Session" "${st:-unknown}"
    st="$(status_field Container)"; [[ "$st" == RUNNING ]] && diag_line PASS "Container" "RUNNING" || diag_line WARN "Container" "${st:-unknown} (guest checks need a RUNNING container)"
    mode="$(timeout 8 waydroid prop get "$ROOT_MODE_PROP" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ -n "$mode" ]]; then diag_line PASS "$ROOT_MODE_PROP" "$mode"; else diag_line WARN "$ROOT_MODE_PROP" "unset: not reported by this image (setting it has no known effect)"; fi
    root_ok && HAVE_ROOT=1 || HAVE_ROOT=0
    if (( ! HAVE_ROOT )); then
        diag_line WARN "Guest checks" "need sudo (run again interactively or after 'sudo -v')"
    elif container_running; then
        idout="$(gsh 'id')"
        if [[ "$idout" == *"uid=0("* ]]; then diag_line PASS "Root shell (host->guest)" "$(head -n 1 <<<"$idout" | cut -c1-80)"; else diag_line WARN "Root shell (host->guest)" "${idout:-no output}"; fi
        sufound="$(gsh 'which su 2>/dev/null; ls /system/xbin/su /system/bin/su /sbin/su 2>/dev/null' | grep -E '^/' | head -n 1 || true)"
        if [[ -n "$sufound" ]]; then diag_line PASS "su in guest" "$sufound"; else diag_line WARN "su in guest" "not found (apps asking for su will not get root)"; fi
        mg="$(gsh 'ls /sbin/magisk /system/etc/init/magisk/magisk64 2>/dev/null' | grep -E '^/' | head -n 1 || true)"
        if [[ -n "$mg" ]]; then diag_line PASS "Magisk in guest" "$mg"; else diag_line WARN "Magisk in guest" "not present"; fi
        selg="$(gsh 'getenforce 2>/dev/null' | head -n 1)"
        diag_line PASS "Guest SELinux" "${selg:-unknown}"
    else
        diag_line WARN "Guest checks" "container not running"
    fi

    log_step "Tier verdict"
    compat_check
    if (( ${#COMPAT_BLOCKERS[@]} == 0 )); then
        diag_line PASS "Tier 2 (Magisk overlay)" "no blockers detected on this machine; the archive itself is checked at install time"
    else
        local b=""
        for b in "${COMPAT_BLOCKERS[@]}"; do diag_line FAIL "Tier 2 blocker" "$b"; done
        print_tier3 || true
    fi
    log_info "Root caveat: root is detectable. Games with anti-cheat and banking apps may refuse to run once su/Magisk is present."
    return 0
}

print_tier3() {
    log_step "Tier 3: safe abort and guidance"
    log_info "  Nothing was changed. What would be required instead:"
    log_info "  - an image/kernel that supports Magisk: an x86_64 host, an overlay-capable kernel (>= 5.10) and a Waydroid image in ${IMAGES_DIR}"
    log_info "  - or a pre-rooted Waydroid system image installed at image level (outside this toolkit's overlay-only scope)"
    log_info "  - or a Magisk build that still ships the standalone setup (libmagisk64.so + libmagiskinit.so + libbusybox.so)"
    return 0
}

# ---------------------------------------------------------------------------
# Backup / rollback
# ---------------------------------------------------------------------------

make_backup() {
    local ts="" rel=""
    local -a present=()
    ts="$(date +%Y%m%d-%H%M%S-%N)"
    BACKUP_DIR="${BACKUP_ROOT}/${ts}"
    mkdir -p -- "$BACKUP_DIR" || return 1
    cp -p -- "$CFG_FILE" "${BACKUP_DIR}/waydroid.cfg" || return 1
    for rel in "${OV_TARGETS[@]}"; do
        [[ -e "${OVERLAY_DIR}/${rel}" || -L "${OVERLAY_DIR}/${rel}" ]] && present+=("$rel")
    done
    printf '%s\n' "${OV_TARGETS[@]}" >"${BACKUP_DIR}/targets.list"
    if (( ${#present[@]} > 0 )); then
        sudo tar -C "$OVERLAY_DIR" -cf - -- "${present[@]}" >"${BACKUP_DIR}/overlay-originals.tar" || return 1
    fi
    printf '%s\n' "${present[@]}" >"${BACKUP_DIR}/originals.list"
    printf '%s\n' "$BACKUP_DIR" >"$LATEST_FILE"
    printf 'Backup: %s\n' "$BACKUP_DIR"
}

remove_overlay_targets() {
    local rel=""
    for rel in "${OV_TARGETS[@]}"; do
        sudo rm -rf -- "${OVERLAY_DIR:?}/${rel}"
    done
}

restore_from_backup() {
    # restore_from_backup <backup dir>: cfg + overlay targets back to the saved state (idempotent).
    local bdir="$1" rel=""
    [[ -d "$bdir" ]] || { printf 'Backup directory not found: %s\n' "$bdir"; return 1; }
    if [[ -f "${bdir}/waydroid.cfg" ]] && ! cmp -s "${bdir}/waydroid.cfg" "$CFG_FILE"; then
        sudo install -m 0644 -- "${bdir}/waydroid.cfg" "$CFG_FILE" || return 1
        printf '  restored %s\n' "$CFG_FILE"
    fi
    remove_overlay_targets
    if [[ -s "${bdir}/overlay-originals.tar" ]]; then
        sudo tar -C "$OVERLAY_DIR" -xf "${bdir}/overlay-originals.tar" || return 1
        printf '  restored previous overlay files\n'
    fi
    rm -f -- "${STATE_DIR}/installed.manifest"
    return 0
}

start_session_and_wait() {
    local i=0
    command -v waydroid >/dev/null 2>&1 || return 1
    mkdir -p -- "$STATE_DIR"
    setsid -f waydroid session start >"${STATE_DIR}/session-start.log" 2>&1 </dev/null || true
    while (( i < RESTART_WAIT_SECS )); do
        container_running && return 0
        sleep 2; i=$(( i + 2 ))
    done
    return 1
}

restart_waydroid() {
    # Full restart; returns 0 when the container is RUNNING again.
    timeout 20 waydroid session stop >/dev/null 2>&1 || true
    sudo systemctl restart "$SERVICE_NAME" || return 1
    start_session_and_wait
}

wait_boot_completed() {
    local i=0 v=""
    while (( i < BOOT_WAIT_SECS )); do
        v="$(gsh 'getprop sys.boot_completed' | tail -n 1 | tr -d '[:space:]')"
        [[ "$v" == 1 ]] && return 0
        sleep 3; i=$(( i + 3 ))
    done
    return 1
}

verify_su() {
    local out="" i=0 o2=""
    while (( i < 6 )); do
        out="$(gsh 'su -c id 2>&1')"
        [[ "$out" == *"uid=0("* ]] && return 0
        o2="$(gsh '/debug_ramdisk/su -c id 2>&1')"
        if [[ "$o2" == *"uid=0("* ]]; then
            SU_NOTE="su works at /debug_ramdisk/su but is not on PATH (check /system/xbin and /system/bin)"
            return 0
        fi
        sleep "${SU_VERIFY_SLEEP:-5}"; i=$(( i + 1 ))
    done
    SU_OUTPUT="${out:-$o2}"
    return 1
}

# Evidence is gathered BEFORE any rollback, because the restart wipes logcat and the tmpfs.
collect_failure_logs() {
    local f="${STATE_DIR}/failure-$(date +%Y%m%d-%H%M%S).log"
    {
        printf '== mounts\n';   gsh 'grep -E "debug_ramdisk|sbin|magisk" /proc/mounts'
        printf '== tmpfs dir\n'; gsh 'ls -la /debug_ramdisk /debug_ramdisk/.magisk 2>&1'
        printf '== processes\n'; gsh 'ps -A 2>/dev/null | grep -i magisk'
        printf '== init.svc / boot\n'; gsh 'getprop | grep -E "init.svc.(zygote|logd)|sys.boot_completed|ro.boot.selinux"'
        printf '== overlay files seen by android\n'; gsh 'ls -la /system/etc/init/magisk 2>&1; ls /system/etc/init/magisk.rc 2>&1'
        printf '== logcat (magisk)\n'; gsh 'logcat -d 2>/dev/null | grep -i -E "magisk|su:" | tail -60'
        printf '== dmesg (init)\n'; gsh 'dmesg 2>/dev/null | grep -i -E "init: .*(magisk|debug_ramdisk|exec)" | tail -40'
        printf '== magisk-toolkit.log (written by the init script)\n'; gsh 'cat /data/local/tmp/magisk-toolkit.log 2>&1 | tail -80'
        printf '== host waydroid.log (container start)\n'; sudo tail -n 40 /var/lib/waydroid/waydroid.log 2>/dev/null
        printf '== su attempt\n'; gsh 'su -c id 2>&1; /debug_ramdisk/su -c id 2>&1'
    } >"$f" 2>&1 || true
    chmod 600 "$f" 2>/dev/null || true
    printf '  Diagnostics saved to %s (read it, or share it, before retrying).\n' "$f"
}

# ---------------------------------------------------------------------------
# Tier 1
# ---------------------------------------------------------------------------

cmd_root_shell() {
    local idout="" mode="" want="" pick=""
    acquire_root
    (( HAVE_ROOT )) || { printf 'sudo is required for waydroid shell.\n'; return 1; }
    container_running || { printf 'The container is not running (waydroid session start, or run repair-waydroid.sh).\n'; return 1; }
    idout="$(gsh 'id')"
    if [[ "$idout" == *"uid=0("* ]]; then
        printf 'Root shell works: %s\n' "$(head -n 1 <<<"$idout" | cut -c1-90)"
    else
        printf 'No root shell: %s\n' "${idout:-no output}"; return 1
    fi
    printf '\n  Note: this is root for YOU on the host (via sudo). It does not give apps a `su`,\n'
    printf '  a Magisk/Zygisk manager or root grants. Apps that demand su need Tier 2.\n\n'
    mode="$(timeout 8 waydroid prop get "$ROOT_MODE_PROP" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ -z "$mode" ]]; then
        printf '  %s is unset: this image does not report it, so there is nothing safe to toggle.\n' "$ROOT_MODE_PROP"
        return 0
    fi
    printf '  %s = %s\n' "$ROOT_MODE_PROP" "$mode"
    [[ "$mode" == true ]] && want=false || want=true
    if (( DRY_RUN )); then printf '[DRY-RUN] would offer: waydroid prop set %s %s (previous value saved)\n' "$ROOT_MODE_PROP" "$want"; return 0; fi
    confirm "Set ${ROOT_MODE_PROP} to ${want} (previous value is saved; --restore puts it back)?" || return 2
    mkdir -p -- "$STATE_DIR"
    [[ -f "$ROOT_MODE_PREV" ]] || printf '%s\n' "$mode" >"$ROOT_MODE_PREV"
    timeout 25 waydroid prop set "$ROOT_MODE_PROP" "$want" || { printf 'waydroid prop set failed.\n'; return 1; }
    [[ "$(timeout 8 waydroid prop get "$ROOT_MODE_PROP" | tr -d '[:space:]')" == "$want" ]] || { printf 'Read-back mismatch.\n'; return 1; }
    printf '  set. Restart the session for it to take effect.\n'
    SUMMARY_NOTE="${ROOT_MODE_PROP}=${want}"
    return 0
}

# ---------------------------------------------------------------------------
# Tier 2
# ---------------------------------------------------------------------------

stage_script() {
    cat <<'STEOF'
#!/system/bin/sh
# waydroid-toolkit: runs one Magisk boot stage and logs everything (read with: adb shell cat /data/local/tmp/magisk-toolkit.log)
LOG=/data/local/tmp/magisk-toolkit.log
M=/debug_ramdisk/magisk
{
    echo "== stage $1 at $(date) uid=$(id -u)"
    if [ "$1" = post-fs-data ]; then
        ls -la /debug_ramdisk /debug_ramdisk/.magisk 2>&1
    fi
    case "$1" in
        post-fs-data)
            # Run in the background with a 25s watchdog so a stuck daemon can never freeze Android's init.
            $M --post-fs-data &
            pid=$!; n=0
            while kill -0 "$pid" 2>/dev/null && [ "$n" -lt 25 ]; do sleep 1; n=$((n+1)); done
            echo "post-fs-data waited ${n}s"
            # Magisk's magic mount copies directory attributes from SELinux xattrs; there are none on this image, so the
            # cloned /system/bin ends up mode 000 and every non-root service fails with "cannot execv ... Permission denied".
            chmod 0755 /debug_ramdisk/.magisk/worker /debug_ramdisk/.magisk/worker/system /debug_ramdisk/.magisk/worker/system/bin
            chmod 0755 /system/bin
            # Apps and adb shell reach the daemon socket through this directory: it must be searchable by everyone (stock Magisk: 0711).
            chmod 0711 /debug_ramdisk /debug_ramdisk/.magisk
            echo "after fix: $(ls -ld /system/bin)"
            grep -E ' /system(/bin)? ' /proc/mounts ;;
        service)       $M --service ;;
        boot-complete) $M --boot-complete
                       if [ ! -e /data/data/com.topjohnwu.magisk ] && [ -f /system/etc/init/magisk/magisk.apk ]; then
                           pm install /system/etc/init/magisk/magisk.apk
                       fi ;;
    esac
    echo "== stage $1 rc=$?"
} >>"$LOG" 2>&1
STEOF
}

rc_content() {
    # Mirrors what magiskinit does on a patched boot ramdisk, for official Magisk (26.x has no --setup-sbin and
    # no --auto-selinux): tmpfs on /debug_ramdisk (this image has no /sbin), binaries + symlinks + .magisk dirs,
    # then the stock post-fs-data / service / boot-complete / zygote-restart hooks. SELinux is disabled on Waydroid.
    cat <<'RCEOF'
# Installed by waydroid-toolkit root-waydroid.sh (remove with: root-waydroid.sh --restore)
on post-fs-data
    start logd
    mount tmpfs tmpfs /debug_ramdisk mode=0755
    copy /system/etc/init/magisk/magisk64 /debug_ramdisk/magisk64
    copy /system/etc/init/magisk/magisk32 /debug_ramdisk/magisk32
    chmod 0755 /debug_ramdisk/magisk64
    chmod 0755 /debug_ramdisk/magisk32
    symlink ./magisk64 /debug_ramdisk/magisk
    symlink ./magisk64 /debug_ramdisk/su
    symlink ./magisk64 /debug_ramdisk/resetprop
    symlink ./magisk64 /debug_ramdisk/magiskpolicy
    mkdir /debug_ramdisk/.magisk 0711
    mkdir /debug_ramdisk/.magisk/mirror 0700
    mkdir /debug_ramdisk/.magisk/block 0700
    mkdir /debug_ramdisk/.magisk/modules 0755
    mkdir /debug_ramdisk/.magisk/busybox 0755
    copy /system/etc/init/magisk/busybox /debug_ramdisk/.magisk/busybox/busybox
    chmod 0755 /debug_ramdisk/.magisk/busybox/busybox
    copy /system/etc/init/magisk/config /debug_ramdisk/.magisk/config
    mkdir /data/adb 0700
    # Never block Android's init on Magisk: every step runs in the background through stage.sh, which logs to a file.
    copy /system/etc/init/magisk/stub.apk /debug_ramdisk/stub.apk
    chmod 0644 /debug_ramdisk/stub.apk
    exec -- /system/bin/sh /system/etc/init/magisk/stage.sh post-fs-data
    chmod 0711 /debug_ramdisk/.magisk
    chmod 0755 /debug_ramdisk/.magisk/worker
    chmod 0755 /debug_ramdisk/.magisk/worker/system
    chmod 0755 /debug_ramdisk/.magisk/worker/system/bin

on zygote-start
    exec_background -- /system/bin/sh /system/etc/init/magisk/stage.sh service

on property:sys.boot_completed=1
    mkdir /data/adb/magisk 755
    exec_background -- /system/bin/sh /system/etc/init/magisk/stage.sh boot-complete

on property:init.svc.zygote=restarting
    exec_background -- /debug_ramdisk/magisk --zygote-restart

on property:init.svc.zygote=stopped
    exec_background -- /debug_ramdisk/magisk --zygote-restart
RCEOF
}

fetch_archive() {
    # fetch_archive <url> <dest>: https only, size-capped, into the /tmp work dir.
    local url="$1" dest="$2"
    [[ "$url" =~ ^https://[A-Za-z0-9._~:/?#@!$\&\'\(\)*+,\;=%-]+$ ]] || { printf 'Refusing non-https or malformed URL.\n'; return 1; }
    command -v curl >/dev/null 2>&1 || { printf 'curl is required for the download.\n'; return 1; }
    curl --proto '=https' --tlsv1.2 -fL --retry 2 --connect-timeout 15 --max-time 300 \
        --max-filesize "$MAGISK_MAX_BYTES" -o "$dest" -- "$url"
}

check_archive() {
    # check_archive <file> <extract dir>: zip sanity, required x86_64 entries, ELF sanity.
    local f="$1" out="$2" e="" sz=0
    command -v unzip >/dev/null 2>&1 || { printf 'unzip is required (sudo apt install unzip).\n'; return 1; }
    sz="$(stat -c %s -- "$f" 2>/dev/null || echo 0)"
    (( sz > 100000 && sz <= MAGISK_MAX_BYTES )) || { printf 'Archive size %s bytes is outside the sane range.\n' "$sz"; return 1; }
    unzip -tqq -- "$f" >/dev/null 2>&1 || { printf 'Archive failed the zip integrity test.\n'; return 2; }
    local entries=""
    entries="$(unzip -Z1 -- "$f" 2>/dev/null || true)"   # captured first: grep -q closing a pipe would SIGPIPE unzip under pipefail
    for e in "${REQUIRED_ENTRIES[@]}"; do
        grep -qxF -- "$e" <<<"$entries" || { printf 'Archive lacks %s.\n' "$e"; return 3; }
    done
    mkdir -p -- "$out"
    unzip -qq -o -j -d "$out" -- "$f" "${REQUIRED_ENTRIES[@]}" || return 1
    for e in "${REQUIRED_ENTRIES[@]}"; do
        [[ "$(head -c 4 -- "${out}/${e##*/}" | od -An -c | tr -d ' ')" == '177ELF' ]] || { printf '%s is not an ELF file.\n' "${e##*/}"; return 1; }
    done
    local opt=""
    for opt in lib/x86_64/libmagiskpolicy.so lib/x86/libmagisk32.so assets/util_functions.sh assets/boot_patch.sh assets/stub.apk; do
        grep -qxF -- "$opt" <<<"$entries" && { unzip -qq -o -j -d "$out" -- "$f" "$opt" 2>/dev/null || true; }
    done
    return 0
}

confirm_checksum() {
    # confirm_checksum <file>: expected hash given -> compare; else show it and require typing its first 8 chars.
    local f="$1" got="" typed=""
    got="$(sha256sum -- "$f" | awk '{print $1}')"
    printf '  SHA256: %s\n' "$got"
    if [[ -n "$OPT_SHA" ]]; then
        [[ "${OPT_SHA,,}" == "$got" ]] || { printf '  Checksum MISMATCH (expected %s). Aborting; nothing was changed.\n' "$OPT_SHA"; return 1; }
        printf '  Checksum matches the value you supplied.\n'
        return 0
    fi
    if (( ASSUME_YES )) || [[ ! -t 0 ]]; then
        printf '  Refusing without a verified hash: pass --magisk-sha256 <hex> (needed with --yes).\n'
        return 1
    fi
    printf '  No expected hash was supplied. Compare the value above with a source you trust.\n'
    read -r -p "  Type the first 8 characters of the SHA256 to accept this file (Enter cancels): " typed || return 1
    typed="$(sanitize_input "$typed")"
    [[ -n "$typed" && "${typed,,}" == "${got:0:8}" ]] || { printf '  Not confirmed.\n'; return 2; }
    return 0
}

install_overlay_files() {
    # install_overlay_files <extract dir>: writes ONLY under ${OVERLAY_DIR}/system/etc/init/.
    local x="$1" d="${OVERLAY_DIR}/${OV_MAGISK_DIR}" tmprc=""
    sudo install -d -m 0755 -- "$d" || return 1
    sudo install -m 0755 -- "${x}/libmagisk64.so" "${d}/magisk64" || return 1
    [[ -f "${x}/libmagisk32.so" ]] && { sudo install -m 0755 -- "${x}/libmagisk32.so" "${d}/magisk32" || return 1; }
    sudo install -m 0755 -- "${x}/libmagiskinit.so" "${d}/magiskinit" || return 1
    sudo install -m 0755 -- "${x}/libbusybox.so" "${d}/busybox" || return 1
    if [[ -f "${x}/libmagiskpolicy.so" ]]; then
        sudo install -m 0755 -- "${x}/libmagiskpolicy.so" "${d}/magiskpolicy" || return 1
    else
        sudo ln -sf -- magiskinit "${d}/magiskpolicy" || return 1
    fi
    [[ -f "${x}/../magisk.apk" ]] && { sudo install -m 0644 -- "${x}/../magisk.apk" "${d}/magisk.apk" || return 1; }
    [[ -f "${x}/stub.apk" ]] && { sudo install -m 0644 -- "${x}/stub.apk" "${d}/stub.apk" || return 1; }
    [[ -f "${x}/util_functions.sh" ]] && { sudo install -m 0644 -- "${x}/util_functions.sh" "${d}/util_functions.sh" || return 1; }
    [[ -f "${x}/boot_patch.sh" ]] && { sudo install -m 0644 -- "${x}/boot_patch.sh" "${d}/boot_patch.sh" || return 1; }
    tmprc="${x}/config"
    printf 'RECOVERYMODE=false\n' >"$tmprc"
    sudo install -m 0644 -- "$tmprc" "${d}/config" || return 1
    tmprc="${x}/stage.sh"
    stage_script >"$tmprc"
    sudo install -m 0755 -- "$tmprc" "${d}/stage.sh" || return 1
    tmprc="${x}/magisk.rc"
    rc_content >"$tmprc"
    sudo install -m 0644 -- "$tmprc" "${OVERLAY_DIR}/${OV_MAGISK_RC}" || return 1
    return 0
}

rollback_install() {
    # rollback_install <reason>
    printf '\n  Rolling back: %s\n' "$1"
    if [[ -n "$BACKUP_DIR" ]]; then
        restore_from_backup "$BACKUP_DIR" || printf '  (partial rollback: check %s)\n' "$BACKUP_DIR"
    fi
    if restart_waydroid; then printf '  Container is RUNNING again with the previous configuration.\n'
    else printf '  Container did not come back: run ./scripts/repair-waydroid.sh, then check %s\n' "${STATE_DIR}/session-start.log"; fi
    INSTALLED=0
}

cmd_magisk() {
    # Wrapper: the /tmp work dir (downloaded archive, extracted binaries) is removed as soon as the attempt ends.
    local rc=0
    cmd_magisk_run || rc=$?
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then rm -rf -- "$TMP_DIR"; fi
    TMP_DIR=""
    return "$rc"
}

cmd_magisk_run() {
    local workdir="" arch="" url="" file="" xdir="" rc=0 src=""
    SU_OUTPUT=""; SU_NOTE=""
    compat_check
    if (( ${#COMPAT_BLOCKERS[@]} > 0 )); then
        local b=""
        for b in "${COMPAT_BLOCKERS[@]}"; do printf '  blocker: %s\n' "$b"; done
        print_tier3
        return 1
    fi
    if [[ -f "${STATE_DIR}/installed.manifest" ]]; then
        printf 'A toolkit root install is already recorded (possibly an older overlay).\n'
        if (( DRY_RUN )); then
            printf '[DRY-RUN] would restore the clean state first, then install again.\n'
        else
            confirm "Update it? This restores the clean state first (one restart), then installs again." || return 2
            cmd_restore || { printf 'Restoring the clean state failed; not reinstalling.\n'; return 1; }
            if [[ -f "${STATE_DIR}/installed.manifest" ]]; then printf 'Old install record still present; run --restore and retry.\n'; return 1; fi
        fi
    fi
    if [[ -n "$OPT_FILE" ]]; then src="local file ${OPT_FILE}"; url=""
    else url="${OPT_URL:-$MAGISK_DEFAULT_URL}"; src="$url"; fi

    printf '\n  WARNING (read before continuing):\n'
    printf '   - A bad overlay can leave the container unable to start (a boot loop). An automatic rollback and --restore exist.\n'
    printf '   - Root is detectable: games with anti-cheat (Free Fire and similar) and banking apps can refuse to run or ban the account.\n'
    printf '   - Archive source: %s\n     (official releases: %s; the SHA256 shown later must match the release page)\n' "$src" "$MAGISK_RELEASES_PAGE"
    printf '   - Only the overlay (%s/system/etc/init/) is changed. %s is never touched.\n\n' "$OVERLAY_DIR" "$IMAGES_DIR"

    if (( DRY_RUN )); then
        printf '[DRY-RUN] would: back up %s and the target overlay paths to %s/backups/, fetch/read the archive in a /tmp work dir,\n' "$CFG_FILE" "$STATE_DIR"
        printf '          verify its SHA256 and layout, install into %s/{%s,%s}, restart the container, verify su, roll back on failure.\n' "$OVERLAY_DIR" "$OV_MAGISK_DIR" "$OV_MAGISK_RC"
        return 0
    fi
    acquire_root
    (( HAVE_ROOT )) || { printf 'sudo is required.\n'; return 1; }
    confirm "I understand the risks. Continue with the Magisk overlay install?" || return 2
    if (( ! ASSUME_YES )); then
        local typed=""
        read -r -p "  Type ROOT to continue: " typed || return 2
        [[ "$(sanitize_input "$typed")" == ROOT ]] || { printf '  Not confirmed.\n'; return 2; }
    fi

    TMPDIR=/tmp ensure_tmp_dir || { printf 'Cannot create a /tmp work dir.\n'; return 1; }
    workdir="$TMP_DIR"
    file="${workdir}/magisk.apk"; xdir="${workdir}/x"
    if [[ -n "$OPT_FILE" ]]; then
        [[ -f "$OPT_FILE" && -r "$OPT_FILE" ]] || { printf 'Cannot read %s\n' "$OPT_FILE"; return 1; }
        cp -- "$OPT_FILE" "$file" || return 1
    else
        printf '  Downloading to %s (removed when this script exits)...\n' "$workdir"
        if ! fetch_archive "$url" "$file"; then
            printf '  Download failed. Nothing was changed.\n'
            print_tier3
            return 1
        fi
    fi
    confirm_checksum "$file" || return $?
    check_archive "$file" "$xdir" || rc=$?
    if (( rc != 0 )); then
        printf '  This archive is not usable for the overlay install (code %d). Nothing was changed.\n' "$rc"
        print_tier3
        return 1
    fi

    make_backup || { printf 'Could not create the backup; nothing was changed.\n'; return 1; }
    printf '%s\n' "${OV_TARGETS[@]}" >"${STATE_DIR}/installed.manifest.tmp"
    if ! install_overlay_files "$xdir"; then
        mv -f -- "${STATE_DIR}/installed.manifest.tmp" "${STATE_DIR}/installed.manifest" 2>/dev/null || true
        rollback_install "writing the overlay failed"
        return 1
    fi
    mv -f -- "${STATE_DIR}/installed.manifest.tmp" "${STATE_DIR}/installed.manifest"
    INSTALLED=1
    printf '  Overlay files installed. Restarting Waydroid...\n'
    if ! restart_waydroid; then
        rollback_install "the container did not reach RUNNING after the restart"
        return 1
    fi
    printf '  Container is RUNNING. Waiting for Android to finish booting (up to %ss)...\n' "$BOOT_WAIT_SECS"
    if ! wait_boot_completed; then
        collect_failure_logs
        rollback_install "Android did not finish booting"
        return 1
    fi
    if verify_su; then
        printf '  su works: %s\n' "$(gsh 'su -c id 2>&1 || /debug_ramdisk/su -c id 2>&1' | head -n 1 | cut -c1-80)"
        [[ -n "${SU_NOTE:-}" ]] && printf '  NOTE: %s\n' "$SU_NOTE"
        printf '  Open the Magisk app to manage root grants. If a different Magisk app is already installed (e.g. 30.x),\n  uninstall it first so the matching 26.4 app from this overlay is installed on the next boot.\n'
        SUMMARY_NOTE="Magisk overlay installed, su verified"
        return 0
    fi
    collect_failure_logs
    rollback_install "su verification failed (${SU_OUTPUT:-no output})"
    return 1
}

# ---------------------------------------------------------------------------
# Restore
# ---------------------------------------------------------------------------

cmd_restore() {
    local bdir="" prev=""
    [[ -f "$LATEST_FILE" ]] && bdir="$(head -n 1 "$LATEST_FILE")"
    if [[ -z "$bdir" || ! -d "$bdir" ]]; then
        if [[ -f "$ROOT_MODE_PREV" ]]; then bdir=""; else printf 'No backup found in %s: nothing to restore.\n' "$STATE_DIR"; return 0; fi
    fi
    printf 'Latest backup: %s\n' "${bdir:-<none: only the root_mode value>}"
    if (( DRY_RUN )); then
        [[ -n "$bdir" ]] && printf '[DRY-RUN] would restore %s and the overlay targets from that backup, then restart Waydroid.\n' "$CFG_FILE"
        [[ -f "$ROOT_MODE_PREV" ]] && printf '[DRY-RUN] would put %s back to %s.\n' "$ROOT_MODE_PROP" "$(head -n 1 "$ROOT_MODE_PREV")"
        return 0
    fi
    acquire_root
    (( HAVE_ROOT )) || { printf 'sudo is required.\n'; return 1; }
    confirm "Restore waydroid.cfg and the overlay from this backup and restart Waydroid?" || return 2
    if [[ -n "$bdir" ]]; then
        restore_from_backup "$bdir" || { printf 'Restore failed; backup kept in %s\n' "$bdir"; return 1; }
        if restart_waydroid; then printf '  Container is RUNNING.\n'; else printf '  Container did not come back: run ./scripts/repair-waydroid.sh\n'; return 1; fi
    fi
    if [[ -f "$ROOT_MODE_PREV" ]] && container_running; then
        prev="$(head -n 1 "$ROOT_MODE_PREV" | tr -d '[:space:]')"
        timeout 25 waydroid prop set "$ROOT_MODE_PROP" "$prev" >/dev/null 2>&1 && rm -f -- "$ROOT_MODE_PREV" && printf '  %s restored to %s\n' "$ROOT_MODE_PROP" "$prev"
    fi
    SUMMARY_NOTE="restored from backup"
    return 0
}

# ---------------------------------------------------------------------------
# Menu, summary, main
# ---------------------------------------------------------------------------

run_menu() {
    local pick="" rc=0
    while true; do
        cat <<'EOF'

  [1] Diagnose (read-only)
  [2] Tier 1: check root shell / root_mode prop
  [3] Tier 2: install Magisk via the overlay (opt-in, reversible)
  [4] Restore from the latest backup
  [0] Done
EOF
        read -r -p "  Select an option [0-4]: " pick || return 0
        pick="$(sanitize_input "$pick")"
        rc=0; SUMMARY_NOTE=""
        case "$pick" in
            1) cmd_diagnose || rc=$? ;;
            2) cmd_root_shell || rc=$? ;;
            3) cmd_magisk || rc=$? ;;
            4) cmd_restore || rc=$? ;;
            0|q|Q) return 0 ;;
            *) printf "  Invalid selection '%s'. Enter a number from 0 to 4.\n" "$pick"; continue ;;
        esac
        (( rc == 0 || rc == 2 )) || log_warn "That action did not complete."
        press_enter_to_continue
    done
}

print_summary() {
    press_enter_to_continue "Press Enter to view summary..."
    printf '\n'
    box_top "Waydroid Root Summary" "v${SCRIPT_VERSION}"
    case "$1" in
        ok)        box_status_row "✔" "$C_GREEN" "Done${SUMMARY_NOTE:+: ${SUMMARY_NOTE}}." ;;
        dry-run)   box_status_row "✔" "$C_GREEN" "Dry run complete: nothing was changed." ;;
        cancelled) box_status_row "!" "$C_YELLOW" "Cancelled; nothing was changed." ;;
        *)         box_status_row "✖" "$C_RED" "Not completed; see messages above." ;;
    esac
    box_divider
    box_row "State:   ${STATE_DIR}"
    box_row "Undo:    ./scripts/${SCRIPT_NAME} --restore"
    box_bottom
}

main() {
    while (( $# > 0 )); do
        case "$1" in
            --diagnose|--check-only) ACTION=diagnose ;;
            --root-shell) ACTION=rootshell ;;
            --magisk)     ACTION=magisk ;;
            --magisk-url)  (( $# >= 2 )) || { printf 'Option --magisk-url requires a value.\n' >&2; exit 2; }; OPT_URL="$2"; shift ;;
            --magisk-file) (( $# >= 2 )) || { printf 'Option --magisk-file requires a value.\n' >&2; exit 2; }; OPT_FILE="$2"; shift ;;
            --magisk-sha256) (( $# >= 2 )) || { printf 'Option --magisk-sha256 requires a value.\n' >&2; exit 2; }; OPT_SHA="$2"; shift ;;
            --restore)    ACTION=restore ;;
            --dry-run)    DRY_RUN=1 ;;
            --yes|-y|--non-interactive) ASSUME_YES=1 ;;
            --no-anim)    NO_ANIM=1 ;;
            -h|--help)    usage; exit 0 ;;
            --)           shift; break ;;
            *) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
        esac
        shift
    done
    if (( $# > 0 )); then printf 'Unexpected argument: %s\n' "$1" >&2; usage >&2; exit 2; fi
    if [[ -n "$OPT_SHA" && ! "$OPT_SHA" =~ ^[0-9A-Fa-f]{64}$ ]]; then printf 'Option --magisk-sha256 needs 64 hex characters.\n' >&2; exit 2; fi
    if [[ -n "$OPT_URL" && -n "$OPT_FILE" ]]; then printf 'Use either --magisk-url or --magisk-file, not both.\n' >&2; exit 2; fi
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then printf 'Do not run this script as root or with sudo.\n' >&2; exit 1; fi
    command -v waydroid >/dev/null 2>&1 || { printf 'waydroid is not installed.\n' >&2; exit 1; }
    [[ -n "$ACTION" ]] || ACTION=menu
    if (( DRY_RUN )); then MODE_DESCRIPTION="${ACTION} mode  ·  dry run"
    else MODE_DESCRIPTION="${ACTION} mode  ·  overlay-only root"; fi
    TOTAL_STEPS=3

    setup_traps
    ui_init
    ui_play_banner_animation
    printf '\n'
    box_top "Waydroid Root (Magisk overlay)" "v${SCRIPT_VERSION}"
    box_row "${BOOT_OS:-Linux} · ${BOOT_DISPLAY:-No display} · ${MODE_DESCRIPTION}"
    box_bottom

    step_begin "Preparing"
    mkdir -p -- "$STATE_DIR" "$BACKUP_ROOT" 2>/dev/null || { log_fail "Cannot create ${STATE_DIR}."; exit 1; }

    step_begin "Running ${ACTION}"
    local rc=0
    case "$ACTION" in
        diagnose)  cmd_diagnose || rc=$? ;;
        rootshell) cmd_root_shell || rc=$? ;;
        magisk)    cmd_magisk || rc=$? ;;
        restore)   cmd_restore || rc=$? ;;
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
