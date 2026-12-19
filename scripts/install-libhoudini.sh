#!/usr/bin/env bash
#
# install-libhoudini.sh - install Intel's libhoudini ARM translation layer into
# Waydroid so ARM-only apps/libraries can run on an x86/x86_64 image.
#
# Zero-binary repository rule: no .so/.apk/.img/.zip blob is stored in this
# repo. Pure shell (git/curl/tar/unzip/awk; no Python). The translation files
# are fetched at runtime into a mktemp -d workspace (removed by the shared EXIT
# trap) and placed into Waydroid's overlay layer
# (/var/lib/waydroid/overlay/system), so system.img is never modified.
# Android properties go into [properties] of waydroid.cfg, followed by
# `waydroid upgrade -o`. Backups + automatic rollback cover every step.
#
# Sources: (1) SGNight/Arm-NativeBridge at a pinned commit, only the folder
# for the image (14.0 for Android 13, 9.0 for Android 11), plus its
# fix_permissions.sh after a static safety review; (2) last resort only: the
# pinned supremegamers archive, MD5-checked. The payload layout is discovered
# dynamically (never hardcoded), ELF-ABI checked, and its SHA-256 is printed
# (--sha256 <hex> enforces a pin).
#
# This script does not touch waydroid-net.sh, the LXC network config or the
# LXC_USE_NFT drop-in.
#
# Usage: ./scripts/install-libhoudini.sh [--dry-run] [--check-only]
#        [--android 11|13] [--sha256 <hex>] [--yes] [--no-anim]
#

set -Eeuo pipefail

SCRIPT_NAME="install-libhoudini.sh"
SCRIPT_VERSION="1.1.0"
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

SUDO_REASON="stop the container and write into /var/lib/waydroid"
SERVICE_NAME="waydroid-container.service"
WAYDROID_VAR_DIR="${WAYDROID_VAR_DIR:-/var/lib/waydroid}"
WAYDROID_CFG="${WAYDROID_CFG:-${WAYDROID_VAR_DIR}/waydroid.cfg}"
IMAGES_DIR="${WAYDROID_IMAGES_DIR:-${WAYDROID_VAR_DIR}/images}"
OVERLAY_SYSTEM="${WAYDROID_OVERLAY_DIR:-${WAYDROID_VAR_DIR}/overlay}/system"
STATE_DIR="${WAYDROID_VAR_DIR}/.toolkit-houdini"
SESSION_WAIT_SECS=90

# Source 1 (primary): SGNight/Arm-NativeBridge at a pinned commit. Only the
# folder that matches the image is fetched (git sparse checkout; a filtered
# tarball extraction is the no-git fallback). Houdini 14.0 (Android 14 layout,
# arm64 + arm32) is used for Android 13 images, 9.0 for Android 11 images.
SGN_REPO_URL="https://github.com/SGNight/Arm-NativeBridge.git"
SGN_TARBALL_URL="https://codeload.github.com/SGNight/Arm-NativeBridge/tar.gz"
SGN_COMMIT="01df3054c478f30568ce74d78c4ef414ae6f6930"
declare -A SGN_DIR=(
    [11]="9.0"
    [13]="14.0"
)
# Source 2 (last resort, only when source 1 is unreachable or lacks the
# layout): pinned supremegamers archive, verified by the MD5 that the
# community waydroid_script project publishes for it. Plain curl + unzip; no
# third-party installer code is run.
HOUDINI_BASE="https://github.com/supremegamers/vendor_intel_proprietary_houdini/archive"
declare -A SRC_COMMIT=(
    [11]="81f2a51ef539a35aead396ab7fce2adf89f46e88"
    [13]="2f8f088671182e17e67321e098e8411a3972a628"
)
declare -A SRC_MD5=(
    [11]="fbff756612b4144797fbc99eadcb6653"
    [13]="37fe0899f1e4da7f9a724cca1c1ab1ea"
)

# Filled in at runtime from what the downloaded payload really contains
# (paths relative to /system), never hardcoded.
OWNED_PATHS=()
HOUDINI_PROPS=()
SRC_ROOT=""          # directory that mirrors /system (contains lib/ lib64/ bin/ ...)
SRC_NAME=""          # which source supplied it
PAYLOAD_SHA256=""
LAST_FAIL_CMD=""

DRY_RUN=0
CHECK_ONLY=0
ASSUME_YES=0
NO_ANIM="${NO_ANIM:-0}"
UI_NO_ALT_SCREEN=1
ANDROID_VERSION=""
EXPECT_SHA256=""

CFG_ARCH=""
PRESENT=0
OTHER_BRIDGE=""
SESSION_RUNNING=0
SERVICE_WAS_ACTIVE=0
SESSION_WAS_RUNNING=0
BACKUP_DIR=""
INSTALL_STARTED=0
EXTRACT_ROOT=""
VERIFIED=0
RUNTIME_CHECKED=0

usage() {
    cat <<EOF
${C_BOLD:-}Usage:${C_RESET:-} ./scripts/${SCRIPT_NAME} [OPTIONS]

Install the libhoudini ARM translation layer into Waydroid (x86/x86_64 images).
Files are downloaded at runtime and written to Waydroid's overlay layer; nothing
is stored in this repository and system.img is not modified.

Options:
  --dry-run        Run all checks and print the plan; change nothing
  --check-only     Report whether ARM translation is present; change nothing
  --android 11|13  Override the detected Android version of the image
  --sha256 <hex>   Also require this SHA-256 of the downloaded payload (printed on every run)
  --yes, -y, --non-interactive
                   Auto-confirm prompts (an existing install is only replaced
                   when it is not complete/verified)
  --no-anim        Disable animations/spinners (static UI)
  -h, --help       Show this help and exit

Exit codes: 0 success, 1 failure (changes rolled back), 2 usage error, 130 interrupted.
EOF
}

status_line() {
    printf '  %s %s: %s\n' "$(badge_styled "$1")" "$2" "$3"
}

# ---------------------------------------------------------------------------
# Detection
# ---------------------------------------------------------------------------

