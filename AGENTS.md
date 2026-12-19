# AGENTS.md

Pure-Bash Waydroid toolkit. No build step, package manager, CI, or in-repo test suite. `README.md` and `scripts/README.md` are the flag/user-behaviour reference: keep them and each script's `--help` in sync with changes. `CLAUDE.md` has overlapping notes; update it too if you add durable rules.

Run commands from this repository root.

## Verify

- Syntax-check everything: `bash -n script.sh lib/ui.sh scripts/*.sh` (shellcheck is not configured or installed).
- Side-effect-free runs: `./script.sh --check-only --no-anim`, `./scripts/repair-waydroid.sh --dry-run`, `./scripts/fix-waydroid-net.sh --dry-run`, `./scripts/install-waydroid.sh --check-only`, `./scripts/uninstall-waydroid.sh --dry-run`. Add `NO_COLOR=1` or pipe output to exercise the plain-text path.
- Never run as root or with `sudo`: every script refuses root and calls `sudo` per phase. Agents usually cannot complete sudo prompts; verify with read-only modes and leave real changes to the user.
- Harness-style tests use the `${VAR:-default}` path overrides at the top of each script, e.g. `WAYDROID_DATA_DIR`, `WAYDROID_CFG`, `WAYDROID_IMAGES_DIR`, `WAYDROID_ROOTFS_DIR`, `WAYDROID_VAR_DIR`, `WAYDROID_OVERLAY_DIR`, `DROPIN_DIR`, `WAYDROID_NET_SCRIPT`, `DPKG_INFO_DIR`, `SYS_MODULE_DIR`, and `WAYDROID_TOOLKIT_STATE_DIR` (redirects all user state). Shadow host commands with executable stubs: a non-executable file on `PATH` does not shadow the real binary.
- PTY menu check: `printf '0\n' | script -qec 'stty rows 24 cols 80; ./script.sh' /dev/null`. `WAYDROID_MENU_ROWS`/`WAYDROID_MENU_COLS` force frame dimensions.

## Architecture

- Entrypoints: `script.sh` (paginated TUI menu) and standalone `scripts/*.sh`, all sourcing `lib/ui.sh` from a path resolved via `${BASH_SOURCE[0]}`. Set `SCRIPT_NAME`/`SCRIPT_VERSION`, `MODE_DESCRIPTION` before `ui_init`/banner output, and `TOTAL_STEPS` before `step_begin`.
- `lib/ui.sh`: logging, `step_begin`, `run_with_spinner`, `confirm` (auto-yes under `ASSUME_YES`), `press_enter_to_continue`, `box_*`, alt-screen handling, and the single `setup_traps` (`EXIT`/`ERR`/`INT`/`TERM`) restoration trap. `ensure_sudo` exits on failure; scripts with optional root use their own non-exiting `acquire_root`.
- `script.sh`: tools live in `CAT_ITEMS` as `label|path-or-action|kind`; missing files render `[SOON]`. `forward_args_for` decides which menu flags each tool receives — update it when adding a tool or flag. After every tool `launch_tool` runs `post_run_cleanup` (`clean-desktop-shortcuts.sh --sweep`; skip with `WAYDROID_TOOLKIT_NO_POSTCLEAN=1`).
- `script.sh` self-bootstraps `curl | bash`: without a neighbouring `lib/ui.sh` it shallow-clones into `~/.cache/waydroid-toolkit/src` (`WAYDROID_TOOLKIT_REPO`/`_BRANCH`/`_DIR`; `WAYDROID_TOOLKIT_ALLOW_LOCAL=1` permits `file://`), then re-execs with `/dev/tty` or runs `--check-only` without a TTY. Keep that pre-bootstrap section self-contained.
- `wp_scan_state` drives the Install & Repair flow: not installed → install; healthy → reinstall/repair/cancel; issues → repair/reinstall/net-fix/cancel.
- Responsibility split: `install-waydroid.sh` = package + service only; `fix-waydroid-net.sh` = the only script that patches `waydroid-net.sh`/drop-in/modules/DNS-port handling; `repair-waydroid.sh` = state detection + targeted repair (including the binder-sync drop-in), delegating image/network fixes; `install-gapps-image.sh` = images only via Waydroid's own OTA; `register-gapps.sh` = GSF Android ID + Play registration; `uninstall-waydroid.sh` = removal and never deletes the repo.

