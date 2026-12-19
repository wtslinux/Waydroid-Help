//! waydroid-keymapper: host-side keymapper/macro daemon for Waydroid.
//!
//!   waydroid-keymapper run              start the daemon (default)
//!   waydroid-keymapper check            diagnose permissions, devices, adb, config (exit 1 on a blocking problem)
//!   waydroid-keymapper ctl <cmd> [json] send one IPC command to a running daemon
//!   waydroid-keymapper template <pkg>   print a starter profile
//!   waydroid-keymapper validate <file>  validate a profile file
//!   waydroid-keymapper pair-info        print the overlay pairing token and address

mod config;
mod engine;
mod focus;
mod input;
mod ipc;
mod keys;
mod schema;
mod state;
mod store;
mod touch;

use anyhow::{bail, Context, Result};
use std::io::{BufRead, BufReader, Write};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex};

static SHUTDOWN: AtomicBool = AtomicBool::new(false);
extern "C" fn on_signal(_: libc::c_int) { SHUTDOWN.store(true, Ordering::SeqCst); }

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let code = match real_main(&args) {
        Ok(c) => c,
        Err(e) => { eprintln!("error: {e:#}"); 1 }
    };
    std::process::exit(code);
}

fn real_main(args: &[String]) -> Result<i32> {
    match args.first().map(String::as_str).unwrap_or("run") {
        "run" => run(),
        "check" => check(),
        "ctl" => ctl(&args[1..]),
        "template" => { println!("{}", template(args.get(1).map(String::as_str).context("usage: template <package>")?)?); Ok(0) }
        "validate" => validate(args.get(1).context("usage: validate <file>")?),
        "pair-info" => pair_info(),
        "version" | "--version" | "-V" => { println!("waydroid-keymapper {}", env!("CARGO_PKG_VERSION")); Ok(0) }
        "-h" | "--help" | "help" => { println!("{}", include_str!("main.rs").lines().take_while(|l| l.starts_with("//")).map(|l| l.trim_start_matches("//!").trim_start_matches("//")).collect::<Vec<_>>().join("\n")); Ok(0) }
        other => bail!("unknown command '{other}' (try --help)"),
    }
}

fn pair_info() -> Result<i32> {
    let p = config::paths();
    config::ensure_dirs(&p)?;
    let cfg = config::load_config(&p)?;
    let tok = config::load_or_create_token(&p)?;
    println!("host={}\ntoken={}", cfg.listen, tok);
    Ok(0)
}

fn run() -> Result<i32> {
    let paths = Arc::new(config::paths());
    config::ensure_dirs(&paths)?;
    config::write_default_config(&paths)?;
    let cfg = config::load_config(&paths)?;
    let token = config::load_or_create_token(&paths)?;
    unsafe {
        libc::signal(libc::SIGINT, on_signal as *const () as libc::sighandler_t);
        libc::signal(libc::SIGTERM, on_signal as *const () as libc::sighandler_t);
    }

    focus::adb_connect(&cfg.adb_serial);
    let disp = focus::display_size(&cfg).unwrap_or_else(|| { eprintln!("[main] display size unknown, assuming 1920x1080 (set `display = \"WxH\"` in config.toml)"); (1920, 1080) });
    let touch: Box<dyn touch::Touch> = if cfg.backend == "adb" { Box::new(touch::Adb::new(&cfg.adb_serial)) } else {
        match touch::Uinput::new(disp.0, disp.1) {
            Ok(t) => Box::new(t),
            Err(e) => { eprintln!("[main] uinput unavailable ({e:#}); falling back to the adb backend (taps and swipes only)"); Box::new(touch::Adb::new(&cfg.adb_serial)) }
        }
    };

    let status: state::SharedStatus = Arc::new(Mutex::new(state::Status { version: env!("CARGO_PKG_VERSION").into(), overlay_mode: "run".into(), ..Default::default() }));
    let bus = state::Bus::default();
    let grab = Arc::new(AtomicBool::new(false));
    let (tx, rx) = mpsc::channel::<state::Msg>();

    let (htx, hrx) = mpsc::channel::<input::HostEvent>();
    let devices = input::start(cfg.device_filter.clone(), grab.clone(), htx);
    if devices.is_empty() { eprintln!("[main] no readable keyboard/mouse found under /dev/input (run `check`; you need the 'input' group)"); }
    status.lock().unwrap().devices = devices.iter().map(|d| format!("{} ({})", d.name, d.kind)).collect();
    { let tx = tx.clone(); std::thread::spawn(move || { for ev in hrx { if tx.send(state::Msg::Host(ev)).is_err() { return; } } }); }

    ipc::start(ipc::Ctx { paths: paths.clone(), cfg: cfg.clone(), status: status.clone(), bus: bus.clone(), tx: tx.clone(), token })?;
    focus::start(cfg.clone(), tx.clone());

    eprintln!("[main] waydroid-keymapper {} running: backend={} display={}x{} devices={} socket={}",
        env!("CARGO_PKG_VERSION"), touch.name(), disp.0, disp.1, devices.len(), ipc::socket_path().display());
    let eng = engine::Engine::new(paths, cfg, status, bus, grab, touch, disp);
    let handle = std::thread::spawn(move || eng.run(rx));
    while !SHUTDOWN.load(Ordering::SeqCst) && !handle.is_finished() { std::thread::sleep(std::time::Duration::from_millis(200)); }
    let _ = tx.send(state::Msg::Cmd(state::Cmd::Shutdown));
    let _ = handle.join();
    let _ = std::fs::remove_file(ipc::socket_path());
    eprintln!("[main] stopped; every touch released and input devices ungrabbed");
    Ok(0)
}

