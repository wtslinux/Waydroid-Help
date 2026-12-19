#!/usr/bin/env bash
#
# install-gapps-image.sh - download/install the Google Play (GAPPS) Waydroid
# system image (or VANILLA with --system VANILLA) via the official
# `waydroid init`. Nothing proprietary is bundled; Waydroid fetches the image
# from its own OTA servers.
#
# If the selected image is already installed the script says so and asks
# whether to reinstall (explicit confirmation; stops the service; app data may
# be reset) or leave. It never overwrites an installed image silently.
#
# Android ID / Play certification lives in a separate script:
#   ./scripts/register-gapps.sh
#
# Usage: ./scripts/install-gapps-image.sh [--system GAPPS|VANILLA]
#        [--force-reinit] [--check-only] [--yes] [--no-anim]
#   --download is accepted for compatibility (it is the only mode).
#

set -Eeuo pipefail

SCRIPT_NAME="install-gapps-image.sh"
SCRIPT_VERSION="2.0.0"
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

SUDO_REASON="run 'waydroid init' and manage the service"
SERVICE_NAME="waydroid-container.service"
WAYDROID_CFG="${WAYDROID_CFG:-/var/lib/waydroid/waydroid.cfg}"
WAYDROID_VAR_DIR="${WAYDROID_VAR_DIR:-/var/lib/waydroid}"

SYSTEM_TYPE="GAPPS"
FORCE_REINIT=0
CHECK_ONLY=0
ASSUME_YES=0
NO_ANIM="${NO_ANIM:-0}"
UI_NO_ALT_SCREEN=1

INSTALLED=0
CURRENT_IMAGE_TYPE="NONE"
CFG_EXISTS=0
INITIALIZED=0

usage() {
    cat <<EOF
${C_BOLD:-}Usage:${C_RESET:-} ./scripts/${SCRIPT_NAME} [OPTIONS]

Install the Google Play (GAPPS) Waydroid image via 'sudo waydroid init'
(~1+ GB download from Waydroid OTA). If it is already installed you are asked
whether to reinstall or leave it untouched.

Options:
  --system TYPE   Image to provision: GAPPS (default) or VANILLA
  --force-reinit  Reinstall even if the image is already present (stops the
                  service; Android app data may be reset)
  --check-only    Report install/image/service state; change nothing
  --yes, -y, --non-interactive
                  Auto-confirm prompts; an installed image is only replaced
                  when --force-reinit is also given
  --no-anim       Disable animations/spinners (static UI)
  -h, --help      Show this help and exit

Next step after installing GAPPS: ./scripts/register-gapps.sh
(queries the Android ID and guides Play Protect registration)

Exit codes: 0 success/left unchanged, 1 failure, 2 usage error, 130 interrupted.
EOF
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

waydroid_initialized() {
    [[ -f "$WAYDROID_CFG" \
        && -d "${WAYDROID_VAR_DIR}/rootfs" \
        && -f "${WAYDROID_VAR_DIR}/images/system.img" \
        && -f "${WAYDROID_VAR_DIR}/images/vendor.img" ]]
}

status_line() {
    printf '  %s %s: %s\n' "$(badge_styled "$1")" "$2" "$3"
}

check_state() {
    INSTALLED=0
    if command -v waydroid >/dev/null 2>&1; then
        INSTALLED=1
        status_line PASS "Waydroid binary" "$(command -v waydroid)"
    else
        status_line FAIL "Waydroid binary" "not found - run ./scripts/install-waydroid.sh first"
    fi

    CFG_EXISTS=0
    [[ -f "$WAYDROID_CFG" ]] && CFG_EXISTS=1
    CURRENT_IMAGE_TYPE="$(parse_image_type)"
    INITIALIZED=0
    waydroid_initialized && INITIALIZED=1
    if (( INITIALIZED )); then
        status_line PASS "Image" "installed (${CURRENT_IMAGE_TYPE})"
    elif (( CFG_EXISTS )); then
        status_line WARN "Image" "config present (${CURRENT_IMAGE_TYPE}), images incomplete"
    else
        status_line WARN "Image" "not installed (no waydroid.cfg)"
    fi

    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        local enabled="" active=""
        enabled="$(systemctl is-enabled "$SERVICE_NAME" 2>/dev/null || true)"
        active="$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)"
        if [[ "$active" == "active" ]]; then
            status_line PASS "Service" "${SERVICE_NAME} enabled=${enabled:-unknown} active=active"
        else
            status_line WARN "Service" "${SERVICE_NAME} enabled=${enabled:-unknown} active=${active:-unknown}"
        fi
    else
        status_line WARN "Service" "systemd not detected"
    fi
}

already_installed_choice() {
    # Prints the user's decision: reinstall | leave. Line-based, loops on bad input.
    local line=""
    if (( ASSUME_YES )); then
        if (( FORCE_REINIT )); then printf 'reinstall'; else printf 'leave'; fi
        return 0
    fi
    while true; do
        {
            printf '\n'
            box_top "Image already installed" ""
            box_row "Google Play / GApps image is already installed."
            box_row "Reinstalling stops the service and may reset app data."
            box_divider
            box_row "[1] Reinstall the ${SYSTEM_TYPE} image (asks to confirm)"
            box_row "[0] Leave it as is / return to the menu"
            box_bottom
        } >&2
        if ! read -r -p "  Select: " line; then
            printf 'leave'
            return 0
        fi
        line="$(printf '%s' "$line" | tr -d ' \t\r' | tr '[:upper:]' '[:lower:]')"
        case "$line" in
            1) printf 'reinstall'; return 0 ;;
            0) printf 'leave'; return 0 ;;
            *)
                log_warn "Invalid selection: '${line}'. Please enter a valid option from the menu." >&2
                press_enter_to_continue "Press Enter to return to the menu..." >&2
                ;;
        esac
    done
}

