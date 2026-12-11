use crate::{Error, Result};
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex,
    },
};
use tokio::sync::{broadcast, mpsc, oneshot};
use tokio_tungstenite::tungstenite::Message;

#[derive(Debug, Clone)]
pub struct CdpEvent {
    pub method: String,
    pub params: Value,
}

/// Synthetic event emitted when the socket closes (the broadcast channel itself never closes
/// while a `CdpClient` clone is alive).
pub const CLOSED_EVENT: &str = "__closed";

type Pending = Arc<Mutex<HashMap<u64, oneshot::Sender<Result<Value>>>>>;

/// Minimal CDP client: request/response correlation plus a broadcast event stream.
#[derive(Clone)]
pub struct CdpClient {
    next_id: Arc<AtomicU64>,
    out: mpsc::UnboundedSender<Message>,
    pending: Pending,
    events: broadcast::Sender<CdpEvent>,
}

impl CdpClient {
    pub async fn connect(ws_url: &str) -> Result<Self> {
        let (ws, _) = tokio_tungstenite::connect_async(ws_url).await?;
        let (mut sink, mut stream) = ws.split();
        let (out, mut out_rx) = mpsc::unbounded_channel::<Message>();
        let (events, _) = broadcast::channel(4096);
        let pending: Pending = Default::default();

        tokio::spawn(async move {
            while let Some(msg) = out_rx.recv().await {
                let closing = matches!(msg, Message::Close(_));
                if sink.send(msg).await.is_err() || closing {
                    break;
                }
            }
        });

        let (p, ev) = (pending.clone(), events.clone());
        tokio::spawn(async move {
            while let Some(Ok(msg)) = stream.next().await {
                let Message::Text(text) = msg else { continue };
                let Ok(v) = serde_json::from_str::<Value>(&text) else { continue };
                if let Some(id) = v.get("id").and_then(Value::as_u64) {
                    if let Some(tx) = p.lock().unwrap().remove(&id) {
                        let res = match v.get("error") {
                            Some(e) => Err(Error::Cdp(e.to_string())),
                            None => Ok(v.get("result").cloned().unwrap_or(Value::Null)),
                        };
                        let _ = tx.send(res);
                    }
                } else if let Some(method) = v.get("method").and_then(Value::as_str) {
                    let _ = ev.send(CdpEvent {
                        method: method.to_string(),
                        params: v.get("params").cloned().unwrap_or(Value::Null),
                    });
                }
            }
            for (_, tx) in p.lock().unwrap().drain() {
                let _ = tx.send(Err(Error::Closed));
            }
            let _ = ev.send(CdpEvent { method: CLOSED_EVENT.into(), params: Value::Null });
        });

        Ok(Self { next_id: Arc::new(AtomicU64::new(1)), out, pending, events })
    }

    pub async fn send(&self, method: &str, params: Value) -> Result<Value> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = oneshot::channel();
        self.pending.lock().unwrap().insert(id, tx);
        let msg = json!({ "id": id, "method": method, "params": params });
        self.out.send(Message::text(msg.to_string())).map_err(|_| Error::Closed)?;
        rx.await.map_err(|_| Error::Closed)?
    }

    /// Identifies this client as a React Native DevTools ("Fusebox") client. RN's HostAgent shows
    /// an "unsupported debugging client" notice unless this is sent before `Runtime.enable`.
    pub async fn identify(&self) {
        let _ = self.send("FuseboxClient.setClientMetadata", json!({})).await;
    }

    /// Starts a graceful close; a `CLOSED_EVENT` is emitted once the socket is gone.
    pub fn close(&self) {
        let _ = self.out.send(Message::Close(None));
    }

    pub fn subscribe(&self) -> broadcast::Receiver<CdpEvent> {
        self.events.subscribe()
    }
}
