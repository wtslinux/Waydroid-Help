//! The mapping engine: host events in, touch events out. Single thread, owns all runtime state.

use crate::config::{Config, Paths};
use crate::input::HostEvent;
use crate::keys::{self, Chord};
use crate::schema::*;
use crate::state::*;
use crate::store;
use crate::touch::Touch;
use serde_json::json;
use std::collections::{HashMap, HashSet};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::Receiver;
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime};

const TICK: Duration = Duration::from_millis(4);
const SLOT_JOY: usize = 0;
const SLOT_AIM: usize = 1;
const DYN_SLOTS: std::ops::RangeInclusive<usize> = 2..=4;
const SLOT_TOGGLE: usize = 5;
const MACRO_SLOT_BASE: usize = 6;   // 6..=8
const SLOT_SCROLL: usize = 9;

#[derive(Clone, Debug)]
enum Act {
    Down(usize, i32, i32),
    Move(usize, i32, i32),
    Up(usize),
    Free(usize),
    MacroNext(u64),
    Key(u32, i32),
}

struct Timed { at: Instant, seq: u64, act: Act }

#[derive(Default)]
struct JoyState { dirs: [bool; 4], walk: bool, sprint: bool, cur: (f32, f32), touching: bool, idle_since: Option<Instant> }

#[derive(Default)]
struct AimState { pos: (f32, f32), touching: bool, freelook: bool }

#[derive(Default)]
struct ScrollState { dirs: [bool; 4], pos: (f32, f32), vel: (f32, f32), touching: bool }

struct SkillState { slot: usize, id: String }

struct MacroRun {
    run_id: u64, mac: Macro, step: usize, loops: u32, hold_key: Option<u32>, held_keys: HashSet<u32>, held_slots: HashSet<usize>,
}

struct Recording { name: String, last: Instant, steps: Vec<MacroStep>, pend: (i32, i32), pend_at: Instant }

pub struct Engine {
    paths: Arc<Paths>,
    cfg: Config,
    status: SharedStatus,
    bus: Bus,
    grab: Arc<AtomicBool>,
    touch: Box<dyn Touch>,
    disp: (i32, i32),
    prof: Option<Arc<Profile>>,
    chords: HashMap<String, Option<Chord>>,
    enabled: bool,
    aim_on: bool,
    mods: u8,
    down: HashSet<u32>,
    busy: [bool; crate::touch::MAX_SLOTS],
    sched: Vec<Timed>,
    seq: u64,
    rng: u64,
    joy: JoyState,
    aim: AimState,
    scroll: ScrollState,
    skills: HashMap<u32, SkillState>,
    longpress_on: HashSet<String>,
    repeaters: HashMap<String, (Instant, Point, f32, u32)>,
    vcursor: (f32, f32),
    macro_run: Option<MacroRun>,
    macro_ids: u64,
    recording: Option<Recording>,
    lat: Vec<u64>,
    events: u64,
    last_tick: Instant,
}

impl Engine {
    pub fn new(paths: Arc<Paths>, cfg: Config, status: SharedStatus, bus: Bus, grab: Arc<AtomicBool>, touch: Box<dyn Touch>, disp: (i32, i32)) -> Self {
        let seed = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map(|d| d.as_nanos() as u64).unwrap_or(88172645463325252) | 1;
        Engine {
            paths, cfg, status, bus, grab, touch, disp, prof: None, chords: HashMap::new(), enabled: false, aim_on: false, mods: 0,
            down: HashSet::new(), busy: [false; crate::touch::MAX_SLOTS], sched: vec![], seq: 0, rng: seed, joy: JoyState::default(),
            aim: AimState::default(), scroll: ScrollState::default(), skills: HashMap::new(), longpress_on: HashSet::new(),
            repeaters: HashMap::new(), vcursor: (0.0, 0.0), macro_run: None, macro_ids: 0, recording: None, lat: vec![], events: 0,
            last_tick: Instant::now(),
        }
    }

    // ---------------------------------------------------------------- main loop
    pub fn run(mut self, rx: Receiver<Msg>) {
        self.publish_status();
        loop {
            match rx.recv_timeout(TICK) {
                Ok(Msg::Host(ev)) => self.on_host(ev, false),
                Ok(Msg::Cmd(Cmd::Shutdown)) => { self.panic("shutdown"); return; }
                Ok(Msg::Cmd(c)) => self.on_cmd(c),
                Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {}
                Err(_) => { self.panic("channel closed"); return; }
            }
            // drain a bounded burst so a flood of mouse events cannot starve timers
            for _ in 0..256 {
                match rx.try_recv() {
                    Ok(Msg::Host(ev)) => self.on_host(ev, false),
                    Ok(Msg::Cmd(Cmd::Shutdown)) => { self.panic("shutdown"); return; }
                    Ok(Msg::Cmd(c)) => self.on_cmd(c),
                    Err(_) => break,
                }
            }
            self.tick(Instant::now());
        }
    }

    fn err(&mut self, m: &str) {
        eprintln!("[engine] {m}");
        if let Ok(mut s) = self.status.lock() { s.last_error = m.to_string(); }
        self.bus.publish(json!({"event":"error","message":m}));
    }

    fn publish_status(&mut self) {
        let (avg, p95, max, n) = {
            let mut v = self.lat.clone();
            v.sort_unstable();
            let n = v.len();
            if n == 0 { (0, 0, 0, 0) } else { (v.iter().sum::<u64>() / n as u64, v[(n * 95 / 100).min(n - 1)], v[n - 1], n) }
        };
        let snapshot = {
            let mut s = self.status.lock().unwrap();
            s.enabled = self.enabled;
            s.aim_on = self.aim_on;
            s.profile_loaded = self.prof.is_some();
            s.profile_revision = self.prof.as_ref().map(|p| p.meta.revision).unwrap_or(0);
            s.backend = self.touch.name().to_string();
            s.display = self.disp;
            s.recording = self.recording.as_ref().map(|r| r.name.clone());
            s.macro_running = self.macro_run.as_ref().map(|m| m.mac.id.clone());
            s.latency = Latency { samples: n, avg_us: avg, p95_us: p95, max_us: max };
            s.events = self.events;
            s.clone()
        };
        self.bus.publish(json!({"event":"status","status":snapshot}));
    }