stop_for_reinit() {
    ensure_sudo
    if command -v waydroid >/dev/null 2>&1; then
        timeout 10 waydroid session stop >/dev/null 2>&1 || true
    fi
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        run_with_spinner "Stopping ${SERVICE_NAME} before re-initialization" \
            sudo systemctl stop "$SERVICE_NAME" || {
            log_fail "Could not stop ${SERVICE_NAME}; refusing to re-initialize."
            return 1
        }
    fi
}

download_image() {
    # $1 = 1 to force (-f). Returns 0 ok, 1 failure, 2 declined.
    local force="${1:-0}"
    if (( force )); then
        log_warn "Replacing ${CURRENT_IMAGE_TYPE} image with ${SYSTEM_TYPE}; Android app data may be reset."
        confirm "Reinstall the ${SYSTEM_TYPE} image now? App data may be reset." || { log_warn "Declined; image unchanged."; return 2; }
        stop_for_reinit || return 1
        ensure_sudo
        run_with_spinner "Downloading ${SYSTEM_TYPE} image (force)" \
            sudo waydroid init -s "$SYSTEM_TYPE" -f || { log_fail "waydroid init -s ${SYSTEM_TYPE} -f failed. Check network access to ota.waydro.id/SourceForge."; return 1; }
    else
        log_info "Downloads the official ${SYSTEM_TYPE} image via Waydroid: sudo waydroid init -s ${SYSTEM_TYPE}"
        confirm "Download official Waydroid ${SYSTEM_TYPE} images (~1+ GB) now?" || { log_warn "Download declined; nothing changed."; return 2; }
        ensure_sudo
        run_with_spinner "Downloading ${SYSTEM_TYPE} image" \
            sudo waydroid init -s "$SYSTEM_TYPE" || { log_fail "waydroid init -s ${SYSTEM_TYPE} failed. Check network access to ota.waydro.id/SourceForge."; return 1; }
    fi

    if ! waydroid_initialized; then
        log_fail "waydroid init finished but images/config are incomplete under ${WAYDROID_VAR_DIR}."
        return 1
    fi
    CURRENT_IMAGE_TYPE="$(parse_image_type)"
    INITIALIZED=1
    if [[ "$CURRENT_IMAGE_TYPE" == "$SYSTEM_TYPE" ]]; then
        log_ok "Verified waydroid.cfg image type: ${CURRENT_IMAGE_TYPE}."
    else
        log_warn "waydroid.cfg reports '${CURRENT_IMAGE_TYPE}' instead of '${SYSTEM_TYPE}'."
    fi
    return 0
}

