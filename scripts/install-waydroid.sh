#!/usr/bin/env bash
#
# install-waydroid.sh - safe, idempotent Waydroid installer for Linux desktops.
#
# Supported package managers / families:
#   * Debian / Ubuntu (apt-get) - base repo when Waydroid is shipped there,
#     otherwise the official Waydroid APT repository (repo.waydro.id)
#   * Arch Linux / Manjaro (pacman) - distro repositories
#   * Fedora Workstation (dnf) - distro repositories
#
# Safety properties:
#   * --check-only performs local read-only pre-flight checks and prints a plan.
#   * Interactive mode asks before every privileged phase (package changes,
#     kernel module configuration, image download, service start).
#   * Re-running is idempotent: existing packages, repo files, module config,
#     images, and services are detected and skipped or left untouched.
#   * Network failures are diagnosed, not masked: missing nf_tables/ip_tables/
#     iptable_nat modules are loaded/persisted with confirmation, and a failed
#     `waydroid-net.sh start` probe triggers journal capture plus one safe
#     stop -> start reset before the install is allowed to fail.
#   * The install is only marked complete after a launch-verification gate
#     (service active + network probe passes + `waydroid show-full-ui` smoke
#     session reaches RUNNING); GAPPS android_id is then queried for Play
#     Protect certification (manual registration only, nothing auto-submitted).
#   * No Google binaries or third-party blobs are bundled here. The default
#     GAPPS image is fetched directly by Waydroid's official
#     `waydroid init -s GAPPS` command; use `--system VANILLA` for no Google Apps.
#   * If waydroid.cfg is already configured as VANILLA (or another image), the
#     script warns that app data may be reset, prompts before switching (unless
#     --force-reinit/--yes), stops waydroid-container.service first, and runs
#     `waydroid init -s <type> -f`. ARM translation blobs are never installed.
#
# UI:
#   * Pure Bash + standard tput/ANSI escapes; no gum/dialog dependency.
#   * ANSI colors, animations and cursor control are automatically disabled when
#     stdout is not a TTY (piped/redirected), when TERM=dumb, with NO_COLOR,
#     or with --no-anim.
#
# Usage: ./scripts/install-waydroid.sh [--system GAPPS|VANILLA] [--force-reinit]
#                                      [--check-only] [--yes] [--skip-init] [--no-anim]
#
# Shared TUI/spinner helpers live in ../lib/ui.sh (sourced via a path resolved
# from this script's own location, so it works from any working directory).

set -Eeuo pipefail

# Resolve toolkit paths from this script's real location so the installer works
# from any current working directory.
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TOOLKIT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
UI_LIB="${TOOLKIT_ROOT}/lib/ui.sh"

if [[ ! -r "$UI_LIB" ]]; then
    printf 'Error: shared UI library not found: %s\n' "$UI_LIB" >&2
    exit 1
fi

# shellcheck source=../lib/ui.sh
source "$UI_LIB"

SCRIPT_NAME="install-waydroid.sh"
SCRIPT_VERSION="2.2.0"

WAYDROID_REPO_BASE="https://repo.waydro.id"
WAYDROID_REPO_KEY_URL="${WAYDROID_REPO_BASE}/waydroid.gpg"
# Primary key fingerprint published in repo.waydro.id's InRelease metadata.
WAYDROID_REPO_KEY_FPR="7CE0331F71E0A238BB1002D70E406D181DCEE19C"
WAYDROID_REPO_KEYRING="/etc/apt/keyrings/waydroid.gpg"
WAYDROID_REPO_LIST="/etc/apt/sources.list.d/waydroid.list"
# Codenames accepted by the official Waydroid APT repo (checked 2026-12).
WAYDROID_REPO_CODENAMES="mantic focal jammy kinetic lunar noble oracular plucky questing resolute buster bookworm bullseye trixie sid landing crimson byzantium amber"

MODULES_LOAD_CONF="/etc/modules-load.d/waydroid.conf"
SERVICE_NAME="waydroid-container.service"
MIN_FREE_GB=8
WAYDROID_NET_SCRIPT="/usr/lib/waydroid/data/scripts/waydroid-net.sh"
NFT_DROPIN_PATH="/etc/systemd/system/waydroid-container.service.d/nft.conf"
WAYDROID_BRIDGE="waydroid0"

SYSTEM_TYPE="GAPPS"          # selected Waydroid image: GAPPS (default) or VANILLA
FORCE_REINIT=0
GAPPS_CERT_URL="https://www.google.com/android/uncertified/"
# Exact command printed for Play Protect certification (kept verbatim; sqlite3 query).
PLAY_CERT_CMD="$(cat <<'EOF'
waydroid shell -- sh -c "sqlite3 /data/data/*/*/gservices.db 'select * from main where name = \"android_id\";'"
EOF
)"

CHECK_ONLY=0
ASSUME_YES=0
SKIP_INIT=0
SKIP_NET_CHECK=0
NO_ANIM=0

FAILURES=0
WARNINGS=0

OS_ID=""
OS_LIKE=""
OS_PRETTY=""
OS_VERSION_ID=""
OS_CODENAME=""
DISTRO_FAMILY=""
PKG_MANAGER=""
APT_CODENAME=""
ARCH_RAW=""
DPKG_ARCH=""
PKG_RESULT_STATUS="WARN"
PKG_RESULT_DETAIL="not checked"

DISPLAY_SERVER=""
WAYLAND_OK=0
WAYLAND_SOCKET=""

GPU_VENDORS=()
GPU_LINES=()
HAS_NVIDIA=0

KERNEL_RELEASE=""
BINDER_STATE="missing"       # ready | needs-load | missing
ASHMEM_STATE="not-needed"    # ready | needs-load | missing | not-needed
ASHMEM_MODULE_AVAILABLE=0
MEMFD_READY=0
ASHMEM_READY=0
MODULES_TO_LOAD=()
MODULES_TO_AUTOLOAD=()

HAS_SYSTEMD=0
PKG_INSTALLED=0
INITIALIZED=0
IMAGES_READY=0
IMAGE_TYPE_MATCH=0
CURRENT_IMAGE_TYPE="NONE"    # GAPPS | VANILLA | FOSS | UNKNOWN | NONE
CFG_EXISTS=0
SERVICE_READY=0

# Network pre-flight / repair and launch-verification state.
NETWORK_READY=0
VERIFY_READY=0
VERIFY_STARTED_SESSION=0
VERIFY_PREEXISTING_SESSION=0
SMOKE_PID=""
SMOKE_LOG=""
CERT_ANDROID_ID=""
CERT_STATUS="not queried"    # ok | unavailable | deferred
NET_MODULES_TO_LOAD=()
NET_MODULES_UNAVAILABLE=()
NET_MODULES_PERSIST=()
IPTABLES_BACKEND="unknown"
IPTABLES_SCRIPT_BACKEND="unknown"
DNSMASQ_BIN=""
NET_PORT_CONFLICT=""
NET_FAILURE_REASON=""
NET_FAILURE_KIND=""
NFT_DROPIN_TRIED=0

# Pre-flight result rows (key -> status/detail) displayed in the summary table.
declare -A RESULT_STATUS=()
declare -A RESULT_DETAIL=()
RESULT_ORDER=("Distro" "Packages" "Kernel" "Binder/Ashmem" "Network" "GPU" "Display Server" "Disk" "Systemd")

init_results() {
    RESULT_STATUS=()
    RESULT_DETAIL=()
    local key=""
    for key in "${RESULT_ORDER[@]}"; do
        RESULT_STATUS["$key"]="WARN"
        RESULT_DETAIL["$key"]="not checked"
    done
}

set_result() {
    RESULT_STATUS["$1"]="$2"
    RESULT_DETAIL["$1"]="$3"
}

compute_totals() {
    FAILURES=0
    WARNINGS=0
    local key="" st=""
    for key in "${RESULT_ORDER[@]}"; do
        st="${RESULT_STATUS[$key]:-WARN}"
        case "$st" in
            FAIL) FAILURES=$(( FAILURES + 1 )) ;;
            WARN) WARNINGS=$(( WARNINGS + 1 )) ;;
        esac
    done
}

print_results_table() {
    local key="" st="" detail=""
    local kw="$TABLE_KEY_W" bw="$TABLE_BADGE_W" dw="$TABLE_DETAIL_W"
    local hk="" hb="" hd=""
    hk="$(repeat_char '─' $(( kw + 2 )))"
    hb="$(repeat_char '─' $(( bw + 2 )))"
    hd="$(repeat_char '─' $(( dw + 2 )))"

    printf '\n'
    printf '  %s╭%s┬%s┬%s╮%s\n' "$C_BORDER" "$hk" "$hb" "$hd" "$C_RESET"
    printf '  %s│%s %s %s│%s %s %s│%s %s %s│%s\n' \
        "$C_BORDER" "$C_RESET" "$(pad_text "Check" "$kw")" \
        "$C_BORDER" "$C_RESET" "$C_BOLD$(pad_text "Status" "$bw")$C_RESET" \
        "$C_BORDER" "$C_RESET" "$C_BOLD$(pad_text "Details" "$dw")$C_RESET" \
        "$C_BORDER" "$C_RESET"
    printf '  %s├%s┼%s┼%s┤%s\n' "$C_BORDER" "$hk" "$hb" "$hd" "$C_RESET"

    for key in "${RESULT_ORDER[@]}"; do
        st="${RESULT_STATUS[$key]:-WARN}"
        detail="${RESULT_DETAIL[$key]:-}"
        printf '  %s│%s %s %s│%s %s %s│%s %s %s│%s\n' \
            "$C_BORDER" "$C_RESET" "$(pad_text "$key" "$kw")" \
            "$C_BORDER" "$C_RESET" "$(badge_styled "$st")" \
            "$C_BORDER" "$C_RESET" "$(pad_text "$detail" "$dw")" \
            "$C_BORDER" "$C_RESET"
    done

    printf '  %s╰%s┴%s┴%s╯%s\n' "$C_BORDER" "$hk" "$hb" "$hd" "$C_RESET"
}

# ---------------------------------------------------------------------------
# CLI helpers
# ---------------------------------------------------------------------------

usage() {
    cat <<EOF
${C_BOLD}Usage:${C_RESET} ./scripts/${SCRIPT_NAME} [OPTIONS]

Safely install Waydroid on Debian/Ubuntu, Arch/Manjaro, or Fedora Workstation.

Options:
  --system TYPE   Android image: GAPPS (default) or VANILLA
  --force-reinit  Force re-initialization with -f (stops service; may reset app data)
  --check-only    Run compatibility checks and print the plan; make no changes
  --yes, -y       Answer yes to all confirmation prompts (non-interactive)
  --skip-init     Skip downloading/initializing official Waydroid images
  --skip-net-check
                  Explicit opt-in only: skip the waydroid-net.sh network probe
                  (manual network verification required; never automatic)
  --no-anim       Disable animations, spinners, and cursor control (static UI)
  -h, --help      Show this help and exit

Without --yes, the script asks for confirmation before:
  1. modifying system packages (and adding the official Waydroid APT repo)
  2. loading binder kernel modules or writing /etc/modules-load.d/waydroid.conf
  3. downloading/initializing official Waydroid images for the selected type (~1+ GB),
     or replacing a different existing image (which may reset app data)
  4. enabling/starting ${SERVICE_NAME}
  5. loading nf_tables/ip_tables/iptable_nat kernel modules when waydroid-net needs them
  6. probing the Waydroid network (waydroid-net.sh) and smoke-launching the
     Waydroid UI to verify it actually starts (session is stopped afterwards);
     the network probe is skipped ONLY with the explicit --skip-net-check opt-in

The installer is not marked complete until the container service is active, the
network probe above succeeds, and a 'waydroid show-full-ui' smoke check reaches a
RUNNING session (when a Wayland session is available). With GAPPS it also queries
the Google Services Framework android_id for Play Protect certification; no
browser submission is automated.

Image selection:
  GAPPS (default) includes Google Apps / Play Store. No Google binaries are bundled
  in this repository; Waydroid's official 'waydroid init -s GAPPS' fetches the image.
  Use '--system VANILLA' for the minimal image without Google Apps. If an existing
  VANILLA installation is detected while GAPPS is selected, the script prompts before
  replacing it (or use --force-reinit). ${SERVICE_NAME} is stopped before a
  forced re-initialization, and existing Android app data may be reset when switching.

Environment:
  NO_COLOR        Disable colors (animations still require a TTY).
  Non-TTY stdout  Automatically disables colors, animations, and spinners.
  UI_NO_ALT_SCREEN=1 / WAYDROID_TOOLKIT_NO_ALT=1
                  Disable the full-screen alternate-screen wizard.

Exit codes: 0 success, 1 pre-flight/runtime failure, 2 usage error, 130 interrupted.
EOF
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

# ---------------------------------------------------------------------------
# Generic helpers
# ---------------------------------------------------------------------------

version_ge() {
    # Return 0 if dotted version $1 >= $2. Empty versions are treated as false.
    local a="${1:-}" b="${2:-}"
    [[ -n "$a" && -n "$b" ]] || return 1
    [[ "$a" == "$b" ]] && return 0
    [[ "$(printf '%s\n%s\n' "$b" "$a" | sort -V | sed -n '1p')" == "$b" ]]
}

weston_install_hint() {
    case "${DISTRO_FAMILY:-}" in
        debian) printf 'sudo apt-get install weston' ;;
        arch)   printf 'sudo pacman -S weston' ;;
        fedora) printf 'sudo dnf install weston' ;;
        *)      printf 'install Weston with your package manager' ;;
    esac
}

package_installed() {
    case "${DISTRO_FAMILY:-}" in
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

package_version() {
    local ver=""
    case "${DISTRO_FAMILY:-}" in
        debian)
            ver="$(dpkg-query -W -f='${Version}' waydroid 2>/dev/null || true)"
            ;;
        arch)
            ver="$(pacman -Q waydroid 2>/dev/null | awk 'NR == 1 {print $2}' || true)"
            ;;
        fedora)
            ver="$(rpm -q --qf '%{VERSION}-%{RELEASE}' waydroid 2>/dev/null || true)"
            ;;
    esac
    printf '%s' "${ver:-unknown}"
}

