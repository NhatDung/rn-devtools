use rndt_core::{
    cdp::{CdpClient, CdpEvent, CLOSED_EVENT},
    console, discovery, frames, network,
    state::{self, StateMessage},
    Target,
};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex, Weak,
};
use std::time::Duration;
use tokio::sync::broadcast;

uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum DevtoolsError {
    #[error("{message}")]
    Failed { message: String },
}

impl From<rndt_core::Error> for DevtoolsError {
    fn from(e: rndt_core::Error) -> Self {
        Self::Failed { message: e.to_string() }
    }
}

impl From<serde_json::Error> for DevtoolsError {
    fn from(e: serde_json::Error) -> Self {
        Self::Failed { message: e.to_string() }
    }
}

#[derive(uniffi::Record)]
pub struct FrameInfo {
    pub seq: u64,
    pub start_us: f64,
    pub duration_ms: f64,
    pub has_screenshot: bool,
    pub idle: bool,
}

#[derive(uniffi::Record)]
pub struct ScreenshotInfo {
    pub seq: u64,
    pub mime: String,
    pub bytes: Vec<u8>,
}

#[derive(uniffi::Record)]
pub struct FrameRecordingInfo {
    pub start_us: f64,
    pub end_us: f64,
    pub frames: Vec<FrameInfo>,
    pub screenshots: Vec<ScreenshotInfo>,
    pub data_loss: bool,
    pub truncated: bool,
}

#[derive(uniffi::Record)]
pub struct TargetInfo {
    pub id: String,
    pub title: String,
    pub description: String,
    pub device_name: String,
    pub ws_url: String,
}

impl From<&TargetInfo> for Target {
    fn from(t: &TargetInfo) -> Self {
        Target {
            id: t.id.clone(),
            title: t.title.clone(),
            description: t.description.clone(),
            ws_url: t.ws_url.clone(),
            device_name: t.device_name.clone(),
        }
    }
}

/// Network entry; headers are JSON strings to keep the FFI surface flat.
/// `id` is unique across reconnects; `request_id` is the raw CDP id (valid for the current session).
#[derive(uniffi::Record)]
pub struct NetworkEntryInfo {
    pub id: String,
    pub request_id: String,
    pub url: String,
    pub method: String,
    pub request_headers_json: String,
    pub request_body: Option<String>,
    pub status: Option<u16>,
    pub mime_type: Option<String>,
    pub response_headers_json: String,
    pub encoded_size: Option<f64>,
    pub started_at: f64,
    pub finished_at: Option<f64>,
    pub error: Option<String>,
}

impl NetworkEntryInfo {
    fn new(e: &network::NetworkEntry, generation: u32) -> Self {
        Self {
            id: format!("{generation}-{}", e.id),
            request_id: e.id.clone(),
            url: e.url.clone(),
            method: e.method.clone(),
            request_headers_json: e.request_headers.to_string(),
            request_body: e.request_body.clone(),
            status: e.status,
            mime_type: e.mime_type.clone(),
            response_headers_json: e.response_headers.to_string(),
            encoded_size: e.encoded_size,
            started_at: e.started_at,
            finished_at: e.finished_at,
            error: e.error.clone(),
        }
    }
}

#[derive(uniffi::Enum)]
pub enum StateEventKind {
    Register { library: String, writable: bool },
    Snapshot,
    Update,
    /// `state_json` is None; `patch_json` holds the ops array.
    Patch,
}

#[derive(uniffi::Record)]
pub struct StateEventInfo {
    pub store: String,
    pub kind: StateEventKind,
    pub state_json: Option<String>,
    pub action_json: Option<String>,
    pub seq: Option<u64>,
    pub base_seq: Option<u64>,
    pub patch_json: Option<String>,
}