fn check() -> Result<i32> {
    let mut bad = 0;
    let mut line = |ok: bool, blocking: bool, msg: String| {
        println!("[{}] {}", if ok { " OK " } else if blocking { "FAIL" } else { "WARN" }, msg);
        if !ok && blocking { bad += 1; }
    };
    let paths = config::paths();
    line(true, false, format!("state dir: {}", paths.root.display()));
    match config::load_config(&paths) { Ok(c) => {
        line(true, false, format!("config: backend={} adb={} listen={}", c.backend, c.adb_serial, if c.listen.is_empty() { "(off)" } else { &c.listen }));
        let ui = std::fs::OpenOptions::new().write(true).open("/dev/uinput");
        line(ui.is_ok(), c.backend == "uinput", match &ui { Ok(_) => "/dev/uinput is writable".into(), Err(e) => format!("/dev/uinput not writable: {e} (backend 'uinput' needs it; setup-keymapper-rust.sh --permissions)") });
        let devs = input::enumerate(&c.device_filter);
        line(!devs.is_empty(), true, if devs.is_empty() { "no readable keyboard/mouse in /dev/input (join the 'input' group, then log in again)".into() } else { format!("{} input device(s): {}", devs.len(), devs.iter().map(|d| d.name.clone()).collect::<Vec<_>>().join(", ")) });
        focus::adb_connect(&c.adb_serial);
        let d = focus::display_size(&c);
        line(d.is_some(), false, match d { Some((w, h)) => format!("adb reachable, display {w}x{h}"), None => format!("adb {} not reachable or display unknown (run scripts/setup-wireless-adb.sh)", c.adb_serial) });
        match c.listen.parse::<std::net::SocketAddr>() { Ok(a) => { let ok = std::net::TcpListener::bind(a).is_ok() || ipc::socket_path().exists(); line(ok, false, format!("listen address {a} {}", if ok { "usable" } else { "cannot be bound (waydroid0 bridge down?)" })); }
            Err(_) if c.listen.is_empty() => {}, Err(_) => line(false, false, format!("listen address '{}' is not host:port", c.listen)) }
    } Err(e) => line(false, true, format!("config invalid: {e:#}")) }
    let profiles = store::list(&paths);
    let mut invalid = 0;
    for p in &profiles { if let Err(e) = store::load(&paths, p) { invalid += 1; line(false, false, format!("profile {p}: {e:#}")); } }
    line(true, false, format!("{} profile(s), {} invalid", profiles.len(), invalid));
    println!("{}", if bad == 0 { "check: no blocking problem" } else { "check: blocking problems found" });
    Ok(if bad == 0 { 0 } else { 1 })
}

fn ctl(args: &[String]) -> Result<i32> {
    let cmd = args.first().context("usage: ctl <cmd> [json-args]")?;
    let mut req = match args.get(1) { Some(j) => serde_json::from_str::<serde_json::Value>(j).context("args must be a JSON object")?, None => serde_json::json!({}) };
    req["cmd"] = serde_json::Value::String(cmd.clone());
    req["id"] = serde_json::json!(1);
    let mut s = std::os::unix::net::UnixStream::connect(ipc::socket_path()).context("daemon not running (start it with `run`)")?;
    s.set_read_timeout(Some(std::time::Duration::from_secs(5)))?;
    writeln!(s, "{}", req)?;
    let mut rd = BufReader::new(s);
    let mut resp = String::new();
    rd.read_line(&mut resp)?;
    let v: serde_json::Value = serde_json::from_str(resp.trim())?;
    println!("{}", serde_json::to_string_pretty(&v)?);
    Ok(if v["ok"].as_bool().unwrap_or(false) { 0 } else { 1 })
}

fn validate(file: &str) -> Result<i32> {
    let txt = std::fs::read_to_string(file).with_context(|| format!("reading {file}"))?;
    let p: schema::Profile = toml::from_str(&txt).context("parse error")?;
    let errs = p.validate();
    if errs.is_empty() { println!("OK: {} ({} controls, {} macros)", p.meta.package, p.controls.len(), p.macros.len()); Ok(0) }
    else { for e in &errs { println!("problem: {e}"); } Ok(1) }
}