cfg_value() {
    # cfg_value <key>: value of "key = value" anywhere in waydroid.cfg.
    [[ -r "$WAYDROID_CFG" ]] || return 0
    awk -v k="$1" '{ i = index($0, "="); if (i == 0) next; key = substr($0, 1, i - 1); gsub(/[ \t]/, "", key); if (key == k) { v = substr($0, i + 1); sub(/^[ \t]+/, "", v); sub(/[ \t\r]+$/, "", v); print v; exit } }' "$WAYDROID_CFG" || true
}

session_status_text() { timeout 8 waydroid status 2>&1 || true; }

refresh_session_state() {
    SESSION_RUNNING=0
    local st=""
    st="$(session_status_text)"
    if grep -Eq '^Session:[[:space:]]*RUNNING' <<<"$st" && grep -Eq '^Container:[[:space:]]*RUNNING' <<<"$st"; then
        SESSION_RUNNING=1
    fi
}

detect_android_version() {
    # Sets ANDROID_VERSION (major number) or leaves it empty.
    [[ -n "$ANDROID_VERSION" ]] && return 0
    local v=""
    if (( SESSION_RUNNING )); then
        v="$(timeout 10 waydroid prop get ro.build.version.release 2>/dev/null | tr -d '\r' | head -n 1 || true)"
    fi
    if [[ -z "$v" ]] && sudo -n true 2>/dev/null; then
        v="$(sudo grep -m1 '^ro.build.version.release=' "${WAYDROID_VAR_DIR}/rootfs/system/build.prop" 2>/dev/null | cut -d= -f2 || true)"
    fi
    if [[ -z "$v" ]] && sudo -n true 2>/dev/null && [[ -f "${IMAGES_DIR}/system.img" ]]; then
        # Read-only loop mount of the image; never writes to it.
        local mnt=""
        ensure_tmp_dir || true
        mnt="$(mktemp -d "${TMP_DIR}/sysimg.XXXXXX" 2>/dev/null || true)"
        if [[ -n "$mnt" ]] && sudo mount -o ro,loop "${IMAGES_DIR}/system.img" "$mnt" 2>/dev/null; then
            v="$(sudo grep -m1 '^ro.build.version.release=' "$mnt/system/build.prop" "$mnt/build.prop" 2>/dev/null | head -n 1 | cut -d= -f2 || true)"
            sudo umount "$mnt" 2>/dev/null || true
        fi
    fi
    ANDROID_VERSION="${v%%.*}"
    return 0
}

detect_presence() {
    PRESENT=0
    OTHER_BRIDGE=""
    local bridge=""
    bridge="$(cfg_value ro.dalvik.vm.native.bridge)"
    if (( SESSION_RUNNING )) && [[ -z "$bridge" || "$bridge" == "0" ]]; then
        bridge="$(timeout 10 waydroid prop get ro.dalvik.vm.native.bridge 2>/dev/null | tr -d '\r' | head -n 1 || true)"
    fi
    if [[ "$bridge" == "libhoudini.so" ]] || [[ -f "${OVERLAY_SYSTEM}/lib64/libhoudini.so" && -f "${OVERLAY_SYSTEM}/bin/houdini64" ]]; then
        PRESENT=1
    elif [[ -n "$bridge" && "$bridge" != "0" ]]; then
        OTHER_BRIDGE="$bridge"
    fi
}

check_state() {
    # Returns 1 for blocking problems.
    local blocking=0
    if command -v waydroid >/dev/null 2>&1; then
        status_line PASS "Waydroid binary" "$(command -v waydroid)"
    else
        status_line FAIL "Waydroid binary" "not found - run ./scripts/install-waydroid.sh"
        return 1
    fi

    if [[ -f "${IMAGES_DIR}/system.img" && -f "${IMAGES_DIR}/vendor.img" && -f "$WAYDROID_CFG" ]]; then
        status_line PASS "Images" "${IMAGES_DIR}"
    else
        status_line FAIL "Images" "system/vendor images or waydroid.cfg missing - run ./scripts/install-gapps-image.sh"
        return 1
    fi

    CFG_ARCH="$(cfg_value arch)"
    case "$CFG_ARCH" in
        x86_64|x86) status_line PASS "Architecture" "${CFG_ARCH} (ARM translation applies)" ;;
        "")         status_line WARN "Architecture" "unknown (no 'arch' in waydroid.cfg)" ;;
        *)          status_line FAIL "Architecture" "${CFG_ARCH}: native ARM image, translation is not needed"; blocking=1 ;;
    esac

    refresh_session_state
    if (( SESSION_RUNNING )); then
        status_line WARN "Session" "RUNNING (will be stopped cleanly before changes)"
    else
        status_line PASS "Session" "not running"
    fi

    detect_android_version
    if [[ -n "$ANDROID_VERSION" && -n "${SRC_COMMIT[$ANDROID_VERSION]:-}" ]]; then
        status_line PASS "Android version" "${ANDROID_VERSION} (libhoudini source available)"
    elif [[ -n "$ANDROID_VERSION" ]]; then
        status_line FAIL "Android version" "${ANDROID_VERSION}: no known compatible libhoudini build (supported: 11, 13)"
        blocking=1
    else
        status_line WARN "Android version" "could not be detected (needs sudo or a running session; use --android 11|13)"
    fi

    detect_presence
    if (( PRESENT )); then
        status_line PASS "ARM translation" "libhoudini already present"
    elif [[ -n "$OTHER_BRIDGE" ]]; then
        status_line WARN "ARM translation" "another native bridge is configured: ${OTHER_BRIDGE}"
    else
        status_line WARN "ARM translation" "not installed"
    fi
    return "$blocking"
}

# ---------------------------------------------------------------------------
# Prompts
# ---------------------------------------------------------------------------