impl From<StateMessage> for StateEventInfo {
    fn from(m: StateMessage) -> Self {
        match m {
            StateMessage::Register { store, library, writable } => Self {
                store,
                kind: StateEventKind::Register { library, writable },
                state_json: None,
                action_json: None,
                seq: None,
                base_seq: None,
                patch_json: None,
            },
            StateMessage::Snapshot { store, state, seq } => Self {
                store,
                kind: StateEventKind::Snapshot,
                state_json: Some(state.to_string()),
                action_json: None,
                seq,
                base_seq: None,
                patch_json: None,
            },
            StateMessage::Update { store, state, action, seq } => Self {
                store,
                kind: StateEventKind::Update,
                state_json: Some(state.to_string()),
                action_json: action.filter(|a| !a.is_null()).map(|a| a.to_string()),
                seq,
                base_seq: None,
                patch_json: None,
            },
            StateMessage::Patch { store, seq, base_seq, action, ops } => Self {
                store,
                kind: StateEventKind::Patch,
                state_json: None,
                action_json: action.filter(|a| !a.is_null()).map(|a| a.to_string()),
                seq: Some(seq),
                base_seq: Some(base_seq),
                patch_json: Some(ops.to_string()),
            },
        }
    }
}

#[derive(uniffi::Enum)]
pub enum ConnectionStatus {
    Connected,
    Reconnecting { attempt: u32 },
    Disconnected,
}

#[uniffi::export(callback_interface)]
pub trait DevtoolsListener: Send + Sync {
    fn on_network(&self, entry: NetworkEntryInfo);
    fn on_state(&self, event: StateEventInfo);
    fn on_console(&self, entry: ConsoleEntryInfo);
    fn on_connection(&self, status: ConnectionStatus);
}

#[derive(uniffi::Record)]
pub struct ConsoleEntryInfo {
    pub level: String,
    pub text: String,
    pub timestamp: f64,
    pub stack: Option<String>,
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn list_targets(metro_url: String) -> Result<Vec<TargetInfo>, DevtoolsError> {
    Ok(discovery::list_targets(&metro_url)
        .await?
        .into_iter()
        .map(|t| TargetInfo {
            id: t.id,
            title: t.title,
            description: t.description,
            device_name: t.device_name,
            ws_url: t.ws_url,
        })
        .collect())
}

/// Read-only liveness signals for one target, used to tell the real app runtime from leftovers.
#[derive(uniffi::Record)]
pub struct TargetProbe {
    pub id: String,
    pub reachable: bool,
    pub uptime_ms: Option<f64>,
    /// Mounted React roots, or -1 if the React DevTools hook is unavailable.
    pub react_roots: Option<i32>,
    /// Console/Network events observed during the listen window.
    pub events: u32,
}

const PROBE_EXPR: &str = r#"JSON.stringify({
  up: Math.round(globalThis.performance && performance.now ? performance.now() : 0),
  roots: (function () {
    try {
      var h = globalThis.__REACT_DEVTOOLS_GLOBAL_HOOK__;
      if (!h || !h.getFiberRoots || !h.renderers) return -1;
      var n = 0;
      h.renderers.forEach(function (_r, id) { n += h.getFiberRoots(id).size; });
      return n;
    } catch (e) { return -1; }
  })()
})"#;

async fn probe_one(t: &TargetInfo, listen: Duration) -> TargetProbe {
    let mut out = TargetProbe { id: t.id.clone(), reachable: false, uptime_ms: None, react_roots: None, events: 0 };
    let Ok(client) = CdpClient::connect(&t.ws_url).await else { return out };
    let mut events = client.subscribe();
    client.identify().await;
    out.reachable = client.send("Runtime.enable", serde_json::json!({})).await.is_ok();
    if let Ok(r) = client
        .send("Runtime.evaluate", serde_json::json!({ "expression": PROBE_EXPR, "returnByValue": true }))
        .await
    {
        if let Some(v) = r
            .pointer("/result/value")
            .and_then(|v| v.as_str())
            .and_then(|s| serde_json::from_str::<serde_json::Value>(s).ok())
        {
            out.uptime_ms = v.get("up").and_then(|x| x.as_f64());
            out.react_roots = v.get("roots").and_then(|x| x.as_i64()).map(|x| x as i32);
        }
    }
    let _ = tokio::time::timeout(listen, async {
        while let Ok(ev) = events.recv().await {
            if ev.method == CLOSED_EVENT {
                break;
            }
            if ev.method == "Runtime.consoleAPICalled" || ev.method.starts_with("Network.") {
                out.events += 1;
            }
        }
    })
    .await;
    client.close();
    out
}