## Conventions and traps

- All scripts use `set -Eeuo pipefail` plus an ERR trap. A bare `(( cond )) && cmd` trips the ERR trap when false — use `if ...; then ...; fi`. Under `pipefail`, `grep -q` closing a pipe early can SIGPIPE the producer (e.g. `unzip`): capture output first, then match. Guard expected-failure greps/counters with `|| true`.
- Interactive selections are Enter-confirmed line reads (`read -r`), never raw keypresses. Invalid/empty menu input prints `Invalid selection: '<input>'. Please enter a valid option from the menu.`, waits for Enter, then redraws. Exception: `debloat-waydroid.sh`'s documented Spacebar multi-select TUI (`--simple`/non-TTY gives numbered line mode).
- `--yes`/`-y`/`--non-interactive` auto-confirm and skip Enter pauses (`press_enter_to_continue` skips when `ASSUME_YES` or stdin is not a TTY). `--check-only`/`--dry-run` and `--diagnose`/`--list` where offered must stay side-effect-free. `--no-anim`, `NO_COLOR`, `TERM=dumb`, and non-TTY stdout must emit no ANSI/cursor/CR sequences.
- `install-waydroid.sh` keys wizard pauses off `USER_ASSUME_YES` (the flag as passed), because the Screen-2 confirmation gate sets `ASSUME_YES=1` mid-run — don't replace it with `ASSUME_YES`.
- `script.sh` keeps the animated banner as a persistent top header: animate once on entry, redraw only below the header, never replay the animation on keypress; fall back to compact banner/status/line mode on short, narrow, non-ANSI, or non-TTY terminals.
- `waydroid shell` needs root: always call via `sudo` (unprivileged it prints `needs root access`, easy to mistake for empty output). Waydroid user data is `~/.local/share/waydroid/data`, not `/var/lib/waydroid/data`. The GSF Android ID is decimal — never parse it with a 16-hex regex.
- Network: packaged `waydroid-net.sh` can hardcode `LXC_USE_NFT="false"` and prefer `iptables-legacy`, so the systemd drop-in cannot always override it. `.bak` is the rollback point and must exist before patching; package upgrades reset the patch. `waydroid-net.sh start` can exit 0 while printing an iptables error — grep output, not just the exit code. A resolver bound to `*:53` (AdGuardHome/Pi-hole) breaks its dnsmasq; the fix patches dnsmasq to `--port=0` with `--dhcp-option=option:dns-server,${LXC_ADDR}` so the host resolver serves DNS.
- `repair-waydroid.sh` quarantines corrupt images to `images/.quarantine-<timestamp>/` (moved, never deleted) before re-download. Tweak tools write to the overlay (`root-waydroid.sh`, `install-libhoudini.sh` use `/var/lib/waydroid/overlay`) or guest props, never `/var/lib/waydroid/images/`. Backups/state live outside the repo in `~/.local/state/waydroid-toolkit/<tool>/` (override `WAYDROID_TOOLKIT_STATE_DIR`) or `/var/lib/waydroid/.toolkit-*`.
- `root-waydroid.sh`'s overlay Magisk is a custom bootstrap for official Magisk 26.x on Android 13 (no `/sbin`, SELinux off): tmpfs `/debug_ramdisk`, background stages via `stage.sh` (never block Android init; logs to `/data/local/tmp/magisk-toolkit.log`), `.magisk` mode 0711 for app/adb socket access, and `/system/bin` mode 0755 repair after magic mount. Its embedded init scripts are fragile — test a real boot before changing them.
- Zero-binary rule: never commit `.so/.apk/.img/.zip/.tar*` (`.gitignore` enforces it); fetch at runtime with integrity checks. Never bundle Google binaries; GAPPS/VANILLA images come only from Waydroid's OTA (`waydroid init`).
