//! Local IPC: newline-delimited JSON over a unix socket (CLI, no auth, mode 0600) and an optional TCP listener bound
//! to the waydroid0 bridge address (guest overlay, shared-token auth).
//!
//! Request:  {"id":1,"cmd":"status"}            Response: {"id":1,"ok":true,"data":{...}} | {"id":1,"ok":false,"error":"..."}
//! Events (after {"cmd":"subscribe"}): {"event":"status"|"profile"|"enabled"|"aim"|"overlay"|"macro"|"panic"|"error",...}

use crate::config::{Config, Paths};
use crate::schema::Profile;
use crate::state::*;
use crate::store;
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixListener;
use std::net::TcpListener;
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex};
use std::time::Duration;

const MAX_LINE: u64 = 2 * 1024 * 1024;

#[derive(Clone)]
pub struct Ctx {
    pub paths: Arc<Paths>,
    pub cfg: Config,
    pub status: SharedStatus,
    pub bus: Bus,
    pub tx: Sender<Msg>,
    pub token: String,
}

pub fn socket_path() -> std::path::PathBuf {
    match std::env::var_os("XDG_RUNTIME_DIR") {
        Some(d) => std::path::PathBuf::from(d).join("waydroid-keymapper.sock"),
        None => std::path::PathBuf::from(format!("/tmp/waydroid-keymapper-{}.sock", unsafe { libc::getuid() })),
    }
}

fn ct_eq(a: &str, b: &str) -> bool {
    if a.len() != b.len() { return false; }
    a.bytes().zip(b.bytes()).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

pub fn start(ctx: Ctx) -> anyhow::Result<()> {
    let path = socket_path();
    if path.exists() {
        if std::os::unix::net::UnixStream::connect(&path).is_ok() { anyhow::bail!("another keymapper daemon already owns {}", path.display()); }
        let _ = std::fs::remove_file(&path);
    }
    let l = UnixListener::bind(&path)?;
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))?;
    let c = ctx.clone();
    std::thread::spawn(move || {
        for s in l.incoming().flatten() {
            let c = c.clone();
            std::thread::spawn(move || { if let Ok(w) = s.try_clone() { serve(s, w, c, false); } });
        }
    });
    if !ctx.cfg.listen.is_empty() {
        match TcpListener::bind(&ctx.cfg.listen) {
            Ok(l) => {
                let c = ctx.clone();
                std::thread::spawn(move || {
                    for s in l.incoming().flatten() {
                        let _ = s.set_nodelay(true);
                        let c = c.clone();
                        std::thread::spawn(move || { if let Ok(w) = s.try_clone() { serve(s, w, c, true); } });
                    }
                });
            }
            Err(e) => eprintln!("[ipc] cannot listen on {} ({e}); guest overlay sync disabled (is the waydroid0 bridge up?)", ctx.cfg.listen),
        }
    }
    Ok(())
}

fn serve<R: Read + Send + 'static, W: Write + Send + 'static>(r: R, w: W, ctx: Ctx, need_auth: bool) {
    let w = Arc::new(Mutex::new(w));
    let mut rd = BufReader::new(r);
    let mut authed = !need_auth;
    let mut line = String::new();
    loop {
        line.clear();
        match (&mut rd).take(MAX_LINE).read_line(&mut line) {
            Ok(0) | Err(_) => return,
            Ok(_) => {}
        }
        if !line.ends_with('\n') { send(&w, json!({"ok":false,"error":"line too long"})); return; }
        let req: Value = match serde_json::from_str(line.trim()) { Ok(v) => v, Err(e) => { send(&w, json!({"ok":false,"error":format!("bad json: {e}")})); continue; } };
        let id = req.get("id").cloned().unwrap_or(Value::Null);
        let cmd = req.get("cmd").and_then(|c| c.as_str()).unwrap_or("").to_string();
        if !authed {
            if cmd == "auth" && ct_eq(req.get("token").and_then(|t| t.as_str()).unwrap_or(""), &ctx.token) { authed = true; send(&w, json!({"id":id,"ok":true,"data":"authenticated"})); continue; }
            send(&w, json!({"id":id,"ok":false,"error":"authenticate first: {\"cmd\":\"auth\",\"token\":...}"}));
            std::thread::sleep(Duration::from_millis(300));
            continue;
        }
        if cmd == "subscribe" {
            let rx = ctx.bus.subscribe();
            let w2 = w.clone();
            std::thread::spawn(move || { for ev in rx { if write_line(&w2, &ev).is_err() { return; } } });
            send(&w, json!({"id":id,"ok":true,"data":"subscribed"}));
            continue;
        }
        let res = handle(&ctx, &cmd, &req);
        match res {
            Ok(d) => send(&w, json!({"id":id,"ok":true,"data":d})),
            Err(e) => send(&w, json!({"id":id,"ok":false,"error":e})),
        }
    }
}

fn write_line<W: Write>(w: &Arc<Mutex<W>>, s: &str) -> std::io::Result<()> {
    let mut g = w.lock().unwrap();
    g.write_all(s.as_bytes())?; g.write_all(b"\n")?; g.flush()
}
fn send<W: Write>(w: &Arc<Mutex<W>>, v: Value) { let _ = write_line(w, &v.to_string()); }

fn s<'a>(req: &'a Value, k: &str) -> Result<&'a str, String> {
    req.get(k).and_then(|v| v.as_str()).ok_or_else(|| format!("missing '{k}'"))
}

