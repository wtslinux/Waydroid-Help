<p align="center">
  <img src="assets/banner.svg" alt="Waydroid Toolkit: install, repair and tune Waydroid on Linux" width="100%">
</p>

# Waydroid Installer for Linux

`install-waydroid.sh` is a safe, idempotent installer for [Waydroid](https://waydro.id/) on Linux desktops. It checks compatibility first, explains every change, asks for confirmation, and includes a clean terminal UI with an ASCII banner, step progress tracker, live spinners, a color-coded pre-flight table, and summary boxes.

Responsibilities are split cleanly: the core installer only installs the Waydroid package and service. Network/kernel remediation lives in `scripts/fix-waydroid-net.sh`, Google image (GAPPS) provisioning lives in `scripts/install-gapps-image.sh`, and broken-state detection/repair lives in `scripts/repair-waydroid.sh`. No Google binaries are bundled; Waydroid fetches images itself.

## Run it straight from GitHub

```bash
curl -fsSL https://raw.githubusercontent.com/wtslinux/Waydroid-Help/main/script.sh | bash
```

Safe check-only run (nothing is launched or changed):

```bash
curl -fsSL https://raw.githubusercontent.com/wtslinux/Waydroid-Help/main/script.sh | bash -s -- --check-only --no-anim
```

What happens: `script.sh` notices it was piped (no repository next to it), makes a **shallow `git clone` into `~/.cache/waydroid-toolkit/src`** (outside any repository; override with `WAYDROID_TOOLKIT_DIR`), and re-runs the real menu from there with your terminal attached. Without a terminal it only runs `--check-only`. Re-running updates that copy. Requires `git`; no archives are downloaded.

> **Security note:** piping a script into a shell runs whatever the URL serves. Inspect it first (`curl -fsSL <url> | less`), or clone the repository and run `./script.sh` yourself. Repo URL and branch can be overridden with `WAYDROID_TOOLKIT_REPO` (https only) and `WAYDROID_TOOLKIT_BRANCH`.

## What the toolkit covers

- **Install, repair, network:** core installer, state-aware Install & Repair, `fix-waydroid-net.sh`, GAPPS image and Play registration.
- **Reboot-failure recovery** in Repair Waydroid: binder device names vs `waydroid.cfg`, stale `config_nodes`, stale session, cfg rollback, with `--diagnose` / `--restore`.
- **TCP ADB (port 5555)** plus app-permission auto-detect (`pm grant` only after confirmation, logged outside the repo, `--verify-persist` after a reboot) and a **Shizuku** preset. Android's Wireless Debugging pairing UI cannot be fixed by a script.
- **Keyboard/clipboard** tools, including an opt-in temporary raw-keyboard bridge for key mappers such as K2er. There is no built-in Keymapper module.
- **Tiered root:** host root shell check, then opt-in Magisk through the overlay (official release URL, `/tmp`-only fetch, SHA256 confirmation, auto-rollback), then safe abort.
- **Multi-window toggle**, **desktop shortcut cleanup**, debloat, libhoudini ARM translation.
- **Zero binaries, archives, APKs or clones in this repository** (`.gitignore` enforces it).

## Repository layout

```text
waydroid-toolkit/
├── script.sh                  # Categorized TUI menu (status strip + paginated tools)
├── lib/
│   └── ui.sh                  # Shared TUI/spinner/animation helpers (sourced by scripts)
├── scripts/                   # one tool per file; see scripts/README.md for every flag
│   ├── README.md
│   ├── install-waydroid.sh    # Core installer: package + service only
│   ├── repair-waydroid.sh     # Broken-state detection + targeted repair
│   ├── fix-waydroid-net.sh    # Network/kernel fixes (nft drop-in, modules, probe)
│   ├── install-gapps-image.sh # Google Play (GAPPS) image install / reinstall only
│   ├── uninstall-waydroid.sh  # Safe removal (dry-run by default preview)
│   ├── register-gapps.sh      # GSF Android ID query + Play Protect registration guide
│   ├── fix-waydroid-input.sh  # physical keyboard + clipboard + mouse integration/fixes
│   ├── debloat-waydroid.sh    # multi-select app debloat (per-user, reversible)
│   ├── setup-wireless-adb.sh  # TCP adb (5555) + adb permission manager (pm grant, grant log, post-reboot verify)
│   ├── setup-xtmapper.sh      # install/start XtMapper (third-party keyboard+mouse mapper) from its own GitHub release
│   ├── root-waydroid.sh       # tiered root: root-shell check, opt-in Magisk via overlay (fetch to /tmp only), rollback/--restore
│   ├── waydroid-multiwindow.sh # toggle persist.waydroid.multi_windows (floating per-app windows)
│   ├── clean-desktop-shortcuts.sh # remove Waydroid-generated host .desktop entries + optional auto-block watcher
│   └── install-libhoudini.sh  # ARM translation (libhoudini), fetched at runtime, overlay install
├── configs/
│   └── .gitkeep               # Future config files
├── assets/
│   ├── banner.svg             # project banner (vector, no binary blob)
│   ├── images/.gitkeep
│   ├── wallpapers/.gitkeep
│   └── svg/.gitkeep
└── README.md
```


## Supported systems

| Distro family | Package manager | Install method |
|---|---|---|
| Debian / Ubuntu (and derivatives) | `apt-get` / `dpkg` | Native distro repo on Ubuntu 26.10+ / Debian 14+; otherwise the official Waydroid APT repo (`repo.waydro.id`) |
| Arch Linux / Manjaro | `pacman` | Distro repositories (`pacman -Syu --needed waydroid`) |
| Fedora Workstation | `dnf` | Distro repositories (`dnf install waydroid`) |

Additional requirements checked by the script:

- **CPU:** `x86_64` or `aarch64`
- **Display:** a live Wayland session (`XDG_SESSION_TYPE=wayland` / `WAYLAND_DISPLAY`). On X11, the script warns and explains the nested-Weston fallback (`weston --x11`).
- **Kernel:** `binderfs` / `binder_linux`, plus `memfd_create` or `ashmem_linux`. Exact `modprobe` and package hints are printed when something is missing.
- **Network (detected here, fixed separately):** `nf_tables`, `ip_tables`, and `iptable_nat` for Waydroid's `waydroid-net.sh` bridge/DHCP/NAT (it prefers `iptables-legacy` when installed), plus `dnsmasq` and free `192.168.240.1:53/67` ports. The core installer only reports these; run `scripts/fix-waydroid-net.sh` to load/persist modules, switch nft alternatives, apply the `LXC_USE_NFT=true` drop-in, and probe the real network script.
- **GPU:** Intel and AMD are generally supported via Mesa. NVIDIA and unrecognized/VM GPUs trigger a warning with the official software-rendering fallback.
- **Storage:** at least **8 GiB free** on `/` and on the filesystem holding `/var/lib/waydroid`; SSD/NVMe is recommended (HDDs trigger a warning).
- **Service manager:** `systemd` running as PID 1.

> **This PC:** Ubuntu 26.04 (`resolute`), Wayland/GNOME, AMD GPU, kernel `7.0.0-34-generic`, NVMe root with plenty of free space. The script selects the official Waydroid APT repository because Ubuntu 26.04 does not ship Waydroid in its base repositories.

## Image provisioning (separate script)

Google image provisioning lives only in `scripts/install-gapps-image.sh` (Android ID registration is a different script, below):

| Flag | Effect |
|---|---|
| *(default)* | Installs the Google Play image: `sudo waydroid init -s GAPPS` (~1 GB+ from Waydroid OTA), after confirmation |
| `--system VANILLA` | Minimal image without Google Apps |
| `--force-reinit` | Reinstall even if present (`waydroid init -f` after stopping the service; may reset app data) |
| `--check-only` | Report install/image/service state; change nothing |

If the selected image is **already installed**, the script says "Google Play / GApps image is already installed." and offers `[1] Reinstall` (with a second explicit confirmation) or `[0] Leave it as is`. With `--yes` an installed image is only replaced when `--force-reinit` is also given. `--download` is accepted for compatibility. When done it points to `./scripts/register-gapps.sh`.

## Install & Repair: state scan, menu routing, and the repair script

The first category in `script.sh` is now **Install & Repair**. Its first entry runs a quick state/health scan (installed? broken/partial? corrupt image? service/network/drop-in/kernel issues?) and routes by result:

| Scan result | Choices offered |
|---|---|
| Not installed | **[1] Install Waydroid** (fresh install via `install-waydroid.sh`), [0] Cancel |
| Installed, no issues | [1] Reinstall (clean uninstall + fresh install), [2] Repair (full scan & targeted fixes), [0] Cancel |
| Issues detected | The exact problems are listed (e.g. `Corrupt system image`, `Broken dpkg state`, `Service/network drop-in mismatch`), then [1] **Repair detected issues (recommended)**, [2] Reinstall from scratch, [3] Run Network/Kernel Fix (`fix-waydroid-net.sh`), [0] Cancel |

A separate **Repair Waydroid** entry launches `scripts/repair-waydroid.sh` directly. Menu `--check-only` prints the scan report only; menu `--yes` picks the recommended choice per state (healthy installs are left alone).

The repair script detects *real* breakage (not just "restart the service") and applies a targeted fix per issue, delegating to the owning script:

| Detected issue | Targeted repair |
|---|---|
| Missing/non-running `waydroid` binary; `waydroid-net.sh` missing | Reinstall package via `install-waydroid.sh` |
| Broken dpkg state (`dpkg --audit`, half-configured packages) | `sudo dpkg --configure -a`, then `apt-get -y -f install` if still broken |
| Corrupt/truncated `system.img`/`vendor.img` (zero/tiny, unknown magic, failed squashfs superblock/listing or ext `e2fsck` checks) | **Quarantine** the file to `/var/lib/waydroid/images/.quarantine-<timestamp>/` (moved, never silently reused or deleted), then re-download via `install-gapps-image.sh --download --force-reinit` — its own explicit confirmation (app data may reset) |
| Missing image / missing rootfs | Download via `install-gapps-image.sh --download` |
| Broken/stale systemd drop-ins (empty, malformed, conflicting `LXC_USE_NFT`) | Back up to `*.broken-<timestamp>`, remove, `daemon-reload`, restart service |
| Patched `waydroid-net.sh` (vs. dpkg-shipped copy) without a clean `.bak` | Back up the live script to `waydroid-net.sh.bak` first (rollback point for `fix-waydroid-net.sh --restore`) |
| Service not enabled/active | `systemctl enable --now waydroid-container.service` |
| Missing `waydroid0` bridge, unloaded kernel network modules, drop-in mismatch | Delegated to `scripts/fix-waydroid-net.sh` (offered at the end; never duplicated here) |

```bash
./scripts/repair-waydroid.sh --dry-run   # detection + plan only; changes nothing
./scripts/repair-waydroid.sh             # interactive: confirms each phase
./scripts/repair-waydroid.sh --yes       # non-interactive repairs
./scripts/repair-waydroid.sh --diagnose  # post-reboot evidence (service, binder nodes, cfg, session, forwarding)
./scripts/repair-waydroid.sh --restore   # undo the binder-sync drop-in and roll waydroid.cfg back to the latest backup
```

After repairing, the script re-scans and reports any remaining issues (exit `1` if some remain). Paths can be overridden via environment (`WAYDROID_DATA_DIR`, `WAYDROID_IMAGES_DIR`, `DROPIN_DIR`, `WAYDROID_NET_SCRIPT`, …) which the test harnesses use.

## Review before running

Run these commands from this directory. Review the script before giving it `sudo` access:

```bash
# 1. Syntax check (no execution, no changes)
bash -n scripts/install-waydroid.sh

# 2. Read the script yourself
less scripts/install-waydroid.sh

# 3. Dry run: read-only compatibility checks + plan (no sudo, no changes)
chmod +x scripts/install-waydroid.sh
./scripts/install-waydroid.sh --check-only
```

`--check-only` exits `0` when all blocking checks pass and `1` when a blocking issue is found. Warnings (X11, NVIDIA, HDD, etc.) are reported explicitly.

## Execute

```bash
# Interactive core install (recommended): asks before each privileged phase
./scripts/install-waydroid.sh

# Or run with bash directly
bash scripts/install-waydroid.sh

# Non-interactive: auto-confirm everything
./scripts/install-waydroid.sh --yes

# Follow-ups run separately (menu Install & Repair or directly):
./scripts/repair-waydroid.sh --dry-run       # detect broken states + print repair plan
./scripts/fix-waydroid-net.sh --dry-run     # preview network/kernel repairs
./scripts/install-gapps-image.sh --check-only
./scripts/install-gapps-image.sh           # install the Google Play image (offers reinstall if present)
./scripts/register-gapps.sh --check-only   # image/service/session state for Android ID registration

# Static UI (no animations, spinners, or cursor control)
./scripts/install-waydroid.sh --no-anim

# Clean log-friendly output when piped/redirected (colors and animations off automatically)
NO_COLOR=1 ./scripts/install-waydroid.sh --check-only | tee waydroid-check.log
```

Options:

- `--check-only` — pre-flight checks and plan only; makes no changes.
- `--yes`, `-y` — auto-confirm all prompts for non-interactive runs.
- `--system` / `--force-reinit` / `--skip-init` / `--skip-net-check` — legacy compat flags, accepted with a pointer warning; image/network work lives in `install-gapps-image.sh` / `fix-waydroid-net.sh`.
- `--no-anim` — keep colors but disable animations, spinners, and cursor control (static check marks and progress bars).
- `-h`, `--help` — usage.

Do **not** run the script as root or with `sudo ./scripts/install-waydroid.sh`; it calls `sudo` only for the phases you approve.

## Uninstalling Waydroid

`scripts/uninstall-waydroid.sh` (also in the Install & Repair menu) first reports everything it finds — package, `waydroid-container.service`, running session/processes, systemd drop-ins, `/var/lib/waydroid`, `waydroid-extra` dirs, per-user data/cache, module configs, APT repo files, desktop shortcuts, the `waydroid0` bridge, and any `waydroid-net.sh.bak` (restored before purge so removal is clean). The toolkit repository itself is never deleted.

```bash
bash -n scripts/uninstall-waydroid.sh
./scripts/uninstall-waydroid.sh --dry-run   # preview only; changes nothing
./scripts/uninstall-waydroid.sh             # interactive confirmation
./scripts/uninstall-waydroid.sh --yes       # non-interactive removal + verification
```

Removal stops the session/service, restores the `.bak`, purges the package (+ autoremove on Debian/Ubuntu), deletes the discovered artifacts, reloads systemd, removes `waydroid0`, then verifies no `waydroid` binary, active service, or `/var/lib/waydroid` remains. A fresh install afterwards is just `./scripts/install-waydroid.sh`.

## Terminal UI and accessibility

- **Step tracker:** `[1/5]`…`[5/5]` in `--check-only` mode; execution uses `[1/3]`…`[3/3]` (packages → service → core verification) with a 20-cell progress bar (`[████████░░░░░░░░░░░░] 40%`). Steps 1–3 are read-only checks (step 3 also covers network modules, iptables backend, `dnsmasq`, and DNS/DHCP port conflicts — detection only; repairs live in `fix-waydroid-net.sh`).
- **Spinners:** long-running tasks (`apt-get`, `pacman`, `dnf`, `modprobe`, `waydroid init`, `systemctl enable --now`, repo setup) run through a reusable `run_with_spinner` helper using Braille frames (`⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏`). Verbose output is captured to a temp log; on success you get `✔ Label (2.4s)`, and on failure `✖ Label (1.2s)` followed only by the captured error log. The cursor is hidden during spinners and restored via `trap` on exit, error, or interrupt.
- **Pre-flight table:** aligned `Check / Status / Details` table with color-coded `PASS`, `WARN`, `FAIL` badges for Distro, Packages, Kernel, Binder/Ashmem, Network, GPU, Display Server, Disk, and Systemd.
- **Summary boxes:** a branded header box (version, detected OS, display server, selected image type, mode), an installation summary with next steps (`waydroid status`, `waydroid prop get ...`, Play Store certification), and a check-only report.
- **Fallback rules:**
  - All menu/sub-menu selections are Enter-confirmed line input (`read -r`): type the number/letter and press Enter; nothing fires on a raw keypress. Invalid or empty input shows `Invalid selection: '<input>'. Please enter a valid option from the menu.`, waits for Enter, then re-displays the menu. Sub-scripts pause with “Press Enter to view summary...” before their summary screen; pauses are skipped only with `--yes`/`--non-interactive` (or non-TTY stdin).
  - stdout not a TTY (piped/redirected): colors, animations, spinners, cursor control, and carriage returns are disabled automatically.
  - `NO_COLOR` set: all ANSI colors are disabled.
  - `--no-anim` or `TERM=dumb`: static UI with no spinner/progress animation or cursor control.
  - Only pure Bash plus standard `tput`/ANSI escapes are used; `gum` is not required.

### Alternate screen & install wizard

On an interactive TTY the menu (`script.sh`) and the installer run full-screen in the terminal alternate buffer (like `htop`/`vim`): `lib/ui.sh` enters with `tput smcup` and always restores your original screen, scrollback, and cursor via its single `EXIT`/`INT`/`TERM` cleanup trap — including on errors and Ctrl+C. The alternate screen is skipped automatically with `--no-anim`, `NO_COLOR`, `--check-only`, `--json`, non-TTY stdin/stdout, or `WAYDROID_TOOLKIT_NO_ALT=1`. When the menu launches a tool it leaves the alternate screen first, pauses with “Press Enter to return to menu…”, then re-enters and redraws the same category/page. In the menu, the animated banner stays as the persistent top header: entry plays the animation once, and redraws only clear/repaint below it (static banner frame after a resize or tool return, never re-running the sleeping animation). On short/narrow terminals the frame falls back to a compact one-line banner and compact status strip (page size shrinks only as a last resort) so the system status and all menu sections stay visible together.

The installer’s interactive flow is a 4-page wizard: **Screen 1** system & compatibility checks (read-only, `[Enter] Next | [Q] Quit`), **Screen 2** action selection with one explicit confirmation gate, **Screen 3** core execution (`[1/3]`–`[3/3]`, spinners), and **Screen 4** completion summary pointing to `fix-waydroid-net.sh` / `install-gapps-image.sh` (with a `[P]` jump to `register-gapps.sh` when GAPPS is already present). `--check-only` keeps the original linear report; `--yes` skips the pauses.

### What the phases do

1. **Packages** — shows the exact commands/repo details, then installs Waydroid (and on Ubuntu 26.04 adds the signed official APT key/source: `/etc/apt/keyrings/waydroid.gpg` and `/etc/apt/sources.list.d/waydroid.list`, verifying the key fingerprint).
2. **Service** — runs `sudo systemctl enable --now waydroid-container.service` and verifies it is active.
3. **Core verification** — package installed + service active. Kernel/network *detection* is shown in pre-flight only; remediation (`fix-waydroid-net.sh`: modules, nft alternatives/drop-in, `waydroid-net.sh` probe, `.bak` restore) and image provisioning (`install-gapps-image.sh`: GAPPS/VANILLA download or UI-guided setup) are separate scripts.

Each phase is skipped if already satisfied, so re-running after an interruption or failure is safe. `Ctrl-C` exits with code `130`, restores the cursor, and removes temporary files.

## After installation

Start Waydroid from your application menu, or run:

```bash
waydroid show-full-ui
```

Then verify in another terminal (a running session is required for `waydroid prop get`):

```bash
waydroid status
waydroid prop get persist.waydroid.multi_windows
waydroid prop get ro.hardware.egl
sudo systemctl status waydroid-container.service
```

Useful commands:

```bash
waydroid log                         # follow logs
waydroid session stop                # stop the Android session
waydroid app install /path/app.apk   # install an APK
```

### Google Play certification (GAPPS)

Google Play Protect must recognize your device before the Play Store works reliably. `scripts/register-gapps.sh` finds the Google Services Framework (GSF) Android ID and guides the manual registration (nothing is submitted automatically).

```bash
./scripts/register-gapps.sh                 # query the running session, show + copy the ID
./scripts/register-gapps.sh --check-only    # image/service/session state only
./scripts/register-gapps.sh --id <id>       # skip the query and show a known ID
./scripts/register-gapps.sh --no-clipboard  # do not copy with wl-copy/xclip/xsel
```

What it does:

1. Verifies the GAPPS image and that the session/container is RUNNING; if not, offers to start `waydroid show-full-ui`.
2. Queries `/data/data/com.google.android.gsf/databases/gservices.db` with `sudo waydroid shell` + `sqlite3`. **`waydroid shell` needs root**; running it unprivileged prints `Action "shell" needs root access`, which older versions of the toolkit mistook for an empty result ("Android ID query unavailable"). If the Android image has no `sqlite3`, it copies the database from `~/.local/share/waydroid/data` (via sudo) and queries the copy with the host's `sqlite3`/`python3`.
3. Prints the decimal ID on its own unframed line (easy to copy) plus <https://www.google.com/android/uncertified/>.
4. If the database does not exist yet (before Google Play first initializes), it tells you to open the Waydroid UI once, wait 1–2 minutes, and press Enter to retry.

Then register the ID manually, wait, run `waydroid session stop`, relaunch with `waydroid show-full-ui`, and open the Play Store.

### Optional extras

- **VANILLA image:** run `./scripts/install-gapps-image.sh --system VANILLA` if you do not want Google Apps.
- **Debloat:** `./scripts/debloat-waydroid.sh` (menu: Google & Apps). Lists packages from the running container (`pm list packages` via `sudo waydroid shell`) in groups with a Spacebar multi-select (Up/Down or j/k, Space, `a` recommended, `n` none, Enter; `--simple` or a non-TTY gives a numbered list). Only safe bloat (Lineage extras, camera/recorder/gallery, Google Music/Videos/Duo/Wellbeing/Android Auto/Files) is pre-selected; YouTube/Maps/Gmail etc. are optional; Play Store, Play services, GSF, WebView and the package installer are shown as CORE (unselected, removable only after typing `REMOVE`, with a sign-in/Android-ID warning); core Android packages are never listed. Removal is per-user and reversible (`pm uninstall --user 0`, falling back to `pm disable-user --user 0`); each run logs to `~/.local/state/waydroid-toolkit/debloat/removed-<timestamp>.txt` and `--restore [FILE]` brings the apps back. `--list` and `--dry-run` change nothing and work without sudo (they then show the built-in catalog, unverified).
- **Wireless ADB & permissions:** `./scripts/setup-wireless-adb.sh` (menu: Desktop & Tweaks). Enables classic TCP adb (`persist.adb.tcp.port`/`service.adb.tcp.port` = 5555 via `sudo waydroid shell`, `adbd` restart, `adb connect <ip>:5555`); the previous property values are saved to `~/.local/state/waydroid-toolkit/adb/props.prev` and `--restore` puts them back. `--apps` / `--app PKG` list apps and parse `dumpsys package` into: already granted, grantable with `pm grant` (runtime + development permissions), and not grantable (app-ops such as `SYSTEM_ALERT_WINDOW`, signature/privileged); highlights `WRITE_SECURE_SETTINGS`, `DUMP`, `PACKAGE_USAGE_STATS`, `SYSTEM_ALERT_WINDOW`. Nothing is granted without picking permissions and confirming; every grant is logged to `grants-<pkg>.log` in the same state dir. `--verify-persist` after a reboot checks port 5555, reconnects adb, re-checks the logged grants and offers a re-grant for missing ones (app-ops/special access and image wipes may still need manual steps). Presets: `--shizuku` (detects `moe.shizuku.privileged.api`, verifies the 5555 connection, runs Shizuku's exported `start.sh` over adb; if `start.sh` does not exist yet it says the app must be opened once manually). `--diagnose`, `--dry-run`. **Limit:** Android's Developer Options "Wireless debugging" pairing UI (and blank/black Developer Options screens) cannot be fixed by a script on Waydroid; this uses plain TCP adb instead, and the first connection may need an "Allow debugging" tap inside Waydroid.
- **Root (Magisk via overlay):** `./scripts/root-waydroid.sh` (menu: Image Tweaks). `--diagnose` reports service/session, arch, kernel, SELinux, overlayfs, the overlay dir, `persist.waydroid.root_mode` (often unset: images may not support it) and `su`/Magisk inside the guest. Tier 1 (`--root-shell`) checks `sudo waydroid shell -- id` (host-side root only, not a `su` for apps). Tier 2 (`--magisk`, opt-in) backs up `waydroid.cfg` and the target overlay paths to `~/.local/state/waydroid-toolkit/root/`, fetches (or reads `--magisk-file`) an archive **only into a `/tmp` work dir**, requires its SHA256 (`--magisk-sha256`, or typing the first 8 chars of the printed hash), checks zip integrity and the required x86_64 files, installs only `overlay/system/etc/init/{magisk/,magisk.rc}`, restarts the session and verifies `su`; any failure rolls back automatically. Tier 3 aborts without changes and explains what would be needed. `--restore` undoes it from the latest backup. `/var/lib/waydroid/images/` is never written. The default source is the official release page (https://github.com/topjohnwu/Magisk/releases, v26.4, the last release with split `libmagisk64.so`/`libmagiskinit.so`/`libbusybox.so`); compare the printed SHA256 with the release page. v27+ ships a single `libmagisk.so` and is refused by the layout check. This overlay layout is a community method, not an official Waydroid feature, and is untested with official builds on every image; the automatic rollback covers failures. Root is detectable: anti-cheat games and banking apps may refuse to run.
- **Multi-window mode:** `./scripts/waydroid-multiwindow.sh` (menu: Desktop & Tweaks). Reads/sets `persist.waydroid.multi_windows` through `waydroid prop` (only possible while the container is RUNNING). `--diagnose` reports the value, session state and side effects; `--enable`/`--disable` save the previous value to `~/.local/state/waydroid-toolkit/display/multi_windows.prev`, set it, restart the session + `waydroid-container.service` and verify the read-back, rolling back automatically if the restart fails; `--restore` re-applies the saved value; `--no-restart`, `--dry-run`. Multi-window mode can change full-screen behaviour of games, key-mapping focus and clipboard sync.
- **Desktop shortcuts:** `./scripts/clean-desktop-shortcuts.sh` (menu: Desktop & Tweaks). Waydroid's session rewrites `~/.local/share/applications/waydroid.<pkg>.desktop` at every session start and app install (no `waydroid.cfg` switch exists), so deleting alone is temporary. `--diagnose` lists entries and watcher state; `--clean` backs up then removes only user-owned files that Waydroid generated (package-owned `Waydroid.desktop` etc. are never touched); `--watch-on`/`--watch-off` install/remove a user systemd path unit (`waydroid-toolkit-shortcuts.path`) that re-sweeps whenever they reappear; `--watch`/`--watch-stop` is a systemd-free alternative (inotifywait if installed, else 5s polling, PID file); `--keep-main` spares the main Waydroid launcher; `--restore [DIR]` undoes (backups in `~/.local/state/waydroid-toolkit/desktop-shortcuts-backup/`). `script.sh` also runs a **post-run hook** after every tool it launches (`--sweep`: back up + remove anything Waydroid generated; skipped for the cleaner itself and with `WAYDROID_TOOLKIT_NO_POSTCLEAN=1`); `--dry-run` previews. `waydroid app launch <pkg>` keeps working.
- **Keymapper (XtMapper):** `./scripts/setup-xtmapper.sh` (menu: Desktop & Tweaks) installs and starts [XtMapper](https://github.com/Xtr126/XtMapper) (GPL-3.0, upstream project; this toolkit ships none of its code). `--install` downloads the **nightly** APK from XtMapper's own GitHub release into a temp dir under `/tmp` (native Waydroid capture lives only in builds with upstream PR #237; stable v2.6.1 needs the discontinued Cage setup and is available with `--stable`), checks it (zip, manifest, package name), prints its SHA256 and signing-certificate hash and makes you type the first 8 hash characters before `adb install`; the download is deleted afterwards. `--open` launches XtMapper in Waydroid so you can pick *Input Mode > Waydroid* (that generates its `start-waydroid.sh`), `--start` installs a root systemd service (`waydroid-xtmapper.service`) that runs XtMapper's generated `start-waydroid.sh` in the background: it starts with the Waydroid container (`PartOf=`/`WantedBy=waydroid-container.service`), waits for the container to be RUNNING and the launcher to exist, and stops when the container stops or freezes (logs: `journalctl -u waydroid-xtmapper`); `--start --foreground` runs it in the terminal instead; `--stop` removes the service and its two root-owned files; `--diagnose`, `--uninstall` (also removes the service), `--dry-run`. Docs: https://xtr126.github.io/XtMapper-docs/waydroid/1-overview/. Nightly is a moving debug pre-release; verify what you install.
- **Keyboard, clipboard & mouse:** `./scripts/fix-waydroid-input.sh` (menu: Desktop & Tweaks). **Mouse clicks/drags dropped in Play Store or games** (home screen works): `--diagnose` now checks host pointer devices, remapper/grab daemons, a stale evdev bridge, `multi_windows`, `fake_touch`, guest input devices, pointer-capture requests and runs an adb tap/swipe probe to tell a broken guest touch layer from host pointer-to-touch translation. `--mouse-fix [--mouse-app PKG]` (opt-in) adds the Play Store (and PKG) to `persist.waydroid.fake_touch` and can turn `multi_windows` off; values are backed up to `~/.local/state/waydroid-toolkit/input-fix/mouse.env`, `--restore` reverts, and a session restart applies them. Relative mouse-look (pointer capture) is not provided by Waydroid; use a mapper or touch-drag mapping. Keyboard notes: Key mappers that read raw `/dev/input/event*` (K2er) see nothing on stock Waydroid, because the guest only has virtual `wayland_*` input devices. `--evdev-on` (menu option 6) temporarily exposes the host keyboard nodes inside the container with `sudo lxc-device add` (permissions fixed in the guest), `--evdev-off` (option 7) removes them; a Waydroid restart also clears them. Side effect: Android sees a second keyboard, so keys may type twice and host keystrokes reach the focused Android app while it is on. `--diagnose` reports the Wayland seat, compositor shortcut limits, IME state, `persist.waydroid.*` input props (report-only) and clipboard sync status. The default action sets `show_ime_with_hard_keyboard=0` inside Android (original values backed up once to `~/.local/state/waydroid-toolkit/input/original.env`, undo with `--restore`; `--dry-run` previews). If an app or game still shows the keyboard, `--disable-ime` also disables every soft IME except `default_input_method` (never the last one; `--restore` re-enables them). Games: Waydroid has no built-in key-mapping or FPS/BR mouse-look capture, so use an external mapper or gamepad, and do not change IME settings mid-match. `--paste` types the host clipboard into the focused Android field (ASCII, max 2000 chars) when the compositor blocks native sync. Guest commands run through `sudo waydroid shell`.
- **ARM translation (`libhoudini`):** `./scripts/install-libhoudini.sh` (menu: Image Tweaks). Binaries are never stored in this repo (`.gitignore` blocks `.so/.apk/.img/.zip`); the script (pure shell, no Python) sparse-fetches only the matching folder (`14.0` for Android 13, `9.0` for Android 11) of `SGNight/Arm-NativeBridge` at a pinned commit (git verifies the commit hash), reviews its `fix_permissions.sh` before running it unprivileged on the staged copy, discovers the real payload layout dynamically, checks the x86/x86_64 ELF ABI and prints the payload SHA-256 (`--sha256 <hex>` enforces a pin). Only if that source is unreachable or lacks the layout does it fall back to a pinned `supremegamers/vendor_intel_proprietary_houdini` archive (MD5-checked, curl + unzip). It then installs into Waydroid's overlay (`/var/lib/waydroid/overlay/system`) and adds native-bridge props to `[properties]` in `waydroid.cfg`. Supports Android 11 and 13 images. It stops the session/container first, backs up `waydroid.cfg` and any replaced files to `/var/lib/waydroid/.toolkit-houdini/backup-<timestamp>/`, rolls back automatically on failure, and never touches `waydroid-net.sh` or `LXC_USE_NFT`. `--dry-run` prints the plan only; an existing install offers Reinstall or Return. libhoudini is Intel proprietary code with its own license.
- **Other add-ons** (`libndk`, etc.): third-party blobs with their own licenses; not installed by this toolkit.
- **Multi-window mode:** `waydroid prop set persist.waydroid.multi_windows true`, then `waydroid session stop` and relaunch.

## Troubleshooting quick reference

- **X11 session:** Waydroid needs Wayland. Install `weston`, run `weston --x11` (or `weston`), then start `waydroid show-full-ui` from a terminal inside Weston, or log out and choose a Wayland session.
- **NVIDIA / black screen / VM:** edit `/var/lib/waydroid/waydroid.cfg`, add under `[properties]`:
  `ro.hardware.gralloc=default` and `ro.hardware.egl=swiftshader`, then run `sudo waydroid upgrade -o`.
- **Missing binder:** `sudo modprobe binder_linux`; if Secure Boot blocks it, check `mokutil --sb-state`, use your distro's signed kernel modules, or enroll a MOK.
- **Network/iptables failures (`waydroid-net.sh start`):** `waydroid-net.sh` prefers `iptables-legacy`, which fails with “can't initialize iptables table `filter': Table does not exist” until the legacy modules are loaded. Run `./scripts/fix-waydroid-net.sh` (it loads/persists modules in `/etc/modules-load.d/waydroid.conf` with confirmation), ensure `dnsmasq` is installed, and free `192.168.240.1:53/67` from conflicting DNS services (for example disable the systemd-resolved stub listener, or move AdGuardHome off port 53). If `iptables --version` reports `(legacy)` while `/usr/sbin/iptables-nft` exists, the fix script also offers to switch alternatives first: `sudo update-alternatives --set iptables /usr/sbin/iptables-nft && sudo update-alternatives --set ip6tables /usr/sbin/ip6tables-nft`. If legacy tables still fail while `sudo nft list ruleset` succeeds, `fix-waydroid-net.sh` offers the `/etc/systemd/system/waydroid-container.service.d/nft.conf` drop-in (`Environment=LXC_USE_NFT=true`), reloads/restarts the service, and re-tests `waydroid-net.sh start` once before failing. If that drop-in already exists yet legacy still wins, the exact overriding lines from the packaged script (`grep -nE 'LXC_USE_NFT|iptables-legacy'`) are printed — stock builds hardcode `LXC_USE_NFT="false"` and prefer the `iptables-legacy` binary, so a package upgrade may be required. Inspect with `journalctl -u waydroid-container.service -n 50 --no-pager` and retry `sudo /usr/lib/waydroid/data/scripts/waydroid-net.sh stop` followed by `sudo /usr/lib/waydroid/data/scripts/waydroid-net.sh start`. Note the default `iptables` may already be `(nf_tables)` while `waydroid-net.sh` invokes `iptables-legacy` directly — the Verification Failed box shows that exact line untruncated. `--skip-net-check` is an explicit opt-in to skip the network probe (network then stays unverified in the summary); it is never applied automatically.
- **Service issues:** `systemctl status waydroid-container.service` and `journalctl -u waydroid-container.service -n 50`.
- **Waydroid will not open after a reboot** (service active, `waydroid status` shows Session RUNNING / Container STOPPED, journal full of `Can't open /dev/binder`): after boot the host's binderfs exposes `anbox-binder`/`anbox-vndbinder`/`anbox-hwbinder`, but `waydroid.cfg` (written at `waydroid init`) still names `binder`/`vndbinder`/`hwbinder`, so the container is started without binder. `./scripts/repair-waydroid.sh` detects this (plus stale sessions, empty/malformed `waydroid.cfg`, non-directory overlay paths and `ip_forward=0`), backs up `waydroid.cfg` to `/var/lib/waydroid/.toolkit-binder/`, corrects the names, installs `/usr/local/lib/waydroid-toolkit/waydroid-binder-sync.sh` as a `toolkit-binder.conf` `ExecStartPre` drop-in so every boot re-syncs them, stops the stale session and restarts the service. A broken cfg is rolled back to the latest backup. `--restore` undoes it.
- **Corrupt images / broken states** (binary won't run, half-configured dpkg, truncated `system.img`, stale drop-ins): run `./scripts/repair-waydroid.sh --dry-run` to see the exact detected problems and planned fixes, then `./scripts/repair-waydroid.sh` to apply them. Corrupt images are quarantined to `/var/lib/waydroid/images/.quarantine-<timestamp>/` before re-download — never silently reused.
- **Switching an existing VANILLA install to GAPPS:** run `./scripts/install-gapps-image.sh --download` and accept the switch prompt (or `--yes`), or `./scripts/install-gapps-image.sh --download --force-reinit --yes`. It stops `waydroid-container.service` first and warns that app data may be reset.