print_summary() {
    # $1 = installed|already|declined|check-only|failed
    press_enter_to_continue "Press Enter to view summary..."
    printf '\n'
    box_top "Google Image Summary" "v${SCRIPT_VERSION}"
    case "$1" in
        installed)  box_status_row "✔" "$C_GREEN" "Image installed: ${CURRENT_IMAGE_TYPE}" ;;
        already)    box_status_row "✔" "$C_GREEN" "Already installed: ${CURRENT_IMAGE_TYPE}; left unchanged." ;;
        declined)   box_status_row "!" "$C_YELLOW" "Declined; nothing was changed." ;;
        check-only) box_status_row "✔" "$C_GREEN" "Check-only complete: nothing was changed." ;;
        *)          box_status_row "✖" "$C_RED" "Image setup incomplete; see errors above." ;;
    esac
    box_divider
    if [[ "$CURRENT_IMAGE_TYPE" == "GAPPS" ]]; then
        box_row "Next: ./scripts/register-gapps.sh"
        box_row "(Android ID + Play Protect registration)"
    else
        box_row "Want Google Play?  ./scripts/${SCRIPT_NAME}"
    fi
    box_bottom
}

main() {
    while (( $# > 0 )); do
        case "$1" in
            --download)     ;;  # compatibility: the only mode
            --force-reinit) FORCE_REINIT=1 ;;
            --check-only)   CHECK_ONLY=1 ;;
            --yes|-y|--non-interactive) ASSUME_YES=1 ;;
            --no-anim)      NO_ANIM=1 ;;
            --system)
                if (( $# < 2 )); then
                    printf 'Option --system requires a value: GAPPS or VANILLA.\n' >&2
                    usage >&2
                    exit 2
                fi
                SYSTEM_TYPE="${2^^}"
                shift
                ;;
            --system=*)     SYSTEM_TYPE="${1#*=}"; SYSTEM_TYPE="${SYSTEM_TYPE^^}" ;;
            -h|--help)      usage; exit 0 ;;
            --)             shift; break ;;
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
    case "$SYSTEM_TYPE" in
        GAPPS|VANILLA) ;;
        *) printf "Invalid --system value '%s'. Expected GAPPS or VANILLA.\n" "$SYSTEM_TYPE" >&2; exit 2 ;;
    esac
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        printf 'Do not run this script as root or with sudo.\n' >&2
        exit 1
    fi

    if (( CHECK_ONLY )); then
        MODE_DESCRIPTION="check-only mode  ·  nothing will be changed"
    else
        MODE_DESCRIPTION="install mode  ·  official waydroid init"
    fi
    TOTAL_STEPS=3

    setup_traps
    ui_init
    ui_play_banner_animation
    printf '\n'
    box_top "Google Image / GApps Setup" "v${SCRIPT_VERSION}"
    box_row "image: ${SYSTEM_TYPE}  ·  ${MODE_DESCRIPTION}"
    box_bottom

    step_begin "Checking Waydroid state"
    check_state

    if (( INSTALLED == 0 )); then
        log_fail "Waydroid is not installed; run ./scripts/install-waydroid.sh first."
        step_begin "Summarizing"
        print_summary "failed"
        exit 1
    fi

    local already=0
    (( INITIALIZED )) && [[ "$CURRENT_IMAGE_TYPE" == "$SYSTEM_TYPE" ]] && already=1

    if (( CHECK_ONLY )); then
        if (( already )); then
            log_ok "Google Play / GApps image is already installed (${CURRENT_IMAGE_TYPE})."
        else
            log_info "Install with: ./scripts/${SCRIPT_NAME}"
        fi
        step_begin "Done"
        step_begin "Summarizing"
        print_summary "check-only"
        return 0
    fi

    step_begin "Provisioning ${SYSTEM_TYPE} image"
    local force=0 rc=0
    if (( already )); then
        log_ok "Google Play / GApps image is already installed (${CURRENT_IMAGE_TYPE})."
        if [[ "$(already_installed_choice)" != "reinstall" ]]; then
            log_info "Leaving the installed image untouched."
            step_begin "Summarizing"
            print_summary "already"
            return 0
        fi
        force=1
    elif (( CFG_EXISTS )) && [[ "$CURRENT_IMAGE_TYPE" != "NONE" && "$CURRENT_IMAGE_TYPE" != "$SYSTEM_TYPE" ]]; then
        log_warn "Existing image is ${CURRENT_IMAGE_TYPE}; ${SYSTEM_TYPE} was selected (switching may reset app data)."
        force=1
    elif (( FORCE_REINIT )); then
        force=1
    fi

    download_image "$force" || rc=$?
    step_begin "Summarizing"
    case "$rc" in
        0) print_summary "installed" ;;
        2) print_summary "declined"; return 0 ;;
        *) print_summary "failed"; exit 1 ;;
    esac
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
