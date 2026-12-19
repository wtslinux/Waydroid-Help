//! Tracks the focused Android package (and display size) through adb.

use crate::config::Config;
use crate::state::{Cmd, Msg};
use std::process::{Command, Stdio};
use std::sync::mpsc::Sender;
use std::time::Duration;

fn adb(serial: &str, args: &[&str]) -> Option<String> {
    let out = Command::new("timeout").args(["6", "adb", "-s", serial, "shell"]).args(args)
        .stdin(Stdio::null()).stderr(Stdio::null()).output().ok()?;
    if !out.status.success() { return None; }
    Some(String::from_utf8_lossy(&out.stdout).replace('\r', ""))
}

pub fn adb_connect(serial: &str) {
    let _ = Command::new("timeout").args(["6", "adb", "connect", serial]).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).status();
}

pub fn display_size(cfg: &Config) -> Option<(i32, i32)> {
    if let Some((w, h)) = cfg.display.split_once('x') {
        if let (Ok(w), Ok(h)) = (w.trim().parse(), h.trim().parse()) { return Some((w, h)); }
    }
    let txt = adb(&cfg.adb_serial, &["wm", "size"])?;
    // "Physical size: 1920x1080" and optionally "Override size: WxH" (the override wins)
    let mut best = None;
    for line in txt.lines() {
        if let Some(v) = line.split(':').nth(1) {
            if let Some((w, h)) = v.trim().split_once('x') {
                if let (Ok(w), Ok(h)) = (w.parse::<i32>(), h.parse::<i32>()) { best = Some((w, h)); }
            }
        }
    }
    best
}

pub fn parse_focus(dump: &str) -> Option<String> {
    for line in dump.lines() {
        if !(line.contains("mCurrentFocus") || line.contains("mFocusedApp")) { continue; }
        if let Some(i) = line.find(" u0 ") {
            let rest = &line[i + 4..];
            let pkg: String = rest.chars().take_while(|c| c.is_ascii_alphanumeric() || *c == '.' || *c == '_').collect();
            if pkg.contains('.') && crate::store::valid_package(&pkg) { return Some(pkg); }
        }
    }
    None
}

pub fn start(cfg: Config, tx: Sender<Msg>) {
    std::thread::spawn(move || {
        let mut last = String::new();
        loop {
            if let Some(dump) = adb(&cfg.adb_serial, &["dumpsys window | grep -E 'mCurrentFocus|mFocusedApp'"]) {
                if let Some(pkg) = parse_focus(&dump) {
                    if pkg != last && !pkg.starts_with("com.android.systemui") {
                        last = pkg.clone();
                        if tx.send(Msg::Cmd(Cmd::Focus(pkg))).is_err() { return; }
                    }
                }
            }
            std::thread::sleep(Duration::from_millis(cfg.focus_poll_ms.max(300)));
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn parses_window_dump() {
        let d = "  mCurrentFocus=Window{4f3a u0 com.example.game/com.example.game.Main}\n  mFocusedApp=ActivityRecord{1 u0 com.example.game/.Main t5}";
        assert_eq!(parse_focus(d).as_deref(), Some("com.example.game"));
        assert_eq!(parse_focus("mCurrentFocus=null"), None);
    }
}