present_choice() {
    # Prints reinstall|leave. Line-based; loops on invalid input.
    local line=""
    if (( ASSUME_YES )); then printf 'leave'; return 0; fi
    while true; do
        {
            printf '\n'
            box_top "libhoudini already present" ""
            box_row "ARM translation (libhoudini) is already installed."
            box_row "Reinstalling stops the container and rewrites the files."
            box_divider
            box_row "[1] Reinstall libhoudini (asks to confirm)"
            box_row "[0] Return to the menu"
            box_bottom
        } >&2
        if ! read -r -p "  Select: " line; then printf 'leave'; return 0; fi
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

choose_android_version() {
    # Asks which Android version the image is (only when it could not be detected).
    local line=""
    (( ASSUME_YES )) && return 1
    [[ -t 0 ]] || return 1
    while true; do
        {
            printf '\n'
            box_top "Which Android version is this image?" ""
            box_row "[1] Android 11 (LineageOS 18.1)"
            box_row "[2] Android 13 (LineageOS 20)"
            box_row "[0] Cancel"
            box_bottom
        } >&2
        read -r -p "  Select: " line || return 1
        line="$(printf '%s' "$line" | tr -d ' \t\r')"
        case "$line" in
            1) ANDROID_VERSION="11"; return 0 ;;
            2) ANDROID_VERSION="13"; return 0 ;;
            0) return 1 ;;
            *)
                log_warn "Invalid selection: '${line}'. Please enter a valid option from the menu." >&2
                press_enter_to_continue "Press Enter to return to the menu..." >&2
                ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# Download + verification (no files ever land in the repository)
# ---------------------------------------------------------------------------

check_elf() {
    # check_elf <file>: must be an ELF object for x86 (0x03) or x86-64 (0x3e).
    local f="$1" hdr=""
    [[ -f "$f" ]] || { printf 'missing %s\n' "$f"; return 1; }
    hdr="$(od -An -v -tx1 -N20 -- "$f" | tr -d ' \n')"
    # bytes: 7f454c46 | class | ... | e_machine at offset 18 (2 bytes, LE)
    if [[ "${hdr:0:8}" != "7f454c46" || ( "${hdr:36:4}" != "0300" && "${hdr:36:4}" != "3e00" ) ]]; then
        printf 'not an x86/x86_64 ELF: %s (header %s)\n' "$f" "$hdr"
        return 1
    fi
}

print_tree() {
    # print_tree <dir> [depth]: compact listing used in failure reports.
    local d="$1" depth="${2:-3}"
    [[ -d "$d" ]] || { printf '(no directory %s)\n' "$d"; return 0; }
    printf 'Tree of %s (depth %s, first 60 entries):\n' "$d" "$depth"
    (cd -- "$d" && find . -maxdepth "$depth" 2>/dev/null | LC_ALL=C sort | head -n 60 | sed 's/^/    /') || true
}

fetch_sgnight() {
    # fetch_sgnight <workspace>: sparse-fetch only the matching folder.
    local ws="$1" dir="${SGN_DIR[$ANDROID_VERSION]}" repo="" got=""
    repo="${ws}/sgnight"
    mkdir -p -- "$repo" || return 1
    printf 'Source 1: %s @ %s (folder %s/)\n' "$SGN_REPO_URL" "${SGN_COMMIT:0:12}" "$dir"
    if command -v git >/dev/null 2>&1; then
        if git -C "$repo" init -q \
            && git -C "$repo" remote add origin "$SGN_REPO_URL" \
            && git -C "$repo" -c protocol.version=2 fetch -q --depth 1 --filter=blob:none origin "$SGN_COMMIT" \
            && git -C "$repo" sparse-checkout set --cone -- "$dir" \
            && git -C "$repo" -c advice.detachedHead=false checkout -q FETCH_HEAD; then
            got="$(git -C "$repo" rev-parse HEAD 2>/dev/null || true)"
            if [[ "$got" != "$SGN_COMMIT" ]]; then
                printf 'Commit mismatch: got %s, pinned %s.\n' "$got" "$SGN_COMMIT"
                return 1
            fi
            printf 'git verified commit %s (content-addressed).\n' "$got"
            SRC_ROOT="${repo}/${dir}"
            return 0
        fi
        printf 'git sparse fetch failed; trying the tarball.\n'
        rm -rf -- "$repo" && mkdir -p -- "$repo" || return 1
    fi
    if curl -fL --proto '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 900 -sS \
        -- "${SGN_TARBALL_URL}/${SGN_COMMIT}" \
        | tar -xz -C "$repo" --strip-components=1 --wildcards -- "*/${dir}/*"; then
        SRC_ROOT="${repo}/${dir}"
        printf 'Fetched tarball of pinned commit %s.\n' "${SGN_COMMIT:0:12}"
        return 0
    fi
    printf 'Source 1 unreachable.\n'
    return 1
}

fetch_fallback() {
    # fetch_fallback <workspace>: pinned supremegamers archive (curl + unzip).
    local ws="$1" ver="$ANDROID_VERSION" url="" zip="" got_md5="" out=""
    url="${HOUDINI_BASE}/${SRC_COMMIT[$ver]}.zip"
    zip="${ws}/fallback.zip"; out="${ws}/fallback"
    printf 'Source 2 (fallback): %s\n' "$url"
    curl -fL --proto '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 900 -sS \
        -o "$zip" -- "$url" || { printf 'Fallback download failed.\n'; return 1; }
    got_md5="$(md5sum -- "$zip" | awk '{print $1}')" || return 1
    printf 'MD5 %s (expected %s)\n' "$got_md5" "${SRC_MD5[$ver]}"
    [[ "$got_md5" == "${SRC_MD5[$ver]}" ]] || { printf 'Fallback MD5 mismatch; refusing it.\n'; return 1; }
    mkdir -p -- "$out" || return 1
    if command -v unzip >/dev/null 2>&1; then
        unzip -q -o -- "$zip" -d "$out" || { printf 'unzip failed.\n'; return 1; }
    elif command -v bsdtar >/dev/null 2>&1; then
        bsdtar -xf "$zip" -C "$out" || { printf 'bsdtar failed.\n'; return 1; }
    else
        printf 'Need unzip or bsdtar to unpack the fallback archive.\n'; return 1
    fi
    SRC_ROOT="$out"
    return 0
}