    // ---------------------------------------------------------------- commands
    fn on_cmd(&mut self, c: Cmd) {
        match c {
            Cmd::Focus(pkg) => self.set_package(&pkg),
            Cmd::SetActive(pkg) => self.set_package(&pkg),
            Cmd::Enable(on) => self.set_enabled(on),
            Cmd::ReloadProfile(pkg) => {
                let cur = self.status.lock().unwrap().package.clone();
                if pkg.as_deref().map(|p| p == cur).unwrap_or(true) { self.set_package(&cur); }
            }
            Cmd::MacroStart(id, reply) => { let _ = reply.send(self.macro_start(&id, None).map(|_| json!({"started": id})).map_err(|e| e.to_string())); }
            Cmd::MacroStop => self.macro_stop(),
            Cmd::RecordStart(name, reply) => {
                let r = if self.prof.is_none() { Err("no profile loaded".to_string()) } else if self.recording.is_some() { Err("already recording".to_string()) } else {
                    let now = Instant::now();
                    self.recording = Some(Recording { name: name.clone(), last: now, steps: vec![], pend: (0, 0), pend_at: now });
                    Ok(json!({"recording": name}))
                };
                let _ = reply.send(r);
                self.publish_status();
            }
            Cmd::RecordStop(reply) => { let _ = reply.send(self.record_stop().map_err(|e| e.to_string())); self.publish_status(); }
            Cmd::Panic => self.panic("panic requested"),
            Cmd::OverlayVisible(v) => { if let Ok(mut s) = self.status.lock() { s.overlay_visible = v; } self.bus.publish(json!({"event":"overlay","visible":v})); }
            Cmd::OverlayMode(m) => { if let Ok(mut s) = self.status.lock() { s.overlay_mode = m.clone(); } self.bus.publish(json!({"event":"overlay_mode","mode":m})); }
            Cmd::Shutdown => {}
        }
    }

    fn set_package(&mut self, pkg: &str) {
        self.release_everything();
        self.chords.clear();
        {
            let mut s = self.status.lock().unwrap();
            s.package = pkg.to_string();
        }
        let load = if pkg.is_empty() { Err(anyhow::anyhow!("no package")) } else { store::load(&self.paths, pkg) };
        match load {
            Ok(p) => { self.prof = Some(Arc::new(p)); self.status.lock().unwrap().last_error.clear(); }
            Err(e) => {
                let fb = self.cfg.fallback_profile.clone();
                match if fb.is_empty() { Err(e) } else { store::load(&self.paths, &fb) } {
                    Ok(p) => self.prof = Some(Arc::new(p)),
                    Err(e) => { self.prof = None; if !pkg.is_empty() && self.paths.profiles.join(format!("{pkg}.toml")).exists() { self.err(&format!("profile for {pkg} is invalid: {e}")); } }
                }
            }
        }
        if self.prof.is_none() && self.enabled { self.set_enabled(false); }
        self.bus.publish(json!({"event":"profile","package":pkg,"loaded":self.prof.is_some()}));
        self.publish_status();
    }

    fn set_enabled(&mut self, on: bool) {
        if on && self.prof.is_none() { self.err("no profile for the focused app; keymap not enabled"); return; }
        if on == self.enabled { return; }
        if !on { self.release_everything(); }
        self.enabled = on;
        self.grab.store(on, Ordering::Relaxed);
        self.bus.publish(json!({"event":"enabled","enabled":on}));
        self.publish_status();
    }

    /// Lift every finger, stop macros, clear timers. Used by panic, profile switches and disabling.
    fn release_everything(&mut self) {
        self.sched.clear();
        self.macro_stop();
        let _ = self.touch.all_up();
        self.busy = [false; crate::touch::MAX_SLOTS];
        self.joy = JoyState::default();
        self.aim = AimState::default();
        self.scroll = ScrollState::default();
        self.skills.clear();
        self.longpress_on.clear();
        self.repeaters.clear();
        self.aim_on = false;
        self.down.clear();
        self.recording = None;
    }

    fn panic(&mut self, why: &str) {
        self.release_everything();
        self.enabled = false;
        self.grab.store(false, Ordering::Relaxed);
        self.bus.publish(json!({"event":"panic","reason":why}));
        self.publish_status();
    }

    // ---------------------------------------------------------------- helpers
    fn rnd(&mut self) -> f32 {
        self.rng ^= self.rng << 13; self.rng ^= self.rng >> 7; self.rng ^= self.rng << 17;
        (self.rng >> 11) as f32 / (1u64 << 53) as f32
    }

    fn chord(&mut self, s: &str) -> Option<Chord> {
        if let Some(c) = self.chords.get(s) { return *c; }
        let c = keys::parse_chord(s);
        self.chords.insert(s.to_string(), c);
        c
    }

    fn key_is(&mut self, name: &str, code: u32) -> bool {
        match self.chord(name) { Some(c) => c.code == code && (c.mods & !self.mods) == 0, None => false }
    }

    fn scale(&self) -> (f32, f32, f32, f32) {
        let p = self.prof.as_ref();
        let (rw, rh, fit) = p.map(|p| (p.meta.ref_width as f32, p.meta.ref_height as f32, p.meta.scale_mode == "fit")).unwrap_or((1920.0, 1080.0, false));
        let (dw, dh) = (self.disp.0 as f32, self.disp.1 as f32);
        if fit {
            let s = (dw / rw).min(dh / rh);
            (s, s, (dw - rw * s) / 2.0, (dh - rh * s) / 2.0)
        } else { (dw / rw, dh / rh, 0.0, 0.0) }
    }

    fn px(&self, x: f32, y: f32) -> (i32, i32) {
        let (sx, sy, ox, oy) = self.scale();
        (((x * sx + ox).round() as i32).clamp(0, self.disp.0 - 1), ((y * sy + oy).round() as i32).clamp(0, self.disp.1 - 1))
    }

    fn alloc(&mut self) -> Option<usize> {
        for s in DYN_SLOTS { if !self.busy[s] { self.busy[s] = true; return Some(s); } }
        self.err("no free touch slot (too many simultaneous actions)");
        None
    }

    fn later(&mut self, ms: u32, act: Act) {
        self.seq += 1;
        let at = Instant::now() + Duration::from_millis(ms as u64);
        self.sched.push(Timed { at, seq: self.seq, act });
    }

    fn run_act(&mut self, act: Act) {
        let r = match act {
            Act::Down(s, x, y) => self.touch.down(s, x, y),
            Act::Move(s, x, y) => self.touch.mv(s, x, y),
            Act::Up(s) => self.touch.up(s),
            Act::Free(s) => { if s < self.busy.len() { self.busy[s] = false; } Ok(()) }
            Act::MacroNext(id) => { self.macro_step(id); Ok(()) }
            Act::Key(code, v) => { self.on_key(code, v, Instant::now(), SystemTime::now(), true); Ok(()) }
        };
        if let Err(e) = r { self.err(&format!("touch injection failed: {e}")); }
    }

