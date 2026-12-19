#!/usr/bin/env bash
#
# setup-keymapper-rust.sh - build, check and run the hybrid keymapper/macro system:
#   keymapper-daemon/   Rust host daemon (evdev capture, uinput virtual touchscreen, IPC)
#   android-overlay/    Android overlay app source (HUD + visual editor), built to the state dir
#
# Nothing is built inside the repository: cargo output goes to <state>/build/cargo, the daemon binary to
# <state>/bin, the Android build to <state>/build/android and the APK to <state>/apk. The APK is only ever
# published as a GitHub Release asset (--release-apk), never committed.
#
# This script never touches waydroid-net.sh, LXC_USE_NFT or /var/lib/waydroid/images/.
#
# Usage: ./scripts/setup-keymapper-rust.sh [--diagnose] [--build] [--check] [--run] [--permissions]
#        [--attach] [--detach] [--pair] [--build-apk] [--release-apk TAG] [--install-apk [TAG]] [--restore] [--dry-run] [--yes] [--no-anim]
#

set -Eeuo pipefail

SCRIPT_NAME="setup-keymapper-rust.sh"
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

SUDO_REASON="install a udev rule and attach the virtual touchscreen to the Waydroid container"
STATE_ROOT="${WAYDROID_TOOLKIT_STATE_DIR:-${XDG_STATE_HOME:-${HOME:-/root}/.local/state}/waydroid-toolkit}"
STATE_DIR="${STATE_ROOT}/keymapper-rust"
BIN_DIR="${STATE_DIR}/bin"
BUILD_DIR="${STATE_DIR}/build"
APK_DIR="${STATE_DIR}/apk"
BIN="${BIN_DIR}/waydroid-keymapper"
UDEV_RULE="${UDEV_RULE_FILE:-/etc/udev/rules.d/70-waydroid-keymapper.rules}"
RULE_MARK="${STATE_DIR}/udev-rule.installed"
ATTACH_STATE="${STATE_DIR}/attached.nodes"
LXC_PATH="${WAYDROID_LXC_PATH:-/var/lib/waydroid/lxc}"
LXC_NAME="waydroid"
DAEMON_DIR="${TOOLKIT_ROOT}/keymapper-daemon"
ANDROID_DIR="${TOOLKIT_ROOT}/android-overlay"
APK_NAME="waydroid-keymapper-overlay.apk"
TOUCH_DEV_NAME="waydroid-keymapper touch"
PROC_INPUT_DEVICES="${PROC_INPUT_DEVICES:-/proc/bus/input/devices}"
UI_NO_ALT_SCREEN=1

ACTION=""
RELEASE_TAG=""
DRY_RUN=0
ASSUME_YES=0
NO_ANIM="${NO_ANIM:-0}"
SUMMARY_NOTE=""

usage() {
    cat <<EOF
${C_BOLD:-}Usage:${C_RESET:-} ./scripts/${SCRIPT_NAME} [OPTIONS]

Hybrid keymapper: Rust host daemon + Android overlay. No option: interactive menu.

Options:
  --diagnose          Report toolchain, permissions, devices, adb, daemon and profiles; change nothing
  --build             Build the daemon (release) into ${BIN_DIR}
  --check             Run the daemon's own check (uinput, input devices, adb, profiles)
  --run               Run the daemon in the foreground (Ctrl+C stops it and releases every touch/grab)
  --permissions       Install a udev rule making /dev/uinput usable by the 'input' group (sudo, backed up, undone by --restore)
  --attach            Attach the virtual touchscreen to the Waydroid container (sudo, needs the daemon running)
  --detach            Detach it again
  --pair              Send host address + token to the overlay app (adb-only broadcast)
  --build-apk         Build the overlay APK into ${APK_DIR} (needs JDK 17, Android SDK, gradle)
  --release-apk TAG   Publish the APK to GitHub Release TAG (asks first): built locally when gradle + Android SDK exist,
                      otherwise by triggering the keymapper-apk CI workflow, which builds it and attaches it itself
  --install-apk [TAG] Download the overlay APK from a GitHub Release (default: newest keymapper-v*) into a temp dir under /tmp,
                      verify it, install it with adb, delete the download. No local build needed
  --restore           Undo --permissions and --attach
  --dry-run           Show what would happen; change nothing
  --yes, -y           Auto-confirm prompts (never auto-publishes a release)
  --no-anim           Static UI
  -h, --help          Show this help and exit

State (profiles, macros, logs, token): ${STATE_DIR}
Exit codes: 0 success, 1 failure, 2 usage error, 130 interrupted.
EOF
}