discover_payload() {
    # discover_payload <search-root>: locate the directory that mirrors /system
    # (the parent of lib/ or lib64/ holding libhoudini.so), then derive the list
    # of paths this installer owns from what is really there.
    local base="$1" so="" root="" d="" e="" top=""
    so="$(find "$base" -type f -name libhoudini.so \( -path '*/lib64/*' -o -path '*/lib/*' \) 2>/dev/null | LC_ALL=C sort | head -n 1)"
    [[ -n "$so" ]] || { printf 'No libhoudini.so found anywhere in the archive.\n'; return 1; }
    root="$(dirname -- "$(dirname -- "$so")")"
    OWNED_PATHS=()
    for top in bin lib lib64 fake-libs fake-libs64; do
        [[ -d "${root}/${top}" ]] || continue
        while IFS= read -r e; do
            OWNED_PATHS+=("${top}/${e}")
        done < <(cd -- "${root}/${top}" && find . -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort)
    done
    if [[ -d "${root}/etc" ]]; then
        while IFS= read -r e; do
            OWNED_PATHS+=("etc/${e}")
        done < <(cd -- "${root}/etc" && find . -mindepth 2 -maxdepth 2 \( -type f -o -type l \) -printf '%P\n' | LC_ALL=C sort)
    fi
    # Always ours: the init script is generated/adapted for the overlay.
    case " ${OWNED_PATHS[*]} " in *" etc/init/houdini.rc "*) ;; *) OWNED_PATHS+=("etc/init/houdini.rc") ;; esac
    SRC_ROOT="$root"
    return 0
}

validate_payload() {
    local rel="" f="" have_so=0 have_runner=0
    for rel in lib/libhoudini.so lib64/libhoudini.so; do
        f="${SRC_ROOT}/${rel}"
        [[ -f "$f" ]] || continue
        have_so=1
        check_elf "$f" || return 1
    done
    (( have_so )) || { printf 'No libhoudini.so in the payload.\n'; return 1; }
    for rel in bin/houdini bin/houdini64; do
        if [[ -f "${SRC_ROOT}/${rel}" ]]; then have_runner=1; check_elf "${SRC_ROOT}/${rel}" || return 1; fi
    done
    (( have_runner )) || { printf 'No bin/houdini runner in the payload.\n'; return 1; }
    [[ -d "${SRC_ROOT}/lib/arm" || -d "${SRC_ROOT}/lib64/arm64" ]] \
        || { printf 'No ARM guest runtime (lib/arm or lib64/arm64) in the payload.\n'; return 1; }
    printf 'Layout OK: %d paths (%s)\n' "${#OWNED_PATHS[@]}" "$(printf '%s ' "${OWNED_PATHS[@]}" | cut -c1-110)"
    printf 'ABI check passed: libhoudini and runners are x86/x86_64 ELF objects.\n'
}

review_fix_script() {
    # Static review of an upstream permission helper before it is run. It must
    # be a short POSIX-sh file that only uses chmod/chown/find on relative
    # paths: no network, deletion, privilege or absolute-path usage.
    local f="$1" body=""
    [[ -f "$f" ]] || return 1
    (( $(wc -c <"$f") < 8192 )) || { printf 'fix script too large\n'; return 1; }
    body="$(grep -v '^[[:space:]]*#' "$f" | sed -e 's#2>/dev/null##g' -e 's#>&2##g' -e 's#||#;#g' -e 's#&&#;#g')"
    if grep -Eq '(^|[^[:alnum:]_.-])(sudo|su|rm|mv|dd|curl|wget|nc|eval|source|mkfs|ln|tee|sh|bash|python[0-9]*|perl|install|cp|mount|umount|kill|reboot|exec|setprop|chcon)([^[:alnum:]_.-]|$)' <<<"$body"; then
        printf 'fix script uses a command outside the allowed set\n'; return 1
    fi
    if grep -Eq '[<>|`]|\$\(\(|(^|[[:space:]"=])/[A-Za-z]|\.\./' <<<"$body"; then
        printf 'fix script has redirection, absolute or parent paths\n'; return 1
    fi
    if grep -Eq 'chmod[[:space:]]+("?)(\+?[ugo]*\+?s|[2-7][0-7]{3})' <<<"$body"; then
        printf 'fix script sets setuid/setgid/sticky bits\n'; return 1
    fi
    return 0
}

