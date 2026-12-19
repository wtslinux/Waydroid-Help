<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/svg/banner.svg">
  <img src="assets/svg/banner.svg" alt="Waydroid Toolkit banner" width="100%">
</picture>
<!-- TODO: add assets/svg/banner.svg (animated SVG banner/divider) -->

# Waydroid Installer for Linux

`install-waydroid.sh` is a safe, idempotent installer for [Waydroid](https://waydro.id/) on Linux desktops. It checks compatibility first, explains every change, asks for confirmation, and includes a clean terminal UI with an ASCII banner, step progress tracker, live spinners, a color-coded pre-flight table, and summary boxes.

By default it installs the **GAPPS** image (Google Apps / Play Store) by running Waydroid's official `waydroid init -s GAPPS`. No Google binaries or other proprietary blobs are bundled in this repository; Waydroid fetches the official image directly. Use `--system VANILLA` for the minimal Google-free image.

## Repository layout

```text
waydroid-toolkit/
├── script.sh                  # Categorized TUI menu (status strip + paginated tools)
├── lib/
│   └── ui.sh                  # Shared TUI/spinner/animation helpers (sourced by scripts)
├── scripts/
│   ├── install-waydroid.sh    # GAPPS-enabled installer (this document)
│   ├── uninstall-waydroid.sh  # Safe removal (dry-run by default preview)
│   └── play-register.sh       # Extract + highlight android_id for Play registration
├── configs/
│   └── .gitkeep               # Future config files
├── assets/
│   ├── images/.gitkeep
│   ├── wallpapers/.gitkeep
│   └── svg/.gitkeep           # banner.svg goes here (see <picture> above)
└── README.md
```

Planned modular scripts (not created yet): `hide-shortcuts.sh`, `debloat-gapps.sh`, and `arm-translator.sh`. They will be added incrementally and will reuse `lib/ui.sh`.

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
- **Network:** `nf_tables`, `ip_tables`, and `iptable_nat` for Waydroid's `waydroid-net.sh` bridge/DHCP/NAT (it prefers `iptables-legacy` when installed), plus `dnsmasq` and free `192.168.240.1:53/67` ports. Missing-but-loadable modules get a `WARN` and are loaded/persisted with confirmation; only genuinely unavailable modules block the install. The installer then probes the real network script and smoke-launches the UI before marking the install complete.
- **GPU:** Intel and AMD are generally supported via Mesa. NVIDIA and unrecognized/VM GPUs trigger a warning with the official software-rendering fallback.
- **Storage:** at least **8 GiB free** on `/` and on the filesystem holding `/var/lib/waydroid`; SSD/NVMe is recommended (HDDs trigger a warning).
- **Service manager:** `systemd` running as PID 1.

> **This PC:** Ubuntu 26.04 (`resolute`), Wayland/GNOME, AMD GPU, kernel `7.0.0-34-generic`, NVMe root with plenty of free space. The script selects the official Waydroid APT repository because Ubuntu 26.04 does not ship Waydroid in its base repositories.

## Image selection and switching

| Flag | Image | Notes |
|---|---|---|
| *(default)* / `--system GAPPS` | **GAPPS** — Google Apps / Play Store | Fetched by `sudo waydroid init -s GAPPS`; Play Protect certification is required for the Play Store to work |
| `--system VANILLA` | **VANILLA** — minimal Android, no Google Apps | Fetched by `sudo waydroid init -s VANILLA` |

- The selected image is shown in the startup summary box and step tracker (`[5/6] Initializing GAPPS image & starting service...`, then `[6/6] Verifying network & launching GAPPS UI...`).
- If `/var/lib/waydroid/waydroid.cfg` already exists and is configured as **VANILLA** while GAPPS is selected, the script warns that switching images may reset Android app data, stops `waydroid-container.service` first, and asks for confirmation before running `sudo waydroid init -s GAPPS -f`.
- Pass `--force-reinit` to skip the re-initialization confirmation (for example in automated runs) and force `sudo waydroid init -s <type> -f`; the service is still stopped first and app data may be reset. `--force-reinit` also forces a reinstall when the same image is already present.
- Passing `--yes` also auto-confirms the switch prompt, just like every other confirmation.
- If you decline the switch, the existing image is kept untouched and the summary shows that the selected image was not installed.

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
# Interactive install (recommended): asks before each phase; installs GAPPS by default
./scripts/install-waydroid.sh

# Or run with bash directly
bash scripts/install-waydroid.sh

# Non-interactive: auto-confirm everything
./scripts/install-waydroid.sh --yes

# Choose the minimal image without Google Apps
./scripts/install-waydroid.sh --system VANILLA

# Force re-initialization with -f (stops the service; may reset app data)
./scripts/install-waydroid.sh --force-reinit

# Install the package only; skip the ~1 GB image download
./scripts/install-waydroid.sh --skip-init

# Static UI (no animations, spinners, or cursor control)
./scripts/install-waydroid.sh --no-anim

# Clean log-friendly output when piped/redirected (colors and animations off automatically)
NO_COLOR=1 ./scripts/install-waydroid.sh --check-only | tee waydroid-check.log
```

Options:

- `--system GAPPS|VANILLA` — choose the Waydroid image; defaults to `GAPPS` (Google Apps / Play Store).
- `--force-reinit` — force `waydroid init -s <type> -f` after stopping `waydroid-container.service`; existing app data may be reset.
- `--check-only` — pre-flight checks and plan only; makes no changes.
- `--yes`, `-y` — auto-confirm all prompts for non-interactive runs.
- `--skip-init` — skip image initialization (default GAPPS or `--system VANILLA`); run it later yourself.
- `--no-anim` — keep colors but disable animations, spinners, and cursor control (static check marks and progress bars).
- `-h`, `--help` — usage.

Do **not** run the script as root or with `sudo ./scripts/install-waydroid.sh`; it calls `sudo` only for the phases you approve.

## Uninstalling Waydroid

`scripts/uninstall-waydroid.sh` (also in the Core Setup menu) first reports everything it finds — package, `waydroid-container.service`, running session/processes, systemd drop-ins, `/var/lib/waydroid`, `waydroid-extra` dirs, per-user data/cache, module configs, APT repo files, desktop shortcuts, the `waydroid0` bridge, and any `waydroid-net.sh.bak` (restored before purge so removal is clean). The toolkit repository itself is never deleted.

```bash
bash -n scripts/uninstall-waydroid.sh
./scripts/uninstall-waydroid.sh --dry-run   # preview only; changes nothing
./scripts/uninstall-waydroid.sh             # interactive confirmation
./scripts/uninstall-waydroid.sh --yes       # non-interactive removal + verification
```

Removal stops the session/service, restores the `.bak`, purges the package (+ autoremove on Debian/Ubuntu), deletes the discovered artifacts, reloads systemd, removes `waydroid0`, then verifies no `waydroid` binary, active service, or `/var/lib/waydroid` remains. A fresh install afterwards is just `./scripts/install-waydroid.sh`.

## Terminal UI and accessibility

- **Step tracker:** `[1/5]`…`[5/5]` in `--check-only` mode, `[1/6]`…`[6/6]` for a real install, with a 20-cell progress bar (`[████████░░░░░░░░░░░░] 40%`). Steps 1–3 are read-only checks (step 3 also covers network modules, iptables backend, `dnsmasq`, and DNS/DHCP port conflicts); in `--check-only`, steps 4–5 preview the selected image/plan and print the report; in install mode, step 4 installs packages and configures kernel/network modules, step 5 initializes the selected image (`Initializing GAPPS image & starting service...` or `VANILLA`) and starts the service, and step 6 verifies the network and smoke-launches the UI.
- **Spinners:** long-running tasks (`apt-get`, `pacman`, `dnf`, `modprobe`, `waydroid init`, `systemctl enable --now`, repo setup) run through a reusable `run_with_spinner` helper using Braille frames (`⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏`). Verbose output is captured to a temp log; on success you get `✔ Label (2.4s)`, and on failure `✖ Label (1.2s)` followed only by the captured error log. The cursor is hidden during spinners and restored via `trap` on exit, error, or interrupt.
- **Pre-flight table:** aligned `Check / Status / Details` table with color-coded `PASS`, `WARN`, `FAIL` badges for Distro, Packages, Kernel, Binder/Ashmem, Network, GPU, Display Server, Disk, and Systemd.
- **Summary boxes:** a branded header box (version, detected OS, display server, selected image type, mode), an installation summary with next steps (`waydroid status`, `waydroid prop get ...`, Play Store certification), and a check-only report.
- **Fallback rules:**
  - stdout not a TTY (piped/redirected): colors, animations, spinners, cursor control, and carriage returns are disabled automatically.
  - `NO_COLOR` set: all ANSI colors are disabled.
  - `--no-anim` or `TERM=dumb`: static UI with no spinner/progress animation or cursor control.
  - Only pure Bash plus standard `tput`/ANSI escapes are used; `gum` is not required.

### Alternate screen & install wizard

On an interactive TTY the menu (`script.sh`) and the installer run full-screen in the terminal alternate buffer (like `htop`/`vim`): `lib/ui.sh` enters with `tput smcup` and always restores your original screen, scrollback, and cursor via its single `EXIT`/`INT`/`TERM` cleanup trap — including on errors and Ctrl+C. The alternate screen is skipped automatically with `--no-anim`, `NO_COLOR`, `--check-only`, `--json`, non-TTY stdin/stdout, or `WAYDROID_TOOLKIT_NO_ALT=1`. When the menu launches a tool it leaves the alternate screen first, pauses with “Press Enter to return to menu…”, then re-enters and redraws the same category/page.

The installer’s interactive flow is a 4-page wizard: **Screen 1** system & compatibility checks (read-only, `[Enter] Next | [Q] Quit`), **Screen 2** image/action selection with one explicit confirmation gate, **Screen 3** execution (`[1/5]`–`[5/5]`, spinners, network + launch verification), and **Screen 4** completion summary with an option to jump straight into `scripts/play-register.sh`. `--check-only` keeps the original linear report; `--yes` skips the pauses.

### What the phases do

1. **Packages** — shows the exact commands/repo details, then installs Waydroid (and on Ubuntu 26.04 adds the signed official APT key/source: `/etc/apt/keyrings/waydroid.gpg` and `/etc/apt/sources.list.d/waydroid.list`, verifying the key fingerprint).
2. **Kernel configuration** — loads `binder_linux` now if needed and writes `/etc/modules-load.d/waydroid.conf` so it loads at boot (existing files are backed up; custom files are never silently overwritten).
3. **Network repair** — inspects the iptables backend (`nft`/`legacy`, including the `iptables-legacy` binary `waydroid-net.sh` prefers), loads missing `nf_tables`/`ip_tables`/`iptable_nat` modules with `modprobe` (with confirmation), persists them in `/etc/modules-load.d/waydroid.conf`, checks for `dnsmasq`, and warns about `192.168.240.1:53/67` conflicts (for example a wildcard DNS listener from systemd-resolved or AdGuardHome).
4. **Images** — checks `/var/lib/waydroid/waydroid.cfg`:
   - Not initialized: runs `sudo waydroid init -s GAPPS` (or `-s VANILLA`) and downloads the official image from Waydroid's OTA servers (~1 GB+; nothing is bundled here).
   - Already initialized with the selected type: skipped.
   - Configured as VANILLA while GAPPS is selected (or another mismatch): warns that app data may be reset, asks for confirmation (bypassed by `--force-reinit` or `--yes`), stops `waydroid-container.service`, runs `sudo waydroid init -s GAPPS -f`, and leaves restarting the service to the next phase.
5. **Service** — runs `sudo systemctl enable --now waydroid-container.service` and verifies it is active.
6. **Verification gate** — the install is **not** marked complete until all of these pass: the container service is active, `sudo /usr/lib/waydroid/data/scripts/waydroid-net.sh start` succeeds (on failure it captures `journalctl -u waydroid-container.service -n 50 --no-pager` plus `/var/lib/waydroid/waydroid.log`, prints the exact failing command, and retries once with a safe `waydroid-net.sh stop` → `start` reset), and a backgrounded `waydroid show-full-ui` smoke check reaches a `RUNNING` session (`waydroid status`). A pre-existing session is reused and left running; a smoke session started by the installer is stopped afterwards, and interrupted runs clean it up via the `lib/ui.sh` cleanup hook. With GAPPS, the Google Services Framework `android_id` is queried during this step (manual fallback printed if `sqlite3`/the DB is not ready). Verification is deferred (not failed) with `--skip-init`, without a Wayland socket, or when the service/image step was declined.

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

The GAPPS image includes Google Apps / Play Store, but Google Play Protect must recognize your device before the Play Store works reliably. During the verification step the installer automatically queries the Google Services Framework `android_id` while the smoke session is running and prints it when available. If `sqlite3` or the `gservices.db` database is not ready yet, the exact manual command is printed as a fallback:

```bash
waydroid shell -- sh -c "sqlite3 /data/data/*/*/gservices.db 'select * from main where name = \"android_id\";'"
```

Then, manually (the installer never submits anything to a browser):

1. Open <https://www.google.com/android/uncertified/> and register the returned Android ID.
2. Restart the session: `waydroid session stop`
3. Relaunch and re-verify: `waydroid show-full-ui`, then open the Play Store.

The Play Store will not work reliably until this device ID is registered.

#### Helper script: `scripts/play-register.sh`

`play-register.sh` reuses the same animated TUI (`lib/ui.sh` spinners, step tracker, badges, boxes; pure-Bash fallback if the library is missing) and prints a prominent double-bordered box:

```text
╔══════════════════════════════════════════════════════════════╗
║ ENTER THIS CODE -> <your-android-id>                         ║
║ REGISTER AT:                                                 ║
║ https://www.google.com/android/uncertified/                  ║
╚══════════════════════════════════════════════════════════════╝
```

```bash
bash -n scripts/play-register.sh

./scripts/play-register.sh                 # query running GAPPS session, highlight ID + URL
./scripts/play-register.sh --check-only    # state checks only (binary/image/service/session)
./scripts/play-register.sh --id <16-hex>   # skip the query and highlight a known ID
./scripts/play-register.sh --json          # JSON only on stdout (TUI on stderr)
./scripts/play-register.sh --quiet         # only the ID and URL lines
./scripts/play-register.sh --no-anim       # static UI (also automatic when piped / NO_COLOR)
```

It checks install/service/session state with animated status lines, extracts `android_id` from `gservices.db` (with clear guidance for missing `sqlite3`, a locked/uninitialized database, or microG-only setups), and copies the ID to the clipboard via `wl-copy`, `xclip`, or `xsel` when available (disable with `--no-clipboard`). Registration itself is always manual.

### Optional extras

- **VANILLA image:** run `./scripts/install-waydroid.sh --system VANILLA` if you do not want Google Apps.
- **ARM translation** (`libndk` / `libhoudini`) and similar community add-ons: third-party blobs with their own licenses; not installed by this script.
- **Multi-window mode:** `waydroid prop set persist.waydroid.multi_windows true`, then `waydroid session stop` and relaunch.

## Troubleshooting quick reference

- **X11 session:** Waydroid needs Wayland. Install `weston`, run `weston --x11` (or `weston`), then start `waydroid show-full-ui` from a terminal inside Weston, or log out and choose a Wayland session.
- **NVIDIA / black screen / VM:** edit `/var/lib/waydroid/waydroid.cfg`, add under `[properties]`:
  `ro.hardware.gralloc=default` and `ro.hardware.egl=swiftshader`, then run `sudo waydroid upgrade -o`.
- **Missing binder:** `sudo modprobe binder_linux`; if Secure Boot blocks it, check `mokutil --sb-state`, use your distro's signed kernel modules, or enroll a MOK.
- **Network/iptables failures (`waydroid-net.sh start`):** `waydroid-net.sh` prefers `iptables-legacy`, which fails with “can't initialize iptables table `filter': Table does not exist” until the legacy modules are loaded. Run `sudo modprobe nf_tables ip_tables iptable_nat` (the installer does this with confirmation and persists autoload in `/etc/modules-load.d/waydroid.conf`), ensure `dnsmasq` is installed, and free `192.168.240.1:53/67` from conflicting DNS services (for example disable the systemd-resolved stub listener, or move AdGuardHome off port 53). If `iptables --version` reports `(legacy)` while `/usr/sbin/iptables-nft` exists, the installer also offers to switch alternatives first: `sudo update-alternatives --set iptables /usr/sbin/iptables-nft && sudo update-alternatives --set ip6tables /usr/sbin/ip6tables-nft`. If legacy tables still fail while `sudo nft list ruleset` succeeds, it offers the `/etc/systemd/system/waydroid-container.service.d/nft.conf` drop-in (`Environment=LXC_USE_NFT=true`), reloads/restarts the service, and re-tests `waydroid-net.sh start` once before failing. If that drop-in already exists yet legacy still wins, the exact overriding lines from the packaged script (`grep -nE 'LXC_USE_NFT|iptables-legacy'`) are printed — stock builds hardcode `LXC_USE_NFT="false"` and prefer the `iptables-legacy` binary, so a package upgrade may be required. Inspect with `journalctl -u waydroid-container.service -n 50 --no-pager` and retry `sudo /usr/lib/waydroid/data/scripts/waydroid-net.sh stop` followed by `sudo /usr/lib/waydroid/data/scripts/waydroid-net.sh start`. Note the default `iptables` may already be `(nf_tables)` while `waydroid-net.sh` invokes `iptables-legacy` directly — the Verification Failed box shows that exact line untruncated. `--skip-net-check` is an explicit opt-in to skip the network probe (network then stays unverified in the summary); it is never applied automatically.
- **Service issues:** `systemctl status waydroid-container.service` and `journalctl -u waydroid-container.service -n 50`.
- **Switching an existing VANILLA install to GAPPS:** run `./scripts/install-waydroid.sh` and accept the re-initialization prompt, or run `./scripts/install-waydroid.sh --force-reinit --yes`. The script stops `waydroid-container.service` first and warns that app data may be reset.