waydroid_initialized() {
    [[ -f /var/lib/waydroid/waydroid.cfg \
        && -d /var/lib/waydroid/rootfs \
        && -f /var/lib/waydroid/images/system.img \
        && -f /var/lib/waydroid/images/vendor.img ]]
}

waydroid_cfg_exists() {
    [[ -f /var/lib/waydroid/waydroid.cfg ]]
}

parse_waydroid_image_type() {
    # Read [waydroid] system_ota from waydroid.cfg and classify the image type.
    # Returns: GAPPS | VANILLA | FOSS | UNKNOWN | NONE (no config file).
    local cfg="${1:-/var/lib/waydroid/waydroid.cfg}"
    local line="" section="" in_waydroid=0 system_ota="" value=""

    if [[ ! -f "$cfg" ]]; then
        printf 'NONE'
        return 0
    fi
    if [[ ! -r "$cfg" ]]; then
        printf 'UNKNOWN'
        return 0
    fi

    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        if [[ "$line" =~ ^[[:space:]]*\[([^]]+)\][[:space:]]*$ ]]; then
            section="${BASH_REMATCH[1]}"
            if [[ "$section" == "waydroid" ]]; then
                in_waydroid=1
            else
                in_waydroid=0
            fi
            continue
        fi
        # Accept system_ota inside [waydroid] (real config) or a section-less
        # minimal config for robustness.
        if [[ -z "$section" || "$in_waydroid" -eq 1 ]]; then
            if [[ "$line" =~ ^[[:space:]]*system_ota[[:space:]]*=[[:space:]]*(.*)$ ]]; then
                system_ota="${BASH_REMATCH[1]}"
                # Trim trailing whitespace.
                system_ota="${system_ota%"${system_ota##*[![:space:]]}"}"
                break
            fi
        fi
    done < "$cfg"

    # Strip optional surrounding quotes.
    system_ota="${system_ota#\"}"
    system_ota="${system_ota%\"}"
    system_ota="${system_ota#\'}"
    system_ota="${system_ota%\'}"
    value="${system_ota^^}"

    case "$value" in
        *GAPPS*)   printf 'GAPPS' ;;
        *VANILLA*) printf 'VANILLA' ;;
        *FOSS*)    printf 'FOSS' ;;
        *)         printf 'UNKNOWN' ;;
    esac
}

service_is_enabled() {
    systemctl is-enabled --quiet "$SERVICE_NAME" 2>/dev/null
}

service_is_active() {
    systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null
}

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

kernel_major() {
    local v="${KERNEL_RELEASE%%-*}"
    v="${v%%.*}"
    if [[ "$v" =~ ^[0-9]+$ ]]; then printf '%s' "$v"; else printf '0'; fi
}

kernel_minor() {
    local v="${KERNEL_RELEASE%%-*}"
    if [[ "$v" == *.* ]]; then
        v="${v#*.}"
        v="${v%%.*}"
    else
        v="0"
    fi
    if [[ "$v" =~ ^[0-9]+$ ]]; then printf '%s' "$v"; else printf '0'; fi
}

gpu_short_desc() {
    local vendor="$1" desc="${2#*: }"
    case "$vendor" in
        AMD)
            if [[ "$desc" == "Advanced Micro Devices, Inc. "* ]]; then
                desc="${desc#Advanced Micro Devices, Inc. }"
            fi
            if [[ "$desc" == "[AMD/ATI] "* ]]; then
                desc="${desc:10}"
            fi
            ;;
        NVIDIA)
            if [[ "$desc" == "NVIDIA Corporation "* ]]; then
                desc="${desc#NVIDIA Corporation }"
            fi
            ;;
        Intel)
            if [[ "$desc" == "Intel Corporation "* ]]; then
                desc="${desc#Intel Corporation }"
            fi
            ;;
    esac
    # Drop trailing PCI ID and revision, e.g. " [1002:6fdf] (rev ef)".
    if [[ "$desc" =~ ^(.*[^[:space:]])[[:space:]]+\[[0-9a-fA-F]{4}:[0-9a-fA-F]{4}\].*$ ]]; then
        desc="${BASH_REMATCH[1]}"
    fi
    printf '%s' "$desc"
}

# ---------------------------------------------------------------------------
# Pre-flight step 1: distro, package manager, display, GPU
# ---------------------------------------------------------------------------

detect_apt_method() {
    local native=0
    APT_CODENAME="$OS_CODENAME"

    # Official Waydroid docs: Debian 14+ and Ubuntu 26.10+ ship Waydroid natively.
    if [[ "$OS_ID" == "ubuntu" ]] && version_ge "$OS_VERSION_ID" "26.10"; then
        native=1
    fi
    if [[ "$OS_ID" == "debian" ]] && version_ge "$OS_VERSION_ID" "14"; then
        native=1
    fi

    if (( native )); then
        PKG_MANAGER="apt"
        PKG_RESULT_STATUS="PASS"
        PKG_RESULT_DETAIL="apt-get · distribution repository"
        return 0
    fi

    PKG_MANAGER="apt-repo"
    if [[ -z "$APT_CODENAME" ]]; then
        PKG_RESULT_STATUS="FAIL"
        PKG_RESULT_DETAIL="apt-get · codename unknown (cannot select Waydroid repo)"
        log_fail "Could not determine a distro codename (UBUNTU_CODENAME / DEBIAN_CODENAME / VERSION_CODENAME) for the Waydroid repository."
        log_info "Remediation: use a supported Debian/Ubuntu release or check https://docs.waydro.id/usage/install-on-desktops"
        return 0
    fi

    if [[ " $WAYDROID_REPO_CODENAMES " == *" $APT_CODENAME "* ]]; then
        PKG_RESULT_STATUS="PASS"
        PKG_RESULT_DETAIL="apt-get · official Waydroid repo (${APT_CODENAME})"
    elif command -v curl >/dev/null 2>&1 \
        && curl -fsSL --connect-timeout 5 --max-time 10 \
            "${WAYDROID_REPO_BASE}/dists/${APT_CODENAME}/InRelease" -o /dev/null 2>/dev/null; then
        PKG_RESULT_STATUS="PASS"
        PKG_RESULT_DETAIL="apt-get · official Waydroid repo (${APT_CODENAME})"
    else
        PKG_RESULT_STATUS="FAIL"
        PKG_RESULT_DETAIL="apt-get · no Waydroid repo for '${APT_CODENAME}'"
        log_fail "No Waydroid repository build is known for codename '${APT_CODENAME}'."
        log_info "Remediation: use a supported Debian/Ubuntu release or check https://docs.waydro.id/usage/install-on-desktops"
    fi
}

detect_distro() {
    local arch_ok=1 distro_ok=1 distro_detail="" pkg_status="FAIL" pkg_detail="no supported package manager"
    PKG_MANAGER=""
    DISTRO_FAMILY=""
    APT_CODENAME=""
    PKG_RESULT_STATUS="FAIL"
    PKG_RESULT_DETAIL="no supported package manager"

    if [[ ! -r /etc/os-release ]]; then
        log_fail "Cannot read /etc/os-release; unable to identify this Linux distribution."
        set_result "Distro" "FAIL" "cannot read /etc/os-release"
        set_result "Packages" "FAIL" "no supported package manager detected"
        return 0
    fi

    # shellcheck disable=SC1091
    . /etc/os-release
    OS_ID="${ID:-}"
    OS_LIKE="${ID_LIKE:-}"
    OS_PRETTY="${PRETTY_NAME:-${NAME:-Unknown Linux}}"
    OS_VERSION_ID="${VERSION_ID:-}"
    OS_CODENAME="${UBUNTU_CODENAME:-${DEBIAN_CODENAME:-${VERSION_CODENAME:-}}}"

    ARCH_RAW="$(uname -m)"
    case "$ARCH_RAW" in
        x86_64)  DPKG_ARCH="amd64" ;;
        aarch64) DPKG_ARCH="arm64" ;;
        *)       DPKG_ARCH="" ;;
    esac
    if [[ -z "$DPKG_ARCH" ]]; then
        arch_ok=0
        log_fail "Unsupported CPU architecture '${ARCH_RAW}'. This installer supports x86_64 and aarch64."
    fi

    local os_label="${OS_PRETTY}${OS_CODENAME:+ (${OS_CODENAME})}"
    distro_detail="${os_label} · ${ARCH_RAW}"

    local like_spaces=" ${OS_LIKE:-} "
    if [[ "$OS_ID" == "ubuntu" || "$OS_ID" == "debian" \
        || "$like_spaces" == *" ubuntu "* || "$like_spaces" == *" debian "* ]]; then
        DISTRO_FAMILY="debian"
        if command -v apt-get >/dev/null 2>&1 && command -v dpkg >/dev/null 2>&1; then
            detect_apt_method
            pkg_status="$PKG_RESULT_STATUS"
            pkg_detail="$PKG_RESULT_DETAIL"
        else
            pkg_status="FAIL"
            pkg_detail="apt-get/dpkg missing (Debian/Ubuntu family)"
            log_fail "Debian/Ubuntu-like distribution detected, but apt-get and/or dpkg is missing."
        fi
    elif [[ "$OS_ID" == "arch" || "$OS_ID" == "manjaro" || "$like_spaces" == *" arch "* ]]; then
        DISTRO_FAMILY="arch"
        if command -v pacman >/dev/null 2>&1; then
            PKG_MANAGER="pacman"
            pkg_status="PASS"
            pkg_detail="pacman · Arch/Manjaro repositories"
        else
            pkg_status="FAIL"
            pkg_detail="pacman missing (Arch/Manjaro family)"
            log_fail "Arch/Manjaro-like distribution detected, but pacman is missing."
        fi
    elif [[ "$OS_ID" == "fedora" ]]; then
        DISTRO_FAMILY="fedora"
        if [[ -e /run/ostree-booted ]]; then
            distro_ok=0
            pkg_status="FAIL"
            pkg_detail="immutable Fedora (ostree) - use rpm-ostree"
            log_fail "Immutable Fedora (Silverblue/Kinoite/ostree) detected; 'dnf install' does not persist on this system."
            log_info "Remediation: sudo rpm-ostree install waydroid && sudo systemctl reboot, then re-run the checks."
        elif command -v dnf >/dev/null 2>&1; then
            PKG_MANAGER="dnf"
            pkg_status="PASS"
            pkg_detail="dnf · Fedora Workstation repositories"
        else
            pkg_status="FAIL"
            pkg_detail="dnf missing (Fedora Workstation)"
            log_fail "Fedora detected, but dnf is missing."
        fi
    else
        distro_ok=0
        pkg_status="FAIL"
        pkg_detail="unsupported distribution"
        log_fail "Unsupported distribution: ${OS_PRETTY:-unknown}."
        log_info "Supported: Debian/Ubuntu and derivatives, Arch/Manjaro and derivatives, Fedora Workstation."
    fi

    if (( arch_ok == 0 )); then
        distro_ok=0
        distro_detail="${os_label} · unsupported arch ${ARCH_RAW}"
    fi

    if (( distro_ok )); then
        set_result "Distro" "PASS" "$distro_detail"
    else
        set_result "Distro" "FAIL" "$distro_detail"
    fi
    set_result "Packages" "$pkg_status" "$pkg_detail"
}

