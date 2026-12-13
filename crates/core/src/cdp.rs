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

/// Metro (RN 0.74+) rejects debugger sockets unless `Origin` is Metro's own origin or a loopback
/// host, so derive it from the target's `ws://host:port/...` URL.
pub fn origin_for(ws_url: &str) -> Option<String> {
    let (scheme, rest) = ws_url.split_once("://")?;
    let scheme = match scheme {
        "ws" => "http",
        "wss" => "https",
        _ => return None,
    };
    let authority = rest.split(['/', '?', '#']).next().filter(|a| !a.is_empty())?;
    Some(format!("{scheme}://{authority}"))
}

impl CdpClient {
    pub async fn connect(ws_url: &str) -> Result<Self> {
        use tokio_tungstenite::tungstenite::{client::IntoClientRequest, http::HeaderValue};
        let mut request = ws_url.into_client_request()?;
        if let Some(origin) = origin_for(ws_url).and_then(|o| HeaderValue::from_str(&o).ok()) {
            request.headers_mut().insert("Origin", origin);
        }
        let (ws, _) = tokio_tungstenite::connect_async(request).await?;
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

#[cfg(test)]
mod tests {
    use super::origin_for;

    #[test]
    fn origin_from_metro_ws_url() {
        assert_eq!(
            origin_for("ws://localhost:8081/inspector/debug?device=abc&page=1").as_deref(),
            Some("http://localhost:8081")
        );
        assert_eq!(origin_for("ws://127.0.0.1:8081/inspector/debug").as_deref(), Some("http://127.0.0.1:8081"));
        assert_eq!(origin_for("wss://[::1]:8081/x").as_deref(), Some("https://[::1]:8081"));
        assert_eq!(origin_for("ws://localhost:8081?x=1").as_deref(), Some("http://localhost:8081"));
    }

    #[test]
    fn origin_rejects_bad_urls() {
        assert_eq!(origin_for("http://localhost:8081/x"), None);
        assert_eq!(origin_for("localhost:8081"), None);
        assert_eq!(origin_for("ws:///path"), None);
    }
}