normalize_permissions() {
    # Equivalent of the upstream helper: dirs 0755, files 0644, runners 0755.
    find "$SRC_ROOT" -type d -exec chmod 0755 {} + || return 1
    find "$SRC_ROOT" -type f -exec chmod 0644 {} + || return 1
    local f=""
    for f in "${SRC_ROOT}"/bin/*; do
        [[ -f "$f" ]] && { chmod 0755 "$f" || return 1; }
    done
    return 0
}

fix_permissions_staged() {
    # Run the upstream fix_permissions.sh (if present and it passes review) as
    # the current, unprivileged user against the staged copy only.
    local stage="" script=""
    stage="$(dirname -- "$SRC_ROOT")"; script="${stage}/fix_permissions.sh"
    if [[ -f "$script" && "$(basename -- "$SRC_ROOT")" == system ]]; then
        if review_fix_script "$script"; then
            printf 'Reviewed %s: only chmod/chown/find on relative paths; running it unprivileged on the staged copy.\n' "$script"
            (cd -- "$stage" && sh ./fix_permissions.sh >/dev/null 2>&1) || printf 'fix_permissions.sh reported errors; applying built-in modes.\n'
        else
            printf 'Upstream fix_permissions.sh was NOT run (failed safety review); using built-in modes.\n'
        fi
    fi
    normalize_permissions
}

build_props() {
    local abis="x86_64,x86" abis32="x86" abis64="x86_64"
    HOUDINI_PROPS=()
    if [[ -d "${SRC_ROOT}/lib64/arm64" ]]; then
        abis+=",arm64-v8a"; abis64+=",arm64-v8a"
    fi
    if [[ -d "${SRC_ROOT}/lib/arm" ]]; then
        abis+=",armeabi-v7a,armeabi"; abis32+=",armeabi-v7a,armeabi"
    fi
    HOUDINI_PROPS+=("ro.product.cpu.abilist=${abis}" "ro.product.cpu.abilist32=${abis32}" "ro.product.cpu.abilist64=${abis64}")
    HOUDINI_PROPS+=("ro.dalvik.vm.native.bridge=libhoudini.so" "ro.enable.native.bridge.exec=1" "ro.dalvik.vm.isa.arm=x86")
    if [[ -f "${SRC_ROOT}/lib64/libhoudini.so" && -d "${SRC_ROOT}/lib64/arm64" ]]; then
        HOUDINI_PROPS+=("ro.enable.native.bridge.exec64=1" "ro.dalvik.vm.isa.arm64=x86_64")
    fi
}

hash_payload() {
    PAYLOAD_SHA256="$(cd -- "$SRC_ROOT" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | awk '{print $1}')" || return 1
    printf 'Payload SHA256 %s\n' "$PAYLOAD_SHA256"
    if [[ -n "$EXPECT_SHA256" && "${PAYLOAD_SHA256,,}" != "${EXPECT_SHA256,,}" ]]; then
        printf 'Integrity check FAILED: payload SHA-256 does not match --sha256; refusing to install.\n'
        return 1
    fi
}

download_and_verify() {
    # Runs under run_with_spinner (same shell, errexit suppressed): every
    # command is checked explicitly. Workspace lives in the mktemp -d TMP_DIR,
    # which the shared EXIT trap removes.
    local ws="" name=""
    ensure_tmp_dir || return 1
    ws="$(mktemp -d "${TMP_DIR}/src.XXXXXX")" || return 1
    for name in sgnight fallback; do
        SRC_ROOT=""; OWNED_PATHS=()
        if [[ "$name" == sgnight ]]; then
            fetch_sgnight "$ws" || { printf 'Primary source unavailable; trying the fallback archive.\n'; continue; }
        else
            fetch_fallback "$ws" || { printf 'Fallback source unavailable.\n'; return 1; }
        fi
        if discover_payload "$SRC_ROOT" && validate_payload; then
            SRC_NAME="$name"
            fix_permissions_staged || return 1
            build_props || return 1
            hash_payload || return 1
            printf 'Using source: %s\n' "$name"
            VERIFIED=1
            return 0
        fi
        printf 'Source "%s" does not provide a usable layout.\n' "$name"
        print_tree "$ws" 4
        [[ "$name" == sgnight ]] && printf 'Trying the fallback archive.\n'
    done
    return 1
}

write_init_rc() {
    # write_init_rc <dest>: registers the ARM binfmt handlers once the native
    # bridge is enabled. Prefers the upstream rc, repointed from /vendor to
    # /system (the files live in the overlay); otherwise generates one.
    local up="${SRC_ROOT}/etc/init/houdini.rc"
    if [[ -f "$up" && -d "${SRC_ROOT}/etc/binfmt_misc" ]] && grep -q '/vendor/etc/binfmt_misc' "$up"; then
        sed 's#/vendor/etc/binfmt_misc#/system/etc/binfmt_misc#g' "$up" >"$1"
        return $?
    fi
    cat >"$1" <<'RC'
on early-init
    mount binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc

on property:ro.enable.native.bridge.exec=1
    exec -- /system/bin/sh -c "echo ':arm_exe:M::\\x7f\\x45\\x4c\\x46\\x01\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\x28::/system/bin/houdini:P' > /proc/sys/fs/binfmt_misc/register"
    exec -- /system/bin/sh -c "echo ':arm_dyn:M::\\x7f\\x45\\x4c\\x46\\x01\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x03\\x00\\x28::/system/bin/houdini:P' >> /proc/sys/fs/binfmt_misc/register"

on property:ro.enable.native.bridge.exec64=1
    exec -- /system/bin/sh -c "echo ':arm64_exe:M::\\x7f\\x45\\x4c\\x46\\x02\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\xb7::/system/bin/houdini64:P' >> /proc/sys/fs/binfmt_misc/register"
    exec -- /system/bin/sh -c "echo ':arm64_dyn:M::\\x7f\\x45\\x4c\\x46\\x02\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x03\\x00\\xb7::/system/bin/houdini64:P' >> /proc/sys/fs/binfmt_misc/register"
RC
}

# ---------------------------------------------------------------------------
# Container control, install and rollback
# ---------------------------------------------------------------------------

stop_waydroid() {
    # Records what was running (to restore it afterwards) and stops it cleanly.
    SERVICE_WAS_ACTIVE=0
    service_is_active && SERVICE_WAS_ACTIVE=1
    refresh_session_state
    SESSION_WAS_RUNNING="$SESSION_RUNNING"
    if (( SESSION_RUNNING )); then
        timeout 20 waydroid session stop >/dev/null 2>&1 || true
        sleep 2
    fi
    if (( SERVICE_WAS_ACTIVE )); then
        sudo systemctl stop "$SERVICE_NAME" || return 1
    fi
    if service_is_active; then
        printf '%s is still active after stop.\n' "$SERVICE_NAME"
        return 1
    fi
    return 0
}

start_container() {
    sudo systemctl start "$SERVICE_NAME"
}

X() {
    # X <cmd...>: run a command; on failure remember exactly what failed.
    "$@" && return 0
    LAST_FAIL_CMD="$*"
    return 1
}

print_failure_context() {
    [[ -n "$LAST_FAIL_CMD" ]] && log_fail "Failing command: ${LAST_FAIL_CMD}"
    [[ -n "$SRC_ROOT" ]] && print_tree "$SRC_ROOT" 3
    return 0
}

update_cfg_props() {
    # Rewrites the [properties] section of waydroid.cfg (pure awk): drops old
    # values of our keys, appends the new ones, installs the result atomically.
    local tmp="${TMP_DIR}/waydroid.cfg.new" cur="${TMP_DIR}/waydroid.cfg.cur" pairs=""
    pairs="$(printf '%s\n' "$@")"
    X sudo cat -- "$WAYDROID_CFG" >"$cur" || return 1
    awk -v pairs="$pairs" '
        function flush(   i, k) { for (i = 1; i <= n; i++) { k = order[i]; print k " = " V[k] } }
        function blanks(   j) { for (j = 0; j < nb; j++) print ""; nb = 0 }
        BEGIN {
            n = split(pairs, P, "\n")
            for (i = 1; i <= n; i++) { k = P[i]; sub(/=.*/, "", k); order[i] = k; V[k] = substr(P[i], length(k) + 2); K[k] = 1 }
        }
        {
            t = $0; gsub(/^[ \t]+|[ \t\r]+$/, "", t)
            if (t ~ /^\[.*\]$/) {
                if (inprops) flush()
                blanks()
                inprops = (t == "[properties]"); seen = seen || inprops
                print; next
            }
            if (inprops && t == "") { nb++; next }
            blanks()
            if (inprops && index($0, "=") > 0) {
                key = $0; sub(/=.*/, "", key); gsub(/[ \t]/, "", key)
                if (key in K) next
            }
            print
        }
        END {
            if (inprops) flush()
            else if (!seen) { print ""; print "[properties]"; flush() }
            blanks()
        }' "$cur" >"$tmp" || { LAST_FAIL_CMD="awk rewrite of [properties]"; return 1; }
    [[ -s "$tmp" ]] || { LAST_FAIL_CMD="awk rewrite of [properties] produced an empty file"; return 1; }
    X sudo install -m 0644 -o root -g root -- "$tmp" "$WAYDROID_CFG" || return 1
    return 0
}