detect_display() {
    local session_type="${XDG_SESSION_TYPE:-}"
    local wayland_display="${WAYLAND_DISPLAY:-}"
    local x11_display="${DISPLAY:-}"
    local socket=""
    local socket_ok=0

    if [[ -n "$wayland_display" ]]; then
        if [[ "$wayland_display" == /* ]]; then
            socket="$wayland_display"
        else
            socket="${XDG_RUNTIME_DIR:-}/${wayland_display}"
        fi
        if [[ -S "$socket" ]]; then
            socket_ok=1
        fi
    fi

    if [[ "$session_type" == "wayland" || -n "$wayland_display" ]]; then
        DISPLAY_SERVER="wayland"
        WAYLAND_SOCKET="$socket"
        if (( socket_ok )); then
            WAYLAND_OK=1
            set_result "Display Server" "PASS" "Wayland · ${wayland_display} (socket OK)"
        elif [[ -n "$wayland_display" ]]; then
            WAYLAND_OK=0
            set_result "Display Server" "WARN" "Wayland · socket missing (${wayland_display})"
            log_warn "Wayland variables are set, but socket '${socket:-<empty>}' does not exist."
            log_info "Run from a terminal inside the live desktop session (not over SSH or via sudo); Waydroid needs the Wayland socket."
        else
            WAYLAND_OK=0
            set_result "Display Server" "WARN" "Wayland · WAYLAND_DISPLAY unset"
            log_warn "XDG_SESSION_TYPE=wayland, but WAYLAND_DISPLAY is not set; cannot confirm a live Wayland compositor."
        fi
    elif [[ "$session_type" == "x11" || -n "$x11_display" ]]; then
        DISPLAY_SERVER="x11"
        set_result "Display Server" "WARN" "X11 · use nested Weston fallback"
        log_warn "X11 session detected (DISPLAY=${x11_display:-unset}). Waydroid requires Wayland and will not display directly on X11."
        log_info "Fallback: run Waydroid inside a nested Wayland compositor such as Weston:"
        log_info "  Install Weston: $(weston_install_hint)"
        log_info "  Run 'weston --x11' (nested window on X11) or 'weston', then inside it: waydroid show-full-ui"
        if command -v weston >/dev/null 2>&1; then
            log_info "Weston is already installed: $(command -v weston)"
        else
            log_info "Weston is not currently installed. Preferred fix: log out and choose a Wayland session."
        fi
    else
        DISPLAY_SERVER="none"
        set_result "Display Server" "WARN" "No display · run inside a Wayland session"
        log_warn "No graphical session detected (XDG_SESSION_TYPE='${session_type}', WAYLAND_DISPLAY='${wayland_display}', DISPLAY='${x11_display}')."
        log_info "Installation can continue, but Waydroid needs a Wayland session to display Android."
    fi
}

detect_gpu() {
    GPU_VENDORS=()
    GPU_LINES=()
    HAS_NVIDIA=0

    local line="" vendor="" found=0
    local sw_note=0

    if command -v lspci >/dev/null 2>&1; then
        while IFS= read -r line; do
            [[ -n "$line" ]] || continue
            vendor="Other"
            case "$line" in
                *"[1002:"*) vendor="AMD" ;;
                *"[10de:"*) vendor="NVIDIA" ;;
                *"[8086:"*) vendor="Intel" ;;
            esac
            GPU_VENDORS+=("$vendor")
            GPU_LINES+=("$line")
            found=1
        done < <(lspci -nn 2>/dev/null | grep -E 'VGA compatible controller|3D controller|Display controller' || true)
    fi

    if (( found == 0 )); then
        local vf="" vid=""
        for vf in /sys/class/drm/card*/device/vendor; do
            [[ -r "$vf" ]] || continue
            vid="$(<"$vf")"
            vendor="Other"
            case "$vid" in
                0x1002) vendor="AMD" ;;
                0x10de) vendor="NVIDIA" ;;
                0x8086) vendor="Intel" ;;
            esac
            GPU_VENDORS+=("$vendor")
            GPU_LINES+=("sysfs DRM device ${vf%/device/vendor} (vendor ${vid})")
            found=1
        done
    fi

    local gpu_status="PASS"
    local gpu_detail=""
    local detail_parts=()

    if (( found == 0 )); then
        gpu_status="WARN"
        gpu_detail="None detected · software rendering may be needed"
        log_warn "No GPU detected via lspci or DRM sysfs (headless VM/container?)."
        log_info "Hardware EGL passthrough is unavailable; software rendering may be required."
        sw_note=1
    else
        local i=0 desc="" short=""
        for i in "${!GPU_VENDORS[@]}"; do
            vendor="${GPU_VENDORS[$i]}"
            desc="${GPU_LINES[$i]}"
            short="$(gpu_short_desc "$vendor" "$desc")"
            detail_parts+=("${vendor} · ${short}")
            case "$vendor" in
                Intel)
                    log_info "GPU: Intel · ${short} - Mesa/EGL (i915/xe) is normally supported; keep Mesa and Vulkan/VA-API drivers current."
                    ;;
                AMD)
                    log_info "GPU: AMD · ${short} - Mesa/EGL (amdgpu/radeon) is normally supported; keep Mesa and RADV/Vulkan drivers current."
                    ;;
                NVIDIA)
                    HAS_NVIDIA=1
                    sw_note=1
                    gpu_status="WARN"
                    log_warn "GPU: NVIDIA · ${short} - direct EGL/gralloc passthrough often fails with the NVIDIA proprietary driver."
                    log_info "Caveat: expect black screens, startup failures, or rendering glitches with hardware acceleration."
                    ;;
                *)
                    sw_note=1
                    gpu_status="WARN"
                    log_warn "GPU: unrecognized vendor · ${short}"
                    log_info "Caveat: hardware EGL passthrough may not work; software rendering may be needed."
                    ;;
            esac
        done
        local part=""
        for part in "${detail_parts[@]}"; do
            if [[ -n "$gpu_detail" ]]; then
                gpu_detail+=" + "
            fi
            gpu_detail+="$part"
        done
    fi

    if command -v systemd-detect-virt >/dev/null 2>&1; then
        local virt=""
        virt="$(systemd-detect-virt 2>/dev/null || true)"
        if [[ -n "$virt" && "$virt" != "none" ]]; then
            gpu_status="WARN"
            log_warn "Virtualized environment detected: ${virt}."
            log_info "Caveat: GPU acceleration in VMs requires virtio-gpu with 3D; otherwise use software rendering."
            if [[ -n "$gpu_detail" ]]; then
                gpu_detail+=" · VM (${virt})"
            else
                gpu_detail="VM (${virt})"
            fi
        fi
    fi

    if (( sw_note )); then
        log_info "Software-rendering fallback (official Waydroid FAQ; NOT applied automatically):"
        log_info "  In /var/lib/waydroid/waydroid.cfg under [properties], add:"
        log_info "    ro.hardware.gralloc=default"
        log_info "    ro.hardware.egl=swiftshader"
        log_info "  Then apply with: sudo waydroid upgrade -o"
    fi

    set_result "GPU" "$gpu_status" "$gpu_detail"
}

# ---------------------------------------------------------------------------
# Pre-flight step 2: kernel, binder, ashmem/memfd
# ---------------------------------------------------------------------------

detect_kernel() {
    KERNEL_RELEASE="$(uname -r)"

    local kmaj=0 status="PASS" detail=""
    kmaj="$(kernel_major)"
    if (( kmaj > 0 && kmaj < 5 )); then
        status="WARN"
        detail="${KERNEL_RELEASE} · older than 5.x (modern kernel recommended)"
        log_warn "Kernel ${KERNEL_RELEASE} is older than 5.x; a modern kernel with binderfs and memfd support is recommended."
    elif (( kmaj == 0 )); then
        status="WARN"
        detail="${KERNEL_RELEASE} · kernel version could not be parsed"
    else
        detail="${KERNEL_RELEASE} · modern (>= 5.x)"
    fi
    set_result "Kernel" "$status" "$detail"

    # --- binder ---
    local binder_status="PASS" binder_detail=""
    if grep -qw binder /proc/filesystems 2>/dev/null; then
        BINDER_STATE="ready"
        binder_detail="binderfs"
    elif module_loaded binder_linux; then
        BINDER_STATE="ready"
        binder_detail="binder_linux loaded"
    elif module_available binder_linux; then
        BINDER_STATE="needs-load"
        binder_status="WARN"
        binder_detail="binder_linux available (not loaded)"
        log_warn "binder_linux is available for ${KERNEL_RELEASE} but is not loaded."
        log_info "Remediation: sudo modprobe binder_linux"
        log_info "Persist at boot: echo binder_linux | sudo tee ${MODULES_LOAD_CONF} (this script can do it with confirmation)."
    else
        BINDER_STATE="missing"
        binder_status="FAIL"
        binder_detail="binder support missing"
        log_fail "No 'binder' filesystem in /proc/filesystems and no binder_linux module for kernel ${KERNEL_RELEASE}."
        log_info "Remediation: install/boot a kernel with CONFIG_ANDROID_BINDER_IPC and CONFIG_ANDROID_BINDERFS plus matching modules:"
        log_info "  Ubuntu/Debian: sudo apt-get install linux-image-generic linux-modules-extra-\$(uname -r)  (adjust kernel flavor), then reboot."
        log_info "  Arch/Manjaro: use the official 'linux' or 'linux-lts' kernel (binderfs included), then reboot."
        log_info "  Fedora: sudo dnf install kernel-modules-extra && sudo systemctl reboot (or update to a binder-enabled kernel)."
        log_info "  If Secure Boot blocks loading, use signed modules or enroll a MOK; test with: sudo modprobe binder_linux"
    fi

    # --- memfd / ashmem ---
    MEMFD_READY=0
    if kernel_config_has '^CONFIG_MEMFD_CREATE=y' \
        || grep -q 'memfd_create' /proc/kallsyms 2>/dev/null; then
        MEMFD_READY=1
    else
        local kmaj2=0 kmin2=0
        kmaj2="$(kernel_major)"
        kmin2="$(kernel_minor)"
        if (( kmaj2 > 4 || (kmaj2 == 4 && kmin2 >= 14) )); then
            MEMFD_READY=1
        fi
    fi

    ASHMEM_READY=0
    if [[ -e /dev/ashmem ]] || module_loaded ashmem_linux \
        || kernel_config_has '^CONFIG_ASHMEM=y'; then
        ASHMEM_READY=1
    fi

    ASHMEM_MODULE_AVAILABLE=0
    if module_available ashmem_linux; then
        ASHMEM_MODULE_AVAILABLE=1
    fi

    local ashmem_status="PASS" ashmem_detail=""
    if (( MEMFD_READY )); then
        ASHMEM_STATE="not-needed"
        ashmem_detail="memfd_create"
    elif (( ASHMEM_READY )); then
        ASHMEM_STATE="ready"
        ashmem_detail="ashmem_linux"
    elif (( ASHMEM_MODULE_AVAILABLE )); then
        ASHMEM_STATE="needs-load"
        ashmem_status="WARN"
        ashmem_detail="ashmem_linux available (not loaded)"
        log_warn "memfd_create is unavailable and ashmem_linux is not loaded."
        log_info "Remediation: sudo modprobe ashmem_linux"
        log_info "Persist at boot: echo ashmem_linux | sudo tee -a ${MODULES_LOAD_CONF}"
    else
        ASHMEM_STATE="missing"
        ashmem_status="FAIL"
        ashmem_detail="memfd/ashmem missing"
        log_fail "Neither memfd_create nor ashmem_linux is available."
        log_info "Remediation: install/boot a kernel with CONFIG_MEMFD_CREATE=y (preferred) or ashmem_linux support."
        log_info "Try: sudo modprobe ashmem_linux (or anbox-modules-dkms from AUR on Arch/Manjaro; Secure Boot needs signed modules)."
    fi

    local ba_status="PASS"
    if [[ "$binder_status" == "FAIL" || "$ashmem_status" == "FAIL" ]]; then
        ba_status="FAIL"
    elif [[ "$binder_status" == "WARN" || "$ashmem_status" == "WARN" ]]; then
        ba_status="WARN"
    fi
    set_result "Binder/Ashmem" "$ba_status" "${binder_detail} + ${ashmem_detail}"
}

# ---------------------------------------------------------------------------
# Pre-flight step 3: disk, systemd, current state
# ---------------------------------------------------------------------------

