//! Touch injection backends. `Uinput` creates a virtual multi-touch screen on the host (type-B protocol,
//! 10 slots). `Adb` is a fallback that only supports taps and swipes through `adb shell input`.

use anyhow::{anyhow, Context, Result};
use evdev::uinput::VirtualDevice;
use evdev::{
    AbsInfo, AbsoluteAxisCode, AttributeSet, EventType, InputEvent, InputId, KeyCode, PropType, UinputAbsSetup,
};
use std::process::{Command, Stdio};

pub const MAX_SLOTS: usize = 10;

pub trait Touch: Send {
    fn down(&mut self, slot: usize, x: i32, y: i32) -> Result<()>;
    fn mv(&mut self, slot: usize, x: i32, y: i32) -> Result<()>;
    fn up(&mut self, slot: usize) -> Result<()>;
    fn all_up(&mut self) -> Result<()>;
    fn name(&self) -> &'static str;
}

pub struct Uinput {
    dev: VirtualDevice,
    active: [Option<i32>; MAX_SLOTS],   // tracking id per slot
    next_id: i32,
    cur_slot: i32,
}

impl Uinput {
    pub fn new(width: i32, height: i32) -> Result<Self> {
        let mut keys = AttributeSet::<KeyCode>::new();
        keys.insert(KeyCode::BTN_TOUCH);
        let mut props = AttributeSet::<PropType>::new();
        props.insert(PropType::DIRECT);
        let abs = |code, min, max| UinputAbsSetup::new(code, AbsInfo::new(0, min, max, 0, 0, 0));
        let dev = VirtualDevice::builder()
            .context("cannot open /dev/uinput (add yourself to the 'input' group or use the udev rule from setup-keymapper-rust.sh)")?
            .name("waydroid-keymapper touch")
            .input_id(InputId::new(evdev::BusType::BUS_VIRTUAL, 0x1209, 0x7a11, 1))
            .with_keys(&keys)?
            .with_properties(&props)?
            .with_absolute_axis(&abs(AbsoluteAxisCode::ABS_MT_SLOT, 0, MAX_SLOTS as i32 - 1))?
            .with_absolute_axis(&abs(AbsoluteAxisCode::ABS_MT_TRACKING_ID, 0, 65535))?
            .with_absolute_axis(&abs(AbsoluteAxisCode::ABS_MT_POSITION_X, 0, width.max(2) - 1))?
            .with_absolute_axis(&abs(AbsoluteAxisCode::ABS_MT_POSITION_Y, 0, height.max(2) - 1))?
            .with_absolute_axis(&abs(AbsoluteAxisCode::ABS_X, 0, width.max(2) - 1))?
            .with_absolute_axis(&abs(AbsoluteAxisCode::ABS_Y, 0, height.max(2) - 1))?
            .build()?;
        Ok(Uinput { dev, active: [None; MAX_SLOTS], next_id: 1, cur_slot: -1 })
    }

    fn ev(t: EventType, code: u16, v: i32) -> InputEvent { InputEvent::new(t.0, code, v) }
    fn abs(code: AbsoluteAxisCode, v: i32) -> InputEvent { Self::ev(EventType::ABSOLUTE, code.0, v) }
    fn sync() -> InputEvent { Self::ev(EventType::SYNCHRONIZATION, 0, 0) }

    fn select(&mut self, slot: usize, out: &mut Vec<InputEvent>) {
        if self.cur_slot != slot as i32 { out.push(Self::abs(AbsoluteAxisCode::ABS_MT_SLOT, slot as i32)); self.cur_slot = slot as i32; }
    }
    fn any_active(&self) -> bool { self.active.iter().any(|a| a.is_some()) }
}

