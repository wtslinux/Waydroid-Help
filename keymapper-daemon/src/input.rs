//! Host input capture. Every real keyboard and mouse is read directly through evdev on the host, so keys always
//! arrive here regardless of what the guest overlay is doing. Devices are grabbed (exclusive) only while the
//! keymap is switched on, and released the moment it is switched off or the panic key fires.

use evdev::{Device, EventType, InputEvent, KeyCode, RelativeAxisCode};
use std::os::fd::AsRawFd;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::Sender;
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime};

#[derive(Clone, Copy, Debug)]
pub enum HostEvent {
    /// value: 1 down, 0 up (autorepeat 2 is dropped)
    Key { code: u32, value: i32, at: Instant, kernel_ts: SystemTime },
    Rel { dx: i32, dy: i32 },
    Wheel { amount: i32 },
}

#[derive(Clone, Debug)]
pub struct DeviceInfo {
    pub path: String,
    pub name: String,
    pub kind: &'static str,   // "keyboard" | "mouse"
}

fn classify(dev: &Device) -> Option<&'static str> {
    let name = dev.name().unwrap_or("").to_ascii_lowercase();
    // Never capture our own virtual devices or the toolkit's evdev bridge.
    if name.contains("waydroid-keymapper") || name.contains("virtual") && name.contains("touch") { return None; }
    let keys = dev.supported_keys()?;
    let has_rel = dev.supported_relative_axes().map(|r| r.contains(RelativeAxisCode::REL_X) && r.contains(RelativeAxisCode::REL_Y)).unwrap_or(false);
    if has_rel && keys.contains(KeyCode::BTN_LEFT) { return Some("mouse"); }
    if keys.contains(KeyCode::KEY_A) && keys.contains(KeyCode::KEY_SPACE) && keys.contains(KeyCode::KEY_ENTER) { return Some("keyboard"); }
    None
}

pub fn enumerate(filter: &[String]) -> Vec<DeviceInfo> {
    let mut v = vec![];
    for (path, dev) in evdev::enumerate() {
        if let Some(kind) = classify(&dev) {
            let name = dev.name().unwrap_or("?").to_string();
            if !filter.is_empty() && !filter.iter().any(|f| name.to_ascii_lowercase().contains(&f.to_ascii_lowercase())) { continue; }
            v.push(DeviceInfo { path: path.display().to_string(), name, kind });
        }
    }
    v
}

/// Starts one reader thread per matching device. `grab` is the shared on/off switch.
pub fn start(filter: Vec<String>, grab: Arc<AtomicBool>, tx: Sender<HostEvent>) -> Vec<DeviceInfo> {
    let infos = enumerate(&filter);
    for info in infos.clone() {
        let (grab, tx) = (grab.clone(), tx.clone());
        std::thread::spawn(move || reader(info, grab, tx));
    }
    infos
}

fn reader(info: DeviceInfo, grab: Arc<AtomicBool>, tx: Sender<HostEvent>) {
    let mut dev = match Device::open(&info.path) { Ok(d) => d, Err(e) => { eprintln!("[input] cannot open {}: {e}", info.path); return; } };
    let _ = dev.set_nonblocking(true);
    let mut grabbed = false;
    let fd = dev.as_raw_fd();
    loop {
        let want = grab.load(Ordering::Relaxed);
        if want != grabbed {
            let r = if want { dev.grab() } else { dev.ungrab() };
            if r.is_ok() { grabbed = want; } else if want { eprintln!("[input] grab failed on {}", info.name); grab.store(false, Ordering::Relaxed); }
        }
        let mut pfd = libc::pollfd { fd, events: libc::POLLIN, revents: 0 };
        let n = unsafe { libc::poll(&mut pfd, 1, 40) };
        if n < 0 { std::thread::sleep(Duration::from_millis(40)); continue; }
        if pfd.revents & (libc::POLLERR | libc::POLLHUP | libc::POLLNVAL) != 0 { eprintln!("[input] {} went away", info.name); return; }
        if n == 0 { continue; }
        let events: Vec<InputEvent> = match dev.fetch_events() {
            Ok(it) => it.collect(),
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => continue,
            Err(_) => return,
        };
        let (mut dx, mut dy) = (0i32, 0i32);
        let now = Instant::now();
        for ev in events {
            let ts = ev.timestamp();
            match ev.event_type() {
                EventType::KEY if ev.value() != 2 => { let _ = tx.send(HostEvent::Key { code: ev.code() as u32, value: ev.value(), at: now, kernel_ts: ts }); }
                EventType::RELATIVE => match RelativeAxisCode(ev.code()) {
                    RelativeAxisCode::REL_X => dx += ev.value(),
                    RelativeAxisCode::REL_Y => dy += ev.value(),
                    RelativeAxisCode::REL_WHEEL => { let _ = tx.send(HostEvent::Wheel { amount: ev.value() }); }
                    _ => {}
                },
                _ => {}
            }
        }
        if dx != 0 || dy != 0 { let _ = tx.send(HostEvent::Rel { dx, dy }); }
    }
}
