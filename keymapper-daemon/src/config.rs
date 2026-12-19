//! Daemon configuration and state-directory layout (everything lives outside the repository).

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Config {
    /// "auto" (adb `wm size`) or "WxH".
    #[serde(default = "d_display")] pub display: String,
    /// Waydroid's adb endpoint (see scripts/setup-wireless-adb.sh).
    #[serde(default = "d_adb")] pub adb_serial: String,
    /// Where the guest overlay connects (the waydroid0 bridge address). Empty = no TCP listener.
    #[serde(default = "d_listen")] pub listen: String,
    /// "uinput" (virtual touchscreen on the host, needs access to /dev/uinput) or "adb" (taps/swipes only).
    #[serde(default = "d_backend")] pub backend: String,
    /// Allow `adb:<cmd>` system actions beyond the built-in key names.
    #[serde(default)] pub allow_custom_commands: bool,
    /// Poll interval for the focused-package tracker.
    #[serde(default = "d_poll")] pub focus_poll_ms: u64,
    /// Substring filters: only keyboards/mice whose name contains one of these are captured (empty = all real ones).
    #[serde(default)] pub device_filter: Vec<String>,
    /// Profile used when the focused package has none (empty = nothing is mapped).
    #[serde(default)] pub fallback_profile: String,
}
fn d_display() -> String { "auto".into() }
fn d_adb() -> String { "192.168.240.112:5555".into() }
fn d_listen() -> String { "192.168.240.1:7788".into() }
fn d_backend() -> String { "uinput".into() }
fn d_poll() -> u64 { 1200 }
impl Default for Config {
    fn default() -> Self {
        Config { display: d_display(), adb_serial: d_adb(), listen: d_listen(), backend: d_backend(),
            allow_custom_commands: false, focus_poll_ms: d_poll(), device_filter: vec![], fallback_profile: String::new() }
    }
}

pub struct Paths {
    pub root: PathBuf,
    pub profiles: PathBuf,
    pub history: PathBuf,
    pub logs: PathBuf,
    pub config: PathBuf,
    pub token: PathBuf,
}

pub fn paths() -> Paths {
    let root = match std::env::var_os("WAYDROID_TOOLKIT_STATE_DIR") {
        Some(p) => PathBuf::from(p).join("keymapper-rust"),
        None => {
            let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("/tmp"));
            let base = std::env::var_os("XDG_STATE_HOME").map(PathBuf::from).unwrap_or_else(|| home.join(".local/state"));
            base.join("waydroid-toolkit").join("keymapper-rust")
        }
    };
    Paths {
        profiles: root.join("profiles"), history: root.join("profiles").join(".history"), logs: root.join("logs"),
        config: root.join("config.toml"), token: root.join("token"), root,
    }
}

pub fn ensure_dirs(p: &Paths) -> Result<()> {
    for d in [&p.root, &p.profiles, &p.history, &p.logs] {
        std::fs::create_dir_all(d).with_context(|| format!("cannot create {}", d.display()))?;
    }
    Ok(())
}

pub fn load_config(p: &Paths) -> Result<Config> {
    if !p.config.exists() { return Ok(Config::default()); }
    let txt = std::fs::read_to_string(&p.config).with_context(|| format!("reading {}", p.config.display()))?;
    toml::from_str(&txt).with_context(|| format!("parsing {}", p.config.display()))
}

pub fn write_default_config(p: &Paths) -> Result<bool> {
    if p.config.exists() { return Ok(false); }
    std::fs::write(&p.config, toml::to_string_pretty(&Config::default())?)?;
    Ok(true)
}

/// Shared secret for the TCP listener (the guest overlay must present it). Created 0600 on first use.
pub fn load_or_create_token(p: &Paths) -> Result<String> {
    use std::os::unix::fs::PermissionsExt;
    if let Ok(t) = std::fs::read_to_string(&p.token) {
        let t = t.trim().to_string();
        if t.len() >= 32 { return Ok(t); }
    }
    let mut buf = [0u8; 24];
    let mut f = std::fs::File::open("/dev/urandom")?;
    std::io::Read::read_exact(&mut f, &mut buf)?;
    let tok: String = buf.iter().map(|b| format!("{b:02x}")).collect();
    std::fs::write(&p.token, format!("{tok}\n"))?;
    std::fs::set_permissions(&p.token, std::fs::Permissions::from_mode(0o600))?;
    Ok(tok)
}