    fn tick(&mut self, now: Instant) {
        let dt = now.duration_since(self.last_tick).as_secs_f32().min(0.1);
        self.last_tick = now;
        if !self.sched.is_empty() {
            self.sched.sort_by(|a, b| a.at.cmp(&b.at).then(a.seq.cmp(&b.seq)));
            let n = self.sched.iter().take_while(|t| t.at <= now).count();
            let due: Vec<Timed> = self.sched.drain(..n).collect();
            for t in due { self.run_act(t.act); }
        }
        if self.enabled && self.prof.is_some() {
            self.tick_joystick(now, dt);
            self.tick_scroll(dt);
            self.tick_repeaters(now);
        }
    }

    // ---------------------------------------------------------------- host events
    fn record_latency(&mut self, kernel_ts: SystemTime) {
        if let Ok(d) = SystemTime::now().duration_since(kernel_ts) {
            self.lat.push(d.as_micros().min(5_000_000) as u64);
            if self.lat.len() > 256 { self.lat.remove(0); }
        }
    }

    fn on_host(&mut self, ev: HostEvent, synthetic: bool) {
        self.events += 1;
        match ev {
            HostEvent::Key { code, value, at, kernel_ts } => self.on_key(code, value, at, kernel_ts, synthetic),
            HostEvent::Rel { dx, dy } => self.on_rel(dx, dy, synthetic),
            HostEvent::Wheel { amount } => self.on_wheel(amount, synthetic),
        }
        if self.events % 64 == 0 { self.publish_status(); }
    }

    fn on_key(&mut self, code: u32, value: i32, at: Instant, kernel_ts: SystemTime, synthetic: bool) {
        let m = keys::modifier_of_code(code);
        if m != 0 { if value == 1 { self.mods |= m; } else { self.mods &= !m; } }
        let Some(prof) = self.prof.clone() else {
            // no profile: still honour nothing but the default toggle so the user gets a clear error
            if !synthetic && value == 1 && self.key_is("KEY_F10", code) { self.set_enabled(true); }
            return;
        };
        let st = &prof.settings;
        if !synthetic && value == 1 {
            if self.enabled && self.key_is(&st.panic_key, code) { self.panic("panic key"); return; }
            if self.key_is(&st.toggle_key, code) { let on = !self.enabled; self.set_enabled(on); return; }
            if self.key_is(&st.overlay_key, code) {
                let v = { let s = self.status.lock().unwrap(); !s.overlay_visible };
                self.on_cmd(Cmd::OverlayVisible(v));
                return;
            }
        }
        if !self.enabled { return; }
        if value == 1 { self.down.insert(code); } else { self.down.remove(&code); }
        if !synthetic { self.record_key(code, value); }
        self.record_latency(kernel_ts);
        let _ = at;
        let aim_on = self.aim_on;
        for ctl in prof.controls.iter() {
            if !ctl.common().enabled { continue; }
            match ctl.common().when.as_deref() { Some("aim") if !aim_on => continue, Some("!aim") if aim_on => continue, _ => {} }
            self.control_key(&prof, ctl, code, value);
        }
        for mac in prof.macros.iter() {
            if let Some(k) = &mac.trigger_key {
                if self.key_is(k, code) {
                    if value == 1 {
                        let running = self.macro_run.as_ref().map(|r| r.mac.id == mac.id).unwrap_or(false);
                        if mac.mode == "toggle" && running { self.macro_stop(); }
                        else if let Err(e) = self.macro_start(&mac.id, Some(code)) { self.err(&e.to_string()); }
                    } else if mac.mode == "hold_to_loop" {
                        if self.macro_run.as_ref().map(|r| r.mac.id == mac.id).unwrap_or(false) { self.macro_stop(); }
                    }
                }
            }
        }
    }

    fn control_key(&mut self, prof: &Arc<Profile>, ctl: &Control, code: u32, value: i32) {
        let down = value == 1;
        match ctl {
            Control::Joystick(j) => {
                let names = [&j.up, &j.down, &j.left, &j.right];
                for (i, n) in names.iter().enumerate() { if self.key_is(n, code) { self.joy.dirs[i] = down; } }
                if let Some(w) = &j.walk_key { if self.key_is(w, code) { self.joy.walk = down; } }
                if let Some(w) = &j.sprint_key { if self.key_is(w, code) { self.joy.sprint = down; } }
            }
            Control::Aim(a) => {
                if down && self.key_is(&a.toggle_key, code) { self.set_aim(!self.aim_on, a); }
                if let Some(k) = &a.freelook_key { if self.key_is(k, code) { self.aim.freelook = down; } }
            }
            Control::MouseButton(mb) => {
                let want = if mb.button == "right" { 0x111 } else { 0x110 };
                if code == want && (!mb.aim_only || self.aim_on) { self.mouse_button(mb, down); }
            }
            Control::Tap(t) => if down && self.key_is(&t.key, code) {
                let (jx, jy) = self.jitter(t.jitter_px);
                self.do_tap(t.at, jx, jy, t.press_ms, t.delay_ms);
            },
            Control::DoubleTap(d) => if down && self.key_is(&d.key, code) {
                self.do_tap(d.at, 0.0, 0.0, d.hold_ms, 0);
                self.do_tap(d.at, 0.0, 0.0, d.hold_ms, d.hold_ms + d.interval_ms);
            },
            Control::LongPress(l) => if self.key_is(&l.key, code) { self.long_press(l, down); },
            Control::Swipe(s) => if down && self.key_is(&s.key, code) { self.do_swipe(s); },
            Control::MultiTouch(m) => if down && self.key_is(&m.key, code) {
                for t in m.touches.iter() { self.do_tap(t.at, 0.0, 0.0, t.hold_ms, t.delay_ms); }
            },
            Control::Pinch(p) => {
                if down {
                    if let Some(k) = &p.zoom_in_key { if self.key_is(k, code) { self.do_pinch(p, true); } }
                    if let Some(k) = &p.zoom_out_key { if self.key_is(k, code) { self.do_pinch(p, false); } }
                    if p.wheel && code == keys::WHEEL_UP { self.do_pinch(p, true); }
                    if p.wheel && code == keys::WHEEL_DOWN { self.do_pinch(p, false); }
                }
            }
            Control::SkillWheel(w) => {
                if self.key_is(&w.key, code) { self.skill_key(w, code, down); }
                if down { if let Some(c) = &w.cancel_key { if self.key_is(c, code) { self.skill_cancel(w); } } }
            }
            Control::Scroll(s) => {
                let names = [&s.up_key, &s.down_key, &s.left_key, &s.right_key];
                for (i, n) in names.iter().enumerate() { if let Some(n) = n { if self.key_is(n, code) { self.scroll.dirs[i] = down; } } }
            }
            Control::Combo(c) => if down { self.combo(prof, c, code); },
            Control::System(s) => if down && self.key_is(&s.key, code) { self.system(&s.action); },
            Control::Tilt(_) => {}
        }
    }

    fn jitter(&mut self, r: f32) -> (f32, f32) {
        if r <= 0.0 { return (0.0, 0.0); }
        let a = self.rnd() * std::f32::consts::TAU;
        let d = self.rnd().sqrt() * r;
        (a.cos() * d, a.sin() * d)
    }

