#!/usr/bin/env bash
#
# install-gapps-image.sh - provision the Google (GAPPS) or VANILLA Waydroid
# system image, separately from the core installer (install-waydroid.sh).
#
# Recommended flow (default / --launch-ui): launch the Waydroid UI session
# first and complete the first-launch image setup from inside Waydroid.
# Script-driven alternative: --download runs the official
# `waydroid init -s GAPPS` (or -s VANILLA) directly, downloading the image
# from Waydroid's OTA servers. Nothing proprietary is bundled here; the
# download is fetched by Waydroid itself. Switching an existing image
# (--force-reinit / mismatched VANILLA) stops the service first and may
# reset Android app data — always confirmed explicitly.
#
# Usage: ./scripts/install-gapps-image.sh [--launch-ui|--download]
#        [--system GAPPS|VANILLA] [--force-reinit]
#        [--check-only] [--yes] [--no-anim]
#
# Shared TUI helpers are sourced from ../lib/ui.sh (resolved from this
# script's own location, so any working directory works).
#

set -Eeuo pipefail

SCRIPT_NAME="install-gapps-image.sh"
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
WAYDROID_CFG="${WAYDROID_CFG:-/var/lib/waydroid/waydroid.cfg}"
REGISTRATION_URL="https://www.google.com/android/uncertified/"
PLAY_CERT_CMD="$(cat <<'EOF'
waydroid shell -- sh -c "sqlite3 /data/data/*/*/gservices.db 'select * from main where name = \"android_id\";'"
EOF
)"

SYSTEM_TYPE="GAPPS"
SYSTEM_FLAG_GIVEN=0
DOWNLOAD_MODE=0
FORCE_REINIT=0
CHECK_ONLY=0
ASSUME_YES=0
NO_ANIM="${NO_ANIM:-0}"
UI_NO_ALT_SCREEN=1

INSTALLED=0
CURRENT_IMAGE_TYPE="NONE"
CFG_EXISTS=0
INITIALIZED=0
UI_STARTED_SESSION=0
UI_PREEXISTING_SESSION=0
UI_PID=""
UI_LOG=""
ANDROID_ID=""
CERT_STATUS="not queried"

usage() {
    cat <<EOF
${C_BOLD:-}Usage:${C_RESET:-} ./scripts/${SCRIPT_NAME} [OPTIONS]

Provision the Waydroid system image (GAPPS default, or VANILLA).

Modes:
  --launch-ui     Recommended: launch Waydroid UI and finish image setup
                  from inside the first-launch flow (this is the default)
  --download      Script-driven: run 'sudo waydroid init -s <TYPE>' directly
                  (downloads ~1+ GB from Waydroid OTA; -f when switching)

Options:
  --system TYPE   Image to provision: GAPPS (default) or VANILLA
  --force-reinit  Force 'waydroid init -s <TYPE> -f' (stops service; may reset data)
  --check-only    Report install/image/service/session state; change nothing
  --yes, -y, --non-interactive
                  Auto-confirm download/switch prompts; skip Enter pauses
  --no-anim       Disable animations/spinners/cursor control (static UI)
  -h, --help      Show this help and exit

After GAPPS is running, register its android_id for Play Protect with:
  ./scripts/play-register.sh
(registration itself is manual; nothing is submitted automatically)

Exit codes: 0 success, 1 state/download failure, 2 usage error, 130 interrupted.
EOF
}

ensure_sudo() {
    if ! command -v sudo >/dev/null 2>&1; then
        log_fail "sudo is required to run 'waydroid init' and manage the service."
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
        && -d /var/lib/waydroid/rootfs \
        && -f /var/lib/waydroid/images/system.img \
        && -f /var/lib/waydroid/images/vendor.img ]]
}

service_is_enabled() {
    systemctl is-enabled --quiet "$SERVICE_NAME" 2>/dev/null
}

service_is_active() {
    systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null
}

session_status_text() {
    if command -v timeout >/dev/null 2>&1; then
        timeout 5 waydroid status 2>&1 || true
    else
        waydroid status 2>&1 || true
    fi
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
    if waydroid_initialized; then
        INITIALIZED=1
    fi
    if (( INITIALIZED )); then
        status_line PASS "Image" "initialized (${CURRENT_IMAGE_TYPE})"
    elif (( CFG_EXISTS )); then
        status_line WARN "Image" "config present (${CURRENT_IMAGE_TYPE}), images incomplete"
    else
        status_line WARN "Image" "not initialized (no waydroid.cfg)"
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

    local st=""
    st="$(session_status_text)"
    if grep -Eq '^Session:[[:space:]]*RUNNING' <<<"$st"; then
        status_line PASS "Session" "RUNNING"
    elif grep -Eq '^Session:' <<<"$st"; then
        status_line WARN "Session" "STOPPED"
    else
        status_line WARN "Session" "unknown"
    fi
}

