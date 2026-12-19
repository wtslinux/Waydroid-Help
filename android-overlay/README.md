# android-overlay

Source for the in-guest half of the Waydroid keymapper: a framework-only Android app (Kotlin, no third-party dependencies) that draws the HUD and editor over the screen and syncs profiles with the host daemon in `../keymapper-daemon`.

What it does and does not do:

- **It never receives keyboard input.** The host daemon reads the real keyboard and mouse through evdev, so keys work whether or not the overlay is visible.
- **Run mode:** the canvas window uses `FLAG_NOT_FOCUSABLE | FLAG_NOT_TOUCHABLE`, so all touches pass straight through to the app underneath.
- **Edit mode:** the canvas becomes touchable (still never focusable). Drag to move (snaps to the profile's grid), yellow dot to resize, tap to edit label/key, long-press to delete. A small toolbar offers Edit/Run, Add, Save, Hide.
- **Sync:** line-delimited JSON over TCP to the host daemon on the `waydroid0` bridge (`192.168.240.1:7788`) with a shared token. Protocol: see `../keymapper-daemon/src/ipc.rs` and `../scripts/README.md`.
- Unknown profile fields are preserved: the editor only changes anchors, size, label and key.

## Build (never inside the repository tree)

The build output directory is forced outside the working tree (`KEYMAPPER_BUILD_DIR`, default `$TMPDIR/waydroid-keymapper-android-build`), so no `.apk` can appear next to the sources.

Requirements: JDK 17, Android SDK (platform 34), Gradle 8.9+ (no wrapper jar is committed).

```bash
../scripts/setup-keymapper-rust.sh --build-apk        # builds + signs with a local key stored under ~/.local/state/waydroid-toolkit/keymapper-rust/android/
```

## Release (the APK lives only on GitHub Releases)

- CI: pushing a tag `keymapper-v*` runs `.github/workflows/keymapper-apk.yml`, builds the APK on a GitHub runner and attaches it to the Release for that tag. Nothing is committed.
- Local: `../scripts/setup-keymapper-rust.sh --release-apk keymapper-v0.1.0` builds and runs `gh release upload` (asks first).
- Signing: set repository secrets `KEYMAPPER_KEYSTORE_B64`, `KEYMAPPER_KS_PASS`, `KEYMAPPER_KEY_ALIAS` for a stable signature across updates; without them CI signs with a throw-away key (the APK installs, but updating needs an uninstall first).

## Install and pair

```bash
adb install -r waydroid-keymapper-overlay.apk
../scripts/setup-keymapper-rust.sh --pair          # sends host + token to the app via the adb-only PAIR broadcast
```

Then open the app once and grant "Display over other apps".