apply_install() {
    # Aborts (non-zero) on the first failure; the caller reports and rolls back.
    local rel="" stamp="" dest="" src=""
    LAST_FAIL_CMD=""
    stamp="$(date +%Y%m%d-%H%M%S)"
    BACKUP_DIR="${STATE_DIR}/backup-${stamp}"
    X sudo install -d -m 0755 "$STATE_DIR" "$BACKUP_DIR" "${BACKUP_DIR}/overlay" || return 1
    INSTALL_STARTED=1
    X sudo cp -a -- "$WAYDROID_CFG" "${BACKUP_DIR}/waydroid.cfg" || return 1

    X sudo install -d -m 0755 "$OVERLAY_SYSTEM" || return 1
    # Move any pre-existing copies aside so rollback can restore them.
    for rel in "${OWNED_PATHS[@]}"; do
        if sudo test -e "${OVERLAY_SYSTEM}/${rel}" || sudo test -L "${OVERLAY_SYSTEM}/${rel}"; then
            X sudo install -d -m 0755 "${BACKUP_DIR}/overlay/$(dirname "$rel")" || return 1
            X sudo mv -- "${OVERLAY_SYSTEM}/${rel}" "${BACKUP_DIR}/overlay/${rel}" || return 1
        fi
    done

    for rel in "${OWNED_PATHS[@]}"; do
        [[ "$rel" == etc/init/houdini.rc ]] && continue   # written below
        src="${SRC_ROOT}/${rel}"; dest="${OVERLAY_SYSTEM}/${rel}"
        X sudo install -d -m 0755 "$(dirname "$dest")" || return 1
        X sudo cp -a -- "$src" "$dest" || return 1
        X sudo chown -R root:root "$dest" || return 1
    done
    write_init_rc "${TMP_DIR}/houdini.rc" || { LAST_FAIL_CMD="write_init_rc"; return 1; }
    X sudo install -d -m 0755 "${OVERLAY_SYSTEM}/etc/init" || return 1
    X sudo install -m 0644 -o root -g root -- "${TMP_DIR}/houdini.rc" "${OVERLAY_SYSTEM}/etc/init/houdini.rc" || return 1
    for rel in bin/houdini bin/houdini64; do
        if sudo test -f "${OVERLAY_SYSTEM}/${rel}"; then
            X sudo chmod 0755 "${OVERLAY_SYSTEM}/${rel}" || return 1
            X sudo chown 0:2000 "${OVERLAY_SYSTEM}/${rel}" || return 1
        fi
    done

    update_cfg_props "${HOUDINI_PROPS[@]}" || return 1
    X sudo waydroid upgrade -o || return 1
    return 0
}

rollback_install() {
    # Best-effort restore of the exact pre-install state. Never aborts early.
    (( INSTALL_STARTED )) || return 0
    local rel=""
    log_warn "Rolling back changes..."
    for rel in "${OWNED_PATHS[@]}"; do
        sudo rm -rf -- "${OVERLAY_SYSTEM:?}/${rel}" 2>/dev/null || true
    done
    if [[ -n "$BACKUP_DIR" ]]; then
        if sudo test -d "${BACKUP_DIR}/overlay"; then
            sudo cp -a -- "${BACKUP_DIR}/overlay/." "${OVERLAY_SYSTEM}/" 2>/dev/null || true
        fi
        if sudo test -f "${BACKUP_DIR}/waydroid.cfg"; then
            sudo install -m 0644 -o root -g root -- "${BACKUP_DIR}/waydroid.cfg" "$WAYDROID_CFG" 2>/dev/null || true
        fi
    fi
    sudo waydroid upgrade -o >/dev/null 2>&1 || true
    if (( SERVICE_WAS_ACTIVE )); then
        sudo systemctl start "$SERVICE_NAME" >/dev/null 2>&1 || true
    fi
    INSTALL_STARTED=0
    log_ok "Rolled back; previous configuration restored (backup kept at ${BACKUP_DIR:-n/a})."
}

start_session_for_verify() {
    local log="" i=0
    ensure_tmp_dir || return 1
    log="${TMP_DIR}/show-full-ui.log"
    if command -v setsid >/dev/null 2>&1; then
        setsid -f waydroid show-full-ui >"$log" 2>&1 </dev/null
    else
        nohup waydroid show-full-ui >"$log" 2>&1 </dev/null &
    fi
    for (( i = 0; i < SESSION_WAIT_SECS / 2; i++ )); do
        refresh_session_state
        (( SESSION_RUNNING )) && return 0
        sleep 2
    done
    [[ -s "$log" ]] && cat "$log"
    printf 'Timed out waiting for the Waydroid session to become RUNNING.\n'
    return 1
}

