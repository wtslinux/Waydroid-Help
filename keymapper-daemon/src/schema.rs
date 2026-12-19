//! Unified per-app profile schema (one TOML file per Android package).
//!
//! Coordinates are in the profile's reference resolution (`meta.ref_width` x `meta.ref_height`) and are scaled
//! to the real display at runtime, so one profile works at any window size / aspect ratio.

use serde::{Deserialize, Serialize};

pub const SCHEMA_VERSION: u32 = 1;

#[derive(Serialize, Deserialize, Clone, Copy, Debug, Default, PartialEq)]
pub struct Point {
    pub x: f32,
    pub y: f32,
}

fn t() -> bool { true }
fn f() -> bool { false }
fn one() -> f32 { 1.0 }
fn half() -> f32 { 0.5 }

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Meta {
    pub package: String,
    #[serde(default)]
    pub name: String,
    #[serde(default = "default_ref_w")]
    pub ref_width: u32,
    #[serde(default = "default_ref_h")]
    pub ref_height: u32,
    /// "stretch" scales x and y independently; "fit" keeps the aspect ratio (letterboxed, centred).
    #[serde(default = "default_scale_mode")]
    pub scale_mode: String,
    #[serde(default = "default_schema")]
    pub schema: u32,
    /// Incremented by the daemon on every save.
    #[serde(default)]
    pub revision: u32,
}
fn default_ref_w() -> u32 { 1920 }
fn default_ref_h() -> u32 { 1080 }
fn default_scale_mode() -> String { "stretch".into() }
fn default_schema() -> u32 { SCHEMA_VERSION }

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Settings {
    /// Host key that turns the keymap on/off (grabs/releases the physical keyboard and mouse).
    #[serde(default = "d_toggle")]
    pub toggle_key: String,
    /// Instant global abort: releases every touch, stops macros, turns the keymap off.
    #[serde(default = "d_panic")]
    pub panic_key: String,
    /// Show/hide the HUD overlay.
    #[serde(default = "d_overlay_key")]
    pub overlay_key: String,
    #[serde(default = "d_opacity")]
    pub overlay_opacity: f32,
    #[serde(default = "d_font")]
    pub label_font_size: u32,
    #[serde(default = "d_color")]
    pub label_color: String,
    #[serde(default = "t")]
    pub snap_to_grid: bool,
    #[serde(default = "d_grid")]
    pub grid_px: u32,
    #[serde(default = "f")]
    pub lock_layout: bool,
    /// Mouse speed multiplier applied on top of per-control sensitivity.
    #[serde(default = "one")]
    pub mouse_sensitivity: f32,
}
fn d_toggle() -> String { "KEY_F10".into() }
fn d_panic() -> String { "KEY_F12".into() }
fn d_overlay_key() -> String { "KEY_F9".into() }
fn d_opacity() -> f32 { 0.7 }
fn d_font() -> u32 { 14 }
fn d_color() -> String { "#FFFFFF".into() }
fn d_grid() -> u32 { 10 }
impl Default for Settings {
    fn default() -> Self {
        Settings {
            toggle_key: d_toggle(), panic_key: d_panic(), overlay_key: d_overlay_key(), overlay_opacity: d_opacity(),
            label_font_size: d_font(), label_color: d_color(), snap_to_grid: true, grid_px: d_grid(),
            lock_layout: false, mouse_sensitivity: 1.0,
        }
    }
}