    // ---------------------------------------------------------------- controls
    fn do_tap(&mut self, at: Point, jx: f32, jy: f32, press_ms: u32, delay_ms: u32) {
        let Some(slot) = self.alloc() else { return };
        let (x, y) = self.px(at.x + jx, at.y + jy);
        self.later(delay_ms, Act::Down(slot, x, y));
        self.later(delay_ms + press_ms.max(8), Act::Up(slot));
        self.later(delay_ms + press_ms.max(8) + 4, Act::Free(slot));
    }

    fn long_press(&mut self, l: &LongPress, down: bool) {
        let id = l.c.id.clone();
        let (x, y) = self.px(l.at.x, l.at.y);
        if l.toggle {
            if !down { return; }
            if self.longpress_on.remove(&id) {
                                let _ = self.touch.up(SLOT_TOGGLE); self.busy[SLOT_TOGGLE] = false;
            } else if !self.busy[SLOT_TOGGLE] {
                self.busy[SLOT_TOGGLE] = true; self.longpress_on.insert(id);
                let _ = self.touch.down(SLOT_TOGGLE, x, y);
            }
            return;
        }
        if down {
            if let Some(slot) = self.alloc() {
                let _ = self.touch.down(slot, x, y);
                self.repeaters.insert(format!("lp:{id}"), (Instant::now() + Duration::from_millis(l.hold_ms as u64), l.at, slot as f32, 0));
            }
        } else if let Some((until, _, slot, _)) = self.repeaters.remove(&format!("lp:{id}")) {
            let slot = slot as usize;
            let wait = until.saturating_duration_since(Instant::now()).as_millis() as u32;
            self.later(wait, Act::Up(slot));
            self.later(wait + 4, Act::Free(slot));
        }
    }

    fn ease(kind: &str, t: f32) -> f32 {
        match kind { "ease_in" => t * t, "ease_out" => 1.0 - (1.0 - t) * (1.0 - t), "ease_in_out" => if t < 0.5 { 2.0 * t * t } else { 1.0 - (-2.0 * t + 2.0).powi(2) / 2.0 }, _ => t }
    }

    fn path_point(path: &[(f32, f32)], t: f32) -> (f32, f32) {
        let total: f32 = path.windows(2).map(|w| ((w[1].0 - w[0].0).powi(2) + (w[1].1 - w[0].1).powi(2)).sqrt()).sum();
        if total <= 0.0 { return path[0]; }
        let mut want = total * t.clamp(0.0, 1.0);
        for w in path.windows(2) {
            let seg = ((w[1].0 - w[0].0).powi(2) + (w[1].1 - w[0].1).powi(2)).sqrt();
            if want <= seg || seg == 0.0 { let k = if seg == 0.0 { 0.0 } else { want / seg }; return (w[0].0 + (w[1].0 - w[0].0) * k, w[0].1 + (w[1].1 - w[0].1) * k); }
            want -= seg;
        }
        *path.last().unwrap()
    }

    fn do_swipe(&mut self, s: &Swipe) {
        let mut path: Vec<(f32, f32)> = s.points.iter().map(|p| (p.x, p.y)).collect();
        if path.len() == 1 { if let Some(v) = s.vector { path.push((path[0].0 + v.x, path[0].1 + v.y)); } }
        if path.len() < 2 { return; }
        if let Some(o) = s.drag_offset { let l = path.len() - 1; path[l].0 += o.x; path[l].1 += o.y; }
        let Some(slot) = self.alloc() else { return };
        let dur = s.duration_ms.max(16);
        let steps = (dur / 8).max(2);
        let (x0, y0) = self.px(path[0].0, path[0].1);
        self.later(0, Act::Down(slot, x0, y0));
        for i in 1..=steps {
            let t = Self::ease(&s.easing, i as f32 / steps as f32);
            let (x, y) = Self::path_point(&path, t);
            let (px, py) = self.px(x, y);
            self.later(i * dur / steps, Act::Move(slot, px, py));
        }
        self.later(dur + 8, Act::Up(slot));
        self.later(dur + 12, Act::Free(slot));
    }

    fn do_pinch(&mut self, p: &Pinch, zoom_in: bool) {
        let (Some(a), Some(b)) = (self.alloc(), self.alloc()) else { return };
        let (d0, d1) = if zoom_in { (p.start_dist, p.end_dist) } else { (p.end_dist, p.start_dist) };
        let dur = ((p.duration_ms as f32) / p.speed.max(0.1)).max(32.0) as u32;
        let steps = (dur / 8).max(2);
        let at = |d: f32, sign: f32, this: &Engine| this.px(p.center.x + sign * d / 2.0, p.center.y);
        let (xa, ya) = at(d0, -1.0, self); let (xb, yb) = at(d0, 1.0, self);
        self.later(0, Act::Down(a, xa, ya)); self.later(0, Act::Down(b, xb, yb));
        for i in 1..=steps {
            let d = d0 + (d1 - d0) * (i as f32 / steps as f32);
            let (xa, ya) = at(d, -1.0, self); let (xb, yb) = at(d, 1.0, self);
            self.later(i * dur / steps, Act::Move(a, xa, ya)); self.later(i * dur / steps, Act::Move(b, xb, yb));
        }
        for s in [a, b] { self.later(dur + 8, Act::Up(s)); self.later(dur + 12, Act::Free(s)); }
    }

    fn mouse_button(&mut self, mb: &MouseButton, down: bool) {
        let id = format!("mb:{}", mb.c.id);
        if mb.mode == "hold" || mb.repeat_hz > 0.0 {
            if down {
                if mb.repeat_hz > 0.0 { self.do_tap(mb.at, 0.0, 0.0, mb.press_ms, 0); self.repeaters.insert(id, (Instant::now(), mb.at, mb.repeat_hz, mb.press_ms)); }
                else if let Some(slot) = self.alloc() { let (x, y) = self.px(mb.at.x, mb.at.y); let _ = self.touch.down(slot, x, y); self.repeaters.insert(id, (Instant::now(), mb.at, -(slot as f32) - 1.0, 0)); }
            } else if let Some((_, _, r, _)) = self.repeaters.remove(&id) {
                if r < 0.0 { let slot = (-r - 1.0) as usize; let _ = self.touch.up(slot); self.busy[slot] = false; }
            }
        } else if down { self.do_tap(mb.at, 0.0, 0.0, mb.press_ms, 0); }
    }

