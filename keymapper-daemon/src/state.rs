//! State shared between the engine, IPC server and CLI: status snapshot, event bus, engine commands.

use serde::Serialize;
use std::sync::mpsc::{Sender, SyncSender};
use std::sync::{Arc, Mutex};

#[derive(Serialize, Clone, Debug, Default)]
pub struct Latency {
    pub samples: usize,
    pub avg_us: u64,
    pub p95_us: u64,
    pub max_us: u64,
}

#[derive(Serialize, Clone, Debug, Default)]
pub struct Status {
    pub version: String,
    pub enabled: bool,
    pub aim_on: bool,
    pub package: String,
    pub profile_loaded: bool,
    pub profile_revision: u32,
    pub backend: String,
    pub display: (i32, i32),
    pub devices: Vec<String>,
    pub overlay_visible: bool,
    pub overlay_mode: String,
    pub recording: Option<String>,
    pub macro_running: Option<String>,
    pub last_error: String,
    pub latency: Latency,
    pub events: u64,
}

pub type SharedStatus = Arc<Mutex<Status>>;

/// Fan-out of server-pushed events (JSON lines) to every subscribed IPC client.
#[derive(Clone, Default)]
pub struct Bus {
    subs: Arc<Mutex<Vec<SyncSender<String>>>>,
}

impl Bus {
    pub fn subscribe(&self) -> std::sync::mpsc::Receiver<String> {
        let (tx, rx) = std::sync::mpsc::sync_channel(256);
        self.subs.lock().unwrap().push(tx);
        rx
    }
    pub fn publish(&self, v: serde_json::Value) {
        let line = v.to_string();
        let mut subs = self.subs.lock().unwrap();
        subs.retain(|s| match s.try_send(line.clone()) {
            Ok(_) => true,
            Err(std::sync::mpsc::TrySendError::Full(_)) => true,   // slow client: drop this event, keep the client
            Err(_) => false,
        });
    }
}

pub type Reply = Sender<Result<serde_json::Value, String>>;

/// Commands the engine accepts from IPC, the focus tracker and main.
pub enum Cmd {
    Focus(String),
    Enable(bool),
    ReloadProfile(Option<String>),
    SetActive(String),
    MacroStart(String, Reply),
    MacroStop,
    RecordStart(String, Reply),
    RecordStop(Reply),
    Panic,
    OverlayVisible(bool),
    OverlayMode(String),
    Shutdown,
}

pub enum Msg {
    Host(crate::input::HostEvent),
    Cmd(Cmd),
}