stop_ui_session() {
    if (( UI_STARTED_SESSION != 1 )); then
        return 0
    fi
    UI_STARTED_SESSION=0
    timeout 10 waydroid session stop >/dev/null 2>&1 || true
    if [[ -n "${UI_PID:-}" ]]; then
        if kill -0 "$UI_PID" 2>/dev/null; then
            kill "$UI_PID" >/dev/null 2>&1 || true
        fi
        wait "$UI_PID" 2>/dev/null || true
        UI_PID=""
    fi
    return 0
}

installer_cleanup_hook() {
    stop_ui_session || true
}

start_ui_session() {
    # Launches Waydroid UI in the background and waits for a RUNNING session.
    # A pre-existing session is reused and left running.
    local st=""
    st="$(session_status_text)"
    if grep -Eq '^Session:[[:space:]]*RUNNING' <<<"$st"; then
        UI_PREEXISTING_SESSION=1
        log_info "A Waydroid session is already running; it will be left as-is."
        return 0
    fi
    ensure_tmp_dir || return 1
    UI_LOG="${TMP_DIR}/show-full-ui.log"
    : > "$UI_LOG" || true
    printf 'Launching Waydroid UI: waydroid show-full-ui (output: %s)\n' "$UI_LOG"
    if command -v timeout >/dev/null 2>&1; then
        timeout --signal=TERM 1800 waydroid show-full-ui >"$UI_LOG" 2>&1 &
    else
        waydroid show-full-ui >"$UI_LOG" 2>&1 &
    fi
    UI_PID=$!
    UI_STARTED_SESSION=1
    local attempt=0
    for (( attempt = 1; attempt <= 30; attempt++ )); do
        st="$(session_status_text)"
        if grep -Eq '^Session:[[:space:]]*RUNNING' <<<"$st" \
            && grep -Eq '^Container:[[:space:]]*RUNNING' <<<"$st"; then
            return 0
        fi
        if ! kill -0 "$UI_PID" 2>/dev/null; then
            printf 'waydroid show-full-ui exited before the session became RUNNING.\n'
            [[ -s "$UI_LOG" ]] && cat "$UI_LOG"
            return 1
        fi
        sleep 2
    done
    printf 'Timed out waiting for the Waydroid session to become RUNNING.\n'
    return 1
}

query_android_id() {
    ANDROID_ID=""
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
            ANDROID_ID="${found,,}"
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

print_cert_guidance() {
    printf '\n'
    box_top "Google Play Certification" "v${SCRIPT_VERSION}"
    if [[ "$SYSTEM_TYPE" == "GAPPS" && "$CURRENT_IMAGE_TYPE" == "GAPPS" ]]; then
        if [[ "${CERT_STATUS:-}" == "ok" && -n "$ANDROID_ID" ]]; then
            box_row "ENTER THIS CODE -> ${ANDROID_ID}"
        else
            box_row "Android ID query unavailable (sqlite3/DB may not be ready)."
            box_row "Manual command:"
            box_row "$PLAY_CERT_CMD"
        fi
        box_row "Register at: ${REGISTRATION_URL}"
        box_row "1. Paste the code and submit the form (manual step)."
        box_row "2. Wait a few minutes, then: waydroid session stop"
        box_row "3. Relaunch: waydroid show-full-ui (open Play Store)"
        box_divider
        box_row "Helper: ./scripts/play-register.sh"
    else
        box_row "No GAPPS android_id to register for ${CURRENT_IMAGE_TYPE}."
        box_row "Run with GAPPS, then: ./scripts/play-register.sh"
    fi
    box_bottom
}

print_summary() {
    # $1 = ok|already|check-only|failed
    press_enter_to_continue "Press Enter to view summary..."
    printf '\n'
    box_top "Google Image Summary" "v${SCRIPT_VERSION}"
    case "$1" in
        ok)
            box_status_row "✔" "$C_GREEN" "Image ready: ${CURRENT_IMAGE_TYPE} (selected ${SYSTEM_TYPE})"
            ;;
        already)
            box_status_row "✔" "$C_GREEN" "Already provisioned: ${CURRENT_IMAGE_TYPE}"
            ;;
        check-only)
            box_status_row "✔" "$C_GREEN" "Check-only complete: nothing was changed."
            ;;
        *)
            box_status_row "✖" "$C_RED" "Image setup incomplete; see errors above."
            ;;
    esac
    box_divider
    box_row "Launch anytime:  waydroid show-full-ui"
    if [[ "$CURRENT_IMAGE_TYPE" == "GAPPS" ]]; then
        box_row "Certify Play Store:  ./scripts/play-register.sh"
    else
        box_row "Want Google Apps?  ./scripts/${SCRIPT_NAME} --download"
    fi
    box_bottom
}

