# scripts/

Every tool is a standalone Bash script that sources `../lib/ui.sh`, can be run directly, and is also reachable from the menu in `../script.sh`.

Common rules:

- Run as your normal user. Scripts call `sudo` per phase and refuse to run as root.
- Shared flags: `--dry-run` / `--check-only` (change nothing), `--yes` (auto-confirm), `--no-anim` (static UI). Output degrades to plain text without a TTY, with `NO_COLOR`, or `TERM=dumb`.
- Backups and state live **outside the repo**, under `~/.local/state/waydroid-toolkit/<tool>/`.
- Zero binaries: nothing here bundles `.so/.apk/.img/.zip/.tar`; anything fetched at runtime is checked and stays in a `/tmp` work dir or Waydroid's own paths.
- Never modified by these scripts except `fix-waydroid-net.sh`: the packaged `waydroid-net.sh` and the `LXC_USE_NFT` drop-in. `/var/lib/waydroid/images/` is never written by the tools below.

| Script | What it does | Main flags |
|---|---|---|
| `install-waydroid.sh` | Core installer: compatibility checks, package + service only. Reports (never fixes) network/kernel problems. | `--check-only`, `--yes`, `--no-anim` |
| `repair-waydroid.sh` | Broken-state detection and targeted repair, including **reboot-failure recovery** (binder device names vs `waydroid.cfg`, stale `config_nodes`, stale session, malformed cfg rollback, `ip_forward`, installs a boot-time binder sync drop-in). | `--diagnose`, `--dry-run`/`--check-only`, `--restore`, `--yes` |
| `fix-waydroid-net.sh` | Network/kernel remediation: iptables alternatives, module load/persist, `LXC_USE_NFT` drop-in, DNS-port-53 conflict patch, guest-internet diagnosis. | `--diagnose`, `--dry-run`, `--verify-only`, `--restore`, `--yes` |
| `install-gapps-image.sh` | Google Play (GAPPS) or vanilla image install/reinstall via Waydroid's own OTA. | `--system GAPPS\|VANILLA`, `--force-reinit`, `--check-only`, `--yes` |
| `register-gapps.sh` | Reads the GSF Android ID and walks through Play Protect registration. | `--check-only`, `--id <id>`, `--no-clipboard` |
| `uninstall-waydroid.sh` | Safe removal with a preview of everything that would go. | `--dry-run`, `--yes` |
| `install-libhoudini.sh` | ARM translation (libhoudini), fetched at runtime with integrity checks, installed through the overlay with backup/rollback. | `--dry-run`, `--check-only`, `--android 11\|13`, `--sha256 <hex>` |
| `fix-waydroid-input.sh` | Physical keyboard, clipboard and **mouse** integration (`--mouse-fix`, mouse diagnostics + adb probe, backups in `input-fix/`): hide the on-screen keyboard, IME handling, clipboard diagnostics and `--paste` bridge. Opt-in, temporary **raw-keyboard bridge** (`--evdev-on/--evdev-off`) for key mappers that read `/dev/input/event*` (e.g. K2er). | `--diagnose`, `--dry-run`, `--restore`, `--disable-ime`, `--paste`, `--evdev-on`, `--evdev-off` |
| `setup-wireless-adb.sh` | **TCP ADB on port 5555** (`persist/service.adb.tcp.port`, `adb connect <ip>:5555`; the AOSP Wireless Debugging pairing UI cannot be fixed by a script). **App-permission auto-detect** from `dumpsys package`: what `pm grant` can grant vs. app-ops/signature permissions, grants only after explicit confirmation, logged to `grants-<pkg>.log`. **Shizuku preset** (`--shizuku`). | `--diagnose`, `--enable`, `--apps`, `--app <pkg>`, `--shizuku`, `--verify-persist`, `--restore`, `--dry-run` |
| `root-waydroid.sh` | **Tiered root**: (1) host-to-guest root shell / `persist.waydroid.root_mode` check, (2) opt-in Magisk through the overlay (official release URL by default, fetched into `/tmp` only, SHA256 confirmed, auto-rollback), (3) safe abort with guidance. | `--diagnose`, `--root-shell`, `--magisk`, `--magisk-url`, `--magisk-file`, `--magisk-sha256`, `--restore`, `--dry-run` |
| `setup-keymapper-rust.sh` | **Keymapper & macros**: builds the Rust daemon into the state dir, checks/fixes `/dev/uinput` access (backed-up udev rule), attaches the virtual touchscreen to the container, pairs the Android overlay, builds the overlay APK locally and publishes it **only** as a GitHub Release asset (asks first). | `--diagnose`, `--build`, `--check`, `--run`, `--permissions`, `--attach`, `--detach`, `--pair`, `--build-apk`, `--release-apk TAG`, `--install-apk [TAG]`, `--restore`, `--dry-run` |
| `waydroid-multiwindow.sh` | Toggle `persist.waydroid.multi_windows` (floating per-app windows) with restart, read-back verification and rollback. | `--diagnose`, `--enable`, `--disable`, `--restore`, `--no-restart`, `--dry-run` |
| `clean-desktop-shortcuts.sh` | Back up and remove Waydroid-generated host `.desktop` entries; optional watcher (systemd path unit or `--watch`) to keep them from coming back; runs as a post-run sweep from the menu. | `--diagnose`, `--clean`, `--keep-main`, `--watch-on/--watch-off`, `--watch/--watch-stop`, `--sweep`, `--restore [DIR]`, `--dry-run` |
| `debloat-waydroid.sh` | Catalog-driven multi-select app debloat (per-user, reversible; core items need typed confirmation). | `--list`, `--dry-run`, `--restore [FILE]`, `--simple` |

## Running

```bash
# From a clone of the repository
./script.sh                       # menu
./scripts/<name>.sh --help        # flags of one tool
./scripts/<name>.sh --diagnose    # read-only report where supported
./scripts/<name>.sh --dry-run     # preview where supported
bash -n scripts/<name>.sh         # syntax check only
```

Undo paths: `repair-waydroid.sh --restore`, `fix-waydroid-net.sh --restore`, `setup-wireless-adb.sh --restore`, `root-waydroid.sh --restore`, `waydroid-multiwindow.sh --restore`, `fix-waydroid-input.sh --restore` / `--evdev-off`, `setup-keymapper-rust.sh --restore`, `clean-desktop-shortcuts.sh --restore`, `debloat-waydroid.sh --restore`.