storage_type() {
    local dev="$1"
    local rota="" tran=""
    if [[ -z "$dev" ]]; then
        printf 'unknown (no block device)'
        return 0
    fi
    case "$dev" in
        /dev/loop*) printf 'loop device'; return 0 ;;
        /dev/nvme*) printf 'NVMe SSD'; return 0 ;;
        /dev/mmcblk*) printf 'eMMC flash'; return 0 ;;
        /dev/*) ;;
        *) printf 'non-block/non-standard (%s)' "$dev"; return 0 ;;
    esac
    if ! command -v lsblk >/dev/null 2>&1; then
        printf 'unknown (lsblk unavailable)'
        return 0
    fi
    rota="$(lsblk -ndo ROTA "$dev" 2>/dev/null | awk 'NR == 1 {print $1}' || true)"
    tran="$(lsblk -ndo TRAN "$dev" 2>/dev/null | awk 'NR == 1 {print $1}' || true)"
    if [[ "$tran" == "nvme" ]]; then printf 'NVMe SSD'; return 0; fi
    if [[ "$tran" == "mmc" ]]; then printf 'eMMC flash'; return 0; fi
    if [[ "$rota" == "0" ]]; then
        if [[ "$tran" == "usb" ]]; then printf 'USB flash/SSD (non-rotational)'; else printf 'SSD (non-rotational)'; fi
        return 0
    fi
    if [[ "$rota" == "1" ]]; then
        if [[ "$tran" == "usb" ]]; then printf 'USB HDD (rotational)'; else printf 'HDD (rotational)'; fi
        return 0
    fi
    printf 'unknown storage type'
}

short_storage_type() {
    local s="$1"
    case "$s" in
        *NVMe*)       printf 'NVMe' ;;
        *eMMC*)       printf 'eMMC' ;;
        *HDD*)        printf 'HDD' ;;
        *SSD*)        printf 'SSD' ;;
        *flash*)      printf 'flash' ;;
        *loop*)       printf 'loop' ;;
        *)            printf 'unknown' ;;
    esac
}

detect_disk() {
    local min_free_kb=$(( MIN_FREE_GB * 1024 * 1024 ))
    local targets=("/" "/var/lib/waydroid")
    local labels=("root filesystem '/'" "Waydroid data '/var/lib/waydroid'")
    local i=0 existing="" label="" dev="" fstype="" avail_kb="" avail_gib="" stor=""

    local -a t_dev=() t_fs=() t_gib=() t_stor=() t_state=()
    local any_fail=0 any_warn=0

    for i in "${!targets[@]}"; do
        existing="${targets[$i]}"
        label="${labels[$i]}"
        while [[ ! -e "$existing" && "$existing" != "/" ]]; do
            existing="$(dirname "$existing")"
        done
        if [[ "$existing" != "${targets[$i]}" ]]; then
            label="${targets[$i]} (not created yet; checking parent ${existing})"
        fi

        dev="$(df -PTk "$existing" 2>/dev/null | awk 'NR == 2 {print $1}' || true)"
        fstype="$(df -PTk "$existing" 2>/dev/null | awk 'NR == 2 {print $2}' || true)"
        avail_kb="$(df -Pk "$existing" 2>/dev/null | awk 'NR == 2 {print $4}' || true)"

        t_dev[$i]="$dev"
        t_fs[$i]="$fstype"

        if [[ -z "$avail_kb" || ! "$avail_kb" =~ ^[0-9]+$ ]]; then
            t_gib[$i]=""
            t_stor[$i]="unknown"
            t_state[$i]="FAIL"
            any_fail=1
            log_fail "Could not determine free space for ${label} (checked ${existing})."
            continue
        fi

        avail_gib="$(awk -v kb="$avail_kb" 'BEGIN { printf "%.1f", kb / 1048576 }')"
        stor="$(storage_type "$dev")"

        t_gib[$i]="$avail_gib"
        t_stor[$i]="$stor"

        if (( avail_kb < min_free_kb )); then
            t_state[$i]="FAIL"
            any_fail=1
            log_fail "${label}: only ${avail_gib} GiB free on ${dev:-unknown} (${fstype:-unknown} FS, ${stor}); at least ${MIN_FREE_GB} GiB is required."
            log_info "Remediation: free space on this filesystem, move /var/lib/waydroid to a larger filesystem, or use --skip-init and download images later."
        elif [[ "$stor" == *"HDD"* ]]; then
            t_state[$i]="WARN"
            any_warn=1
            log_warn "Mechanical/USB HDD detected for ${label}; an SSD or NVMe drive is strongly recommended for Waydroid performance."
        elif [[ "$stor" == *"unknown"* || "$stor" == *"loop"* || "$stor" == *"non-block"* ]]; then
            t_state[$i]="WARN"
            any_warn=1
            log_info "Storage type for ${label} could not be confirmed as SSD/NVMe (${stor}); an SSD/NVMe is recommended."
        else
            t_state[$i]="PASS"
        fi
    done

    local root_part="unknown" wd_part="unknown" detail=""
    if [[ -n "${t_gib[0]:-}" ]]; then
        if [[ "${t_state[0]}" == "FAIL" ]]; then
            root_part="${t_gib[0]} GiB (< ${MIN_FREE_GB} GiB)"
        else
            root_part="${t_gib[0]} GiB free (${t_stor[0]})"
        fi
    fi
    if [[ -n "${t_gib[1]:-}" ]]; then
        if [[ "${t_state[1]}" == "FAIL" ]]; then
            wd_part="${t_gib[1]} GiB (< ${MIN_FREE_GB} GiB)"
        else
            wd_part="${t_gib[1]} GiB free (${t_stor[1]})"
        fi
    fi

    local same_fs=0
    if [[ -n "${t_dev[0]:-}" && "${t_dev[0]}" == "${t_dev[1]:-}" ]]; then
        same_fs=1
    fi

    if (( same_fs )) && [[ -n "${t_gib[0]:-}" && -n "${t_gib[1]:-}" ]]; then
        if (( any_fail )); then
            detail="/: ${root_part} · /var/lib/waydroid: same FS"
        else
            detail="${t_gib[0]} GiB free · ${t_stor[0]} · both paths same FS"
        fi
    else
        detail="/: ${root_part} · /var/lib/waydroid: ${wd_part}"
    fi

    local status="PASS"
    if (( any_fail )); then
        status="FAIL"
    elif (( any_warn )); then
        status="WARN"
    fi
    set_result "Disk" "$status" "$detail"
}

detect_systemd_and_state() {
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        HAS_SYSTEMD=1
        set_result "Systemd" "PASS" "running (PID 1)"
    else
        HAS_SYSTEMD=0
        local pid1=""
        pid1="$(ps -p 1 -o comm= 2>/dev/null | tr -d ' ' || true)"
        set_result "Systemd" "FAIL" "not running (PID 1: ${pid1:-unknown})"
        log_fail "systemd is not running (PID 1: ${pid1:-unknown}); ${SERVICE_NAME} cannot be enabled/started."
        log_info "Remediation: run on a systemd-based desktop, or manage manually: sudo waydroid container start & waydroid session start"
    fi

    if package_installed; then
        PKG_INSTALLED=1
    else
        PKG_INSTALLED=0
    fi

    CURRENT_IMAGE_TYPE="$(parse_waydroid_image_type)"
    CFG_EXISTS=0
    if waydroid_cfg_exists; then
        CFG_EXISTS=1
    fi

    if waydroid_initialized; then
        INITIALIZED=1
        IMAGES_READY=1
        if [[ "$CURRENT_IMAGE_TYPE" == "$SYSTEM_TYPE" ]]; then
            IMAGE_TYPE_MATCH=1
        else
            IMAGE_TYPE_MATCH=0
        fi
    else
        INITIALIZED=0
        IMAGES_READY=0
        IMAGE_TYPE_MATCH=0
    fi

    local state_pkg="not installed" state_img="not initialized" state_svc="not installed"
    if (( PKG_INSTALLED )); then
        state_pkg="installed ($(package_version))"
        state_svc="unknown"
    fi
    if (( INITIALIZED )); then
        if [[ "$CURRENT_IMAGE_TYPE" == "$SYSTEM_TYPE" ]]; then
            state_img="initialized (${CURRENT_IMAGE_TYPE})"
        else
            state_img="initialized (${CURRENT_IMAGE_TYPE}; selected ${SYSTEM_TYPE})"
        fi
    elif (( CFG_EXISTS )); then
        state_img="config present (${CURRENT_IMAGE_TYPE}), incomplete"
    fi
    if (( PKG_INSTALLED && HAS_SYSTEMD )); then
        local enabled="" active=""
        enabled="$(systemctl is-enabled "$SERVICE_NAME" 2>/dev/null || true)"
        active="$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)"
        state_svc="${enabled:-unknown}/${active:-unknown}"
        if [[ "$enabled" == "enabled" && "$active" == "active" ]]; then
            SERVICE_READY=1
        fi
    fi

    log_info "Current state: package ${state_pkg} · images ${state_img} · service ${state_svc}"
}

# ---------------------------------------------------------------------------
# Network pre-flight, repair, and launch verification
# ---------------------------------------------------------------------------

net_module_state() {
    # Echo ready | needs-load | unavailable for one kernel module.
    local mod="$1" cfg_key=""
    case "$mod" in
        nf_tables)   cfg_key="^CONFIG_NF_TABLES=" ;;
        ip_tables)   cfg_key="^CONFIG_IP_NF_FILTER=" ;;
        iptable_nat) cfg_key="^CONFIG_IP_NF_NAT=" ;;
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
    for mod in nf_tables ip_tables iptable_nat; do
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

detect_network() {
    network_modules_plan
    iptables_backend_probe
    DNSMASQ_BIN="$(command -v dnsmasq 2>/dev/null || true)"
    NET_PORT_CONFLICT=""

    local ss_out="" specific53=0 specific67=0 wildcard53=0 network_up=0
    if command -v ss >/dev/null 2>&1; then
        ss_out="$(ss -lntu 2>/dev/null || true)"
    fi
    if [[ -f /run/waydroid-lxc/network_up ]]; then
        network_up=1
    fi
    if grep -Fq '192.168.240.1:53' <<<"$ss_out"; then specific53=1; fi
    if grep -Fq '192.168.240.1:67' <<<"$ss_out"; then specific67=1; fi
    if grep -Eq '(\*:53|0\.0\.0\.0:53)([[:space:]]|$)' <<<"$ss_out"; then wildcard53=1; fi

    if (( specific53 || specific67 )); then
        if (( network_up )); then
            NET_PORT_CONFLICT="bridge ports in use by Waydroid dnsmasq"
        else
            NET_PORT_CONFLICT="192.168.240.1:53/67 already in use"
        fi
    elif (( wildcard53 )); then
        NET_PORT_CONFLICT="wildcard :53 in use (e.g. systemd-resolved/AdGuardHome)"
    fi

    local status="PASS" detail=""
    log_info "Network: iptables backend=${IPTABLES_BACKEND} · waydroid-net.sh will use ${IPTABLES_SCRIPT_BACKEND}."
    if iptables_needs_nft_switch; then
        log_warn "Network: iptables is (legacy) but /usr/sbin/iptables-nft exists; the installer can switch alternatives to nft during repair."
    fi
    if [[ "$IPTABLES_BACKEND" == "nft" && "$IPTABLES_SCRIPT_BACKEND" == "iptables-legacy" ]]; then
        log_warn "Network: default iptables is (nf_tables), but waydroid-net.sh will use iptables-legacy; on kernel 7.x that can fail with 'can't initialize iptables table'."
    fi
    if [[ -n "$DNSMASQ_BIN" ]]; then
        log_info "Network: dnsmasq found at ${DNSMASQ_BIN}."
    else
        log_warn "Network: dnsmasq binary not found (waydroid-net.sh needs it for DHCP/DNS on ${WAYDROID_BRIDGE})."
    fi
    if [[ -n "$NET_PORT_CONFLICT" ]]; then
        log_warn "Network: listener conflict suspected - ${NET_PORT_CONFLICT}."
        log_info "Network: Waydroid dnsmasq binds ${WAYDROID_BRIDGE} at 192.168.240.1:53/67; a wildcard DNS listener (systemd-resolved stub listener or AdGuardHome) can block that bind."
    fi

    if (( ${#NET_MODULES_UNAVAILABLE[@]} > 0 )); then
        status="FAIL"
        detail="unavailable: ${NET_MODULES_UNAVAILABLE[*]}"
        log_fail "Network: kernel modules unavailable: ${NET_MODULES_UNAVAILABLE[*]} (no loadable module for kernel ${KERNEL_RELEASE})."
        log_info "Remediation: install/boot a kernel with CONFIG_NF_TABLES, CONFIG_IP_NF_FILTER and CONFIG_IP_NF_NAT (Debian/Ubuntu: linux-modules-extra-\$(uname -r); Fedora: kernel-modules-extra), then reboot."
    elif (( ${#NET_MODULES_TO_LOAD[@]} > 0 )); then
        status="WARN"
        detail="load on install: ${NET_MODULES_TO_LOAD[*]} · ${IPTABLES_SCRIPT_BACKEND}"
        log_warn "Network: modules not loaded yet: ${NET_MODULES_TO_LOAD[*]}. The installer can load them with modprobe before starting the service."
    else
        detail="modules ok · ${IPTABLES_SCRIPT_BACKEND}"
    fi

    if [[ -z "$DNSMASQ_BIN" ]]; then
        if (( PKG_INSTALLED )); then
            status="FAIL"
            detail+=" · dnsmasq missing"
        elif [[ "$status" != "FAIL" ]]; then
            status="WARN"
            detail+=" · dnsmasq arrives with packages"
        fi
    fi

    if [[ -n "$NET_PORT_CONFLICT" && "$status" == "PASS" ]]; then
        status="WARN"
        detail+=" · port conflict?"
    fi

    if iptables_needs_nft_switch && [[ "$status" == "PASS" ]]; then
        status="WARN"
        detail+=" · legacy (nft switch avail)"
    fi

    set_result "Network" "$status" "$detail"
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

phase_network_repair() {
    log_step "Repairing Waydroid network prerequisites"
    iptables_backend_probe
    log_info "iptables backend: ${IPTABLES_BACKEND} · waydroid-net.sh will use ${IPTABLES_SCRIPT_BACKEND}."
    offer_nft_alternatives_switch

    if ! command -v dnsmasq >/dev/null 2>&1; then
        log_fail "dnsmasq is required by waydroid-net.sh for DHCP/DNS on ${WAYDROID_BRIDGE} but was not found."
        case "${DISTRO_FAMILY:-}" in
            debian) log_info "Remediation: sudo apt-get install -y dnsmasq-base   (or re-run after installing Waydroid/LXC)" ;;
            arch)   log_info "Remediation: sudo pacman -S dnsmasq" ;;
            fedora) log_info "Remediation: sudo dnf install -y dnsmasq" ;;
            *)      log_info "Remediation: install dnsmasq with your package manager." ;;
        esac
        exit 1
    fi
    log_ok "dnsmasq found: $(command -v dnsmasq)"

    network_modules_plan
    if (( ${#NET_MODULES_UNAVAILABLE[@]} > 0 )); then
        log_fail "Required kernel modules are unavailable: ${NET_MODULES_UNAVAILABLE[*]}."
        log_info "Remediation: sudo modprobe <module> after installing a kernel with those modules (Debian/Ubuntu: linux-modules-extra-\$(uname -r); Fedora: kernel-modules-extra), then reboot and re-run."
        exit 1
    fi

    if (( ${#NET_MODULES_TO_LOAD[@]} == 0 )) && (( ${#NET_MODULES_PERSIST[@]} == 0 )); then
        log_ok "Network kernel modules are ready."
        return 0
    fi

    if (( ${#NET_MODULES_TO_LOAD[@]} > 0 )); then
        log_info "Will load now with modprobe: ${NET_MODULES_TO_LOAD[*]}"
    fi
    if (( ${#NET_MODULES_PERSIST[@]} > 0 )); then
        log_info "Will persist at boot in ${MODULES_LOAD_CONF}: ${NET_MODULES_PERSIST[*]}"
    fi

    if ! confirm "Load Waydroid network kernel modules and persist autoload now?"; then
        if (( ${#NET_MODULES_TO_LOAD[@]} > 0 )); then
            log_fail "Network kernel modules are not loaded (${NET_MODULES_TO_LOAD[*]}); waydroid-net.sh will fail. Load them manually, for example: sudo modprobe ${NET_MODULES_TO_LOAD[0]}"
            exit 1
        fi
        log_warn "Kernel autoload changes declined; modules may not load after reboot until configured in ${MODULES_LOAD_CONF}."
        return 0
    fi

    ensure_sudo
    local mod="" state=""
    for mod in "${NET_MODULES_TO_LOAD[@]}"; do
        ensure_sudo
        if ! run_with_spinner "Loading kernel module: ${mod}" sudo modprobe "$mod"; then
            log_fail "modprobe ${mod} failed. If Secure Boot is enabled, the module may be unsigned or blocked."
            log_info "Inspect: mokutil --sb-state; sudo dmesg | tail -n 30"
            log_info "Then retry: sudo modprobe ${mod}"
            exit 1
        fi
        state="$(net_module_state "$mod")"
        if [[ "$state" != "ready" ]]; then
            log_fail "Module ${mod} is still not ready after modprobe (state: ${state})."
            exit 1
        fi
    done

    if (( ${#NET_MODULES_PERSIST[@]} > 0 )); then
        if ! persist_kernel_modules "${NET_MODULES_PERSIST[@]}"; then
            exit 1
        fi
    fi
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

LEGACY_TABLE_PATTERN="iptables.*\\(legacy\\): can't initialize iptables table"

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

box_row_wrapped() {
    # Like box_row but wraps instead of truncating: long exact commands and
    # error reasons stay complete (no ellipsis) inside the box. Words longer
    # than the box width are hard-split so they are never ellipsized either.
    local text="$1" line=""
    local inner=$(( UI_WIDTH - 4 ))
    while IFS= read -r line; do
        while (( ${#line} > inner )); do
            box_row "${line:0:inner}"
            line="${line:inner}"
        done
        box_row "$line"
    done < <(wrap_text "$text" "$inner")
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
    log_info "  1. Load modules if needed: sudo modprobe nf_tables ip_tables iptable_nat"
    log_info "  2. Ensure dnsmasq is installed and free the 192.168.240.1:53/67 ports if another DNS service conflicts."
    log_info "  3. Inspect: journalctl -u ${SERVICE_NAME} -n 50 --no-pager ; systemctl status ${SERVICE_NAME}"
    log_info "  4. Retry manually: sudo ${WAYDROID_NET_SCRIPT} stop; ${exact_cmd}"
    log_info "  5. Check packaged script/rules: grep -n iptables ${WAYDROID_NET_SCRIPT} ; sudo nft list ruleset"
    log_info "  6. Manual-network mode is opt-in only: re-run with --skip-net-check to skip this probe and verify networking yourself."
    return 1
}

session_status_text() {
    if command -v timeout >/dev/null 2>&1; then
        timeout 5 waydroid status 2>&1 || true
    else
        waydroid status 2>&1 || true
    fi
}

stop_smoke_session() {
    if (( VERIFY_STARTED_SESSION != 1 )); then
        return 0
    fi
    VERIFY_STARTED_SESSION=0
    timeout 10 waydroid session stop >/dev/null 2>&1 || true
    if [[ -n "${SMOKE_PID:-}" ]]; then
        if kill -0 "$SMOKE_PID" 2>/dev/null; then
            kill "$SMOKE_PID" >/dev/null 2>&1 || true
        fi
        wait "$SMOKE_PID" 2>/dev/null || true
        SMOKE_PID=""
    fi
    return 0
}

installer_cleanup_hook() {
    # Installed by lib/ui.sh cleanup(): stop only a smoke session we started.
    stop_smoke_session || true
}

start_smoke_session() {
    local st=""
    st="$(session_status_text)"
    if grep -Eq '^Session:[[:space:]]*RUNNING' <<<"$st"; then
        VERIFY_PREEXISTING_SESSION=1
        log_info "A Waydroid session is already running; using it for verification (it will be left running)."
        return 0
    fi

    ensure_tmp_dir || return 1
    SMOKE_LOG="${TMP_DIR}/show-full-ui.log"
    : > "$SMOKE_LOG" || true
    printf 'Launching smoke check: waydroid show-full-ui (output: %s)\n' "$SMOKE_LOG"

    if command -v timeout >/dev/null 2>&1; then
        timeout --signal=TERM 180 waydroid show-full-ui >"$SMOKE_LOG" 2>&1 &
    else
        waydroid show-full-ui >"$SMOKE_LOG" 2>&1 &
    fi
    SMOKE_PID=$!
    VERIFY_STARTED_SESSION=1

    local attempt=0
    for (( attempt = 1; attempt <= 30; attempt++ )); do
        st="$(session_status_text)"
        if grep -Eq '^Session:[[:space:]]*RUNNING' <<<"$st" \
            && grep -Eq '^Container:[[:space:]]*RUNNING' <<<"$st"; then
            printf '%s\n' "$st"
            return 0
        fi
        if ! kill -0 "$SMOKE_PID" 2>/dev/null; then
            printf 'waydroid show-full-ui exited before the session became RUNNING.\n'
            if [[ -s "$SMOKE_LOG" ]]; then
                cat "$SMOKE_LOG"
            fi
            return 1
        fi
        sleep 2
    done

    printf 'Timed out waiting for the Waydroid session to become RUNNING.\n'
    printf 'Last status:\n%s\n' "$st"
    if [[ -s "$SMOKE_LOG" ]]; then
        printf 'show-full-ui output:\n'
        cat "$SMOKE_LOG"
    fi
    return 1
}

query_android_id() {
    CERT_ANDROID_ID=""
    local attempt=1 out="" line="" candidate="" found=""
    for (( attempt = 1; attempt <= 2; attempt++ )); do
        out="$(timeout 15 waydroid shell -- sh -c "sqlite3 /data/data/*/*/gservices.db 'select * from main where name = \"android_id\";'" 2>&1 || true)"
        printf 'Attempt %d output: %s\n' "$attempt" "${out:-<empty>}"
        while IFS= read -r line; do
            candidate="${line##*|}"
            candidate="$(printf '%s' "$candidate" | tr -d ' \t\r\"' || true)"
            if [[ "$candidate" =~ ^[0-9a-fA-F]{16}$ ]]; then
                found="$candidate"
                break
            fi
        done <<<"$out"
        if [[ -z "$found" ]]; then
            found="$(printf '%s' "$out" | grep -oE '[0-9a-fA-F]{16}' | head -n 1 || true)"
        fi
        if [[ "$found" =~ ^[0-9a-fA-F]{16}$ ]]; then
            CERT_ANDROID_ID="$found"
            CERT_STATUS="ok"
            return 0
        fi
        if (( attempt == 1 )); then
            sleep 2
        fi
    done
    CERT_STATUS="unavailable"
    return 1
}