    fn tick_repeaters(&mut self, now: Instant) {
        let due: Vec<(String, Point, f32, u32)> = self.repeaters.iter()
            .filter(|(k, v)| k.starts_with("mb:") && v.2 > 0.0 && now >= v.0).map(|(k, v)| (k.clone(), v.1, v.2, v.3)).collect();
        for (k, at, hz, press) in due {
            self.do_tap(at, 0.0, 0.0, press, 0);
            if let Some(e) = self.repeaters.get_mut(&k) { e.0 = now + Duration::from_secs_f32(1.0 / hz.max(0.5)); }
        }
    }

    fn set_aim(&mut self, on: bool, a: &Aim) {
        if on == self.aim_on { return; }
        self.aim_on = on;
        if on {
            self.aim.pos = (a.center.x, a.center.y);
            let (x, y) = self.px(a.center.x, a.center.y);
            if self.touch.down(SLOT_AIM, x, y).is_ok() { self.aim.touching = true; }
        } else if self.aim.touching { let _ = self.touch.up(SLOT_AIM); self.aim.touching = false; }
        self.bus.publish(json!({"event":"aim","on":on}));
        self.publish_status();
    }

    fn on_rel(&mut self, dx: i32, dy: i32, synthetic: bool) {
        if !self.enabled { return; }
        let Some(prof) = self.prof.clone() else { return };
        if !synthetic { self.record_rel(dx, dy); }
        let ms = prof.settings.mouse_sensitivity;
        // virtual cursor for skill wheels (the real cursor is frozen while grabbed)
        self.vcursor.0 = (self.vcursor.0 + dx as f32).clamp(-400.0, 400.0);
        self.vcursor.1 = (self.vcursor.1 + dy as f32).clamp(-400.0, 400.0);
        let ids: Vec<(u32, String)> = self.skills.iter().map(|(k, v)| (*k, v.id.clone())).collect();
        for (_, id) in ids { self.skill_follow(&prof, &id); }
        if !self.aim_on || !self.aim.touching { return; }
        for ctl in prof.controls.iter() {
            if let Control::Aim(a) = ctl {
                let sens = if self.aim.freelook { a.freelook_sens } else { 1.0 };
                let curve = |v: f32| v.signum() * v.abs().powf(a.accel.max(0.1));
                let mut ddx = curve(dx as f32) * a.sens_x * ms * sens;
                let mut ddy = curve(dy as f32) * a.sens_y * ms * sens;
                if a.invert_x { ddx = -ddx; } if a.invert_y { ddy = -ddy; }
                self.aim.pos.0 += ddx; self.aim.pos.1 += ddy;
                let dist = ((self.aim.pos.0 - a.center.x).powi(2) + (self.aim.pos.1 - a.center.y).powi(2)).sqrt();
                if dist > a.edge_reset_px.max(20.0) {
                    // anti-drift: lift, re-place at the centre, continue from there
                    let _ = self.touch.up(SLOT_AIM);
                    self.aim.pos = (a.center.x, a.center.y);
                    let (x, y) = self.px(a.center.x, a.center.y);
                    let _ = self.touch.down(SLOT_AIM, x, y);
                } else {
                    let (x, y) = self.px(self.aim.pos.0, self.aim.pos.1);
                    let _ = self.touch.mv(SLOT_AIM, x, y);
                }
                break;
            }
        }
    }

    fn on_wheel(&mut self, amount: i32, synthetic: bool) {
        if !self.enabled { return; }
        let Some(prof) = self.prof.clone() else { return };
        if !synthetic { self.record_wheel(amount); }
        let code = if amount > 0 { keys::WHEEL_UP } else { keys::WHEEL_DOWN };
        for ctl in prof.controls.iter() {
            if !ctl.common().enabled { continue; }
            match ctl {
                Control::Pinch(p) if p.wheel => self.do_pinch(p, amount > 0),
                Control::Scroll(s) if s.wheel => { self.scroll.vel.1 += -(amount as f32) * s.speed_px_s * 0.25; self.scroll_begin(s); }
                Control::Tap(t) if self.key_is(&t.key, code) => self.do_tap(t.at, 0.0, 0.0, t.press_ms, t.delay_ms),
                Control::Swipe(s) if self.key_is(&s.key, code) => self.do_swipe(s),
                _ => {}
            }
        }
    }

    fn tick_joystick(&mut self, now: Instant, dt: f32) {
        let Some(prof) = self.prof.clone() else { return };
        for ctl in prof.controls.iter() {
            let Control::Joystick(j) = ctl else { continue };
            if !j.c.enabled { continue; }
            let d = self.joy.dirs;
            let (mut tx, mut ty) = ((d[3] as i32 - d[2] as i32) as f32, (d[1] as i32 - d[0] as i32) as f32);
            let len = (tx * tx + ty * ty).sqrt();
            if len > 0.0 { tx /= len; ty /= len; }
            if !self.joy.sprint { tx = (tx * j.sens_x).clamp(-1.0, 1.0); ty = (ty * j.sens_y).clamp(-1.0, 1.0); }
            if self.joy.walk { tx *= j.walk_factor; ty *= j.walk_factor; }
            if (tx * tx + ty * ty).sqrt() < j.dead_zone { tx = 0.0; ty = 0.0; }
            let held = tx != 0.0 || ty != 0.0;
            if held { self.joy.idle_since = None; } else if self.joy.idle_since.is_none() { self.joy.idle_since = Some(now); }
            let release_wait = !held && self.joy.touching && self.joy.idle_since.map(|t| (now - t).as_millis() < j.release_ms as u128).unwrap_or(false);
            if !release_wait {
                let k = 1.0 - j.smoothing.clamp(0.0, 0.95).powf(dt * 60.0);
                self.joy.cur.0 += (tx - self.joy.cur.0) * k;
                self.joy.cur.1 += (ty - self.joy.cur.1) * k;
            }
            let mag = (self.joy.cur.0.powi(2) + self.joy.cur.1.powi(2)).sqrt();
            if !held && mag < 0.03 {
                if self.joy.touching { let _ = self.touch.up(SLOT_JOY); self.joy.touching = false; }
                self.joy.cur = (0.0, 0.0);
                continue;
            }
            let (x, y) = self.px(j.center.x + self.joy.cur.0 * j.radius, j.center.y + self.joy.cur.1 * j.radius);
            if !self.joy.touching {
                let (cx, cy) = self.px(j.center.x, j.center.y);
                if self.touch.down(SLOT_JOY, cx, cy).is_ok() { self.joy.touching = true; }
            }
            let _ = self.touch.mv(SLOT_JOY, x, y);
            break;
        }
    }

    fn scroll_begin(&mut self, s: &ScrollMap) {
        if !self.scroll.touching {
            self.scroll.pos = (s.at.x, s.at.y);
            let (x, y) = self.px(s.at.x, s.at.y);
            if self.touch.down(SLOT_SCROLL, x, y).is_ok() { self.scroll.touching = true; }
        }
    }