diag_line() { printf '  %s %s: %s\n' "$(badge_styled "$1")" "$2" "$3"; }

sanitize_input() {
    local v="${1:-}"
    v="${v//$'\r'/}"
    v="$(printf '%s' "$v" | tr -d '[:cntrl:][:space:]')"
    printf '%s' "${v:0:80}"
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

have() { command -v "$1" >/dev/null 2>&1; }

cargo_bin() {
    if have cargo; then command -v cargo; elif [[ -x "${HOME}/.cargo/bin/cargo" ]]; then printf '%s\n' "${HOME}/.cargo/bin/cargo"; fi
}

acquire_root() {
    # Never exits (ensure_sudo would exit the whole menu on a cancelled prompt).
    HAVE_ROOT=0
    have sudo || return 0
    if sudo -n true 2>/dev/null; then HAVE_ROOT=1; return 0; fi
    if [[ -t 0 && -t 1 ]]; then
        log_info "sudo is needed for this step (Enter at the password prompt cancels it)."
        if sudo -v; then HAVE_ROOT=1; else log_warn "sudo was not granted."; fi
    fi
    return 0
}

daemon_running() {
    [[ -x "$BIN" ]] && "$BIN" ctl ping >/dev/null 2>&1
}

touch_node() {
    # prints eventN of the virtual touchscreen (empty if not present)
    awk -v n="$TOUCH_DEV_NAME" '
        /^N: Name=/ { name=$0; sub(/^N: Name="/, "", name); sub(/"$/, "", name) }
        /^H: Handlers=/ { if (name==n) { for (i=1;i<=NF;i++) if ($i ~ /^event[0-9]+$/) { print $i; exit } } }
    ' "$PROC_INPUT_DEVICES" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

cmd_diagnose() {
    local c="" tok="" n="" profiles=0 apks="" gver=""
    printf '\n'
    c="$(cargo_bin || true)"
    if [[ -n "$c" ]]; then diag_line OK "cargo" "$("$c" --version 2>/dev/null)"; else diag_line WARN "cargo" "not found (install rustup from https://rustup.rs to build the daemon)"; fi
    if [[ -x "$BIN" ]]; then diag_line OK "daemon binary" "$BIN ($("$BIN" version 2>/dev/null || echo '?'))"; else diag_line WARN "daemon binary" "not built yet (--build)"; fi
    if [[ -w /dev/uinput ]]; then diag_line OK "/dev/uinput" "writable"; else diag_line WARN "/dev/uinput" "not writable by you (--permissions installs a udev rule; the adb backend works without it, taps/swipes only)"; fi
    if id -nG | tr ' ' '\n' | grep -qx input; then diag_line OK "input group" "you are a member"; else diag_line WARN "input group" "not a member of 'input' (sudo usermod -aG input \$USER, then log in again); keyboard/mouse capture needs it"; fi
    if [[ -f "$UDEV_RULE" ]]; then diag_line OK "udev rule" "$UDEV_RULE"; else diag_line INFO "udev rule" "not installed"; fi
    if have adb; then diag_line OK "adb" "$(adb version 2>/dev/null | head -n1)"; else diag_line WARN "adb" "not installed (focus tracking and the adb backend need it)"; fi
    if have waydroid; then diag_line OK "waydroid" "$(timeout 8 waydroid status 2>/dev/null | awk -F: '$1=="Container"{gsub(/ /,"",$2); print $2}')"; else diag_line WARN "waydroid" "not installed"; fi
    if daemon_running; then diag_line OK "daemon" "running"; else diag_line INFO "daemon" "not running"; fi
    n="$(touch_node)"
    if [[ -n "$n" ]]; then diag_line OK "virtual touchscreen" "/dev/input/${n}"; else diag_line INFO "virtual touchscreen" "not present (daemon not running or backend=adb)"; fi
    if [[ -s "$ATTACH_STATE" ]]; then diag_line OK "container attach" "$(tr '\n' ' ' <"$ATTACH_STATE")"; else diag_line INFO "container attach" "not attached"; fi
    if [[ -d "${STATE_DIR}/profiles" ]]; then profiles="$(find "${STATE_DIR}/profiles" -maxdepth 1 -name '*.toml' 2>/dev/null | wc -l || true)"; fi
    diag_line INFO "profiles" "${profiles:-0} in ${STATE_DIR}/profiles"
    if [[ -f "${STATE_DIR}/token" ]]; then tok="present (0600)"; else tok="created on first daemon start"; fi
    diag_line INFO "pairing token" "$tok"
    if have java; then diag_line OK "java" "$(java -version 2>&1 | head -n1)"; else diag_line INFO "java" "missing (only needed for --build-apk)"; fi
    if [[ -n "${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}" ]]; then diag_line OK "Android SDK" "${ANDROID_HOME:-$ANDROID_SDK_ROOT}"; else diag_line INFO "Android SDK" "ANDROID_HOME not set (only needed for --build-apk)"; fi
    if have gradle; then gver="$(gradle --version 2>/dev/null | awk '/^Gradle/{print $2; exit}' || true)"; diag_line OK "gradle" "${gver:-installed}"; else diag_line INFO "gradle" "missing (only needed for --build-apk)"; fi
    if have gh; then diag_line OK "gh" "$(gh auth status 2>&1 | head -n1)"; else diag_line INFO "gh" "missing (only needed for --release-apk)"; fi
    apks="$(cd "$TOOLKIT_ROOT" && git ls-files '*.apk' '*.aab' 2>/dev/null | wc -l || true)"
    if [[ "${apks:-0}" == 0 ]]; then diag_line OK "APKs tracked by git" "0 (APKs live on GitHub Releases only)"; else diag_line FAIL "APKs tracked by git" "${apks} (must be 0)"; fi
    return 0
}

cmd_build() {
    local c=""
    c="$(cargo_bin || true)"
    [[ -n "$c" ]] || { log_fail "cargo not found. Install Rust from https://rustup.rs and retry."; return 1; }
    [[ -f "${DAEMON_DIR}/Cargo.toml" ]] || { log_fail "Missing ${DAEMON_DIR}/Cargo.toml"; return 1; }
    if (( DRY_RUN )); then
        printf '  [DRY-RUN] CARGO_TARGET_DIR=%s cargo build --release --manifest-path %s/Cargo.toml\n' "${BUILD_DIR}/cargo" "$DAEMON_DIR"
        printf '  [DRY-RUN] install -m 0755 daemon binary -> %s\n' "$BIN"
        return 0
    fi
    mkdir -p -- "$BIN_DIR" "$BUILD_DIR"
    log_info "Building the daemon (first build downloads crates from crates.io)..."
    if ! CARGO_TARGET_DIR="${BUILD_DIR}/cargo" "$c" build --release --manifest-path "${DAEMON_DIR}/Cargo.toml"; then
        log_fail "cargo build failed."; return 1
    fi
    install -m 0755 "${BUILD_DIR}/cargo/release/waydroid-keymapper" "$BIN"
    log_ok "Built ${BIN}"
    SUMMARY_NOTE="daemon built"
}

cmd_check() {
    [[ -x "$BIN" ]] || { log_fail "Daemon not built yet; run --build first."; return 1; }
    if (( DRY_RUN )); then printf '  [DRY-RUN] %s check\n' "$BIN"; return 0; fi
    "$BIN" check
}

cmd_run() {
    [[ -x "$BIN" ]] || { log_fail "Daemon not built yet; run --build first."; return 1; }
    if (( DRY_RUN )); then printf '  [DRY-RUN] %s run\n' "$BIN"; return 0; fi
    printf '  Keys: F10 toggle keymap, F9 overlay, F12 panic (stop + release everything). Ctrl+C stops the daemon.\n'
    "$BIN" run || return $?
}

cmd_permissions() {
    local tmp=""
    if [[ -w /dev/uinput ]]; then log_ok "/dev/uinput is already writable; nothing to do."; return 0; fi
    printf '  Installs %s (GROUP="input", MODE="0660" for /dev/uinput) so the daemon can create its virtual\n' "$UDEV_RULE"
    printf '  touchscreen without root. Undo with --restore. Nothing else on the system is changed.\n'
    if (( DRY_RUN )); then
        printf '  [DRY-RUN] write %s ; udevadm control --reload ; udevadm trigger --name-match=uinput ; modprobe uinput\n' "$UDEV_RULE"
        return 0
    fi
    confirm "Install the udev rule now?" || return 2
    acquire_root
    (( HAVE_ROOT )) || { log_fail "Root is required for this step."; return 1; }
    mkdir -p -- "$STATE_DIR"
    tmp="$(mktemp)"
    printf '# Installed by waydroid-toolkit setup-keymapper-rust.sh; remove with --restore\nKERNEL=="uinput", GROUP="input", MODE="0660", OPTIONS+="static_node=uinput"\n' >"$tmp"
    if [[ -f "$UDEV_RULE" && ! -f "${UDEV_RULE}.toolkit-bak" ]]; then sudo cp -a -- "$UDEV_RULE" "${UDEV_RULE}.toolkit-bak"; fi
    sudo install -m 0644 -- "$tmp" "$UDEV_RULE"
    rm -f -- "$tmp"
    sudo modprobe uinput 2>/dev/null || true
    sudo udevadm control --reload 2>/dev/null || true
    sudo udevadm trigger --name-match=uinput 2>/dev/null || sudo udevadm trigger 2>/dev/null || true
    sleep 1
    : >"$RULE_MARK"
    if [[ -w /dev/uinput ]]; then log_ok "/dev/uinput is now writable."; else
        log_warn "Rule installed, but /dev/uinput is still not writable by this shell: make sure you are in the 'input' group and log in again."
    fi
    SUMMARY_NOTE="udev rule installed"
}

guest_sh() { sudo waydroid shell -- sh -c "$1" 2>/dev/null; }

cmd_attach() {
    local node=""
    have lxc-device || { log_fail "lxc-device not found (package lxc)."; return 1; }
    node="$(touch_node)"
    [[ -n "$node" ]] || { log_fail "The virtual touchscreen does not exist. Start the daemon first (--run) with backend=uinput."; return 1; }
    printf '  Attaches /dev/input/%s ("%s") to the running container so Android sees a real multi-touch screen.\n' "$node" "$TOUCH_DEV_NAME"
    printf '  Temporary: gone after a Waydroid restart or --detach. Not verified on every image; --detach undoes it.\n'
    if (( DRY_RUN )); then
        printf '  [DRY-RUN] sudo lxc-device -P %s -n %s add /dev/input/%s ; chmod 0660 + chown 0:1004 in the guest\n' "$LXC_PATH" "$LXC_NAME" "$node"
        return 0
    fi
    [[ "$(timeout 8 waydroid status 2>/dev/null | awk -F: '$1=="Container"{gsub(/ /,"",$2); print $2}')" == RUNNING ]] || { log_fail "Waydroid container is not running."; return 1; }
    confirm "Attach the virtual touchscreen now?" || return 2
    acquire_root
    (( HAVE_ROOT )) || { log_fail "Root is required for this step."; return 1; }
    if ! sudo lxc-device -P "$LXC_PATH" -n "$LXC_NAME" add "/dev/input/${node}" >/dev/null 2>&1; then
        log_fail "lxc-device could not add /dev/input/${node}."; return 1
    fi
    guest_sh "chmod 0660 /dev/input/${node}; chown 0:1004 /dev/input/${node}" >/dev/null || true
    if guest_sh 'ls /dev/input' | grep -qx "$node"; then
        mkdir -p -- "$STATE_DIR"
        grep -qx "$node" "$ATTACH_STATE" 2>/dev/null || printf '%s\n' "$node" >>"$ATTACH_STATE"
        log_ok "Attached. The guest sees /dev/input/${node}."
        SUMMARY_NOTE="touchscreen attached"
    else
        sudo lxc-device -P "$LXC_PATH" -n "$LXC_NAME" del "/dev/input/${node}" >/dev/null 2>&1 || true
        log_fail "The node was added but the guest cannot see it; removed again. Set backend = \"adb\" in config.toml instead."
        return 1
    fi
}

cmd_detach() {
    local node=""
    [[ -s "$ATTACH_STATE" ]] || { log_info "Nothing attached."; return 0; }
    if (( DRY_RUN )); then
        while read -r node; do printf '  [DRY-RUN] sudo lxc-device -P %s -n %s del /dev/input/%s\n' "$LXC_PATH" "$LXC_NAME" "$node"; done <"$ATTACH_STATE"
        return 0
    fi
    acquire_root
    (( HAVE_ROOT )) || { log_fail "Root is required for this step."; return 1; }
    while read -r node; do
        [[ "$node" =~ ^event[0-9]+$ ]] || continue
        sudo lxc-device -P "$LXC_PATH" -n "$LXC_NAME" del "/dev/input/${node}" >/dev/null 2>&1 || true
        log_ok "Detached ${node}."
    done <"$ATTACH_STATE"
    rm -f -- "$ATTACH_STATE"
}

cmd_pair() {
    local host="" token="" info="" serial="192.168.240.112:5555"
    [[ -x "$BIN" ]] || { log_fail "Daemon not built yet; run --build first."; return 1; }
    have adb || { log_fail "adb is not installed."; return 1; }
    info="$("$BIN" pair-info)"
    host="$(awk -F= '$1=="host"{print $2}' <<<"$info")"
    token="$(awk -F= '$1=="token"{print $2}' <<<"$info")"
    [[ -n "$token" ]] || { log_fail "No token available."; return 1; }
    if (( DRY_RUN )); then
        printf '  [DRY-RUN] adb -s %s shell am broadcast -a dev.waydroidtoolkit.keymapper.PAIR --es host %s --es token <hidden>\n' "$serial" "$host"
        return 0
    fi
    adb connect "$serial" >/dev/null 2>&1 || true
    if adb -s "$serial" shell am broadcast -a dev.waydroidtoolkit.keymapper.PAIR -p dev.waydroidtoolkit.keymapper --es host "$host" --es token "$token" >/dev/null 2>&1; then
        log_ok "Pairing sent to the overlay app (host ${host})."
    else
        log_fail "Could not reach the overlay app. Install the APK first and enable TCP adb (setup-wireless-adb.sh --enable)."
        return 1
    fi
}

build_apk() {
    local out="" apk="" ks="${STATE_DIR}/android/signing.jks" pass_file="${STATE_DIR}/android/signing.pass"
    [[ -d "$ANDROID_DIR" ]] || { log_fail "Missing ${ANDROID_DIR}"; return 1; }
    have gradle || { log_fail "gradle is not installed (needs Gradle 8.9+, JDK 17, Android SDK platform 34)."; return 1; }
    have java || { log_fail "JDK 17 is not installed."; return 1; }
    [[ -n "${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}" ]] || { log_fail "ANDROID_HOME is not set."; return 1; }
    mkdir -p -- "$APK_DIR" "${BUILD_DIR}/android" "${STATE_DIR}/android"
    if [[ ! -f "$ks" ]]; then
        have keytool || { log_fail "keytool (JDK) is required to create the local signing key."; return 1; }
        ( umask 077; head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n' >"$pass_file" )
        keytool -genkeypair -keystore "$ks" -storepass "$(cat "$pass_file")" -keypass "$(cat "$pass_file")" -alias keymapper \
            -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=waydroid-keymapper" >/dev/null 2>&1 || { log_fail "keytool failed."; return 1; }
        chmod 600 "$ks" "$pass_file"
        log_info "Created a local signing key in ${STATE_DIR}/android (kept outside the repository)."
    fi
    ( cd "$ANDROID_DIR" && KEYMAPPER_BUILD_DIR="${BUILD_DIR}/android" KEYMAPPER_KEYSTORE="$ks" KEYMAPPER_KS_PASS="$(cat "$pass_file")" gradle --no-daemon :app:assembleRelease ) || { log_fail "Gradle build failed."; return 1; }
    apk="$(find "${BUILD_DIR}/android" -name '*-release.apk' 2>/dev/null | head -n1 || true)"
    [[ -n "$apk" && -f "$apk" ]] || { log_fail "Build finished but no release APK was found."; return 1; }
    out="${APK_DIR}/${APK_NAME}"
    cp -f -- "$apk" "$out"
    log_ok "APK: ${out} (sha256 $(sha256sum "$out" | cut -c1-16)...)"
}

cmd_build_apk() {
    if (( DRY_RUN )); then
        printf '  [DRY-RUN] gradle :app:assembleRelease in %s (output %s, APK -> %s)\n' "$ANDROID_DIR" "${BUILD_DIR}/android" "${APK_DIR}/${APK_NAME}"
        return 0
    fi
    build_apk
    SUMMARY_NOTE="APK built (local only)"
}

cmd_install_apk() {
    local tag="${1:-}" repo="" tmp="" apk="" serial="192.168.240.112:5555" pkg="dev.waydroidtoolkit.keymapper"
    have gh || { log_fail "gh (GitHub CLI) is not installed."; return 1; }
    have adb || { log_fail "adb is not installed."; return 1; }
    gh auth status >/dev/null 2>&1 || { log_fail "gh is not logged in (gh auth login)."; return 1; }
    repo="$(cd "$TOOLKIT_ROOT" && gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || true)"
    repo="${repo:-wtslinux/Waydroid-Help}"
    if [[ -z "$tag" ]]; then
        tag="$(gh release list -R "$repo" --limit 30 --json tagName -q '.[].tagName' 2>/dev/null | grep -E '^keymapper-v' | head -n1 || true)"
    fi
    [[ "$tag" =~ ^[A-Za-z0-9._-]{1,60}$ ]] || { log_fail "No keymapper release found in ${repo}. Publish one first (--release-apk TAG)."; return 1; }
    printf '  Installs the overlay APK from %s release %s into Waydroid (%s).\n' "$repo" "$tag" "$serial"
    if (( DRY_RUN )); then
        printf '  [DRY-RUN] gh release download %s -p *.apk -> temp dir under /tmp ; unzip -t ; adb -s %s install -r ; rm temp dir\n' "$tag" "$serial"
        return 0
    fi
    confirm "Download and install it now?" || return 2
    adb connect "$serial" >/dev/null 2>&1 || true
    timeout 6 adb -s "$serial" get-state >/dev/null 2>&1 || { log_fail "Waydroid is not reachable over adb at ${serial} (run setup-wireless-adb.sh --enable)."; return 1; }
    tmp="$(mktemp -d /tmp/waydroid-keymapper-apk.XXXXXX)"
    if ! gh release download "$tag" -R "$repo" -p '*.apk' -D "$tmp" --clobber; then
        rm -rf -- "$tmp"; log_fail "Download failed."; return 1
    fi
    apk="$(find "$tmp" -maxdepth 1 -name '*.apk' | head -n1 || true)"
    if [[ -z "$apk" ]] || ! unzip -tq "$apk" >/dev/null 2>&1 || ! unzip -Z1 "$apk" | grep -qx 'AndroidManifest.xml'; then
        rm -rf -- "$tmp"; log_fail "The downloaded file is not a valid APK."; return 1
    fi
    log_info "sha256 $(sha256sum "$apk" | cut -d' ' -f1)"
    if ! adb -s "$serial" install -r "$apk"; then rm -rf -- "$tmp"; log_fail "adb install failed."; return 1; fi
    rm -rf -- "$tmp"
    log_ok "Installed ${pkg} (download removed)."
    if confirm "Allow 'display over other apps' for it now (needed for the overlay)?"; then
        adb -s "$serial" shell appops set "$pkg" SYSTEM_ALERT_WINDOW allow >/dev/null 2>&1 && log_ok "Overlay permission granted." || log_warn "Could not grant it; open the app and use its grant button."
    fi
    printf '  Next: start the daemon (--run), then --pair, then open the app in Waydroid.\n'
    SUMMARY_NOTE="APK ${tag} installed"
}

cmd_release_apk() {
    local tag="$1" apk="" repo=""
    [[ "$tag" =~ ^[A-Za-z0-9._-]{1,60}$ ]] || { log_fail "Invalid tag '${tag}'."; return 1; }
    have gh || { log_fail "gh (GitHub CLI) is not installed."; return 1; }
    if (( DRY_RUN )); then
        printf '  [DRY-RUN] without local gradle: gh workflow run keymapper-apk.yml -f tag=%s ; with it: build, then gh release upload %s %s --clobber\n' "$tag" "$tag" "${APK_DIR}/${APK_NAME}"
        printf '  [DRY-RUN] the APK is a Release asset only; nothing is committed.\n'
        return 0
    fi
    gh auth status >/dev/null 2>&1 || { log_fail "gh is not logged in (gh auth login)."; return 1; }
    repo="$(cd "$TOOLKIT_ROOT" && gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || true)"
    [[ -n "$repo" ]] || { log_fail "Cannot determine the GitHub repository from this checkout."; return 1; }
    if ! have gradle || ! have java || [[ -z "${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}" ]]; then
        printf '\n  No local gradle/Android SDK: the keymapper-apk CI workflow will build the APK and attach it to release %s of %s itself.\n' "$tag" "$repo"
        if (( ASSUME_YES )); then log_warn "--yes does not publish releases; run interactively to confirm."; return 2; fi
        confirm "Trigger the CI build and publish release ${tag}?" || return 2
        if ! ( cd "$TOOLKIT_ROOT" && gh workflow run keymapper-apk.yml -R "$repo" -f tag="$tag" ); then log_fail "Could not start the workflow."; return 1; fi
        log_ok "Workflow started. Watch it: gh run list -R ${repo} --workflow keymapper-apk.yml -L 1  (then --install-apk ${tag})"
        SUMMARY_NOTE="CI build started for ${tag}"
        return 0
    fi
    build_apk || return 1
    apk="${APK_DIR}/${APK_NAME}"
    printf '\n  This PUBLISHES %s to a release of %s (tag %s). Anyone can download it.\n' "$APK_NAME" "$repo" "$tag"
    # A release is public: never auto-approved by --yes.
    if (( ASSUME_YES )); then log_warn "--yes does not publish releases; run interactively to confirm."; return 2; fi
    confirm "Publish to ${repo} release ${tag}?" || return 2
    if ! ( cd "$TOOLKIT_ROOT" && { gh release view "$tag" >/dev/null 2>&1 || gh release create "$tag" --title "Keymapper overlay ${tag}" --notes "Android overlay APK for the Waydroid keymapper. SHA256: $(sha256sum "$apk" | cut -d' ' -f1)"; } && gh release upload "$tag" "$apk" --clobber ); then
        log_fail "gh release upload failed."; return 1
    fi
    log_ok "Uploaded ${APK_NAME} to release ${tag}."
    SUMMARY_NOTE="APK attached to release ${tag}"
}

cmd_restore() {
    local did=0
    if [[ -s "$ATTACH_STATE" ]]; then cmd_detach && did=1; fi
    if [[ -f "$RULE_MARK" ]]; then
        printf '  Removes %s (restoring a previous copy if one was saved).\n' "$UDEV_RULE"
        if (( DRY_RUN )); then printf '  [DRY-RUN] sudo rm %s ; udevadm control --reload\n' "$UDEV_RULE"; return 0; fi
        confirm "Remove the udev rule?" || return 2
        acquire_root
        (( HAVE_ROOT )) || { log_fail "Root is required for this step."; return 1; }
        if [[ -f "${UDEV_RULE}.toolkit-bak" ]]; then sudo mv -f -- "${UDEV_RULE}.toolkit-bak" "$UDEV_RULE"; else sudo rm -f -- "$UDEV_RULE"; fi
        sudo udevadm control --reload 2>/dev/null || true
        rm -f -- "$RULE_MARK"; did=1
        log_ok "udev rule removed."
    fi
    (( did )) || log_info "Nothing to restore."
    return 0
}

# ---------------------------------------------------------------------------
# Menu and entry point
# ---------------------------------------------------------------------------

run_menu() {
    local pick="" rc=0 tag=""
    while true; do
        cat <<'EOF'

  [1] Diagnose                        [2] Build daemon
  [3] Check (uinput/devices/adb)      [4] Run daemon (foreground)
  [5] Fix /dev/uinput permissions     [6] Attach virtual touchscreen
  [7] Pair overlay app                [8] Build overlay APK (local)
  [9] Publish APK to a GitHub Release [10] Restore (undo 5/6)
  [11] Install APK from the latest GitHub Release
  [0] Done
EOF
        read -r -p "  Select an option [0-11]: " pick || return 0
        pick="$(sanitize_input "$pick")"
        rc=0; SUMMARY_NOTE=""
        case "$pick" in
            1) cmd_diagnose || rc=$? ;;
            2) cmd_build || rc=$? ;;
            3) cmd_check || rc=$? ;;
            4) cmd_run || rc=$? ;;
            5) cmd_permissions || rc=$? ;;
            6) cmd_attach || rc=$? ;;
            7) cmd_pair || rc=$? ;;
            8) cmd_build_apk || rc=$? ;;
            9) read -r -p "  Release tag (e.g. keymapper-v0.1.0): " tag || tag=""
               tag="$(sanitize_input "$tag")"
               if [[ -z "$tag" ]]; then rc=2; else cmd_release_apk "$tag" || rc=$?; fi ;;
            10) cmd_restore || rc=$? ;;
            11) cmd_install_apk || rc=$? ;;
            0|q|Q) return 0 ;;
            *) printf "  Invalid selection '%s'. Enter a number from 0 to 11.\n" "$pick"; continue ;;
        esac
        (( rc == 0 || rc == 2 )) || log_warn "That action did not complete."
        press_enter_to_continue
    done
}