verify_files_and_cfg() {
    local rel="" ok=1 pair="" must=""
    must="etc/init/houdini.rc"
    for rel in "${OWNED_PATHS[@]}"; do
        case "$rel" in lib/libhoudini.so|lib64/libhoudini.so|bin/houdini|bin/houdini64) must+=" $rel" ;; esac
    done
    for rel in $must; do
        if sudo test -e "${OVERLAY_SYSTEM}/${rel}"; then
            status_line PASS "File" "/system/${rel}"
        else
            status_line FAIL "File" "/system/${rel} missing"; ok=0
        fi
    done
    for pair in "${HOUDINI_PROPS[@]}"; do
        if [[ "$(cfg_value "${pair%%=*}")" != "${pair#*=}" ]]; then
            status_line FAIL "Config" "${pair%%=*} not set in waydroid.cfg"; ok=0
        fi
    done
    (( ok )) && status_line PASS "Config" "[properties] in waydroid.cfg contains the native bridge settings"
    (( ok ))
}

verify_runtime() {
    # Needs a running session. Returns 0 if everything checks out.
    local bridge="" abis="" ok=1
    bridge="$(timeout 10 waydroid prop get ro.dalvik.vm.native.bridge 2>/dev/null | tr -d '\r' | head -n 1 || true)"
    abis="$(timeout 10 waydroid prop get ro.product.cpu.abilist 2>/dev/null | tr -d '\r' | head -n 1 || true)"
    if [[ "$bridge" == "libhoudini.so" ]]; then
        status_line PASS "Native bridge" "ro.dalvik.vm.native.bridge=${bridge}"
    else
        status_line FAIL "Native bridge" "ro.dalvik.vm.native.bridge='${bridge}' (expected libhoudini.so)"; ok=0
    fi
    if [[ "$abis" == *armeabi-v7a* ]]; then
        status_line PASS "ABI list" "${abis}"
    else
        status_line FAIL "ABI list" "'${abis}' lacks ARM ABIs"; ok=0
    fi
    if sudo timeout 20 waydroid shell -- ls /system/lib64/libhoudini.so /system/bin/houdini64 >/dev/null 2>&1; then
        status_line PASS "In container" "libhoudini files visible at /system"
    else
        status_line FAIL "In container" "files not visible inside the running container"; ok=0
    fi
    if sudo timeout 20 waydroid shell -- ls /proc/sys/fs/binfmt_misc/arm_dyn >/dev/null 2>&1; then
        status_line PASS "binfmt_misc" "ARM handlers registered"
    else
        status_line WARN "binfmt_misc" "ARM handlers not registered yet (they appear once Android finishes booting)"
    fi
    (( ok ))
}

print_plan() {
    local ver="${ANDROID_VERSION:-<11 or 13>}" dir="<folder>" md5="<n/a>"
    if [[ -n "$ANDROID_VERSION" ]]; then
        dir="${SGN_DIR[$ANDROID_VERSION]}"; md5="${SRC_MD5[$ANDROID_VERSION]}"
    fi
    log_info "Plan (Android ${ver}):"
    log_info "  1. Fetch only ${dir}/ of SGNight/Arm-NativeBridge @ ${SGN_COMMIT:0:12} (git sparse checkout, pure shell) into a mktemp -d workspace."
    log_info "     Fallback only if unreachable/unusable: pinned supremegamers archive (MD5 ${md5}) via curl + unzip."
    log_info "  2. Discover the real libhoudini/arm/arm64/lib/lib64 layout, check the ELF ABI, review the upstream fix_permissions.sh before running it unprivileged on the staged copy.${EXPECT_SHA256:+ Require payload SHA-256 ${EXPECT_SHA256}.}"
    log_info "  3. Stop the Waydroid session and ${SERVICE_NAME} cleanly."
    log_info "  4. Back up ${WAYDROID_CFG} and any overwritten files, copy the payload into ${OVERLAY_SYSTEM}."
    log_info "  5. Add native-bridge properties to [properties]; run sudo waydroid upgrade -o; restart ${SERVICE_NAME}."
    log_info "  6. Verify files/props (and at runtime if you agree). On any failure: restore backups, print the failing command and the extracted tree."
    log_info "  waydroid-net.sh, LXC network config and the LXC_USE_NFT drop-in are not touched."
}

print_summary() {
    # $1 = ok|dry-run|check-only|left|declined|failed|rolled-back
    press_enter_to_continue "Press Enter to view summary..."
    printf '\n'
    box_top "libhoudini Summary" "v${SCRIPT_VERSION}"
    case "$1" in
        ok)          box_status_row "✔" "$C_GREEN" "libhoudini installed and verified." ;;
        dry-run)     box_status_row "✔" "$C_GREEN" "Dry run complete: nothing was changed." ;;
        check-only)  box_status_row "✔" "$C_GREEN" "Check complete: nothing was changed." ;;
        left)        box_status_row "✔" "$C_GREEN" "Already installed; left unchanged." ;;
        declined)    box_status_row "!" "$C_YELLOW" "Declined; nothing was changed." ;;
        rolled-back) box_status_row "✖" "$C_RED" "Install failed; previous state restored." ;;
        *)           box_status_row "✖" "$C_RED" "libhoudini setup incomplete; see errors above." ;;
    esac
    box_divider
    box_row "Launch:  waydroid show-full-ui"
    box_row "Remove:  restore ${WAYDROID_CFG} from"
    box_row "         ${STATE_DIR}/backup-*"
    box_bottom
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