    fn tick_scroll(&mut self, dt: f32) {
        let Some(prof) = self.prof.clone() else { return };
        for ctl in prof.controls.iter() {
            let Control::Scroll(s) = ctl else { continue };
            let d = self.scroll.dirs;
            let target = ((d[3] as i32 - d[2] as i32) as f32 * s.speed_px_s, (d[1] as i32 - d[0] as i32) as f32 * s.speed_px_s);
            if target != (0.0, 0.0) { self.scroll.vel = target; self.scroll_begin(s); }
            else { let k = s.inertia.clamp(0.0, 0.99).powf(dt * 60.0); self.scroll.vel.0 *= k; self.scroll.vel.1 *= k; }
            if !self.scroll.touching { continue; }
            self.scroll.pos.0 += self.scroll.vel.0 * dt; self.scroll.pos.1 += self.scroll.vel.1 * dt;
            let off = ((self.scroll.pos.0 - s.at.x).powi(2) + (self.scroll.pos.1 - s.at.y).powi(2)).sqrt();
            let (x, y) = self.px(self.scroll.pos.0, self.scroll.pos.1);
            let _ = self.touch.mv(SLOT_SCROLL, x, y);
            let speed = (self.scroll.vel.0.powi(2) + self.scroll.vel.1.powi(2)).sqrt();
            if (target == (0.0, 0.0) && speed < 8.0) || off > 380.0 {
                let _ = self.touch.up(SLOT_SCROLL); self.scroll.touching = false; self.scroll.vel = (0.0, 0.0);
            }
            break;
        }
    }

    fn skill_key(&mut self, w: &SkillWheel, code: u32, down: bool) {
        if down {
            if self.skills.contains_key(&code) { return; }
            let Some(slot) = self.alloc() else { return };
            let (cx, cy) = self.px(w.center.x, w.center.y);
            let _ = self.touch.down(slot, cx, cy);
            self.skills.insert(code, SkillState { slot, id: w.c.id.clone() });
            self.vcursor = (0.0, 0.0);
            if w.quick_cast {
                let (dx, dy) = self.skill_dir(w);
                let (x, y) = self.px(w.center.x + dx * w.radius, w.center.y + dy * w.radius);
                self.later(16, Act::Move(slot, x, y));
                self.later(70, Act::Up(slot));
                self.later(74, Act::Free(slot));
                self.skills.remove(&code);
            }
        } else if let Some(s) = self.skills.remove(&code) {
            self.later(0, Act::Up(s.slot));
            self.later(4, Act::Free(s.slot));
        }
    }

    fn skill_dir(&self, w: &SkillWheel) -> (f32, f32) {
        let (vx, vy) = self.vcursor;
        let m = (vx * vx + vy * vy).sqrt();
        if !w.aim_with_mouse || m < w.dead_zone * 100.0 { return (0.0, -1.0); }
        (vx / m, vy / m)
    }

    fn skill_follow(&mut self, prof: &Arc<Profile>, id: &str) {
        for ctl in prof.controls.iter() {
            if let Control::SkillWheel(w) = ctl {
                if w.c.id != id || w.quick_cast { continue; }
                let slot = self.skills.values().find(|s| s.id == id).map(|s| s.slot);
                if let Some(slot) = slot {
                    let (dx, dy) = self.skill_dir(w);
                    let m = ((self.vcursor.0.powi(2) + self.vcursor.1.powi(2)).sqrt() / 200.0).min(1.0);
                    let (x, y) = self.px(w.center.x + dx * w.radius * m, w.center.y + dy * w.radius * m);
                    let _ = self.touch.mv(slot, x, y);
                }
            }
        }
    }

    fn skill_cancel(&mut self, w: &SkillWheel) {
        let found: Vec<u32> = self.skills.iter().filter(|(_, s)| s.id == w.c.id).map(|(k, _)| *k).collect();
        for k in found {
            if let Some(s) = self.skills.remove(&k) {
                if let Some(z) = w.cancel_zone { let (x, y) = self.px(z.x, z.y); let _ = self.touch.mv(s.slot, x, y); }
                self.later(24, Act::Up(s.slot)); self.later(28, Act::Free(s.slot));
            }
        }
    }

    fn combo(&mut self, prof: &Arc<Profile>, c: &Combo, code: u32) {
        let mut mods = 0u8; let mut codes: Vec<u32> = vec![];
        for part in c.chord.split('+') {
            let p = part.trim().to_ascii_uppercase();
            match p.as_str() { "CTRL" | "CONTROL" => mods |= keys::MOD_CTRL, "ALT" => mods |= keys::MOD_ALT, "SHIFT" => mods |= keys::MOD_SHIFT, "META" | "SUPER" => mods |= keys::MOD_META,
                _ => match keys::code_for(&p) { Some(k) => codes.push(k), None => return } }
        }
        if codes.is_empty() || !codes.contains(&code) || (mods & !self.mods) != 0 { return; }
        if codes.iter().all(|k| self.down.contains(k)) { self.trigger_id(prof, &c.run); }
    }

    fn trigger_id(&mut self, prof: &Arc<Profile>, id: &str) {
        if prof.macros.iter().any(|m| m.id == id) { if let Err(e) = self.macro_start(id, None) { self.err(&e.to_string()); } return; }
        for ctl in prof.controls.iter() {
            if ctl.common().id != id { continue; }
            match ctl {
                Control::Tap(t) => self.do_tap(t.at, 0.0, 0.0, t.press_ms, t.delay_ms),
                Control::DoubleTap(d) => { self.do_tap(d.at, 0.0, 0.0, d.hold_ms, 0); self.do_tap(d.at, 0.0, 0.0, d.hold_ms, d.hold_ms + d.interval_ms); }
                Control::Swipe(s) => self.do_swipe(s),
                Control::MultiTouch(m) => for t in m.touches.iter() { self.do_tap(t.at, 0.0, 0.0, t.hold_ms, t.delay_ms); },
                Control::Pinch(p) => self.do_pinch(p, true),
                Control::System(s) => self.system(&s.action),
                Control::LongPress(l) => { self.do_tap(l.at, 0.0, 0.0, l.hold_ms, 0); }
                _ => {}
            }
            return;
        }
        self.err(&format!("combo/macro target '{id}' not found"));
    }

    fn system(&mut self, action: &str) {
        let key = match action { "back" => Some(4), "home" => Some(3), "recents" => Some(187), "screenshot" => Some(120), "volume_up" => Some(24), "volume_down" => Some(25), _ => None };
        let serial = self.cfg.adb_serial.clone();
        let mut cmd = Command::new("adb");
        cmd.args(["-s", &serial, "shell"]);
        if let Some(k) = key { cmd.args(["input", "keyevent", &k.to_string()]); }
        else if let Some(rest) = action.strip_prefix("adb:") {
            if !self.cfg.allow_custom_commands { self.err("custom adb actions are disabled (set allow_custom_commands = true in config.toml)"); return; }
            cmd.args(rest.split_whitespace());
        } else { self.err(&format!("unknown system action '{action}'")); return; }
        cmd.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        if let Ok(mut c) = cmd.spawn() { std::thread::spawn(move || { let _ = c.wait(); }); }
    }