impl Touch for Uinput {
    fn down(&mut self, slot: usize, x: i32, y: i32) -> Result<()> {
        if slot >= MAX_SLOTS { return Err(anyhow!("slot {slot} out of range")); }
        let mut ev = vec![];
        let first = !self.any_active();
        self.select(slot, &mut ev);
        let id = self.next_id; self.next_id = (self.next_id + 1) % 65000 + 1;
        self.active[slot] = Some(id);
        ev.push(Self::abs(AbsoluteAxisCode::ABS_MT_TRACKING_ID, id));
        ev.push(Self::abs(AbsoluteAxisCode::ABS_MT_POSITION_X, x));
        ev.push(Self::abs(AbsoluteAxisCode::ABS_MT_POSITION_Y, y));
        if first { ev.push(Self::ev(EventType::KEY, KeyCode::BTN_TOUCH.0, 1)); ev.push(Self::abs(AbsoluteAxisCode::ABS_X, x)); ev.push(Self::abs(AbsoluteAxisCode::ABS_Y, y)); }
        ev.push(Self::sync());
        self.dev.emit(&ev)?;
        Ok(())
    }
    fn mv(&mut self, slot: usize, x: i32, y: i32) -> Result<()> {
        if slot >= MAX_SLOTS || self.active[slot].is_none() { return Ok(()); }
        let mut ev = vec![];
        self.select(slot, &mut ev);
        ev.push(Self::abs(AbsoluteAxisCode::ABS_MT_POSITION_X, x));
        ev.push(Self::abs(AbsoluteAxisCode::ABS_MT_POSITION_Y, y));
        ev.push(Self::sync());
        self.dev.emit(&ev)?;
        Ok(())
    }
    fn up(&mut self, slot: usize) -> Result<()> {
        if slot >= MAX_SLOTS || self.active[slot].is_none() { return Ok(()); }
        let mut ev = vec![];
        self.select(slot, &mut ev);
        ev.push(Self::abs(AbsoluteAxisCode::ABS_MT_TRACKING_ID, -1));
        self.active[slot] = None;
        if !self.any_active() { ev.push(Self::ev(EventType::KEY, KeyCode::BTN_TOUCH.0, 0)); }
        ev.push(Self::sync());
        self.dev.emit(&ev)?;
        Ok(())
    }
    fn all_up(&mut self) -> Result<()> {
        for s in 0..MAX_SLOTS { self.up(s)?; }
        Ok(())
    }
    fn name(&self) -> &'static str { "uinput" }
}

/// Fallback: single-finger taps and swipes through `adb shell input`.
pub struct Adb {
    serial: String,
    pos: [Option<(i32, i32, std::time::Instant)>; MAX_SLOTS],
}

impl Adb {
    pub fn new(serial: &str) -> Self { Adb { serial: serial.to_string(), pos: [None; MAX_SLOTS] } }
    fn run(&self, args: &[String]) {
        let mut cmd = Command::new("adb");
        cmd.args(["-s", &self.serial, "shell", "input"]).args(args).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        let _ = cmd.spawn().map(|mut c| std::thread::spawn(move || { let _ = c.wait(); }));
    }
}

impl Touch for Adb {
    fn down(&mut self, slot: usize, x: i32, y: i32) -> Result<()> { if slot < MAX_SLOTS { self.pos[slot] = Some((x, y, std::time::Instant::now())); } Ok(()) }
    fn mv(&mut self, slot: usize, x: i32, y: i32) -> Result<()> {
        if let Some(p) = self.pos.get_mut(slot).and_then(|p| p.as_mut()) { p.0 = x; p.1 = y; }
        Ok(())
    }
    fn up(&mut self, slot: usize) -> Result<()> {
        // Without real touch streams the best approximation is one tap at the last position.
        if let Some((x, y, _)) = self.pos.get_mut(slot).and_then(|p| p.take()) {
            self.run(&["tap".into(), x.to_string(), y.to_string()]);
        }
        Ok(())
    }
    fn all_up(&mut self) -> Result<()> { self.pos = [None; MAX_SLOTS]; Ok(()) }
    fn name(&self) -> &'static str { "adb" }
}
