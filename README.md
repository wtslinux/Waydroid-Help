<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/svg/banner.svg">
  <img src="assets/svg/banner.svg" alt="Waydroid Toolkit banner" width="100%">
</picture>
<!-- TODO: add assets/svg/banner.svg (animated SVG banner/divider) -->

# Waydroid Installer for Linux

`install-waydroid.sh` is a safe, idempotent installer for [Waydroid](https://waydro.id/) on Linux desktops. It checks compatibility first, explains every change, asks for confirmation, and includes a clean terminal UI with an ASCII banner, step progress tracker, live spinners, a color-coded pre-flight table, and summary boxes.

Responsibilities are split cleanly: the core installer only installs the Waydroid package and service. Network/kernel remediation lives in `scripts/fix-waydroid-net.sh`, Google image (GAPPS) provisioning lives in `scripts/install-gapps-image.sh`, and broken-state detection/repair lives in `scripts/repair-waydroid.sh`. No Google binaries are bundled; Waydroid fetches images itself.

## Repository layout

```text
waydroid-toolkit/
├── script.sh                  # Categorized TUI menu (status strip + paginated tools)
├── lib/
│   └── ui.sh                  # Shared TUI/spinner/animation helpers (sourced by scripts)
├── scripts/
│   ├── install-waydroid.sh    # Core installer: package + service only
│   ├── repair-waydroid.sh     # Broken-state detection + targeted repair
│   ├── fix-waydroid-net.sh    # Network/kernel fixes (nft drop-in, modules, probe)
│   ├── install-gapps-image.sh # GAPPS/VANILLA image provisioning + UI launch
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
- **Network (detected here, fixed separately):** `nf_tables`, `ip_tables`, and `iptable_nat` for Waydroid's `waydroid-net.sh` bridge/DHCP/NAT (it prefers `iptables-legacy` when installed), plus `dnsmasq` and free `192.168.240.1:53/67` ports. The core installer only reports these; run `scripts/fix-waydroid-net.sh` to load/persist modules, switch nft alternatives, apply the `LXC_USE_NFT=true` drop-in, and probe the real network script.
- **GPU:** Intel and AMD are generally supported via Mesa. NVIDIA and unrecognized/VM GPUs trigger a warning with the official software-rendering fallback.
- **Storage:** at least **8 GiB free** on `/` and on the filesystem holding `/var/lib/waydroid`; SSD/NVMe is recommended (HDDs trigger a warning).
- **Service manager:** `systemd` running as PID 1.

> **This PC:** Ubuntu 26.04 (`resolute`), Wayland/GNOME, AMD GPU, kernel `7.0.0-34-generic`, NVMe root with plenty of free space. The script selects the official Waydroid APT repository because Ubuntu 26.04 does not ship Waydroid in its base repositories.

## Image provisioning (separate script)

Google image provisioning no longer lives in the core installer. Use `scripts/install-gapps-image.sh`:

| Flag | Effect |
|---|---|
| *(default)* / `--launch-ui` | **Recommended:** launch the Waydroid UI and finish image setup inside the first-launch flow |
| `--download` | Script-driven: `sudo waydroid init -s GAPPS` (or `--system VANILLA`), ~1 GB+ from Waydroid OTA |
| `--system VANILLA` | Minimal image without Google Apps |
| `--force-reinit` | Force `waydroid init -s <type> -f` after stopping the service (may reset app data) |

Switching an existing VANILLA install to GAPPS stops `waydroid-container.service` first and warns that app data may be reset; decline and the existing image is kept. `--check-only` reports install/image/service/session state without changes.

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
./scripts/install-gapps-image.sh           # recommended: launch UI, finish setup inside
./scripts/install-gapps-image.sh --download --yes   # script-driven GAPPS download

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

The installer’s interactive flow is a 4-page wizard: **Screen 1** system & compatibility checks (read-only, `[Enter] Next | [Q] Quit`), **Screen 2** action selection with one explicit confirmation gate, **Screen 3** core execution (`[1/3]`–`[3/3]`, spinners), and **Screen 4** completion summary pointing to `fix-waydroid-net.sh` / `install-gapps-image.sh` (with a `[P]` jump to `play-register.sh` when GAPPS is already present). `--check-only` keeps the original linear report; `--yes` skips the pauses.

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

The GAPPS image includes Google Apps / Play Store, but Google Play Protect must recognize your device before the Play Store works reliably. `install-gapps-image.sh` queries the Google Services Framework `android_id` while its UI session is running; `play-register.sh` does the same on demand. If `sqlite3` or the `gservices.db` database is not ready yet, the exact manual command is printed as a fallback:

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

- **VANILLA image:** run `./scripts/install-gapps-image.sh --download --system VANILLA` if you do not want Google Apps.
- **ARM translation** (`libndk` / `libhoudini`) and similar community add-ons: third-party blobs with their own licenses; not installed by this script.
- **Multi-window mode:** `waydroid prop set persist.waydroid.multi_windows true`, then `waydroid session stop` and relaunch.

## Troubleshooting quick reference

- **X11 session:** Waydroid needs Wayland. Install `weston`, run `weston --x11` (or `weston`), then start `waydroid show-full-ui` from a terminal inside Weston, or log out and choose a Wayland session.
- **NVIDIA / black screen / VM:** edit `/var/lib/waydroid/waydroid.cfg`, add under `[properties]`:
  `ro.hardware.gralloc=default` and `ro.hardware.egl=swiftshader`, then run `sudo waydroid upgrade -o`.
- **Missing binder:** `sudo modprobe binder_linux`; if Secure Boot blocks it, check `mokutil --sb-state`, use your distro's signed kernel modules, or enroll a MOK.
- **Network/iptables failures (`waydroid-net.sh start`):** `waydroid-net.sh` prefers `iptables-legacy`, which fails with “can't initialize iptables table `filter': Table does not exist” until the legacy modules are loaded. Run `./scripts/fix-waydroid-net.sh` (it loads/persists modules in `/etc/modules-load.d/waydroid.conf` with confirmation), ensure `dnsmasq` is installed, and free `192.168.240.1:53/67` from conflicting DNS services (for example disable the systemd-resolved stub listener, or move AdGuardHome off port 53). If `iptables --version` reports `(legacy)` while `/usr/sbin/iptables-nft` exists, the fix script also offers to switch alternatives first: `sudo update-alternatives --set iptables /usr/sbin/iptables-nft && sudo update-alternatives --set ip6tables /usr/sbin/ip6tables-nft`. If legacy tables still fail while `sudo nft list ruleset` succeeds, `fix-waydroid-net.sh` offers the `/etc/systemd/system/waydroid-container.service.d/nft.conf` drop-in (`Environment=LXC_USE_NFT=true`), reloads/restarts the service, and re-tests `waydroid-net.sh start` once before failing. If that drop-in already exists yet legacy still wins, the exact overriding lines from the packaged script (`grep -nE 'LXC_USE_NFT|iptables-legacy'`) are printed — stock builds hardcode `LXC_USE_NFT="false"` and prefer the `iptables-legacy` binary, so a package upgrade may be required. Inspect with `journalctl -u waydroid-container.service -n 50 --no-pager` and retry `sudo /usr/lib/waydroid/data/scripts/waydroid-net.sh stop` followed by `sudo /usr/lib/waydroid/data/scripts/waydroid-net.sh start`. Note the default `iptables` may already be `(nf_tables)` while `waydroid-net.sh` invokes `iptables-legacy` directly — the Verification Failed box shows that exact line untruncated. `--skip-net-check` is an explicit opt-in to skip the network probe (network then stays unverified in the summary); it is never applied automatically.
- **Service issues:** `systemctl status waydroid-container.service` and `journalctl -u waydroid-container.service -n 50`.
- **Corrupt images / broken states** (binary won't run, half-configured dpkg, truncated `system.img`, stale drop-ins): run `./scripts/repair-waydroid.sh --dry-run` to see the exact detected problems and planned fixes, then `./scripts/repair-waydroid.sh` to apply them. Corrupt images are quarantined to `/var/lib/waydroid/images/.quarantine-<timestamp>/` before re-download — never silently reused.
- **Switching an existing VANILLA install to GAPPS:** run `./scripts/install-gapps-image.sh --download` and accept the switch prompt (or `--yes`), or `./scripts/install-gapps-image.sh --download --force-reinit --yes`. It stops `waydroid-container.service` first and warns that app data may be reset.