    // ---------------------------------------------------------------- macros
    fn macro_start(&mut self, id: &str, hold_key: Option<u32>) -> anyhow::Result<()> {
        let prof = self.prof.clone().ok_or_else(|| anyhow::anyhow!("no profile loaded"))?;
        if !self.enabled { anyhow::bail!("keymap is off"); }
        let mac = prof.macros.iter().find(|m| m.id == id).cloned().ok_or_else(|| anyhow::anyhow!("macro '{id}' not found"))?;
        if mac.steps.is_empty() { anyhow::bail!("macro '{id}' has no steps"); }
        self.macro_stop();
        self.macro_ids += 1;
        let run_id = self.macro_ids;
        self.macro_run = Some(MacroRun { run_id, mac, step: 0, loops: 0, hold_key, held_keys: HashSet::new(), held_slots: HashSet::new() });
        self.later(0, Act::MacroNext(run_id));
        self.publish_status();
        Ok(())
    }

    fn macro_stop(&mut self) {
        if let Some(run) = self.macro_run.take() {
            self.sched.retain(|t| !matches!(t.act, Act::MacroNext(id) if id == run.run_id));
            for k in run.held_keys { self.on_key(k, 0, Instant::now(), SystemTime::now(), true); }
            for s in run.held_slots { let _ = self.touch.up(s); }
            self.bus.publish(json!({"event":"macro","state":"stopped","id":run.mac.id}));
            self.publish_status();
        }
    }

    fn macro_step(&mut self, run_id: u64) {
        let Some(mut run) = self.macro_run.take() else { return };
        if run.run_id != run_id { self.macro_run = Some(run); return; }
        let step = run.mac.steps[run.step].clone();
        self.exec_step(&mut run, &step.step);
        run.step += 1;
        if run.step >= run.mac.steps.len() {
            run.loops += 1;
            let again = match run.mac.mode.as_str() {
                "hold_to_loop" => run.hold_key.map(|k| self.down.contains(&k)).unwrap_or(false),
                _ => run.mac.loop_count == 0 || run.loops < run.mac.loop_count,
            };
            if !again {
                for k in run.held_keys.clone() { self.on_key(k, 0, Instant::now(), SystemTime::now(), true); }
                for s in run.held_slots.clone() { let _ = self.touch.up(s); }
                self.bus.publish(json!({"event":"macro","state":"finished","id":run.mac.id}));
                self.publish_status();
                return;
            }
            run.step = 0;
        }
        let base = run.mac.steps[run.step].delay_ms as f32;
        let jit = if run.mac.jitter_ms > 0 { (self.rnd() * 2.0 - 1.0) * run.mac.jitter_ms as f32 } else { 0.0 };
        let wait = ((base + jit).max(0.0) / run.mac.speed.clamp(0.1, 10.0)) as u32;
        self.macro_run = Some(run);
        self.later(wait, Act::MacroNext(run_id));
    }

    fn exec_step(&mut self, run: &mut MacroRun, step: &Step) {
        let now = Instant::now();
        let ts = SystemTime::now();
        match step {
            Step::Key { key, state } => if let Some(c) = keys::code_for(key) {
                match state.as_str() {
                    "down" => { run.held_keys.insert(c); self.on_key(c, 1, now, ts, true); }
                    "up" => { run.held_keys.remove(&c); self.on_key(c, 0, now, ts, true); }
                    _ => { self.on_key(c, 1, now, ts, true); self.later(30, Act::Key(c, 0)); }
                }
            },
            Step::Mouse { button, state } => {
                let c = match button.as_str() { "right" => 0x111, "middle" => 0x112, _ => 0x110 };
                match state.as_str() { "down" => { run.held_keys.insert(c); self.on_key(c, 1, now, ts, true); } "up" => { run.held_keys.remove(&c); self.on_key(c, 0, now, ts, true); }
                    _ => { self.on_key(c, 1, now, ts, true); self.later(30, Act::Key(c, 0)); } }
            }
            Step::MouseMove { dx, dy } => self.on_rel(*dx, *dy, true),
            Step::Wheel { amount } => self.on_wheel(*amount, true),
            Step::TouchDown { slot, at } => { let s = MACRO_SLOT_BASE + (*slot as usize % 3); run.held_slots.insert(s); let (x, y) = self.px(at.x, at.y); let _ = self.touch.down(s, x, y); }
            Step::TouchMove { slot, at } => { let s = MACRO_SLOT_BASE + (*slot as usize % 3); let (x, y) = self.px(at.x, at.y); let _ = self.touch.mv(s, x, y); }
            Step::TouchUp { slot } => { let s = MACRO_SLOT_BASE + (*slot as usize % 3); run.held_slots.remove(&s); let _ = self.touch.up(s); }
            Step::Click { at, hold_ms } => self.do_tap(*at, 0.0, 0.0, *hold_ms, 0),
            Step::Wait { .. } => {}
            Step::Run { id } => if let Some(p) = self.prof.clone() { self.trigger_id(&p, id); },
        }
    }

    // ---------------------------------------------------------------- recording
    fn rec_push(&mut self, step: Step) {
        if let Some(r) = self.recording.as_mut() {
            let now = Instant::now();
            Self::flush_move(r, now);
            let d = now.duration_since(r.last).as_millis() as u32;
            r.last = now;
            r.steps.push(MacroStep { delay_ms: d, step });
        }
    }
    fn flush_move(r: &mut Recording, now: Instant) {
        if r.pend != (0, 0) {
            let d = r.pend_at.duration_since(r.last).as_millis() as u32;
            r.steps.push(MacroStep { delay_ms: d, step: Step::MouseMove { dx: r.pend.0, dy: r.pend.1 } });
            r.last = r.pend_at.max(r.last);
            r.pend = (0, 0);
        }
        let _ = now;
    }
    fn record_key(&mut self, code: u32, value: i32) {
        if self.recording.is_none() { return; }
        let prof = self.prof.clone();
        if let Some(p) = &prof {   // never record the control hotkeys themselves
            for k in [&p.settings.toggle_key, &p.settings.panic_key, &p.settings.overlay_key] { if self.key_is(k, code) { return; } }
        }
        let state = if value == 1 { "down" } else { "up" }.to_string();
        if keys::is_mouse_button(code) {
            let button = match code { 0x111 => "right", 0x112 => "middle", _ => "left" }.to_string();
            self.rec_push(Step::Mouse { button, state });
        } else { self.rec_push(Step::Key { key: keys::name_for(code), state }); }
    }
    fn record_rel(&mut self, dx: i32, dy: i32) {
        if let Some(r) = self.recording.as_mut() {
            let now = Instant::now();
            if r.pend == (0, 0) { r.pend_at = now; }
            r.pend.0 += dx; r.pend.1 += dy;
            if now.duration_since(r.pend_at).as_millis() > 30 { Self::flush_move(r, now); }
        }
    }
    fn record_wheel(&mut self, amount: i32) { self.rec_push(Step::Wheel { amount }); }