download_image() {
    local need_force=0
    if (( FORCE_REINIT )); then
        need_force=1
        log_warn "--force-reinit: replacing existing image (${CURRENT_IMAGE_TYPE}) with ${SYSTEM_TYPE}; Android app data may be reset."
    elif (( CFG_EXISTS )) && [[ "$CURRENT_IMAGE_TYPE" != "$SYSTEM_TYPE" ]]; then
        log_warn "Existing image is ${CURRENT_IMAGE_TYPE}, but ${SYSTEM_TYPE} was selected."
        log_warn "Switching stops ${SERVICE_NAME}, runs 'sudo waydroid init -s ${SYSTEM_TYPE} -f', and may reset Android app data."
        if ! confirm "Switch to ${SYSTEM_TYPE} now? Existing app data may be reset."; then
            log_warn "Switch declined; keeping ${CURRENT_IMAGE_TYPE}."
            return 2
        fi
        need_force=1
    fi

    if (( need_force )); then
        ensure_sudo
        if command -v waydroid >/dev/null 2>&1; then
            timeout 10 waydroid session stop >/dev/null 2>&1 || true
            UI_STARTED_SESSION=0
        fi
        if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
            if ! run_with_spinner "Stopping ${SERVICE_NAME} before re-initialization" \
                sudo systemctl stop "$SERVICE_NAME"; then
                log_fail "Could not stop ${SERVICE_NAME}; refusing to force re-initialize."
                return 1
            fi
        fi
        ensure_sudo
        if ! run_with_spinner "Downloading ${SYSTEM_TYPE} image (force)" \
            sudo waydroid init -s "$SYSTEM_TYPE" -f; then
            log_fail "waydroid init -s ${SYSTEM_TYPE} -f failed. Check network access to ota.waydro.id/SourceForge."
            return 1
        fi
    else
        log_info "Downloading the official ${SYSTEM_TYPE} image via Waydroid (nothing is bundled here): sudo waydroid init -s ${SYSTEM_TYPE}"
        if ! confirm "Download official Waydroid ${SYSTEM_TYPE} images (~1+ GB) now?"; then
            log_warn "Download declined. Re-run with --download when ready."
            return 2
        fi
        ensure_sudo
        if ! run_with_spinner "Downloading ${SYSTEM_TYPE} image" \
            sudo waydroid init -s "$SYSTEM_TYPE"; then
            log_fail "waydroid init -s ${SYSTEM_TYPE} failed. Check network access to ota.waydro.id/SourceForge."
            return 1
        fi
    fi

    if ! waydroid_initialized; then
        log_fail "waydroid init finished but images/config are incomplete under /var/lib/waydroid."
        return 1
    fi
    CURRENT_IMAGE_TYPE="$(parse_image_type)"
    if [[ "$CURRENT_IMAGE_TYPE" == "$SYSTEM_TYPE" ]]; then
        log_ok "Verified waydroid.cfg image type: ${CURRENT_IMAGE_TYPE}."
    else
        log_warn "waydroid.cfg reports '${CURRENT_IMAGE_TYPE}' instead of '${SYSTEM_TYPE}'."
    fi
    INITIALIZED=1
    return 0
}