/// Probes targets one at a time. Metro keeps a single debugger per device, so each probe replaces
/// the previous one; callers must not run this while a session is connected.
#[uniffi::export(async_runtime = "tokio")]
pub async fn probe_targets(targets: Vec<TargetInfo>) -> Vec<TargetProbe> {
    let mut results = Vec::new();
    for t in &targets {
        results.push(probe_one(t, Duration::from_millis(2500)).await);
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
    results
}

#[derive(uniffi::Object)]
pub struct Devtools {
    client: Mutex<Option<CdpClient>>,
    stopped: AtomicBool,
}

type Session = (CdpClient, broadcast::Receiver<CdpEvent>);

/// Opens a socket and enables the Hermes domains. The receiver is subscribed before enabling so
/// the initial store announcements aren't missed.
async fn open(ws_url: &str) -> Result<Session, DevtoolsError> {
    let client = CdpClient::connect(ws_url).await?;
    let events = client.subscribe();
    client.identify().await;
    // Network.enable may be unsupported; events still flow, and state bridging is independent.
    let _ = network::enable(&client).await;
    state::enable(&client).await?;
    Ok((client, events))
}

/// After an app reload Metro issues a new page id, so rediscover the target before reconnecting.
async fn reopen(metro_url: &str, target: &mut Target) -> Result<Session, DevtoolsError> {
    let all = discovery::list_targets(metro_url).await?;
    let next = discovery::find_successor(&all, target)
        .ok_or_else(|| DevtoolsError::Failed { message: "target not found".into() })?
        .clone();
    let session = open(&next.ws_url).await?;
    *target = next;
    Ok(session)
}

async fn pump(mut events: broadcast::Receiver<CdpEvent>, listener: &Arc<dyn DevtoolsListener>, generation: u32) {
    let mut store = network::NetworkStore::default();
    loop {
        let ev = match events.recv().await {
            Ok(ev) if ev.method == CLOSED_EVENT => return,
            Ok(ev) => ev,
            Err(broadcast::error::RecvError::Lagged(_)) => continue,
            Err(_) => return,
        };
        if let Some(id) = store.apply(&ev) {
            if let Some(e) = store.entries().find(|e| e.id == id) {
                listener.on_network(NetworkEntryInfo::new(e, generation));
            }
        } else if let Some(msg) = state::parse_event(&ev) {
            listener.on_state(msg.into());
        } else if let Some(c) = console::parse_event(&ev) {
            listener.on_console(ConsoleEntryInfo {
                level: c.level,
                text: c.text,
                timestamp: c.timestamp,
                stack: c.stack,
            });
        }
    }
}

async fn supervise(
    me: Weak<Devtools>,
    metro_url: String,
    mut target: Target,
    listener: Arc<dyn DevtoolsListener>,
    first: Session,
) {
    let (mut generation, mut attempt, mut current) = (1u32, 0u32, Some(first));
    loop {
        if let Some((client, events)) = current.take() {
            let Some(d) = me.upgrade() else { return };
            *d.client.lock().unwrap() = Some(client);
            drop(d);
            listener.on_connection(ConnectionStatus::Connected);
            pump(events, &listener, generation).await;
        }
        match me.upgrade() {
            Some(d) => {
                *d.client.lock().unwrap() = None;
                if d.stopped.load(Ordering::SeqCst) {
                    break;
                }
            }
            None => break,
        }
        attempt += 1;
        listener.on_connection(ConnectionStatus::Reconnecting { attempt });
        let backoff = (500u64 << attempt.min(4)).min(5000);
        tokio::time::sleep(Duration::from_millis(backoff)).await;
        if let Ok(session) = reopen(&metro_url, &mut target).await {
            generation += 1;
            attempt = 0;
            current = Some(session);
        }
    }
    listener.on_connection(ConnectionStatus::Disconnected);
}

impl Devtools {
    fn client(&self) -> Result<CdpClient, DevtoolsError> {
        self.client
            .lock()
            .unwrap()
            .clone()
            .ok_or_else(|| DevtoolsError::Failed { message: "not connected (reconnecting…)".into() })
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl Devtools {
    /// Connects to a target and keeps the session alive across app reloads, streaming to `listener`.
    #[uniffi::constructor]
    pub async fn connect(
        metro_url: String,
        target: TargetInfo,
        listener: Box<dyn DevtoolsListener>,
    ) -> Result<Arc<Self>, DevtoolsError> {
        let first = open(&target.ws_url).await?;
        let this = Arc::new(Self { client: Mutex::new(None), stopped: AtomicBool::new(false) });
        let listener: Arc<dyn DevtoolsListener> = Arc::from(listener);
        tokio::spawn(supervise(Arc::downgrade(&this), metro_url, (&target).into(), listener, first));
        Ok(this)
    }

    /// Stops reconnecting and closes the current socket.
    pub fn disconnect(&self) {
        self.stopped.store(true, Ordering::SeqCst);
        if let Some(c) = self.client.lock().unwrap().as_ref() {
            c.close();
        }
    }

    pub async fn response_body(&self, request_id: String) -> Result<String, DevtoolsError> {
        Ok(network::response_body(&self.client()?, &request_id).await?.to_string())
    }

    /// Returns `{"usedSize":..,"totalSize":..}` in bytes.
    pub async fn heap_usage(&self) -> Result<String, DevtoolsError> {
        Ok(network::heap_usage(&self.client()?).await?.to_string())
    }

    pub async fn collect_garbage(&self) -> Result<(), DevtoolsError> {
        network::collect_garbage(&self.client()?).await?;
        Ok(())
    }

    pub async fn get_state(&self, store: String) -> Result<String, DevtoolsError> {
        Ok(state::get_state(&self.client()?, &store).await?.to_string())
    }

    pub async fn set_path(&self, store: String, path: Vec<String>, value_json: String) -> Result<(), DevtoolsError> {
        let value = serde_json::from_str(&value_json)?;
        Ok(state::set_path(&self.client()?, &store, &path, &value).await?)
    }

    /// Asks the adapter to resend a full snapshot; it arrives through `on_state`.
    pub async fn resync_state(&self, store: String) -> Result<(), DevtoolsError> {
        Ok(state::resync(&self.client()?, &store).await?)
    }

    pub async fn replace_state(&self, store: String, state_json: String) -> Result<(), DevtoolsError> {
        let value = serde_json::from_str(&state_json)?;
        Ok(state::replace_state(&self.client()?, &store, &value).await?)
    }

    pub async fn dispatch(&self, store: String, action_json: String) -> Result<(), DevtoolsError> {
        let value = serde_json::from_str(&action_json)?;
        Ok(state::dispatch(&self.client()?, &store, &value).await?)
    }

    /// Starts a Fusebox Tracing session for frame timings and screenshots.
    pub async fn start_frame_recording(&self) -> Result<(), DevtoolsError> {
        match frames::start(&self.client()?).await {
            Ok(()) => Ok(()),
            Err(e) => match frames::explain_start_error(&e.to_string()) {
                Some(m) => Err(DevtoolsError::Failed { message: m.into() }),
                None => Err(e.into()),
            },
        }
    }

    /// Ends the session and returns the parsed frames and screenshots (delivered in one batch).
    pub async fn stop_frame_recording(&self) -> Result<FrameRecordingInfo, DevtoolsError> {
        let rec = frames::stop_and_collect(&self.client()?).await?;
        Ok(FrameRecordingInfo {
            start_us: rec.start_us,
            end_us: rec.end_us,
            frames: rec
                .frames
                .into_iter()
                .map(|f| FrameInfo {
                    seq: f.seq,
                    start_us: f.start_us,
                    duration_ms: f.duration_ms,
                    has_screenshot: f.has_screenshot,
                    idle: f.idle,
                })
                .collect(),
            screenshots: rec
                .screenshots
                .into_iter()
                .map(|s| ScreenshotInfo { seq: s.seq, mime: frames::detect_mime(&s.bytes).into(), bytes: s.bytes })
                .collect(),
            data_loss: rec.data_loss,
            truncated: rec.truncated,
        })
    }
}
