//! Key-name parsing: "KEY_W", "W", "Ctrl+Alt+KEY_Q", "BTN_LEFT", "WHEEL_UP".

use evdev::KeyCode;
use std::collections::HashMap;
use std::sync::OnceLock;

pub const WHEEL_UP: u32 = 0x10000;
pub const WHEEL_DOWN: u32 = 0x10001;

pub const MOD_CTRL: u8 = 1;
pub const MOD_ALT: u8 = 2;
pub const MOD_SHIFT: u8 = 4;
pub const MOD_META: u8 = 8;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Chord {
    pub mods: u8,
    pub code: u32,
}

fn table() -> &'static HashMap<String, u32> {
    static T: OnceLock<HashMap<String, u32>> = OnceLock::new();
    T.get_or_init(|| {
        let mut m = HashMap::new();
        for c in 1u16..0x2ff {
            let name = format!("{:?}", KeyCode::new(c));
            if name.starts_with("KEY_") || name.starts_with("BTN_") {
                m.insert(name.to_ascii_uppercase(), c as u32);
            }
        }
        m.insert("WHEEL_UP".into(), WHEEL_UP);
        m.insert("WHEEL_DOWN".into(), WHEEL_DOWN);
        m
    })
}

fn modifier_bit(name: &str) -> Option<u8> {
    match name {
        "CTRL" | "CONTROL" => Some(MOD_CTRL), "ALT" => Some(MOD_ALT), "SHIFT" => Some(MOD_SHIFT),
        "META" | "SUPER" | "WIN" => Some(MOD_META), _ => None,
    }
}

pub fn code_for(name: &str) -> Option<u32> {
    let up = name.trim().to_ascii_uppercase();
    let t = table();
    if let Some(c) = t.get(&up) { return Some(*c); }
    if let Some(c) = t.get(&format!("KEY_{up}")) { return Some(*c); }
    // friendly aliases
    let alias = match up.as_str() {
        "ESC" => "KEY_ESC", "SPACE" => "KEY_SPACE", "ENTER" | "RETURN" => "KEY_ENTER", "TAB" => "KEY_TAB",
        "UP" => "KEY_UP", "DOWN" => "KEY_DOWN", "LEFT" => "KEY_LEFT", "RIGHT" => "KEY_RIGHT",
        "LSHIFT" => "KEY_LEFTSHIFT", "RSHIFT" => "KEY_RIGHTSHIFT", "LCTRL" => "KEY_LEFTCTRL", "RCTRL" => "KEY_RIGHTCTRL",
        "LALT" => "KEY_LEFTALT", "RALT" => "KEY_RIGHTALT", "MOUSE1" | "LEFTCLICK" => "BTN_LEFT",
        "MOUSE2" | "RIGHTCLICK" => "BTN_RIGHT", "MOUSE3" | "MIDDLECLICK" => "BTN_MIDDLE", _ => "",
    };
    if !alias.is_empty() { return t.get(alias).copied(); }
    None
}

/// Parses "Ctrl+Shift+KEY_Q" (modifiers are optional, every `+`-separated part that is a modifier name sets a bit).
pub fn parse_chord(s: &str) -> Option<Chord> {
    let mut mods = 0u8;
    let mut code: Option<u32> = None;
    for part in s.split('+') {
        let p = part.trim();
        if p.is_empty() { return None; }
        if let Some(b) = modifier_bit(&p.to_ascii_uppercase()) { mods |= b; continue; }
        if code.is_some() { return None; }   // exactly one non-modifier key (use Combo for multi-key chords)
        code = Some(code_for(p)?);
    }
    code.map(|c| Chord { mods, code: c })
}

pub fn modifier_of_code(code: u32) -> u8 {
    match code {
        29 | 97 => MOD_CTRL, 56 | 100 => MOD_ALT, 42 | 54 => MOD_SHIFT, 125 | 126 => MOD_META, _ => 0,
    }
}

pub fn name_for(code: u32) -> String {
    if code == WHEEL_UP { return "WHEEL_UP".into(); }
    if code == WHEEL_DOWN { return "WHEEL_DOWN".into(); }
    format!("{:?}", KeyCode::new(code as u16))
}

pub fn is_mouse_button(code: u32) -> bool { (0x110..0x120).contains(&code) }
