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
# Safety properties / scope:
#   * CORE INSTALLER ONLY: installs the Waydroid package + core dependencies
#     and enables the container service. It deliberately does NOT load kernel
#     or nft/iptables modules, patch waydroid-net.sh, or provision Google
#     (GAPPS) images — those live in dedicated sibling scripts (see below).
#   * --check-only performs local read-only pre-flight checks and prints a plan.
#   * Interactive mode asks before every privileged phase (package changes,
#     service start).
#   * Re-running is idempotent: existing packages, repo files, and services
#     are detected and skipped or left untouched.
#   * Completion requires the package installed + service enabled/active.
#     The summary then points to the separate follow-up scripts:
#       - Networking/kernel trouble -> scripts/fix-waydroid-net.sh
#       - Google image / GApps      -> scripts/install-gapps-image.sh
#       - Play certification        -> scripts/play-register.sh
#
# UI:
#   * Pure Bash + standard tput/ANSI escapes; no gum/dialog dependency.
#   * ANSI colors, animations and cursor control are automatically disabled when
#     stdout is not a TTY (piped/redirected), when TERM=dumb, with NO_COLOR,
#     or with --no-anim.
#
# Usage: ./scripts/install-waydroid.sh [--check-only] [--yes] [--no-anim]
# (legacy --system/--force-reinit/--skip-init/--skip-net-check flags are still
#  accepted for compatibility but only print a pointer to the new scripts)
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
SCRIPT_VERSION="3.0.0"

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
WAYDROID_BRIDGE="waydroid0"

SYSTEM_TYPE=""               # legacy --system value only; set when the flag is given
SYSTEM_FLAG_GIVEN=0
FORCE_REINIT=0

CHECK_ONLY=0
ASSUME_YES=0
USER_ASSUME_YES=0    # as passed on the command line (wizard gate sets ASSUME_YES later)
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
VERIFY_READY=0               # core verification (package + service) passed
NET_MODULES_TO_LOAD=()
NET_MODULES_UNAVAILABLE=()
NET_MODULES_PERSIST=()
IPTABLES_BACKEND="unknown"
IPTABLES_SCRIPT_BACKEND="unknown"
DNSMASQ_BIN=""
NET_PORT_CONFLICT=""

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
  --check-only    Run compatibility checks and print the plan; make no changes
  --yes, -y, --non-interactive
                  Answer yes to all confirmation prompts (non-interactive)
  --no-anim       Disable animations, spinners, and cursor control (static UI)
  --system TYPE   Legacy compat (ignored): image provisioning now lives in
                  scripts/install-gapps-image.sh
  --force-reinit  Legacy compat (ignored): see install-gapps-image.sh
  --skip-init     Legacy compat (no-op): this installer never provisions images
  --skip-net-check
                  Legacy compat (no-op): network fixes live in
                  scripts/fix-waydroid-net.sh
  -h, --help      Show this help and exit

Without --yes, the script asks for confirmation before:
  1. modifying system packages (and adding the official Waydroid APT repo)
  2. enabling/starting ${SERVICE_NAME}

This installer is CORE ONLY: package + container service. It does not load
kernel/nft/iptables modules, patch waydroid-net.sh, or provision Google
images. After it completes, follow the printed next steps:
  * Networking/kernel trouble -> ./scripts/fix-waydroid-net.sh
  * Google image / GApps      -> ./scripts/install-gapps-image.sh
  * Play certification        -> ./scripts/play-register.sh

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
        state_img="initialized (${CURRENT_IMAGE_TYPE})"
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

LEGACY_TABLE_PATTERN="iptables.*\\(legacy\\): can't initialize iptables table"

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