print_summary() {
    press_enter_to_continue "Press Enter to view summary..."
    printf '\n'
    box_top "Keymapper Summary" "v${SCRIPT_VERSION}"
    case "$1" in
        ok)        box_status_row "✔" "$C_GREEN" "Done${SUMMARY_NOTE:+: ${SUMMARY_NOTE}}." ;;
        dry-run)   box_status_row "✔" "$C_GREEN" "Dry run complete: nothing was changed." ;;
        cancelled) box_status_row "!" "$C_YELLOW" "Cancelled; nothing was changed." ;;
        *)         box_status_row "✖" "$C_RED" "Not completed; see messages above." ;;
    esac
    box_divider
    box_row "State:    ${STATE_DIR}"
    box_row "Profiles: ${STATE_DIR}/profiles/<package>.toml"
    box_row "Undo:     ./scripts/${SCRIPT_NAME} --restore"
    box_bottom
}

main() {
    while (( $# > 0 )); do
        case "$1" in
            --diagnose) ACTION=diagnose ;;
            --build) ACTION=build ;;
            --check) ACTION=check ;;
            --run) ACTION=run ;;
            --permissions) ACTION=permissions ;;
            --attach) ACTION=attach ;;
            --detach) ACTION=detach ;;
            --pair) ACTION=pair ;;
            --build-apk) ACTION=build-apk ;;
            --release-apk) (( $# >= 2 )) || { printf 'Option --release-apk requires a tag.\n' >&2; exit 2; }
                           ACTION=release-apk; RELEASE_TAG="$2"; shift ;;
            --install-apk) ACTION=install-apk
                           if (( $# >= 2 )) && [[ "$2" != --* ]]; then RELEASE_TAG="$2"; shift; fi ;;
            --restore) ACTION=restore ;;
            --dry-run|--check-only) DRY_RUN=1 ;;
            --yes|-y|--non-interactive) ASSUME_YES=1 ;;
            --no-anim) NO_ANIM=1 ;;
            -h|--help) usage; exit 0 ;;
            --) shift; break ;;
            *) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
        esac
        shift
    done
    if (( $# > 0 )); then printf 'Unexpected argument: %s\n' "$1" >&2; usage >&2; exit 2; fi
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then printf 'Do not run this script as root or with sudo.\n' >&2; exit 1; fi
    [[ -n "$ACTION" ]] || ACTION=menu
    if (( DRY_RUN )); then MODE_DESCRIPTION="${ACTION} mode  ·  dry run"; else MODE_DESCRIPTION="${ACTION} mode"; fi
    TOTAL_STEPS=3

    setup_traps
    ui_init
    ui_play_banner_animation
    printf '\n'
    box_top "Waydroid Keymapper (Rust + Overlay)" "v${SCRIPT_VERSION}"
    box_row "${BOOT_OS:-Linux} · ${BOOT_DISPLAY:-No display} · ${MODE_DESCRIPTION}"
    box_bottom

    step_begin "Preparing"
    mkdir -p -- "$STATE_DIR" 2>/dev/null || { log_fail "Cannot create ${STATE_DIR}."; exit 1; }
    [[ -d "$DAEMON_DIR" ]] || { log_fail "Missing ${DAEMON_DIR}."; exit 1; }

    step_begin "Running ${ACTION}"
    local rc=0
    case "$ACTION" in
        diagnose)    cmd_diagnose || rc=$? ;;
        build)       cmd_build || rc=$? ;;
        check)       cmd_check || rc=$? ;;
        run)         cmd_run || rc=$? ;;
        permissions) cmd_permissions || rc=$? ;;
        attach)      cmd_attach || rc=$? ;;
        detach)      cmd_detach || rc=$? ;;
        pair)        cmd_pair || rc=$? ;;
        build-apk)   cmd_build_apk || rc=$? ;;
        release-apk) cmd_release_apk "$RELEASE_TAG" || rc=$? ;;
        install-apk) cmd_install_apk "$RELEASE_TAG" || rc=$? ;;
        restore)     cmd_restore || rc=$? ;;
        menu)        run_menu ;;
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