fn engine_call(ctx: &Ctx, mk: impl FnOnce(Reply) -> Cmd) -> Result<Value, String> {
    let (tx, rx) = std::sync::mpsc::channel();
    ctx.tx.send(Msg::Cmd(mk(tx))).map_err(|_| "engine stopped".to_string())?;
    rx.recv_timeout(Duration::from_secs(3)).map_err(|_| "engine did not answer".to_string())?
}

fn cmd_(ctx: &Ctx, c: Cmd) -> Result<Value, String> { ctx.tx.send(Msg::Cmd(c)).map_err(|_| "engine stopped".to_string())?; Ok(json!("ok")) }

fn handle(ctx: &Ctx, cmd: &str, req: &Value) -> Result<Value, String> {
    let p = &ctx.paths;
    match cmd {
        "ping" => Ok(json!("pong")),
        "status" => Ok(serde_json::to_value(&*ctx.status.lock().unwrap()).unwrap_or(Value::Null)),
        "diagnostics" => { let st = ctx.status.lock().unwrap().clone(); Ok(json!({"latency":st.latency,"events":st.events,"backend":st.backend,"devices":st.devices,"display":st.display})) }
        "list_profiles" => Ok(json!(store::list(p))),
        "get_profile" => { let pkg = s(req, "package")?; let prof = store::load(p, pkg).map_err(|e| e.to_string())?; serde_json::to_value(prof).map_err(|e| e.to_string()) }
        "put_profile" => {
            let mut prof: Profile = serde_json::from_value(req.get("profile").cloned().ok_or("missing 'profile'")?).map_err(|e| format!("invalid profile: {e}"))?;
            if let Some(pkg) = req.get("package").and_then(|v| v.as_str()) { prof.meta.package = pkg.to_string(); }
            store::save(p, &mut prof).map_err(|e| e.to_string())?;
            let pkg = prof.meta.package.clone();
            let _ = ctx.tx.send(Msg::Cmd(Cmd::ReloadProfile(Some(pkg.clone()))));
            Ok(json!({"package":pkg,"revision":prof.meta.revision}))
        }
        "delete_profile" => { let pkg = s(req, "package")?; store::delete(p, pkg).map_err(|e| e.to_string())?; let _ = ctx.tx.send(Msg::Cmd(Cmd::ReloadProfile(Some(pkg.to_string())))); Ok(json!("deleted")) }
        "clone_profile" => { store::clone(p, s(req, "from")?, s(req, "to")?).map_err(|e| e.to_string())?; Ok(json!("cloned")) }
        "export_profile" => { let t = store::load_text(p, s(req, "package")?).map_err(|e| e.to_string())?; Ok(json!({"toml":t})) }
        "import_profile" => {
            let name = store::import_text(p, req.get("package").and_then(|v| v.as_str()), s(req, "toml")?, req.get("overwrite").and_then(|v| v.as_bool()).unwrap_or(false)).map_err(|e| e.to_string())?;
            let _ = ctx.tx.send(Msg::Cmd(Cmd::ReloadProfile(Some(name.clone()))));
            Ok(json!({"package":name}))
        }
        "profile_history" => Ok(json!(store::history(p, s(req, "package")?))),
        "rollback_profile" => { let pkg = s(req, "package")?; store::rollback(p, pkg, s(req, "entry")?).map_err(|e| e.to_string())?; let _ = ctx.tx.send(Msg::Cmd(Cmd::ReloadProfile(Some(pkg.to_string())))); Ok(json!("rolled back")) }
        "reload" => cmd_(ctx, Cmd::ReloadProfile(req.get("package").and_then(|v| v.as_str()).map(String::from))),
        "set_active" => cmd_(ctx, Cmd::SetActive(s(req, "package")?.to_string())),
        "enable" => cmd_(ctx, Cmd::Enable(req.get("on").and_then(|v| v.as_bool()).unwrap_or(true))),
        "overlay" => {
            if let Some(v) = req.get("visible").and_then(|v| v.as_bool()) { cmd_(ctx, Cmd::OverlayVisible(v))?; }
            if let Some(m) = req.get("mode").and_then(|v| v.as_str()) { if m != "edit" && m != "run" { return Err("mode must be edit or run".into()); } cmd_(ctx, Cmd::OverlayMode(m.to_string()))?; }
            Ok(json!("ok"))
        }
        "macro_list" => {
            let pkg = ctx.status.lock().unwrap().package.clone();
            let prof = store::load(p, &pkg).map_err(|e| e.to_string())?;
            Ok(json!(prof.macros.iter().map(|m| json!({"id":m.id,"name":m.name,"steps":m.steps.len(),"loop_count":m.loop_count,"mode":m.mode})).collect::<Vec<_>>()))
        }
        "macro_start" => { let id = s(req, "macro").or_else(|_| s(req, "id"))?.to_string(); engine_call(ctx, |r| Cmd::MacroStart(id, r)) }
        "macro_stop" => cmd_(ctx, Cmd::MacroStop),
        "macro_record_start" => { let n = s(req, "name")?.to_string(); engine_call(ctx, |r| Cmd::RecordStart(n, r)) }
        "macro_record_stop" => engine_call(ctx, Cmd::RecordStop),
        "panic" => cmd_(ctx, Cmd::Panic),
        "shutdown" => cmd_(ctx, Cmd::Shutdown),
        other => Err(format!("unknown command '{other}'")),
    }
}
