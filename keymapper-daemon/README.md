# keymapper-daemon

Host-side Rust daemon for the Waydroid keymapper/macro system. The Android half is `../android-overlay`; the toolkit entry point is `../scripts/setup-keymapper-rust.sh` (menu: Desktop & Tweaks).

## What it does

1. **Captures** every keyboard and mouse on the host through evdev. Devices are grabbed exclusively only while the keymap is toggled on (default `F10`), so normal desktop use is untouched otherwise. `F12` is the panic key: it lifts every finger, stops macros, releases the grab.
2. **Injects** touch through a uinput virtual multi-touch screen (10 slots, MT type-B). Fallback backend `adb`: `adb shell input` (taps only; no real multi-touch).
3. **Tracks focus**: polls `adb shell dumpsys window` for the focused package and loads `profiles/<package>.toml`.
4. **Serves IPC** to the CLI (unix socket) and the overlay (TCP on the `waydroid0` bridge, token-authenticated).

State lives outside the repository: `~/.local/state/waydroid-toolkit/keymapper-rust/` (`profiles/`, `.history/`, `logs/`, `config.toml`, `token`).

## Commands

```
waydroid-keymapper run | check | ctl <cmd> [json] | template <pkg> | validate <file> | pair-info
```

## IPC protocol

Newline-delimited JSON, one object per line, 2 MiB max per line.

- Unix socket: `$XDG_RUNTIME_DIR/waydroid-keymapper.sock` (mode 0600, no auth).
- TCP: `listen` in `config.toml` (default `192.168.240.1:7788`, the Waydroid bridge). First message must be `{"cmd":"auth","token":"<token>"}`; the token is in `.../keymapper-rust/token` (0600) and is compared in constant time. Wrong tokens are delayed 300 ms.
- Request `{"id":N,"cmd":"<name>", ...}`; response `{"id":N,"ok":true,"data":...}` or `{"id":N,"ok":false,"error":"..."}`.
- After `{"cmd":"subscribe"}` the server also pushes events (no `id`): `status`, `profile`, `enabled`, `aim`, `overlay`, `overlay_mode`, `macro`, `panic`, `error`.

| cmd | arguments | result |
|---|---|---|
| `ping`, `status`, `diagnostics` | | state, latency stats (avg/p95/max µs, last 256 events), devices, backend |
| `list_profiles` | | package names |
| `get_profile` / `put_profile` | `package` / `profile` (JSON form of the TOML) | profile / new revision |
| `delete_profile` | `package` | recoverable (kept in `.history/`) |
| `clone_profile` | `from`, `to` | |
| `export_profile` / `import_profile` | `package` / `toml`, optional `package`, `overwrite` | TOML text / package |
| `profile_history`, `rollback_profile` | `package` (, `entry`) | last 20 versions kept |
| `reload`, `set_active` | `package` | |
| `enable` | `on` | keymap on/off |
| `overlay` | `visible`, `mode` (`edit`/`run`) | |
| `macro_list`, `macro_start`, `macro_stop` | `macro` (macro id; the request's numeric `id` is the correlation id) | |
| `macro_record_start`, `macro_record_stop` | `name` | recorded macro is saved into the active profile |
| `panic`, `shutdown` | | |

## Profile schema (`profiles/<package>.toml`)

One file per app holds everything: `[meta]` (package, `ref_width`/`ref_height`, `scale_mode = "stretch"|"fit"`, revision), `[settings]` (toggle/panic/overlay keys, overlay opacity, label font and colour, snap-to-grid, grid size, lock layout, mouse sensitivity), `[[controls]]` and `[[macros]]`. Coordinates are in the reference resolution and scaled to the real display at runtime. Run `waydroid-keymapper template com.example.app` for a working example.

Control types (`type = ...`): `joystick` (dead zone, X/Y sensitivity, walk/sprint modifiers, diagonal smoothing, release-to-centre delay), `aim` (toggle key, independent X/Y sensitivity, acceleration curve, inversion, edge reset / anti-drift, free-look key and sensitivity), `mouse_button` (tap or hold, repeat rate while held, aim-only pairing), `tap` (press time, delay, jitter radius), `double_tap`, `long_press` (momentary or toggle), `swipe` (multi-point path or vector, duration, easing, recoil/drag offset), `multi_touch`, `pinch` (keys or wheel), `skill_wheel` (centre + radius, quick-cast vs hold-to-aim with mouse direction, cancel key and zone), `scroll` (keys or wheel, inertia), `combo` (chord that runs a control or macro), `system` (back, home, recents, screenshot, volume, or `adb:<args>` when `allow_custom_commands = true`) and `tilt` (reserved: schema and IPC only, not injected yet). Any control may carry `enabled`, `opacity`, `label`, and `when = "aim" | "!aim"` (conditional trigger).

Macros: ordered `steps` (`key`, `mouse`, `mouse_move`, `wheel`, `touch_down/move/up`, `click`, `wait`, `run`) with per-step `delay_ms`, `loop_count` (0 = endless), `speed` (0.1 to 10), `jitter_ms`, `mode = "once" | "hold_to_loop" | "toggle"` and an optional `trigger_key`. They can be recorded from live input.

## Limitations (stated plainly)

- Injection into Waydroid through the uinput touchscreen needs the node attached to the container (`setup-keymapper-rust.sh --attach`); this is not verified on every image. Without it use `backend = "adb"` (taps only).
- Joystick `mode = "dynamic"` is accepted and currently behaves like `static`.
- `tilt` is schema-only.
- `/dev/uinput` needs the `input` group plus a udev rule (`--permissions`).

## Develop

```bash
cargo test            # unit tests: schema round trip, key parsing, engine behaviour with a fake touch backend
cargo check
```

Build output for normal use goes to the state dir via the setup script, never into the repository.
