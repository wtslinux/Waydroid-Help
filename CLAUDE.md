# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A pure-Bash toolkit for installing, repairing and uninstalling [Waydroid](https://waydro.id/) on Debian/Ubuntu, Arch and Fedora. There is no build step, package manager, linter config or test suite. `README.md` documents every flag and user-facing behaviour; keep it in sync when you change flags or repair behaviour.

## Commands

```bash
bash -n scripts/<name>.sh                  # syntax check (the only static check used; shellcheck is not set up)
./script.sh [--no-anim] [--yes] [--check-only]   # TUI menu entrypoint

# Safe, side-effect-free ways to exercise a script:
./scripts/repair-waydroid.sh --dry-run     # detect + print plan
./scripts/fix-waydroid-net.sh --dry-run    # preview network/kernel repairs
./scripts/fix-waydroid-net.sh --verify-only   # diagnose + probe, no repairs (needs sudo)
./scripts/fix-waydroid-net.sh --restore    # roll back waydroid-net.sh patch and nft drop-in
./scripts/install-waydroid.sh --check-only
./scripts/uninstall-waydroid.sh --dry-run
NO_COLOR=1 ./scripts/<name>.sh --check-only | tee out.log   # plain output
```

Scripts refuse to run as root (they call `sudo` per phase), so do not run them with `sudo`. Most `sudo` steps cannot run non-interactively in an agent session; use `--dry-run`/`--check-only` and ask the user to run the real repair. Path overrides exist for harness-style testing: `WAYDROID_DATA_DIR`, `WAYDROID_IMAGES_DIR`, `DROPIN_DIR`, `WAYDROID_NET_SCRIPT`, `DPKG_INFO_DIR`, `SYS_MODULE_DIR`.

## Architecture