launch_flow() {
    # Recommended flow: bring the UI up, let the user finish setup inside it,
    # then verify + (for GAPPS) query the certification ID before stopping
    # only a session this script started.
    if ! run_with_spinner "Launching Waydroid UI (waydroid show-full-ui)" start_ui_session; then
        log_fail "Could not start a Waydroid session. Inspect: waydroid status; waydroid log"
        log_info "Networking broken? Run: ./scripts/fix-waydroid-net.sh"
        stop_ui_session || true
        return 1
    fi
    log_ok "Waydroid UI session is RUNNING."
    if [[ "$CURRENT_IMAGE_TYPE" != "$SYSTEM_TYPE" ]]; then
        printf '\n'
        log_info "In the Waydroid window, complete first-launch setup now."
        log_info "If prompted for the image type, choose ${SYSTEM_TYPE} (for Google Play Store choose GAPPS)."
        log_info "Alternatively close the UI and re-run this script with --download."
    fi
    press_enter_to_continue "Press Enter when setup is done (a session started by this script will then be stopped)..."
    CURRENT_IMAGE_TYPE="$(parse_image_type)"
    if [[ "$CURRENT_IMAGE_TYPE" == "GAPPS" ]]; then
        if ! run_with_spinner "Querying Google Services Framework android_id" query_android_id; then
            log_warn "Automatic android_id query failed; use the manual command in the summary."
        fi
    fi
    if (( UI_STARTED_SESSION )); then
        stop_ui_session || true
        log_info "Session started by this script was stopped; launch anytime with: waydroid show-full-ui"
    elif (( UI_PREEXISTING_SESSION )); then
        log_info "Pre-existing session left running."
    fi
    return 0
}

main() {
    while (( $# > 0 )); do
        case "$1" in
            --launch-ui)    DOWNLOAD_MODE=0 ;;
            --download)     DOWNLOAD_MODE=1 ;;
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
                SYSTEM_FLAG_GIVEN=1
                shift
                ;;
            --system=*)
                SYSTEM_TYPE="${1#*=}"
                SYSTEM_TYPE="${SYSTEM_TYPE^^}"
                SYSTEM_FLAG_GIVEN=1
                ;;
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
        *)
            printf "Invalid --system value '%s'. Expected GAPPS or VANILLA.\n" "$SYSTEM_TYPE" >&2
            exit 2
            ;;
    esac

    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        printf 'Do not run this script as root or with sudo.\n' >&2
        exit 1
    fi

    if (( CHECK_ONLY )); then
        MODE_DESCRIPTION="check-only mode  ·  nothing will be changed"
    elif (( DOWNLOAD_MODE )); then
        MODE_DESCRIPTION="download mode  ·  script-driven waydroid init"
    else
        MODE_DESCRIPTION="recommended mode  ·  launch UI and finish setup inside it"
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

    if (( CHECK_ONLY )); then
        step_begin "Summarizing state"
        if (( INSTALLED == 0 )); then
            log_info "Install core Waydroid first: ./scripts/install-waydroid.sh"
            step_begin "Done"
            print_summary "failed"
            exit 1
        fi
        if (( INITIALIZED )) && [[ "$CURRENT_IMAGE_TYPE" == "$SYSTEM_TYPE" ]]; then
            log_ok "Selected ${SYSTEM_TYPE} image is already initialized."
            step_begin "Done"
            print_summary "check-only"
            return 0
        fi
        log_info "Next: ${SCRIPT_NAME} --download   (or launch the UI and finish setup inside it)"
        step_begin "Done"
        print_summary "check-only"
        return 0
    fi

    if (( INSTALLED == 0 )); then
        log_fail "Waydroid is not installed; run ./scripts/install-waydroid.sh first."
        print_summary "failed"
        exit 1
    fi

    step_begin "Provisioning ${SYSTEM_TYPE} image"
    if (( DOWNLOAD_MODE )); then
        if (( INITIALIZED )) && [[ "$CURRENT_IMAGE_TYPE" == "$SYSTEM_TYPE" ]] && (( ! FORCE_REINIT )); then
            log_ok "Waydroid images are already initialized (${SYSTEM_TYPE}); skipping download."
        else
            local drc=0
            download_image || drc=$?
            if (( drc == 2 )); then
                print_summary "failed"
                return 0
            fi
            if (( drc != 0 )); then
                print_summary "failed"
                exit 1
            fi
        fi
    else
        log_info "Recommended flow: Waydroid UI will launch next; finish image setup inside it."
        if (( INITIALIZED )) && [[ "$CURRENT_IMAGE_TYPE" == "$SYSTEM_TYPE" ]]; then
            log_info "Detected ${SYSTEM_TYPE} is already initialized; launching UI to verify and fetch the certification ID."
        fi
    fi

    step_begin "Launching UI and verifying"
    if ! launch_flow; then
        print_summary "failed"
        exit 1
    fi

    CURRENT_IMAGE_TYPE="$(parse_image_type)"
    if (( INITIALIZED )) || waydroid_initialized; then
        INITIALIZED=1
    fi
    if [[ "$CURRENT_IMAGE_TYPE" == "GAPPS" ]]; then
        print_cert_guidance
    fi
    print_summary "ok"
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