print_verify_failed_summary() {
    local stage="${1:-verification}"
    # Leave the alternate screen first so this diagnostics box stays in scrollback.
    if declare -F ui_leave_alt_screen >/dev/null 2>&1; then ui_leave_alt_screen; fi
    printf '\n'
    box_top "Verification Failed" "v${SCRIPT_VERSION}"
    box_status_row "✖" "$C_RED" "Stopped at: ${stage}."
    box_divider
    box_row "Installation is NOT marked complete."
    if [[ -n "${NET_FAILURE_REASON:-}" ]]; then
        box_divider
        box_row "Root cause (exact):"
        box_row_wrapped "${NET_FAILURE_REASON}"
    fi
    box_divider
    box_row "Exact failing command:"
    box_row_wrapped "sudo ${WAYDROID_NET_SCRIPT} start"
    box_row "Exact diagnostics:"
    box_row_wrapped "journalctl -u ${SERVICE_NAME} -n 50 --no-pager"
    box_row_wrapped "sudo ${WAYDROID_NET_SCRIPT} stop"
    box_row_wrapped "sudo ${WAYDROID_NET_SCRIPT} start"
    box_row_wrapped "systemctl status ${SERVICE_NAME}"
    if [[ "${NET_FAILURE_KIND:-}" == "legacy-table" ]]; then
        box_row "Check packaged script version:"
        box_row_wrapped "grep -n iptables ${WAYDROID_NET_SCRIPT}"
        box_row_wrapped "sudo nft list ruleset"
        box_row_wrapped "Note: default iptables may be nft while waydroid-net.sh uses iptables-legacy."
        box_row_wrapped "NFT drop-in: ${NFT_DROPIN_PATH} (Environment=LXC_USE_NFT=true)"
        box_row_wrapped "sudo systemctl daemon-reload && sudo systemctl restart ${SERVICE_NAME}"
        if nft_dropin_is_set; then
            local nline=""
            box_row "Drop-in already set, but packaged script overrides it:"
            while IFS= read -r nline; do
                [[ -n "$nline" ]] && box_row_wrapped "$nline"
            done < <(grep -nE 'LXC_USE_NFT|iptables-legacy' "$WAYDROID_NET_SCRIPT" 2>/dev/null || true)
        fi
    fi
    box_row "Fix the issue above, then re-run:"
    box_row_wrapped "./scripts/${SCRIPT_NAME}"
    if (( ! SKIP_NET_CHECK )); then
        box_row_wrapped "Manual-network opt-in only: re-run with --skip-net-check to skip the probe and verify networking yourself."
    fi
    box_bottom
}

phase_verify_launch() {
    if (( SKIP_INIT )); then
        log_warn "Launch verification deferred (--skip-init): images are not initialized yet."
        CERT_STATUS="deferred"
        return 0
    fi
    if (( ! IMAGES_READY )); then
        log_warn "Launch verification deferred: Waydroid images are not ready."
        CERT_STATUS="deferred"
        return 0
    fi
    if (( ! IMAGE_TYPE_MATCH )); then
        log_warn "Launch verification deferred: existing ${CURRENT_IMAGE_TYPE} image kept; ${SYSTEM_TYPE} is not installed."
        CERT_STATUS="deferred"
        return 0
    fi
    if (( ! HAS_SYSTEMD )) || ! service_is_active; then
        log_warn "Launch verification deferred: ${SERVICE_NAME} is not active (enable it, then launch Waydroid to verify)."
        CERT_STATUS="deferred"
        return 0
    fi
    if (( ! WAYLAND_OK )); then
        log_warn "Launch verification deferred: no live Wayland session socket (XDG_SESSION_TYPE=${XDG_SESSION_TYPE:-unset})."
        log_info "Start Waydroid from a Wayland desktop session (or nested Weston on X11) with: waydroid show-full-ui"
        CERT_STATUS="deferred"
        return 0
    fi
    if ! command -v waydroid >/dev/null 2>&1; then
        log_warn "Launch verification deferred: waydroid binary not found."
        CERT_STATUS="deferred"
        return 0
    fi

    if (( SKIP_NET_CHECK )); then
        log_warn "EXPLICIT OPT-IN: --skip-net-check was passed by the user; skipping the waydroid-net.sh network probe. Networking will NOT be verified by this installer."
        log_info "Verify networking manually: sudo ${WAYDROID_NET_SCRIPT} start ; sudo nft list ruleset ; journalctl -u ${SERVICE_NAME} -n 50 --no-pager"
        NETWORK_READY=0
    else
        ensure_sudo
        if ! probe_waydroid_network; then
            print_verify_failed_summary "network probe (waydroid-net.sh start)"
            exit 1
        fi
    fi

    if ! run_with_spinner "Smoke-launching Waydroid UI (waydroid show-full-ui)" start_smoke_session; then
        stop_smoke_session || true
        print_verify_failed_summary "UI smoke launch (waydroid show-full-ui)"
        exit 1
    fi

    local st=""
    st="$(session_status_text)"
    if ! grep -Eq '^Session:[[:space:]]*RUNNING' <<<"$st"; then
        stop_smoke_session || true
        log_fail "waydroid status did not report a RUNNING session after show-full-ui:"
        printf '%s\n' "$st" >&2
        print_verify_failed_summary "session status check"
        exit 1
    fi
    VERIFY_READY=1
    log_ok "Launch smoke check passed: waydroid status reports a RUNNING session."

    if [[ "$SYSTEM_TYPE" == "GAPPS" ]]; then
        if ! run_with_spinner "Querying Google Services Framework android_id" query_android_id; then
            log_warn "Automatic android_id query failed (sqlite3 or gservices.db may not be ready yet); use the manual command in the summary below."
        fi
    fi

    if (( VERIFY_STARTED_SESSION )); then
        stop_smoke_session || true
        log_info "Smoke-test session stopped (temporary test state cleaned up); launch Waydroid anytime with: waydroid show-full-ui"
    elif (( VERIFY_PREEXISTING_SESSION )); then
        log_info "Pre-existing Waydroid session left running."
    fi
    log_ok "Verification passed: service active, network up, UI session reachable."
}

# ---------------------------------------------------------------------------
# Plan (check-only)
# ---------------------------------------------------------------------------

kernel_setup_plan() {
    MODULES_TO_LOAD=()
    MODULES_TO_AUTOLOAD=()

    if [[ "$BINDER_STATE" == "needs-load" ]]; then
        MODULES_TO_LOAD+=("binder_linux")
    fi
    if [[ "$ASHMEM_STATE" == "needs-load" ]]; then
        MODULES_TO_LOAD+=("ashmem_linux")
    fi

    # Autoload the module at boot if it exists as a loadable module and no
    # modules-load.d file already lists it.
    if module_available binder_linux && ! module_autoload_configured binder_linux; then
        MODULES_TO_AUTOLOAD+=("binder_linux")
    fi
    if (( MEMFD_READY == 0 )) && (( ASHMEM_MODULE_AVAILABLE == 1 )) \
        && ! module_autoload_configured ashmem_linux; then
        MODULES_TO_AUTOLOAD+=("ashmem_linux")
    fi
}

plan_line() {
    local label="$1" text="$2"
    local label_fmt="" line="" first=1 indent=""
    printf -v indent '%*s' 14 ''
    printf -v label_fmt '%-9s' "$label"
    while IFS= read -r line; do
        if (( first )); then
            printf '  %s•%s %s%s%s %s\n' "$C_CYAN" "$C_RESET" "$C_BOLD" "$label_fmt" "$C_RESET" "$line"
            first=0
        else
            printf '%s%s\n' "$indent" "$line"
        fi
    done < <(wrap_text "$text" 64)
}