- `script.sh` is a paginated, categorized menu. Tools are registered in the `CAT_ITEMS` associative array as `label|path-or-action|kind`; a tool whose file does not exist is shown as `[SOON]` rather than crashing. Its "Install & Repair" entry runs a quick state scan (`wp_scan_state`) and routes to install / repair / reinstall.
- `lib/ui.sh` is the shared library every script sources (resolved from the script's own location): logging (`log_info/ok/warn/fail`, `log_step`), `step_begin` progress tracker, `run_with_spinner`, `confirm`, `box_*`, `badge_styled`, `setup_traps`, alternate-screen handling. Each script must set `SCRIPT_NAME`, `SCRIPT_VERSION`, `SYSTEM_TYPE`, `MODE_DESCRIPTION` **before** sourcing it, and `TOTAL_STEPS` before `step_begin`. Prompts via `confirm` auto-answer under `--yes`. `script.sh`'s `launch_tool` ends with `post_run_cleanup` (runs the shortcut cleaner `--sweep`).
- Responsibilities are deliberately split and scripts delegate rather than duplicate:
  - `install-waydroid.sh`: package + service only; it *detects* network/kernel problems but never fixes them.
  - `fix-waydroid-net.sh`: all network/kernel remediation (iptables alternatives, module load/persist in `/etc/modules-load.d/waydroid.conf`, `LXC_USE_NFT` systemd drop-in, DNS-port-53 conflict patch, probing `waydroid-net.sh start`).
  - `repair-waydroid.sh`: post-reboot recovery (binder names in `waydroid.cfg` vs real `/dev` nodes, stale session, cfg/overlay rollback; installs the `toolkit-binder.conf` ExecStartPre sync; `--diagnose`/`--restore`) and detects broken state (`add_issue CODE label detail` into `ISSUE_*` arrays), applies targeted fixes, and delegates via `run_child_script <script> <flags>` (forwarding `--yes`/`--no-anim` with `forward_child_flags`). Network issues are routed to `fix-waydroid-net.sh` through `needs_network_fix`.
  - `install-gapps-image.sh` (image install/reinstall only), `register-gapps.sh` (GSF Android ID query + Play registration guide; independent of the image script), `uninstall-waydroid.sh`, `setup-wireless-adb.sh` (TCP adb 5555 via `sudo waydroid shell` props + host `adb`; `dumpsys package` permission classification, `pm grant` only after explicit selection+confirm, grants logged in the user state dir, `--verify-persist`, `--shizuku` preset; never exits on a cancelled sudo prompt: uses its own `acquire_root`, adb reads need no root), `root-waydroid.sh` (tiered, overlay-only Magisk: backup of waydroid.cfg + target overlay paths in the user state dir, archive only in a /tmp work dir with mandatory SHA256 confirmation, auto-rollback if the container/su fails, `--restore`; never writes images/), `waydroid-multiwindow.sh` (`persist.waydroid.multi_windows` via `waydroid prop`, container must be RUNNING; saves previous value in the user state dir, restarts and rolls back on failure), `clean-desktop-shortcuts.sh` (backs up + removes Waydroid-generated `waydroid.*.desktop` in the user apps dir; optional user systemd path unit or `--watch` loop re-sweeps when the session recreates them), `debloat-waydroid.sh` (catalog-driven multi-select; per-user `pm uninstall --user 0`/`disable-user`, restore log in the user state dir, CORE items need typed confirmation), `fix-waydroid-input.sh` (keyboard + clipboard + mouse in one script; state dir `input-fix/` (migrated from `input/`); mouse: `diagnose_mouse` + opt-in `--mouse-fix` editing `persist.waydroid.fake_touch`/`multi_windows` with `mouse.env` backup, undone by `--restore`; opt-in `--evdev-on/off` bridge: `lxc-device add/del` of host keyboard event nodes for raw-evdev key mappers; IME `show_ime_with_hard_keyboard` + clipboard diagnostics/`--paste` bridge; backups in the user state dir, never touches net/images), `setup-xtmapper.sh` (installs the third-party XtMapper keyboard/mouse mapper from its own GitHub release: APK fetched only into a `/tmp` work dir, zip/manifest/package checks, mandatory typed SHA256 prefix (never skipped by `--yes`), `adb install`, download deleted; nightly is the default because native Waydroid capture needs upstream PR #237, stable v2.6.1 needs the unmaintained Cage setup; `--start` installs a root systemd unit + root-owned wrapper (`/usr/local/lib/waydroid-toolkit/xtmapper-launcher.sh`, `waydroid-xtmapper.service`, PartOf/WantedBy waydroid-container.service, backs up pre-existing files, `--stop` removes) that runs the app-generated `start-waydroid.sh` via `waydroid shell` while `lxc-info` says RUNNING (`--foreground` uses sudo in the terminal); no mapper code lives in this repo, and no APK is ever committed), `install-libhoudini.sh` (ARM translation, pure shell: sparse git fetch of SGNight/Arm-NativeBridge at a pinned commit, supremegamers archive only as fallback; payload layout discovered dynamically; installs into the overlay layer + `[properties]` in waydroid.cfg, with backup/rollback).
- Flag conventions shared across scripts: `--dry-run`/`--check-only`, `--yes`, `--no-anim`; output must degrade to plain text when stdout is not a TTY, `NO_COLOR` is set, or `TERM=dumb`.

## Things that are easy to get wrong

- The packaged `/usr/lib/waydroid/data/scripts/waydroid-net.sh` is patched in place by the fix script; a `.bak` copy (`NET_SCRIPT_BAK`) is the rollback point and must exist before any patch. `repair-waydroid.sh` also detects "patched without backup" by comparing against the dpkg md5sums.
- `waydroid-net.sh` starts its own dnsmasq on `192.168.240.1:53/67`. A resolver bound to `*:53` (e.g. AdGuardHome, Pi-hole) makes it fail with "Address already in use", which tears down the `waydroid0` bridge. The fix is to patch dnsmasq to `--port=0` (DHCP only) with `--dhcp-option=option:dns-server,${LXC_ADDR}` so the existing resolver answers on the bridge address. A package upgrade resets that patch.
- `waydroid-net.sh start` can exit 0 yet print errors (legacy iptables table error); success checks grep the output, not just the exit code.
- The packaged script uses `iptables-legacy` directly even when `iptables --version` says nf_tables; kernel 7.x may lack legacy tables.
- Scripts run under `set -Eeuo pipefail`: guard greps and counters with `|| true` in pipelines and command substitutions.
- `waydroid shell` needs root: always call it through `sudo` (unprivileged it prints `needs root access`, easy to mistake for an empty result). The GSF Android ID is a decimal number; never match it with a 16-hex regex (would truncate it). Waydroid user data lives in `~/.local/share/waydroid/data`, not `/var/lib/waydroid/data`.
- Zero-binary rule: never add `.so/.apk/.img/.zip` blobs to the repo (`.gitignore` enforces it); fetch at runtime with integrity checks instead.
- Never download or bundle Google binaries; image provisioning goes through Waydroid's own OTA.