fn template(pkg: &str) -> Result<String> {
    use schema::*;
    if !store::valid_package(pkg) { bail!("invalid package name"); }
    let c = |id: &str, label: &str| Common { id: id.into(), label: label.into(), enabled: true, opacity: None, when: None, hud_size: None };
    let mut p = Profile::new(pkg);
    p.controls = vec![
        Control::Joystick(Joystick { c: c("move", "Move"), center: Point { x: 300.0, y: 800.0 }, radius: 160.0, up: "KEY_W".into(), down: "KEY_S".into(), left: "KEY_A".into(), right: "KEY_D".into(),
            mode: "static".into(), dead_zone: 0.05, sens_x: 1.0, sens_y: 1.0, walk_key: Some("KEY_LEFTCTRL".into()), walk_factor: 0.5, sprint_key: Some("KEY_LEFTSHIFT".into()), smoothing: 0.25, release_ms: 0 }),
        Control::Aim(Aim { c: c("aim", "Aim"), toggle_key: "KEY_F1".into(), center: Point { x: 1400.0, y: 540.0 }, sens_x: 1.0, sens_y: 1.0, accel: 1.0, invert_x: false, invert_y: false,
            edge_reset_px: 220.0, fire_sync: Some("fire".into()), freelook_key: Some("KEY_LEFTALT".into()), freelook_sens: 0.5, release_cursor_when_off: true }),
        Control::MouseButton(MouseButton { c: c("fire", "Fire"), button: "left".into(), at: Point { x: 1700.0, y: 800.0 }, mode: "hold".into(), repeat_hz: 0.0, press_ms: 40, aim_only: true }),
        Control::MouseButton(MouseButton { c: c("scope", "Scope"), button: "right".into(), at: Point { x: 1550.0, y: 650.0 }, mode: "tap".into(), repeat_hz: 0.0, press_ms: 40, aim_only: true }),
        Control::Tap(Tap { c: c("reload", "Reload"), key: "KEY_R".into(), at: Point { x: 1600.0, y: 950.0 }, press_ms: 40, delay_ms: 0, jitter_px: 3.0 }),
        Control::LongPress(LongPress { c: c("crouch", "Crouch"), key: "KEY_C".into(), at: Point { x: 1800.0, y: 700.0 }, hold_ms: 0, toggle: true }),
        Control::Swipe(Swipe { c: c("peek", "Peek"), key: "KEY_Q".into(), points: vec![Point { x: 960.0, y: 540.0 }, Point { x: 760.0, y: 540.0 }], vector: None, duration_ms: 180, easing: "ease_out".into(), drag_offset: None }),
        Control::Pinch(Pinch { c: c("zoom", "Zoom"), center: Point { x: 960.0, y: 540.0 }, start_dist: 120.0, end_dist: 420.0, duration_ms: 220, zoom_in_key: Some("KEY_EQUAL".into()), zoom_out_key: Some("KEY_MINUS".into()), wheel: false, speed: 1.0 }),
        Control::System(SystemAction { c: c("back", "Back"), key: "KEY_ESC".into(), action: "back".into() }),
    ];
    p.macros = vec![Macro { id: "double_tap_demo".into(), name: "Demo".into(), trigger_key: Some("KEY_F6".into()), loop_count: 3, speed: 1.0, jitter_ms: 10, mode: "once".into(),
        steps: vec![MacroStep { delay_ms: 0, step: Step::Click { at: Point { x: 960.0, y: 540.0 }, hold_ms: 40 } }, MacroStep { delay_ms: 300, step: Step::Click { at: Point { x: 960.0, y: 540.0 }, hold_ms: 40 } }] }];
    Ok(toml::to_string_pretty(&p)?)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn template_roundtrips_and_validates() {
        let txt = template("com.example.app").unwrap();
        let p: schema::Profile = toml::from_str(&txt).expect("template must parse back");
        assert!(p.validate().is_empty(), "{:?}", p.validate());
        assert_eq!(p.controls.len(), 9);
        assert_eq!(p.macros.len(), 1);
        // every control kind in the template survives a second round trip
        let again: schema::Profile = toml::from_str(&toml::to_string_pretty(&p).unwrap()).unwrap();
        assert_eq!(again.controls.len(), p.controls.len());
    }

    #[test]
    fn chords_parse() {
        let c = keys::parse_chord("Ctrl+Shift+KEY_Q").unwrap();
        assert_eq!(c.mods, keys::MOD_CTRL | keys::MOD_SHIFT);
        assert_eq!(keys::code_for("w"), keys::code_for("KEY_W"));
        assert_eq!(keys::code_for("mouse1"), Some(0x110));
        assert!(keys::parse_chord("KEY_Q+KEY_E").is_none());
        assert!(keys::parse_chord("nope").is_none());
    }

    #[test]
    fn package_names_are_validated() {
        assert!(store::valid_package("com.example.app"));
        assert!(!store::valid_package("../etc/passwd"));
        assert!(!store::valid_package("a/b"));
        assert!(!store::valid_package(""));
    }

    #[test]
    fn invalid_profile_is_reported() {
        let mut p = schema::Profile::new("com.example.app");
        p.controls.push(schema::Control::Swipe(schema::Swipe { c: schema::Common { id: "s".into(), enabled: true, ..Default::default() }, key: "KEY_Q".into(), points: vec![], vector: None, duration_ms: 100, easing: "linear".into(), drag_offset: None }));
        assert!(!p.validate().is_empty());
    }
}