print_plan() {
    local pkg_text=""
    if (( PKG_INSTALLED )); then
        pkg_text="Waydroid already installed ($(package_version)); package step will be skipped."
    else
        case "${PKG_MANAGER:-}" in
            apt)
                pkg_text="sudo apt-get update && sudo apt-get install -y waydroid (distribution repository)"
                ;;
            apt-repo)
                pkg_text="add signed official Waydroid APT repo (${APT_CODENAME}) and install ca-certificates, curl, then waydroid"
                ;;
            pacman)
                pkg_text="sudo pacman -Syu --needed --noconfirm waydroid (full upgrade + install)"
                ;;
            dnf)
                pkg_text="sudo dnf install -y waydroid"
                ;;
            *)
                pkg_text="no supported package manager method detected"
                ;;
        esac
    fi
    plan_line "Packages" "$pkg_text"

    kernel_setup_plan
    local kernel_text=""
    if (( ${#MODULES_TO_LOAD[@]} == 0 && ${#MODULES_TO_AUTOLOAD[@]} == 0 )); then
        kernel_text="no module loading or autoload changes needed"
    else
        if (( ${#MODULES_TO_LOAD[@]} > 0 )); then
            kernel_text="load now with modprobe: ${MODULES_TO_LOAD[*]}"
        fi
        if (( ${#MODULES_TO_AUTOLOAD[@]} > 0 )); then
            if [[ -n "$kernel_text" ]]; then kernel_text+="; "; fi
            kernel_text+="write ${MODULES_LOAD_CONF} with: ${MODULES_TO_AUTOLOAD[*]}"
        fi
    fi
    plan_line "Kernel" "$kernel_text"

    local image_text=""
    local plan_type=""
    local plan_cfg_exists=0
    plan_type="$(parse_waydroid_image_type)"
    if waydroid_cfg_exists; then
        plan_cfg_exists=1
    fi

    if (( SKIP_INIT )); then
        image_text="skipped (--skip-init); selected image: ${SYSTEM_TYPE}"
    elif (( FORCE_REINIT )); then
        image_text="force re-initialize with sudo waydroid init -s ${SYSTEM_TYPE} -f (stops ${SERVICE_NAME}; may reset app data)"
    elif (( plan_cfg_exists )) && [[ "$plan_type" != "$SYSTEM_TYPE" ]]; then
        if [[ "$plan_type" == "VANILLA" && "$SYSTEM_TYPE" == "GAPPS" ]]; then
            image_text="existing VANILLA detected: prompt to stop ${SERVICE_NAME} and run sudo waydroid init -s GAPPS -f (may reset app data)"
        else
            image_text="existing ${plan_type} detected: prompt to stop ${SERVICE_NAME} and run sudo waydroid init -s ${SYSTEM_TYPE} -f (may reset app data)"
        fi
    elif waydroid_initialized && [[ "$plan_type" == "$SYSTEM_TYPE" ]]; then
        image_text="already initialized (${SYSTEM_TYPE}); download will be skipped"
    else
        if [[ "$SYSTEM_TYPE" == "GAPPS" ]]; then
            image_text="sudo waydroid init -s GAPPS - official image with Google Apps / Play Store (~1+ GB; fetched by Waydroid, not bundled)"
        else
            image_text="sudo waydroid init -s VANILLA - official minimal Android image (~1+ GB; no Google Apps)"
        fi
    fi
    plan_line "Images" "$image_text"

    local service_text=""
    if (( PKG_INSTALLED && HAS_SYSTEMD )) && service_is_enabled && service_is_active; then
        service_text="${SERVICE_NAME} is already enabled and active"
    else
        service_text="sudo systemctl enable --now ${SERVICE_NAME} (package scripts may also start it)"
    fi
    plan_line "Service" "$service_text"

    network_modules_plan
    local network_text=""
    if (( ${#NET_MODULES_UNAVAILABLE[@]} > 0 )); then
        network_text="FAIL: kernel modules unavailable: ${NET_MODULES_UNAVAILABLE[*]} (install a kernel with nf_tables/ip_tables/iptable_nat)"
    elif (( ${#NET_MODULES_TO_LOAD[@]} > 0 )); then
        network_text="load with modprobe: ${NET_MODULES_TO_LOAD[*]}; persist in ${MODULES_LOAD_CONF}; probe waydroid-net.sh"
    elif [[ -z "${DNSMASQ_BIN:-}" ]]; then
        network_text="dnsmasq missing (installed with Waydroid/LXC packages); probe waydroid-net.sh"
    else
        network_text="nf_tables/ip_tables/iptable_nat ready; dnsmasq present; probe waydroid-net.sh start"
    fi
    if [[ -n "${NET_PORT_CONFLICT:-}" ]]; then
        network_text+="; port note: ${NET_PORT_CONFLICT}"
    fi
    iptables_backend_probe
    if iptables_needs_nft_switch; then
        network_text+="; offer nft alternatives switch (iptables/ip6tables)"
    fi
    plan_line "Network" "$network_text"

    local verify_text=""
    if (( SKIP_NET_CHECK )); then
        verify_text="network probe SKIPPED via explicit --skip-net-check opt-in (manual verification required), smoke-launch waydroid show-full-ui until RUNNING"
    elif (( SKIP_INIT )); then
        verify_text="deferred (--skip-init)"
    elif [[ "$SYSTEM_TYPE" == "GAPPS" ]]; then
        verify_text="probe waydroid-net.sh start (stop -> start retry on failure), smoke-launch waydroid show-full-ui until RUNNING, query android_id for Play certification"
    else
        verify_text="probe waydroid-net.sh start (stop -> start retry on failure), smoke-launch waydroid show-full-ui until RUNNING"
    fi
    plan_line "Verify" "$verify_text"

    printf '\n  %sEvery privileged phase asks for confirmation unless --yes is given.%s\n' "$C_DIM" "$C_RESET"
}

# ---------------------------------------------------------------------------
# Install phases
# ---------------------------------------------------------------------------

configure_waydroid_apt_repo() {
    # Designed to run inside run_with_spinner: all output is captured and
    # printed only if setup fails. Returns non-zero on failure.
    if ! ensure_tmp_dir; then
        log_fail "Could not create a temporary directory."
        return 1
    fi
    local key_tmp="${TMP_DIR}/waydroid.gpg.$$"
    local repo_line="deb [arch=${DPKG_ARCH} signed-by=${WAYDROID_REPO_KEYRING}] ${WAYDROID_REPO_BASE}/ ${APT_CODENAME} main"
    local fpr=""

    if ! curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --retry-delay 2 \
        --connect-timeout 15 "$WAYDROID_REPO_KEY_URL" -o "$key_tmp"; then
        log_fail "Failed to download the Waydroid repository signing key from ${WAYDROID_REPO_KEY_URL}"
        return 1
    fi

    if command -v gpg >/dev/null 2>&1; then
        fpr="$(gpg --show-keys --with-colons "$key_tmp" 2>/dev/null \
            | awk -F: '$1 == "fpr" && !seen {print $10; seen=1}' || true)"
        if [[ "$fpr" != "$WAYDROID_REPO_KEY_FPR" ]]; then
            log_fail "Unexpected Waydroid signing key fingerprint: '${fpr:-<none>}' (expected ${WAYDROID_REPO_KEY_FPR}). Refusing to add the repository."
            return 1
        fi
        log_ok "Verified Waydroid repository key fingerprint: ${fpr}"
    else
        log_warn "gpg is not installed; skipping local key fingerprint check (APT still verifies repository signatures)."
    fi

    if ! sudo install -d -m 0755 /etc/apt/keyrings; then
        log_fail "Failed to create /etc/apt/keyrings."
        return 1
    fi
    if [[ -f "$WAYDROID_REPO_KEYRING" ]] && cmp -s "$key_tmp" "$WAYDROID_REPO_KEYRING"; then
        log_ok "Signing key already up to date: ${WAYDROID_REPO_KEYRING}"
    else
        if ! sudo install -m 0644 "$key_tmp" "$WAYDROID_REPO_KEYRING"; then
            log_fail "Failed to install signing key at ${WAYDROID_REPO_KEYRING}."
            return 1
        fi
        log_ok "Installed signing key: ${WAYDROID_REPO_KEYRING}"
    fi

    if [[ -f "$WAYDROID_REPO_LIST" ]] \
        && [[ "$(cat "$WAYDROID_REPO_LIST" 2>/dev/null || true)" == "$repo_line" ]]; then
        log_ok "Waydroid APT source already configured: ${WAYDROID_REPO_LIST}"
    else
        if [[ -f "$WAYDROID_REPO_LIST" ]]; then
            local backup="${WAYDROID_REPO_LIST}.bak.$(date +%Y%m%d-%H%M%S)"
            if ! sudo cp -a "$WAYDROID_REPO_LIST" "$backup"; then
                log_fail "Failed to back up existing ${WAYDROID_REPO_LIST}."
                return 1
            fi
            log_warn "Existing ${WAYDROID_REPO_LIST} backed up to ${backup}"
        fi
        if ! printf '%s\n' "$repo_line" | sudo tee "$WAYDROID_REPO_LIST" >/dev/null; then
            log_fail "Failed to write ${WAYDROID_REPO_LIST}."
            return 1
        fi
        sudo chmod 0644 "$WAYDROID_REPO_LIST" || true
        log_ok "Configured Waydroid APT source: ${WAYDROID_REPO_LIST}"
    fi

    rm -f -- "$key_tmp" 2>/dev/null || true
    return 0
}

phase_packages() {
    if (( PKG_INSTALLED )); then
        log_ok "Waydroid package is already installed ($(package_version)); skipping package installation."
        return 0
    fi

    local candidate=""

    case "${PKG_MANAGER:-}" in
        apt)
            log_info "Method: distribution APT repository."
            log_info "Note: the package's post-install script may enable/start ${SERVICE_NAME}."
            if ! confirm "Modify system packages now (apt-get update and install waydroid)?"; then
                log_warn "Declined. Exiting without making changes."
                exit 0
            fi
            ensure_sudo
            if ! run_with_spinner "Refreshing APT package lists" sudo apt-get update; then
                log_fail "apt-get update failed. Fix the repository/network error above and re-run."
                exit 1
            fi
            ensure_sudo
            if ! run_with_spinner "Installing Waydroid (apt)" \
                sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y waydroid; then
                log_fail "apt-get failed to install waydroid."
                exit 1
            fi
            ;;
        apt-repo)
            log_info "Method: official Waydroid APT repository for '${APT_CODENAME}'."
            log_info "Will configure key ${WAYDROID_REPO_KEYRING} (fingerprint verified) and source ${WAYDROID_REPO_LIST}."
            log_info "Note: the package's post-install script may enable/start ${SERVICE_NAME}."
            if ! confirm "Add the official Waydroid APT repository and install waydroid now?"; then
                log_warn "Declined. Exiting without making changes."
                exit 0
            fi
            ensure_sudo
            if ! run_with_spinner "Refreshing APT package lists" sudo apt-get update; then
                log_fail "apt-get update failed. Fix the repository/network error above and re-run."
                exit 1
            fi
            ensure_sudo
            if ! run_with_spinner "Installing prerequisites (ca-certificates, curl)" \
                sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates curl; then
                log_fail "Failed to install ca-certificates/curl prerequisites."
                exit 1
            fi
            ensure_sudo
            if ! run_with_spinner "Configuring official Waydroid APT repository (${APT_CODENAME})" \
                configure_waydroid_apt_repo; then
                log_fail "Could not configure the official Waydroid APT repository."
                log_info "Check network access to ${WAYDROID_REPO_BASE} and the error output above."
                exit 1
            fi
            ensure_sudo
            if ! run_with_spinner "Refreshing APT package lists (Waydroid repository)" sudo apt-get update; then
                log_fail "apt-get update failed after adding the official Waydroid repository."
                exit 1
            fi
            candidate="$(apt-cache policy waydroid 2>/dev/null \
                | awk '/Candidate:/ && !seen {print $2; seen=1}' || true)"
            if [[ -z "$candidate" || "$candidate" == "(none)" ]]; then
                log_fail "Waydroid is not available from APT after adding the official repository."
                log_info "Check network access to ${WAYDROID_REPO_BASE} and inspect: apt-cache policy waydroid"
                exit 1
            fi
            ensure_sudo
            if ! run_with_spinner "Installing Waydroid (${candidate})" \
                sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y waydroid; then
                log_fail "apt-get failed to install waydroid."
                exit 1
            fi
            ;;
        pacman)
            log_info "Method: Arch/Manjaro official repositories (pacman)."
            log_info "Note: -Syu performs a full system upgrade, as required by Arch's rolling-release policy."
            log_info "Note: package scripts may enable/start ${SERVICE_NAME}."
            if ! confirm "Run pacman -Syu and install waydroid now?"; then
                log_warn "Declined. Exiting without making changes."
                exit 0
            fi
            ensure_sudo
            if ! run_with_spinner "Upgrading system and installing Waydroid (pacman)" \
                sudo pacman -Syu --needed --noconfirm waydroid; then
                log_fail "pacman failed to install waydroid."
                exit 1
            fi
            ;;
        dnf)
            log_info "Method: Fedora Workstation official repositories (dnf)."
            log_info "Note: package scripts may enable/start ${SERVICE_NAME}."
            if ! confirm "Install waydroid with dnf now?"; then
                log_warn "Declined. Exiting without making changes."
                exit 0
            fi
            ensure_sudo
            if ! run_with_spinner "Installing Waydroid (dnf)" sudo dnf install -y waydroid; then
                log_fail "dnf failed to install waydroid."
                exit 1
            fi
            ;;
        *)
            log_fail "No supported package manager method is available."
            exit 1
            ;;
    esac

    if ! package_installed; then
        log_fail "The package command finished, but waydroid is not registered as installed."
        exit 1
    fi
    PKG_INSTALLED=1
    log_ok "Waydroid installed: $(package_version)"
}

phase_kernel_config() {
    kernel_setup_plan
    if (( ${#MODULES_TO_LOAD[@]} == 0 && ${#MODULES_TO_AUTOLOAD[@]} == 0 )); then
        log_ok "Kernel modules: binder support is active and autoload is already configured or built in."
        return 0
    fi

    if (( ${#MODULES_TO_LOAD[@]} > 0 )); then
        log_info "Will load now with modprobe: ${MODULES_TO_LOAD[*]}"
    fi
    if (( ${#MODULES_TO_AUTOLOAD[@]} > 0 )); then
        log_info "Will write ${MODULES_LOAD_CONF} to autoload at boot: ${MODULES_TO_AUTOLOAD[*]}"
    fi

    if ! confirm "Apply kernel module configuration (modprobe and/or ${MODULES_LOAD_CONF})?"; then
        log_warn "Kernel module configuration declined."
        if [[ "$BINDER_STATE" == "needs-load" || "$ASHMEM_STATE" == "needs-load" ]]; then
            log_fail "Required kernel support is not active; Waydroid cannot run until you load it manually (for example: sudo modprobe binder_linux) or re-run this script."
            exit 1
        fi
        if (( ${#MODULES_TO_AUTOLOAD[@]} > 0 )); then
            log_info "Waydroid can still work now, but the module may not load automatically after reboot until configured."
        fi
        return 0
    fi

    ensure_sudo

    local mod=""
    for mod in "${MODULES_TO_LOAD[@]}"; do
        ensure_sudo
        if ! run_with_spinner "Loading kernel module: ${mod}" sudo modprobe "$mod"; then
            log_fail "modprobe ${mod} failed. If Secure Boot is enabled, the module may be unsigned or blocked."
            log_info "Inspect: mokutil --sb-state; sudo dmesg | tail -n 30"
            log_info "Then retry: sudo modprobe ${mod}"
            exit 1
        fi
    done

    if [[ "$BINDER_STATE" == "needs-load" ]]; then
        if ! grep -qw binder /proc/filesystems 2>/dev/null; then
            log_fail "binder_linux was loaded, but 'binder' is still missing from /proc/filesystems."
            exit 1
        fi
        BINDER_STATE="ready"
        log_ok "binderfs is now available."
    fi
    if [[ "$ASHMEM_STATE" == "needs-load" ]]; then
        if [[ ! -e /dev/ashmem ]] && ! module_loaded ashmem_linux; then
            log_fail "ashmem_linux was loaded, but /dev/ashmem is still missing."
            exit 1
        fi
        ASHMEM_STATE="ready"
        log_ok "ashmem_linux is now available."
    fi

    if (( ${#MODULES_TO_AUTOLOAD[@]} > 0 )); then
        local desired="# Added by install-waydroid.sh - load Android kernel modules for Waydroid"
        local backup=""
        for mod in "${MODULES_TO_AUTOLOAD[@]}"; do
            desired+=$'\n'"${mod}"
        done
        desired+=$'\n'

        if [[ -f "$MODULES_LOAD_CONF" ]]; then
            backup="${MODULES_LOAD_CONF}.bak.$(date +%Y%m%d-%H%M%S)"
            if ! sudo cp -a "$MODULES_LOAD_CONF" "$backup"; then
                log_fail "Failed to back up existing ${MODULES_LOAD_CONF}."
                exit 1
            fi
            log_warn "Existing ${MODULES_LOAD_CONF} backed up to ${backup}"
        fi
        if ! printf '%s' "$desired" | sudo tee "$MODULES_LOAD_CONF" >/dev/null; then
            log_fail "Failed to write ${MODULES_LOAD_CONF}."
            exit 1
        fi
        sudo chmod 0644 "$MODULES_LOAD_CONF" || true
        log_ok "Wrote ${MODULES_LOAD_CONF} (${MODULES_TO_AUTOLOAD[*]})."
    fi
}

phase_init() {
    if (( SKIP_INIT )); then
        log_info "Skipping Waydroid image initialization (--skip-init); selected image: ${SYSTEM_TYPE}."
        return 0
    fi
    if ! command -v waydroid >/dev/null 2>&1; then
        log_warn "Waydroid binary not found; skipping image initialization."
        return 0
    fi

    local cfg="/var/lib/waydroid/waydroid.cfg"
    local cfg_exists=0 current_type="NONE" need_force=0
    if [[ -f "$cfg" ]]; then
        cfg_exists=1
    fi
    current_type="$(parse_waydroid_image_type "$cfg")"
    CURRENT_IMAGE_TYPE="$current_type"

    # Already initialized with the selected image and no forced reinit requested.
    if (( cfg_exists && ! FORCE_REINIT )) \
        && [[ "$current_type" == "$SYSTEM_TYPE" ]] && waydroid_initialized; then
        IMAGES_READY=1
        INITIALIZED=1
        IMAGE_TYPE_MATCH=1
        log_ok "Waydroid images are already initialized (${SYSTEM_TYPE}); skipping download."
        return 0
    fi

    # Decide whether a destructive (-f) re-initialization is needed.
    if (( FORCE_REINIT )); then
        need_force=1
        if (( cfg_exists )); then
            log_warn "--force-reinit requested: replacing existing Waydroid image (${current_type}) with ${SYSTEM_TYPE}; Android app data and settings may be reset."
        fi
    elif (( cfg_exists )) && [[ "$current_type" != "$SYSTEM_TYPE" ]]; then
        if [[ "$current_type" == "VANILLA" && "$SYSTEM_TYPE" == "GAPPS" ]]; then
            log_warn "Existing Waydroid installation is configured as VANILLA (no Google Apps)."
        else
            log_warn "Existing Waydroid installation is configured as ${current_type}, but the selected image is ${SYSTEM_TYPE}."
        fi
        log_warn "Switching images stops ${SERVICE_NAME}, runs 'sudo waydroid init -s ${SYSTEM_TYPE} -f', and may reset Android app data, installed apps, and settings."
        if ! confirm "Re-initialize Waydroid with ${SYSTEM_TYPE} now? Existing app data may be reset."; then
            log_warn "Re-initialization declined; keeping the existing ${current_type} image."
            if waydroid_initialized; then
                IMAGES_READY=1
                INITIALIZED=1
            else
                IMAGES_READY=0
                INITIALIZED=0
            fi
            IMAGE_TYPE_MATCH=0
            CURRENT_IMAGE_TYPE="$current_type"
            return 0
        fi
        need_force=1
    fi

    if (( need_force )); then
        log_warn "Re-initializing Waydroid with ${SYSTEM_TYPE} (-f). Existing Android app data and settings may be reset."
        if (( HAS_SYSTEMD )); then
            ensure_sudo
            if ! run_with_spinner "Stopping ${SERVICE_NAME} before re-initialization" \
                sudo systemctl stop "$SERVICE_NAME"; then
                log_fail "Could not stop ${SERVICE_NAME}; refusing to force re-initialize while the container may still be running."
                exit 1
            fi
            if service_is_active; then
                log_fail "${SERVICE_NAME} is still active after stopping; aborting forced re-initialization."
                exit 1
            fi
            log_ok "${SERVICE_NAME} stopped."
        fi
        ensure_sudo
        if ! run_with_spinner "Re-initializing Waydroid images (${SYSTEM_TYPE}, force)" \
            sudo waydroid init -s "$SYSTEM_TYPE" -f; then
            log_fail "waydroid init -s ${SYSTEM_TYPE} -f failed. Check network access to ota.waydro.id and SourceForge, then retry."
            log_info "Inspect logs with: waydroid log"
            exit 1
        fi
    else
        log_info "Selected image: ${SYSTEM_TYPE}."
        if [[ "$SYSTEM_TYPE" == "GAPPS" ]]; then
            log_info "The official GAPPS image (Google Apps / Play Store) is fetched directly by Waydroid's 'waydroid init -s GAPPS' (~1+ GB). No Google binaries are bundled by this script."
        else
            log_info "The official VANILLA image (minimal Android, no Google Apps) is fetched directly by Waydroid's 'waydroid init -s VANILLA' (~1+ GB)."
        fi
        log_info "Command: sudo waydroid init -s ${SYSTEM_TYPE}"
        if ! confirm "Download official Waydroid ${SYSTEM_TYPE} images (~1+ GB) and initialize now?"; then
            log_warn "Image initialization declined. Run later: sudo waydroid init -s ${SYSTEM_TYPE}"
            return 0
        fi

        ensure_sudo
        if ! run_with_spinner "Downloading & initializing Waydroid images (${SYSTEM_TYPE})" \
            sudo waydroid init -s "$SYSTEM_TYPE"; then
            log_fail "waydroid init -s ${SYSTEM_TYPE} failed. Check network access to ota.waydro.id and SourceForge, then retry."
            log_info "Inspect logs with: waydroid log"
            exit 1
        fi
    fi

    if ! waydroid_initialized; then
        log_fail "waydroid init finished, but expected configuration/images are incomplete under /var/lib/waydroid."
        exit 1
    fi
    local verified_type=""
    verified_type="$(parse_waydroid_image_type "$cfg")"
    if [[ "$verified_type" == "$SYSTEM_TYPE" ]]; then
        log_ok "Verified waydroid.cfg image type: ${verified_type}."
    else
        log_warn "waydroid.cfg reports image type '${verified_type}' instead of '${SYSTEM_TYPE}'."
    fi
    IMAGES_READY=1
    INITIALIZED=1
    IMAGE_TYPE_MATCH=1
    CURRENT_IMAGE_TYPE="$SYSTEM_TYPE"
    log_ok "Waydroid images initialized (${SYSTEM_TYPE})."
}

phase_service() {
    if (( ! HAS_SYSTEMD )); then
        log_warn "Skipping ${SERVICE_NAME}: systemd is not available."
        return 0
    fi
    if ! command -v waydroid >/dev/null 2>&1; then
        log_warn "Waydroid binary not found; skipping ${SERVICE_NAME} setup."
        return 0
    fi
    if service_is_enabled && service_is_active; then
        SERVICE_READY=1
        log_ok "${SERVICE_NAME} is already enabled and active."
        return 0
    fi

    if ! confirm "Enable and start ${SERVICE_NAME} now?"; then
        log_warn "Service setup declined. Run later: sudo systemctl enable --now ${SERVICE_NAME}"
        return 0
    fi

    ensure_sudo
    if ! run_with_spinner "Enabling and starting ${SERVICE_NAME}" \
        sudo systemctl enable --now "$SERVICE_NAME"; then
        log_fail "Failed to enable/start ${SERVICE_NAME}."
        log_info "Inspect: systemctl status ${SERVICE_NAME}; journalctl -u ${SERVICE_NAME} -n 50"
        exit 1
    fi
    if ! service_is_active; then
        log_fail "${SERVICE_NAME} is not active after starting."
        log_info "Inspect: systemctl status ${SERVICE_NAME}; journalctl -u ${SERVICE_NAME} -n 50"
        exit 1
    fi
    SERVICE_READY=1
    log_ok "${SERVICE_NAME} is enabled and active."
}

# ---------------------------------------------------------------------------
# Final / check-only reports
# ---------------------------------------------------------------------------

print_blocked_summary() {
    box_top "Installation Blocked" "v${SCRIPT_VERSION}"
    box_status_row "✖" "$C_RED" "${FAILURES} blocking pre-flight check(s) failed (${WARNINGS} warning(s))."
    box_divider
    box_row "No changes were made."
    box_row "Fix the issues printed above, then re-run:"
    box_row "    ./scripts/${SCRIPT_NAME} --check-only"
    box_bottom
}

print_gapps_certification() {
    # $1 = "final" (after installation) or "check-only"; uses CERT_* when known.
    local context="${1:-final}"
    printf '\n  %sGoogle Play certification (required for Play Store with GAPPS):%s\n' "$C_BOLD" "$C_RESET"
    if [[ "$context" == "final" && "${CERT_STATUS:-}" == "ok" && -n "${CERT_ANDROID_ID:-}" ]]; then
        printf '  %sAndroid ID:%s %s%s%s\n' "$C_BOLD" "$C_RESET" "$C_CYAN" "$CERT_ANDROID_ID" "$C_RESET"
        printf '  Register it with Google (manual step; nothing is submitted automatically):\n'
        printf '    1. Open %s%s%s\n' "$C_CYAN" "$GAPPS_CERT_URL" "$C_RESET"
        printf '    2. Sign in, enter the Android ID above, and submit the registration.\n'
        printf '    3. Restart the session:  waydroid session stop\n'
        printf '    4. Relaunch and re-verify:  waydroid show-full-ui  (then open the Play Store)\n'
        printf '  Manual fallback command:\n'
        printf '    %s\n' "$PLAY_CERT_CMD"
        return 0
    fi

    if [[ "$context" == "check-only" ]]; then
        printf '  After installing GAPPS and starting Waydroid, get your Android ID:\n'
    elif (( IMAGES_READY && IMAGE_TYPE_MATCH )); then
        if [[ "${CERT_STATUS:-}" == "unavailable" ]]; then
            printf '  Automatic query failed (sqlite3 or gservices.db may not be ready yet). Run this manually once Waydroid has fully booted:\n'
        else
            printf '  With Waydroid running, get your Android ID:\n'
        fi
    else
        printf '  Once GAPPS is initialized and Waydroid is running, get your Android ID:\n'
    fi
    printf '    %s\n' "$PLAY_CERT_CMD"
    printf '  Register it with Google (manual step; nothing is submitted automatically):\n'
    printf '    1. Open %s%s%s\n' "$C_CYAN" "$GAPPS_CERT_URL" "$C_RESET"
    printf '    2. Sign in, enter the returned Android ID, and submit the registration.\n'
    printf '    3. Restart the session:  waydroid session stop\n'
    printf '    4. Relaunch and re-verify:  waydroid show-full-ui  (then open the Play Store)\n'
    printf '  The Play Store will not work reliably until this device ID is registered.\n'
}

print_check_only_summary() {
    printf '\n'
    box_top "Check-only Summary" "v${SCRIPT_VERSION}"
    if (( FAILURES == 0 )); then
        box_status_row "✔" "$C_GREEN" "Compatible: all blocking checks passed (${WARNINGS} warning(s))."
        box_divider
        box_row "No changes were made."
        box_row "Install with:  ./scripts/${SCRIPT_NAME}"
        box_row "Every privileged step asks for confirmation."
        box_row "Pass --yes to auto-confirm all prompts."
    else
        box_status_row "✖" "$C_RED" "Not compatible: ${FAILURES} blocking check(s) failed (${WARNINGS} warning(s))."
        box_divider
        box_row "No changes were made."
        box_row "Fix the issues printed above, then re-run:"
        box_row "    ./scripts/${SCRIPT_NAME} --check-only"
    fi
    if [[ "$SYSTEM_TYPE" == "GAPPS" ]]; then
        box_row "Selected image: GAPPS (Google Apps / Play Store)"
    else
        box_row "Selected image: VANILLA (minimal Android)"
    fi
    box_bottom

    if [[ "$SYSTEM_TYPE" == "GAPPS" ]]; then
        print_gapps_certification "check-only"
    fi
}

print_final_summary() {
    printf '\n'
    box_top "Installation Summary" "v${SCRIPT_VERSION}"

    if package_installed; then
        box_status_row "✔" "$C_GREEN" "Package   waydroid $(package_version)"
    else
        box_status_row "!" "$C_YELLOW" "Package   not installed"
    fi

    if (( IMAGES_READY )); then
        if (( IMAGE_TYPE_MATCH )); then
            box_status_row "✔" "$C_GREEN" "Images    initialized (${SYSTEM_TYPE})"
        else
            box_status_row "!" "$C_YELLOW" "Images    existing ${CURRENT_IMAGE_TYPE} kept; ${SYSTEM_TYPE} not installed"
        fi
    else
        box_status_row "!" "$C_YELLOW" "Images    not initialized (${SYSTEM_TYPE} selected)"
    fi

    if (( SERVICE_READY )); then
        box_status_row "✔" "$C_GREEN" "Service   ${SERVICE_NAME} enabled & active"
    else
        box_status_row "!" "$C_YELLOW" "Service   not enabled/active"
    fi

    if (( NETWORK_READY )); then
        box_status_row "✔" "$C_GREEN" "Network   waydroid-net probe passed"
    else
        box_status_row "!" "$C_YELLOW" "Network   not verified (waydroid-net)"
    fi

    if (( VERIFY_READY )); then
        box_status_row "✔" "$C_GREEN" "Launch    UI smoke check passed (RUNNING)"
    else
        box_status_row "!" "$C_YELLOW" "Launch    not verified (show-full-ui)"
    fi

    if (( ! IMAGES_READY || ! IMAGE_TYPE_MATCH || ! SERVICE_READY || ! NETWORK_READY || ! VERIFY_READY )); then
        box_divider
        box_row "Finish remaining setup:"
        if (( IMAGES_READY && ! IMAGE_TYPE_MATCH )); then
            box_row "    Stop ${SERVICE_NAME}, then run:"
            box_row "    sudo waydroid init -s ${SYSTEM_TYPE} -f"
        elif (( ! IMAGES_READY )); then
            box_row "    sudo waydroid init -s ${SYSTEM_TYPE}"
        fi
        if (( ! SERVICE_READY )); then
            box_row "    sudo systemctl enable --now ${SERVICE_NAME}"
        fi
        if (( IMAGES_READY && SERVICE_READY && ! NETWORK_READY )); then
            box_row "    sudo ${WAYDROID_NET_SCRIPT} stop"
            box_row "    sudo ${WAYDROID_NET_SCRIPT} start"
        fi
        if (( IMAGES_READY && SERVICE_READY && NETWORK_READY && ! VERIFY_READY )); then
            box_row "    waydroid show-full-ui"
        fi
    fi

    box_divider
    box_row "Next steps"
    box_row "  1. Launch Waydroid (Wayland session required):"
    box_row "       waydroid show-full-ui"
    box_row "     or choose Waydroid from the application menu."
    box_row "  2. Verify (while Waydroid is running):"
    box_row "       waydroid status"
    box_row "       waydroid prop get persist.waydroid.multi_windows"
    box_row "       waydroid prop get ro.hardware.egl"
    box_row "       sudo systemctl status ${SERVICE_NAME}"
    box_divider
    if [[ "$SYSTEM_TYPE" == "GAPPS" ]]; then
        box_row "Selected image: GAPPS (Google Apps / Play Store)"
        box_row "Play Store certification steps are printed below."
        box_row "ARM translation (libndk/libhoudini) is not installed."
    else
        box_row "Selected image: VANILLA (no Google Apps)."
        box_row "Use --system GAPPS if you want Play Store support."
        box_row "ARM translation (libndk/libhoudini) is not installed."
    fi
    box_bottom

    if [[ "$SYSTEM_TYPE" == "GAPPS" ]]; then
        print_gapps_certification "final"
    fi

    if [[ "$DISPLAY_SERVER" == "x11" ]]; then
        printf '\n'
        log_warn "X11 session: run Waydroid inside a nested Wayland compositor such as Weston ($(weston_install_hint))."
    fi
}


# ---------------------------------------------------------------------------
# Wizard (alternate-screen multi-page flow; install mode only)
# ---------------------------------------------------------------------------

wizard_enter() {
    if declare -F ui_enter_alt_screen >/dev/null 2>&1; then
        ui_enter_alt_screen
    fi
}

wizard_leave() {
    if declare -F ui_leave_alt_screen >/dev/null 2>&1; then
        ui_leave_alt_screen
    fi
}

wizard_header() {
    # $1 = page title, $2 = subtitle (short, single line)
    local title="$1" subtitle="${2:-}"
    if declare -F ui_alt_active >/dev/null 2>&1 && ui_alt_active; then
        ui_clear_screen
    fi
    printf '\n'
    box_top "$title" ""
    if [[ -n "$subtitle" ]]; then
        box_row "$(fit_text "$subtitle" $(( UI_WIDTH - 4 )))"
    fi
    box_bottom
}

wizard_quit() {
    wizard_leave
    printf '\n  Exiting wizard; no further changes were made.\n'
    exit 0
}

wizard_pause() {
    # Pauses between wizard pages. Skipped for --yes/--check-only/non-TTY stdin.
    # $1 = prompt text; Enter continues, Q quits (handled here).
    local prompt="$1" key=""
    if (( ASSUME_YES || CHECK_ONLY )); then
        return 0
    fi
    if [[ ! -t 0 ]]; then
        return 0
    fi
    printf '\n  %s' "$prompt"
    IFS= read -rsn1 key || return 0
    printf '\n'
    if [[ "${key,,}" == "q" ]]; then
        wizard_quit
    fi
    return 0
}

wizard_confirm_setup() {
    # Screen 2 gate: one explicit confirmation approves the privileged phases
    # that follow (per-phase confirm() then auto-proceeds via ASSUME_YES).
    if (( ASSUME_YES )); then
        log_info "--yes specified; setup confirmed automatically."
        ASSUME_YES=1
        return 0
    fi
    if [[ ! -t 0 ]]; then
        return 0
    fi
    local key=""
    printf '\n  [Enter] Confirm & continue  |  [Q] Quit: '
    IFS= read -rsn1 key || return 0
    printf '\n'
    if [[ "${key,,}" == "q" ]]; then
        wizard_quit
    fi
    ASSUME_YES=1
    log_ok "Setup confirmed; privileged phases will run (each is already covered by this approval)."
    return 0
}

wizard_completion_prompt() {
    # Screen 4 footer prompt (after the summary, on the normal screen).
    if [[ "$SYSTEM_TYPE" == "GAPPS" ]]; then
        log_info "Next: register the Android ID above, then run: ${PLAY_CERT_CMD}"
        if [[ -t 0 ]] && (( ! ASSUME_YES )); then
            local key=""
            printf '  [P] Run scripts/play-register.sh  |  [Enter/Q] Finish: '
            IFS= read -rsn1 key || return 0
            printf '\n'
            if [[ "${key,,}" == "p" ]]; then
                local pr="${TOOLKIT_ROOT}/scripts/play-register.sh"
                if [[ -f "$pr" ]]; then
                    local -a fwd=()
                    (( NO_ANIM )) && fwd+=("--no-anim")
                    log_step "Launching: scripts/play-register.sh"
                    local rc=0
                    bash "$pr" "${fwd[@]}" || rc=$?
                    if (( rc == 0 )); then
                        log_ok "Play registration helper finished."
                    else
                        log_warn "Play registration helper exited with code ${rc}."
                    fi
                else
                    log_warn "scripts/play-register.sh not found at ${pr}."
                fi
            fi
        fi
    else
        log_info "VANILLA selected: no Play certification step. Re-run with --system GAPPS if needed."
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

main() {
    setup_traps

    while (( $# > 0 )); do
        case "$1" in
            --check-only) CHECK_ONLY=1 ;;
            --yes|-y)     ASSUME_YES=1 ;;
            --skip-init)  SKIP_INIT=1 ;;
            --skip-net-check) SKIP_NET_CHECK=1 ;;
            --no-anim)    NO_ANIM=1 ;;
            --force-reinit) FORCE_REINIT=1 ;;
            --system)
                if (( $# < 2 )); then
                    log_fail "Option --system requires a value: GAPPS or VANILLA."
                    usage >&2
                    exit 2
                fi
                SYSTEM_TYPE="${2^^}"
                shift
                ;;
            --system=*)
                SYSTEM_TYPE="${1#*=}"
                SYSTEM_TYPE="${SYSTEM_TYPE^^}"
                ;;
            -h|--help)    usage; exit 0 ;;
            --)           shift; break ;;
            *)
                log_fail "Unknown option: $1"
                usage >&2
                exit 2
                ;;
        esac
        shift
    done
    if (( $# > 0 )); then
        log_fail "Unexpected argument: $1"
        usage >&2
        exit 2
    fi

    case "$SYSTEM_TYPE" in
        GAPPS|VANILLA) ;;
        *)
            log_fail "Invalid --system value '${SYSTEM_TYPE}'. Expected GAPPS or VANILLA."
            exit 2
            ;;
    esac

    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        log_fail "Do not run this script as root or with sudo."
        log_info "Run it as your normal desktop user; it calls sudo only after you confirm each privileged phase."
        log_info "Example: ./scripts/${SCRIPT_NAME} --check-only"
        exit 1
    fi

    if (( CHECK_ONLY )); then
        MODE_DESCRIPTION="check-only mode  ·  no changes will be made"
    elif (( ASSUME_YES )); then
        MODE_DESCRIPTION="non-interactive mode  ·  --yes"
    else
        MODE_DESCRIPTION="interactive mode  ·  you approve every privileged change"
    fi

    if (( CHECK_ONLY )); then
        TOTAL_STEPS=5
    else
        TOTAL_STEPS=6
    fi

    if (( CHECK_ONLY )); then
        UI_NO_ALT_SCREEN=1
        TOTAL_STEPS=5
    fi

    ui_init
    init_results
    print_banner

    if (( CHECK_ONLY )); then
        # ---- Check-only flow (no alternate screen, no pauses) -------------
        step_begin "Detecting system & session"
        detect_distro
        detect_display
        detect_gpu

        step_begin "Checking kernel modules"
        detect_kernel

        step_begin "Checking storage, systemd & network"
        detect_disk
        detect_systemd_and_state
        detect_network
        compute_totals
        print_results_table
        if (( FAILURES == 0 )); then
            log_ok "Pre-flight: all blocking checks passed (${WARNINGS} warning(s))."
        else
            log_fail "Pre-flight: ${FAILURES} blocking check(s) failed, ${WARNINGS} warning(s)."
        fi

        step_begin "Reviewing ${SYSTEM_TYPE} install plan"
        print_plan

        step_begin "Preparing check-only report"
        print_check_only_summary
        if (( FAILURES > 0 )); then
            exit 1
        fi
        exit 0
    fi

    TOTAL_STEPS=5
    wizard_enter

    # ---- Wizard Screen 1: system & compatibility check --------------------
    wizard_header "Screen 1/4 - System & Compatibility Check" "Pre-flight checks are read-only; nothing is changed yet."
    detect_distro
    detect_display
    detect_gpu
    detect_kernel
    detect_disk
    detect_systemd_and_state
    detect_network
    compute_totals
    print_results_table
    local svc_state="unknown"
    if (( HAS_SYSTEMD )) && service_is_active; then
        svc_state="active"
    elif (( HAS_SYSTEMD )); then
        svc_state="inactive"
    fi
    log_info "Detected state: image=${CURRENT_IMAGE_TYPE} (selected ${SYSTEM_TYPE}) · package installed=${PKG_INSTALLED} · service=${svc_state}"
    if (( FAILURES == 0 )); then
        log_ok "Pre-flight: all blocking checks passed (${WARNINGS} warning(s))."
    else
        log_fail "Pre-flight: ${FAILURES} blocking check(s) failed, ${WARNINGS} warning(s)."
    fi

    if (( FAILURES > 0 )); then
        wizard_leave
        print_blocked_summary
        exit 1
    fi

    wizard_pause "[Enter] Next page (Setup Options)  |  [Q] Quit"

    # ---- Wizard Screen 2: image & action selection ------------------------
    wizard_header "Screen 2/4 - Image & Action Selection" "Review the plan; confirm before anything is modified."
    log_info "Detected image: ${CURRENT_IMAGE_TYPE} · selected image: ${SYSTEM_TYPE}"
    if [[ "$SYSTEM_TYPE" == "GAPPS" ]]; then
        log_info "GAPPS includes Google Apps / Play Store (fetched by Waydroid; nothing is bundled here)."
    else
        log_info "VANILLA is the minimal image without Google Apps."
    fi
    print_plan
    wizard_confirm_setup

    # ---- Wizard Screen 3: execution ---------------------------------------
    wizard_header "Screen 3/4 - Execution" "Packages, modules, images, service, network and launch verification."
    CURRENT_STEP=0
    LAST_PROGRESS=0
    TOTAL_STEPS=5
    step_begin "Installing packages"
    phase_packages
    step_begin "Configuring kernel & network modules"
    phase_kernel_config
    phase_network_repair
    step_begin "Initializing ${SYSTEM_TYPE} image"
    phase_init
    step_begin "Starting container service"
    phase_service
    step_begin "Verifying network & launching ${SYSTEM_TYPE} UI"
    phase_verify_launch

    # ---- Wizard Screen 4: completion summary (normal screen) --------------
    wizard_leave
    wizard_header "Screen 4/4 - Completion Summary" "Final status, next steps, and Play certification."
    print_final_summary
    wizard_completion_prompt
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