# ---------------------------------------------------------------------------
# Plan (check-only)
# ---------------------------------------------------------------------------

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

    local service_text=""
    if (( PKG_INSTALLED && HAS_SYSTEMD )) && service_is_enabled && service_is_active; then
        service_text="${SERVICE_NAME} is already enabled and active"
    else
        service_text="sudo systemctl enable --now ${SERVICE_NAME} (package scripts may also start it)"
    fi
    plan_line "Service" "$service_text"

    local image_text=""
    local plan_type=""
    plan_type="$(parse_waydroid_image_type)"
    if waydroid_initialized; then
        image_text="already initialized (${plan_type}); left untouched by core installer"
    elif waydroid_cfg_exists; then
        image_text="config present (${plan_type}), incomplete; provision via scripts/install-gapps-image.sh"
    else
        image_text="not provisioned here; run scripts/install-gapps-image.sh (GAPPS default or VANILLA)"
    fi
    plan_line "Images" "$image_text"

    network_modules_plan
    local network_text=""
    if (( ${#NET_MODULES_UNAVAILABLE[@]} > 0 )); then
        network_text="FAIL: kernel modules unavailable: ${NET_MODULES_UNAVAILABLE[*]} (see scripts/fix-waydroid-net.sh)"
    elif (( ${#NET_MODULES_TO_LOAD[@]} > 0 )); then
        network_text="detection only here: ${NET_MODULES_TO_LOAD[*]} not loaded; fix with scripts/fix-waydroid-net.sh"
    elif [[ -z "${DNSMASQ_BIN:-}" ]]; then
        network_text="detection only here: dnsmasq missing (arrives with packages); verify with scripts/fix-waydroid-net.sh"
    else
        network_text="detection only here: modules/dnsmasq present; verify with scripts/fix-waydroid-net.sh"
    fi
    if [[ -n "${NET_PORT_CONFLICT:-}" ]]; then
        network_text+="; port note: ${NET_PORT_CONFLICT}"
    fi
    iptables_backend_probe
    if iptables_needs_nft_switch; then
        network_text+="; legacy default (fix script can switch to nft alternatives)"
    fi
    plan_line "Network" "$network_text"

    plan_line "Verify" "core only: package installed + ${SERVICE_NAME} active (network/image checks live in their own scripts)"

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

phase_verify_core() {
    # Core-only verification: package present + service active (when systemd
    # is available and the user did not decline starting it). Network/image
    # verification intentionally lives in fix-waydroid-net.sh /
    # install-gapps-image.sh.
    local ok=1
    if package_installed; then
        log_ok "Package installed: waydroid $(package_version)."
        PKG_INSTALLED=1
    else
        log_fail "waydroid package is not installed after the package phase."
        ok=0
    fi
    if (( HAS_SYSTEMD )); then
        if service_is_active; then
            SERVICE_READY=1
            log_ok "${SERVICE_NAME} is active."
        elif (( SERVICE_READY )); then
            log_ok "${SERVICE_NAME} was enabled/active."
        else
            log_warn "${SERVICE_NAME} is not active (start it with: sudo systemctl enable --now ${SERVICE_NAME})."
        fi
    fi
    if (( ok )); then
        VERIFY_READY=1
        log_ok "Core installation verified (package + service)."
        return 0
    fi
    return 1
}

print_blocked_summary() {
    box_top "Installation Blocked" "v${SCRIPT_VERSION}"
    box_status_row "✖" "$C_RED" "${FAILURES} blocking pre-flight check(s) failed (${WARNINGS} warning(s))."
    box_divider
    box_row "No changes were made."
    box_row "Fix the issues printed above, then re-run:"
    box_row "    ./scripts/${SCRIPT_NAME} --check-only"
    box_bottom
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
    box_row "Core installer only: package + service."
    box_row "Images: ./scripts/install-gapps-image.sh"
    box_row "Network fixes: ./scripts/fix-waydroid-net.sh"
    box_bottom
}

print_final_summary() {
    printf '\n'
    box_top "Installation Summary" "v${SCRIPT_VERSION}"

    if package_installed; then
        box_status_row "✔" "$C_GREEN" "Package   waydroid $(package_version)"
    else
        box_status_row "!" "$C_YELLOW" "Package   not installed"
    fi

    if (( SERVICE_READY )); then
        box_status_row "✔" "$C_GREEN" "Service   ${SERVICE_NAME} enabled & active"
    else
        box_status_row "!" "$C_YELLOW" "Service   not enabled/active"
    fi

    if (( VERIFY_READY )); then
        box_status_row "✔" "$C_GREEN" "Core      package + service verified"
    else
        box_status_row "!" "$C_YELLOW" "Core      verification incomplete"
    fi

    if (( INITIALIZED )); then
        box_status_row "✔" "$C_GREEN" "Images    detected: ${CURRENT_IMAGE_TYPE} (left untouched)"
    else
        box_status_row "!" "$C_YELLOW" "Images    not provisioned by core installer"
    fi

    if (( ! SERVICE_READY )); then
        box_divider
        box_row "Finish remaining setup:"
        box_row "    sudo systemctl enable --now ${SERVICE_NAME}"
    fi

    box_divider
    box_row "Next steps"
    box_row "  1. Networking/kernel (required if sessions fail to start):"
    box_row "       ./scripts/fix-waydroid-net.sh"
    box_row "  2. Google image / GApps (Play Store; GAPPS default):"
    box_row "       ./scripts/install-gapps-image.sh"
    if [[ "$CURRENT_IMAGE_TYPE" == "GAPPS" ]]; then
        box_row "  3. Play certification (GAPPS already present):"
        box_row "       ./scripts/play-register.sh"
    fi
    box_row "  4. Launch Waydroid (Wayland session required):"
    box_row "       waydroid show-full-ui"
    box_row "  5. Verify service:  sudo systemctl status ${SERVICE_NAME}"
    box_bottom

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

wizard_press_enter() {
    # Pause before a summary/next screen (Enter-confirmed). Unlike the
    # shared helper this keys off USER_ASSUME_YES (the flag as passed),
    # because wizard_confirm_setup() sets ASSUME_YES=1 after the Screen 2
    # gate even in interactive runs. Skipped for --yes/non-interactive and
    # non-TTY stdin.
    local prompt="${1:-Press Enter to continue...}"
    if (( USER_ASSUME_YES )); then
        return 0
    fi
    if [[ ! -t 0 ]]; then
        return 0
    fi
    local _discard=""
    read -r -p "  ${prompt} " _discard || true
    return 0
}

wizard_read_line() {
    # Echo one Enter-confirmed line (trimmed, lowercased). Returns 1 on EOF.
    local line=""
    if ! read -r -p "  $1" line; then
        return 1
    fi
    printf '%s' "$line" | tr -d ' \t\r' | tr '[:upper:]' '[:lower:]'
}

wizard_invalid() {
    # $1 = rejected input. Standard error + Enter pause, then caller loops.
    log_warn "Invalid selection: '${1:-}'. Please enter a valid option from the menu."
    wizard_press_enter "Press Enter to return to the menu..."
}

wizard_pause() {
    # Pauses between wizard pages. Skipped for --yes/--check-only/non-TTY stdin.
    # Enter continues, Q quits; anything else is rejected and re-prompted.
    local prompt="$1" input=""
    if (( ASSUME_YES || CHECK_ONLY )); then
        return 0
    fi
    if [[ ! -t 0 ]]; then
        return 0
    fi
    while true; do
        if ! input="$(wizard_read_line "${prompt}: ")"; then
            return 0
        fi
        case "$input" in
            "") return 0 ;;
            q) wizard_quit ;;
            *) wizard_invalid "$input" ;;
        esac
    done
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
    local input=""
    while true; do
        if ! input="$(wizard_read_line "[Enter] Confirm & continue  |  [Q] Quit: ")"; then
            return 0
        fi
        case "$input" in
            "")
                ASSUME_YES=1
                log_ok "Setup confirmed; privileged phases will run (each is already covered by this approval)."
                return 0
                ;;
            q) wizard_quit ;;
            *) wizard_invalid "$input" ;;
        esac
    done
}

wizard_completion_prompt() {
    # Screen 4 footer prompt (after the summary, on the normal screen).
    if [[ "$CURRENT_IMAGE_TYPE" == "GAPPS" ]]; then
        log_info "GAPPS image already present: certify with scripts/play-register.sh."
        if [[ -t 0 ]] && (( ! USER_ASSUME_YES )); then
            local input=""
            while true; do
                if ! input="$(wizard_read_line "[P] Run scripts/play-register.sh  |  [Enter/Q] Finish: ")"; then
                    return 0
                fi
                case "$input" in
                    ""|q)
                        return 0
                        ;;
                    p)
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
                        wizard_press_enter "Press Enter to finish..."
                        return 0
                        ;;
                    *)
                        wizard_invalid "$input"
                        ;;
                esac
            done
        fi
    else
        log_info "Next: ./scripts/install-gapps-image.sh (GAPPS default), then ./scripts/fix-waydroid-net.sh if networking fails."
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
            --yes|-y|--non-interactive) ASSUME_YES=1 ;;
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
                SYSTEM_FLAG_GIVEN=1
                shift
                ;;
            --system=*)
                SYSTEM_TYPE="${1#*=}"
                SYSTEM_TYPE="${SYSTEM_TYPE^^}"
                SYSTEM_FLAG_GIVEN=1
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
    USER_ASSUME_YES="$ASSUME_YES"

    case "$SYSTEM_TYPE" in
        ""|GAPPS|VANILLA) ;;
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
    if (( SYSTEM_FLAG_GIVEN )); then
        log_warn "Compatibility note: --system ${SYSTEM_TYPE} is accepted but image provisioning moved to ./scripts/install-gapps-image.sh; this core installer ignores it."
    fi
    if (( FORCE_REINIT || SKIP_INIT )); then
        log_warn "Compatibility note: --force-reinit/--skip-init no longer apply to the core installer; see ./scripts/install-gapps-image.sh."
    fi
    if (( SKIP_NET_CHECK )); then
        log_warn "Compatibility note: --skip-net-check is a no-op in the core installer (it never probes the network); see ./scripts/fix-waydroid-net.sh."
    fi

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

        step_begin "Reviewing core install plan"
        print_plan

        wizard_press_enter "Press Enter to view summary..."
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
    log_info "Detected state: image=${CURRENT_IMAGE_TYPE} · package installed=${PKG_INSTALLED} · service=${svc_state}"
    if (( FAILURES == 0 )); then
        log_ok "Pre-flight: all blocking checks passed (${WARNINGS} warning(s))."
    else
        log_fail "Pre-flight: ${FAILURES} blocking check(s) failed, ${WARNINGS} warning(s)."
    fi

    if (( FAILURES > 0 )); then
        wizard_press_enter "Press Enter to view summary..."
        wizard_leave
        print_blocked_summary
        exit 1
    fi

    wizard_pause "[Enter] Next page (Setup Options)  |  [Q] Quit"

    # ---- Wizard Screen 2: image & action selection ------------------------
    wizard_header "Screen 2/4 - Image & Action Selection" "Review the plan; confirm before anything is modified."
    log_info "Detected image: ${CURRENT_IMAGE_TYPE} (left untouched by the core installer)"
    log_info "Image provisioning is separate: ./scripts/install-gapps-image.sh (GAPPS default)"
    log_info "Network/kernel fixes are separate: ./scripts/fix-waydroid-net.sh"
    print_plan
    wizard_confirm_setup

    # ---- Wizard Screen 3: execution ---------------------------------------
    wizard_header "Screen 3/4 - Execution" "Core package install, service start, and core verification."
    CURRENT_STEP=0
    LAST_PROGRESS=0
    TOTAL_STEPS=3
    step_begin "Installing packages"
    phase_packages
    step_begin "Starting container service"
    phase_service
    step_begin "Verifying core installation"
    phase_verify_core

    # Let the execution output be read before switching to the summary.
    wizard_press_enter "Press Enter to view summary..."

    # ---- Wizard Screen 4: completion summary (normal screen) --------------
    wizard_leave
    wizard_header "Screen 4/4 - Completion Summary" "Final status and next steps (network fixes, Google image)."
    print_final_summary
    wizard_completion_prompt
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