main() {
    while (( $# > 0 )); do
        case "$1" in
            --dry-run)    DRY_RUN=1 ;;
            --check-only) CHECK_ONLY=1 ;;
            --yes|-y|--non-interactive) ASSUME_YES=1 ;;
            --no-anim)    NO_ANIM=1 ;;
            --android)
                if (( $# < 2 )); then printf 'Option --android requires 11 or 13.\n' >&2; usage >&2; exit 2; fi
                ANDROID_VERSION="$2"; shift
                ;;
            --android=*)  ANDROID_VERSION="${1#*=}" ;;
            --sha256)
                if (( $# < 2 )); then printf 'Option --sha256 requires a hex digest.\n' >&2; usage >&2; exit 2; fi
                EXPECT_SHA256="$2"; shift
                ;;
            --sha256=*)   EXPECT_SHA256="${1#*=}" ;;
            -h|--help)    usage; exit 0 ;;
            --)           shift; break ;;
            *) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
        esac
        shift
    done
    if (( $# > 0 )); then printf 'Unexpected argument: %s\n' "$1" >&2; usage >&2; exit 2; fi
    if [[ -n "$ANDROID_VERSION" && -z "${SRC_COMMIT[$ANDROID_VERSION]:-}" ]]; then
        printf "Unsupported --android '%s' (supported: 11, 13).\n" "$ANDROID_VERSION" >&2
        exit 2
    fi
    if [[ -n "$EXPECT_SHA256" && ! "$EXPECT_SHA256" =~ ^[0-9a-fA-F]{64}$ ]]; then
        printf 'Invalid --sha256: expected 64 hex characters.\n' >&2
        exit 2
    fi
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        printf 'Do not run this script as root or with sudo.\n' >&2
        exit 1
    fi

    if (( DRY_RUN )); then
        MODE_DESCRIPTION="dry-run mode  ·  nothing will be changed"; TOTAL_STEPS=3
    elif (( CHECK_ONLY )); then
        MODE_DESCRIPTION="check-only mode  ·  nothing will be changed"; TOTAL_STEPS=2
    else
        MODE_DESCRIPTION="install mode  ·  runtime download, overlay install"; TOTAL_STEPS=5
    fi

    setup_traps
    ui_init
    ui_play_banner_animation
    printf '\n'
    box_top "Install libhoudini (ARM translation)" "v${SCRIPT_VERSION}"
    box_row "${MODE_DESCRIPTION}"
    box_bottom

    step_begin "Checking Waydroid and the image"
    (( DRY_RUN || CHECK_ONLY )) || ensure_sudo
    local blocking=0
    check_state || blocking=1

    if (( CHECK_ONLY )); then
        step_begin "Summarizing"
        print_summary "check-only"
        return "$blocking"
    fi
    if (( blocking )); then
        step_begin "Summarizing"
        print_summary "failed"
        exit 1
    fi

    if [[ -z "$ANDROID_VERSION" ]] && (( ! DRY_RUN )); then
        if ! choose_android_version; then
            log_fail "Android version unknown; re-run with --android 11 or --android 13."
            step_begin "Summarizing"
            print_summary "failed"
            exit 1
        fi
    fi

    if (( DRY_RUN )); then
        step_begin "Planning"
        print_plan
        step_begin "Summarizing"
        print_summary "dry-run"
        return 0
    fi

    if (( PRESENT )); then
        log_ok "ARM translation (libhoudini) is already installed."
        if [[ "$(present_choice)" != "reinstall" ]]; then
            log_info "Leaving the existing installation untouched."
            step_begin "Summarizing"
            print_summary "left"
            return 0
        fi
    elif [[ -n "$OTHER_BRIDGE" ]]; then
        log_warn "A different native bridge (${OTHER_BRIDGE}) is configured; libhoudini would replace it."
    fi

    print_plan
    if ! confirm "Stop Waydroid and install libhoudini for Android ${ANDROID_VERSION}? (changes are rolled back on failure)"; then
        log_warn "Declined; nothing was changed."
        step_begin "Summarizing"
        print_summary "declined"
        return 0
    fi

    step_begin "Downloading and verifying libhoudini"
    if ! run_with_spinner "Downloading libhoudini (Android ${ANDROID_VERSION}) and verifying integrity" download_and_verify; then
        log_fail "No usable source (unreachable, corrupted or incompatible layout); nothing on the system was changed."
        print_failure_context
        step_begin "Summarizing"
        print_summary "failed"
        exit 1
    fi

    step_begin "Stopping Waydroid and installing"
    if ! run_with_spinner "Stopping Waydroid session and ${SERVICE_NAME}" stop_waydroid; then
        log_fail "Could not stop Waydroid cleanly; nothing was changed."
        step_begin "Summarizing"
        print_summary "failed"
        exit 1
    fi
    if ! run_with_spinner "Installing libhoudini into the overlay" apply_install; then
        log_fail "Installation failed."
        print_failure_context
        rollback_install
        step_begin "Summarizing"
        print_summary "rolled-back"
        exit 1
    fi

    step_begin "Restarting and verifying"
    local vrc=0
    if ! run_with_spinner "Starting ${SERVICE_NAME}" start_container; then
        log_fail "Container failed to start with libhoudini."
        LAST_FAIL_CMD="sudo systemctl start ${SERVICE_NAME}"
        print_failure_context
        rollback_install
        step_begin "Summarizing"
        print_summary "rolled-back"
        exit 1
    fi
    verify_files_and_cfg || vrc=1
    if (( vrc == 0 )); then
        if confirm "Start Waydroid now (opens the UI) to verify the translation layer at runtime?"; then
            if run_with_spinner "Starting Waydroid session" start_session_for_verify; then
                RUNTIME_CHECKED=1
                verify_runtime || vrc=1
            else
                log_warn "Session did not start; runtime verification skipped."
                vrc=1
            fi
        else
            log_info "Runtime check skipped. Later: waydroid show-full-ui, then waydroid prop get ro.dalvik.vm.native.bridge"
        fi
    fi
    if (( vrc != 0 )); then
        log_fail "Verification failed."
        if (( ASSUME_YES )) || confirm "Roll back to the previous state?"; then
            timeout 20 waydroid session stop >/dev/null 2>&1 || true
            sudo systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
            rollback_install
            step_begin "Summarizing"
            print_summary "rolled-back"
            exit 1
        fi
        step_begin "Summarizing"
        print_summary "failed"
        exit 1
    fi
    INSTALL_STARTED=0
    step_begin "Summarizing"
    print_summary "ok"
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