    fn record_stop(&mut self) -> anyhow::Result<serde_json::Value> {
        let mut r = self.recording.take().ok_or_else(|| anyhow::anyhow!("not recording"))?;
        Self::flush_move(&mut r, Instant::now());
        let pkg = self.status.lock().unwrap().package.clone();
        let mut prof = store::load(&self.paths, &pkg)?;
        let base: String = r.name.chars().map(|c| if c.is_ascii_alphanumeric() { c.to_ascii_lowercase() } else { '_' }).collect();
        let mut id = if base.is_empty() { "macro".to_string() } else { base };
        let mut n = 1;
        while prof.macros.iter().any(|m| m.id == id) { n += 1; id = format!("{id}_{n}"); }
        let steps = r.steps.len();
        prof.macros.push(Macro { id: id.clone(), name: r.name, trigger_key: None, loop_count: 1, speed: 1.0, jitter_ms: 0, mode: "once".into(), steps: r.steps });
        store::save(&self.paths, &mut prof)?;
        self.prof = Some(Arc::new(prof));
        self.bus.publish(json!({"event":"profile","package":pkg,"loaded":true}));
        Ok(json!({"id": id, "steps": steps}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    #[derive(Default)]
    struct Log(Arc<Mutex<Vec<String>>>);
    struct Fake(Arc<Mutex<Vec<String>>>);
    impl Touch for Fake {
        fn down(&mut self, s: usize, x: i32, y: i32) -> anyhow::Result<()> { self.0.lock().unwrap().push(format!("down {s} {x} {y}")); Ok(()) }
        fn mv(&mut self, s: usize, x: i32, y: i32) -> anyhow::Result<()> { self.0.lock().unwrap().push(format!("move {s} {x} {y}")); Ok(()) }
        fn up(&mut self, s: usize) -> anyhow::Result<()> { self.0.lock().unwrap().push(format!("up {s}")); Ok(()) }
        fn all_up(&mut self) -> anyhow::Result<()> { self.0.lock().unwrap().push("all_up".into()); Ok(()) }
        fn name(&self) -> &'static str { "fake" }
    }

    fn engine(profile_toml: &str) -> (Engine, Arc<Mutex<Vec<String>>>) {
        let log = Log::default();
        let dir = std::env::temp_dir().join(format!("wk-test-{}-{}", std::process::id(), profile_toml.len()));
        let paths = Arc::new(Paths { root: dir.clone(), profiles: dir.join("p"), history: dir.join("h"), logs: dir.join("l"), config: dir.join("c"), token: dir.join("t") });
        let status: SharedStatus = Arc::new(Mutex::new(Status::default()));
        let mut e = Engine::new(paths, Config::default(), status, Bus::default(), Arc::new(AtomicBool::new(false)), Box::new(Fake(log.0.clone())), (1920, 1080));
        e.prof = Some(Arc::new(toml::from_str(profile_toml).unwrap()));
        e.enabled = true;
        (e, log.0)
    }

    const P: &str = r#"
[meta]
package = "com.example.app"
[[controls]]
type = "tap"
id = "reload"
key = "KEY_R"
at = { x = 960.0, y = 540.0 }
press_ms = 10
[[controls]]
type = "joystick"
id = "move"
center = { x = 300.0, y = 800.0 }
up = "KEY_W"
down = "KEY_S"
left = "KEY_A"
right = "KEY_D"
smoothing = 0.0
[[macros]]
id = "m"
loop_count = 2
steps = [ { op = "click", at = { x = 100.0, y = 100.0 }, hold_ms = 5 }, { delay_ms = 20, op = "wait", ms = 20 } ]
"#;

    fn key(e: &mut Engine, name: &str, v: i32) { e.on_key(keys::code_for(name).unwrap(), v, Instant::now(), SystemTime::now(), false); }
    fn pump(e: &mut Engine, ms: u64) { let end = Instant::now() + Duration::from_millis(ms); while Instant::now() < end { e.tick(Instant::now()); std::thread::sleep(Duration::from_millis(2)); } }

    #[test]
    fn tap_key_produces_down_then_up_at_scaled_point() {
        let (mut e, log) = engine(P);
        e.disp = (960, 540);   // half-size display: reference (960,540) must land at (480,270)
        key(&mut e, "KEY_R", 1);
        pump(&mut e, 60);
        let l = log.lock().unwrap().clone();
        assert!(l.iter().any(|s| s == "down 2 480 270"), "{l:?}");
        assert!(l.iter().any(|s| s == "up 2"), "{l:?}");
    }

    #[test]
    fn joystick_moves_toward_key_direction_and_releases() {
        let (mut e, log) = engine(P);
        key(&mut e, "KEY_W", 1);
        pump(&mut e, 60);
        key(&mut e, "KEY_W", 0);
        pump(&mut e, 80);
        let l = log.lock().unwrap().clone();
        assert!(l.iter().any(|s| s.starts_with("down 0 300 800")), "{l:?}");
        // up = negative y: some move must be above the centre (y < 800) and x unchanged
        assert!(l.iter().any(|s| s.starts_with("move 0 300 ") && s.split(' ').nth(3).and_then(|y| y.parse::<i32>().ok()).map(|y| y < 800).unwrap_or(false)), "{l:?}");
        assert!(l.iter().any(|s| s == "up 0"), "{l:?}");
    }

    #[test]
    fn panic_lifts_everything_and_disables() {
        let (mut e, log) = engine(P);
        key(&mut e, "KEY_W", 1);
        pump(&mut e, 30);
        e.panic("test");
        assert!(!e.enabled);
        assert!(log.lock().unwrap().iter().any(|s| s == "all_up"));
    }

    #[test]
    fn macro_runs_requested_loops() {
        let (mut e, log) = engine(P);
        e.macro_start("m", None).unwrap();
        pump(&mut e, 250);
        let downs = log.lock().unwrap().iter().filter(|s| s.starts_with("down ")).count();
        assert_eq!(downs, 2, "{:?}", log.lock().unwrap());
        assert!(e.macro_run.is_none());
    }

    #[test]
    fn disabled_keymap_ignores_keys() {
        let (mut e, log) = engine(P);
        e.enabled = false;
        key(&mut e, "KEY_R", 1);
        pump(&mut e, 40);
        assert!(log.lock().unwrap().is_empty());
    }
}