/// Fields shared by every control.
#[derive(Serialize, Deserialize, Clone, Debug, Default)]
pub struct Common {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub label: String,
    #[serde(default = "t")]
    pub enabled: bool,
    /// Per-control HUD opacity override (0..1).
    #[serde(default)]
    pub opacity: Option<f32>,
    /// Conditional trigger: only active in this mode. "aim" / "!aim" / "always".
    #[serde(default)]
    pub when: Option<String>,
    /// HUD marker size in reference px (set by the overlay editor's resize handle).
    #[serde(default)]
    pub hud_size: Option<f32>,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Joystick {
    #[serde(flatten)] pub c: Common,
    pub center: Point,
    #[serde(default = "d_radius")] pub radius: f32,
    pub up: String, pub down: String, pub left: String, pub right: String,
    /// "static": touch always starts at `center`. "dynamic": starts at `center` but re-anchors after release.
    #[serde(default = "d_static")] pub mode: String,
    /// Fraction of the radius below which the stick is treated as centred.
    #[serde(default = "d_dead")] pub dead_zone: f32,
    #[serde(default = "one")] pub sens_x: f32,
    #[serde(default = "one")] pub sens_y: f32,
    /// Hold to walk (scales the deflection by `walk_factor`).
    #[serde(default)] pub walk_key: Option<String>,
    #[serde(default = "half")] pub walk_factor: f32,
    /// Hold to sprint (full deflection regardless of sensitivity).
    #[serde(default)] pub sprint_key: Option<String>,
    /// 0 = instant, 0.9 = very smooth. Applies to diagonal and release transitions.
    #[serde(default = "d_smooth")] pub smoothing: f32,
    /// How long the stick stays deflected after every key is released.
    #[serde(default)] pub release_ms: u32,
}
fn d_radius() -> f32 { 160.0 }
fn d_static() -> String { "static".into() }
fn d_dead() -> f32 { 0.05 }
fn d_smooth() -> f32 { 0.25 }

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Aim {
    #[serde(flatten)] pub c: Common,
    #[serde(default = "d_aim_key")] pub toggle_key: String,
    /// Where the camera-drag touch starts (and returns to on edge reset).
    pub center: Point,
    #[serde(default = "one")] pub sens_x: f32,
    #[serde(default = "one")] pub sens_y: f32,
    /// Acceleration curve exponent: 1.0 linear, >1 faster for fast flicks.
    #[serde(default = "one")] pub accel: f32,
    #[serde(default = "f")] pub invert_x: bool,
    #[serde(default = "f")] pub invert_y: bool,
    /// Distance from `center` (reference px) at which the touch is lifted and re-placed (anti-drift).
    #[serde(default = "d_edge")] pub edge_reset_px: f32,
    /// Id of a MouseButton control that fires while aiming.
    #[serde(default)] pub fire_sync: Option<String>,
    /// Hold to look around with a separate, slower sensitivity without moving the aim.
    #[serde(default)] pub freelook_key: Option<String>,
    #[serde(default = "half")] pub freelook_sens: f32,
    /// Release the mouse (keymap stays on) while aim is toggled off.
    #[serde(default = "t")] pub release_cursor_when_off: bool,
}
fn d_aim_key() -> String { "KEY_F1".into() }
fn d_edge() -> f32 { 220.0 }

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct MouseButton {
    #[serde(flatten)] pub c: Common,
    /// "left" or "right"
    pub button: String,
    pub at: Point,
    /// "tap" or "hold"
    #[serde(default = "d_tap")] pub mode: String,
    /// Autorepeat rate while held (0 = off).
    #[serde(default)] pub repeat_hz: f32,
    #[serde(default = "d_press")] pub press_ms: u32,
    /// Only active while aim mode is on (typical fire/ADS pairing).
    #[serde(default = "f")] pub aim_only: bool,
}
fn d_tap() -> String { "tap".into() }
fn d_press() -> u32 { 40 }

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Tap {
    #[serde(flatten)] pub c: Common,
    pub key: String,
    pub at: Point,
    #[serde(default = "d_press")] pub press_ms: u32,
    #[serde(default)] pub delay_ms: u32,
    /// Random offset radius in reference px, to avoid hitting the exact same pixel.
    #[serde(default)] pub jitter_px: f32,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct DoubleTap {
    #[serde(flatten)] pub c: Common,
    pub key: String,
    pub at: Point,
    #[serde(default = "d_interval")] pub interval_ms: u32,
    #[serde(default = "d_press")] pub hold_ms: u32,
}
fn d_interval() -> u32 { 80 }

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct LongPress {
    #[serde(flatten)] pub c: Common,
    pub key: String,
    pub at: Point,
    /// Touch stays down at least this long after the key is pressed (momentary mode).
    #[serde(default = "d_hold")] pub hold_ms: u32,
    /// Toggle mode: first press holds the touch down, second press releases it.
    #[serde(default = "f")] pub toggle: bool,
}
fn d_hold() -> u32 { 600 }

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Swipe {
    #[serde(flatten)] pub c: Common,
    pub key: String,
    /// Path of at least two points (multi-point paths are followed in order).
    #[serde(default)] pub points: Vec<Point>,
    /// Alternative to `points`: start at `points[0]` and move by this vector.
    #[serde(default)] pub vector: Option<Point>,
    #[serde(default = "d_swipe_ms")] pub duration_ms: u32,
    /// "linear" | "ease_in" | "ease_out" | "ease_in_out"
    #[serde(default = "d_linear")] pub easing: String,
    /// Extra offset applied to the end of the path (recoil/drag compensation).
    #[serde(default)] pub drag_offset: Option<Point>,
}
fn d_swipe_ms() -> u32 { 250 }
fn d_linear() -> String { "linear".into() }

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct TouchPoint {
    pub at: Point,
    #[serde(default)] pub delay_ms: u32,
    #[serde(default = "d_press")] pub hold_ms: u32,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct MultiTouch {
    #[serde(flatten)] pub c: Common,
    pub key: String,
    pub touches: Vec<TouchPoint>,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Pinch {
    #[serde(flatten)] pub c: Common,
    pub center: Point,
    /// Reference-pixel distance between the two fingers at the start / end of a zoom-in.
    #[serde(default = "d_pinch_a")] pub start_dist: f32,
    #[serde(default = "d_pinch_b")] pub end_dist: f32,
    #[serde(default = "d_pinch_ms")] pub duration_ms: u32,
    #[serde(default)] pub zoom_in_key: Option<String>,
    #[serde(default)] pub zoom_out_key: Option<String>,
    /// Use the mouse wheel (up = zoom in, down = zoom out).
    #[serde(default = "f")] pub wheel: bool,
    #[serde(default = "one")] pub speed: f32,
}
fn d_pinch_a() -> f32 { 120.0 }
fn d_pinch_b() -> f32 { 420.0 }
fn d_pinch_ms() -> u32 { 220 }

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct SkillWheel {
    #[serde(flatten)] pub c: Common,
    pub key: String,
    pub center: Point,
    pub radius: f32,
    /// Quick-cast: tap the key to cast toward the cursor direction; false = hold to aim, release to cast.
    #[serde(default = "t")] pub quick_cast: bool,
    /// Aim with the (frozen-cursor) relative mouse movement instead of a fixed direction.
    #[serde(default = "t")] pub aim_with_mouse: bool,
    #[serde(default)] pub cancel_key: Option<String>,
    /// Touch point released onto when casting is cancelled (outside the wheel).
    #[serde(default)] pub cancel_zone: Option<Point>,
    #[serde(default = "d_dead")] pub dead_zone: f32,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct ScrollMap {
    #[serde(flatten)] pub c: Common,
    pub at: Point,
    #[serde(default)] pub up_key: Option<String>,
    #[serde(default)] pub down_key: Option<String>,
    #[serde(default)] pub left_key: Option<String>,
    #[serde(default)] pub right_key: Option<String>,
    /// Map the mouse wheel to vertical scrolling.
    #[serde(default = "f")] pub wheel: bool,
    #[serde(default = "d_scroll")] pub speed_px_s: f32,
    /// 0..1: how long the content keeps drifting after input stops.
    #[serde(default)] pub inertia: f32,
}
fn d_scroll() -> f32 { 900.0 }

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Combo {
    #[serde(flatten)] pub c: Common,
    /// Chord such as "Ctrl+Alt+KEY_Q" or ["KEY_Q","KEY_E"] written as "KEY_Q+KEY_E".
    pub chord: String,
    /// Id of a control or macro to trigger.
    pub run: String,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct SystemAction {
    #[serde(flatten)] pub c: Common,
    pub key: String,
    /// back | home | recents | screenshot | volume_up | volume_down | adb:<args after "shell">
    pub action: String,
}

/// Reserved: Waydroid cannot be given fake accelerometer data without root-level changes, so this control is kept
/// in the schema and forwarded over IPC (the overlay shows it) but the daemon does not inject it yet.
#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Tilt {
    #[serde(flatten)] pub c: Common,
    pub left: String, pub right: String, pub forward: String, pub back: String,
    #[serde(default = "d_angle")] pub max_angle: f32,
}
fn d_angle() -> f32 { 30.0 }

#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Control {
    Joystick(Joystick),
    Aim(Aim),
    MouseButton(MouseButton),
    Tap(Tap),
    DoubleTap(DoubleTap),
    LongPress(LongPress),
    Swipe(Swipe),
    MultiTouch(MultiTouch),
    Pinch(Pinch),
    SkillWheel(SkillWheel),
    Scroll(ScrollMap),
    Combo(Combo),
    System(SystemAction),
    Tilt(Tilt),
}

impl Control {
    pub fn common(&self) -> &Common {
        match self {
            Control::Joystick(v) => &v.c, Control::Aim(v) => &v.c, Control::MouseButton(v) => &v.c,
            Control::Tap(v) => &v.c, Control::DoubleTap(v) => &v.c, Control::LongPress(v) => &v.c,
            Control::Swipe(v) => &v.c, Control::MultiTouch(v) => &v.c, Control::Pinch(v) => &v.c,
            Control::SkillWheel(v) => &v.c, Control::Scroll(v) => &v.c, Control::Combo(v) => &v.c,
            Control::System(v) => &v.c, Control::Tilt(v) => &v.c,
        }
    }
}

/// One step of a macro. Host-input steps are replayed through the same engine as real input, so controls react.
#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum Step {
    /// state: "down" | "up" | "tap"
    Key { key: String, #[serde(default = "d_tap_state")] state: String },
    /// button: "left" | "right"; state: "down" | "up" | "tap"
    Mouse { button: String, #[serde(default = "d_tap_state")] state: String },
    MouseMove { dx: i32, dy: i32 },
    Wheel { amount: i32 },
    /// Direct touch (reference px), slot 4..9 are reserved for macros.
    TouchDown { slot: u8, at: Point },
    TouchMove { slot: u8, at: Point },
    TouchUp { slot: u8 },
    Click { at: Point, #[serde(default = "d_press")] hold_ms: u32 },
    Wait { ms: u32 },
    /// Trigger a control by id.
    Run { id: String },
}
fn d_tap_state() -> String { "tap".into() }

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct MacroStep {
    /// Pause before this step runs (ms, before speed scaling).
    #[serde(default)] pub delay_ms: u32,
    #[serde(flatten)] pub step: Step,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Macro {
    pub id: String,
    #[serde(default)] pub name: String,
    #[serde(default)] pub trigger_key: Option<String>,
    /// 1 = once; N = repeat N times; 0 = until stopped.
    #[serde(default = "d_loops")] pub loop_count: u32,
    /// Playback speed multiplier, 0.5 .. 5.0.
    #[serde(default = "one")] pub speed: f32,
    /// +/- random milliseconds added to every delay.
    #[serde(default)] pub jitter_ms: u32,
    /// "once" (run to the end), "hold_to_loop" (loops while the trigger key is held), "toggle" (press to start/stop).
    #[serde(default = "d_macro_mode")] pub mode: String,
    #[serde(default)] pub steps: Vec<MacroStep>,
}
fn d_loops() -> u32 { 1 }
fn d_macro_mode() -> String { "once".into() }

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Profile {
    pub meta: Meta,
    #[serde(default)] pub settings: Settings,
    #[serde(default)] pub controls: Vec<Control>,
    #[serde(default)] pub macros: Vec<Macro>,
}

impl Profile {
    pub fn new(package: &str) -> Profile {
        Profile {
            meta: Meta {
                package: package.into(), name: package.into(), ref_width: 1920, ref_height: 1080,
                scale_mode: default_scale_mode(), schema: SCHEMA_VERSION, revision: 0,
            },
            settings: Settings::default(), controls: vec![], macros: vec![],
        }
    }

    /// Structural validation; returns every problem found.
    pub fn validate(&self) -> Vec<String> {
        let mut errs = vec![];
        if !crate::store::valid_package(&self.meta.package) { errs.push(format!("invalid package name '{}'", self.meta.package)); }
        if self.meta.ref_width == 0 || self.meta.ref_height == 0 { errs.push("ref_width/ref_height must be > 0".into()); }
        let mut seen = std::collections::HashSet::new();
        for (i, c) in self.controls.iter().enumerate() {
            let id = &c.common().id;
            if id.is_empty() { errs.push(format!("controls[{i}]: missing id")); }
            else if !seen.insert(id.clone()) { errs.push(format!("duplicate id '{id}'")); }
            match c {
                Control::Swipe(s) if s.points.is_empty() => errs.push(format!("{id}: swipe needs points")),
                Control::Swipe(s) if s.points.len() < 2 && s.vector.is_none() => errs.push(format!("{id}: swipe needs 2+ points or a vector")),
                Control::Joystick(j) if j.radius <= 0.0 => errs.push(format!("{id}: radius must be > 0")),
                Control::SkillWheel(w) if w.radius <= 0.0 => errs.push(format!("{id}: radius must be > 0")),
                _ => {}
            }
        }
        for m in &self.macros {
            if m.id.is_empty() { errs.push("macro without id".into()); }
            if !(0.1..=10.0).contains(&m.speed) { errs.push(format!("macro {}: speed out of range", m.id)); }
            if !matches!(m.mode.as_str(), "once" | "hold_to_loop" | "toggle") { errs.push(format!("macro {}: bad mode", m.id)); }
        }
        errs
    }
}
