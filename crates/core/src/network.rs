use crate::cdp::{CdpClient, CdpEvent};
use crate::Result;
use serde::Serialize;
use serde_json::{json, Value};
use std::collections::HashMap;

#[derive(Debug, Clone, Default, Serialize)]
pub struct NetworkEntry {
    pub id: String,
    pub url: String,
    pub method: String,
    pub request_headers: Value,
    pub request_body: Option<String>,
    pub status: Option<u16>,
    pub mime_type: Option<String>,
    pub response_headers: Value,
    pub encoded_size: Option<f64>,
    pub started_at: f64,
    pub finished_at: Option<f64>,
    pub error: Option<String>,
}

/// Merges `Network.*` CDP events (emitted natively by recent RN) into per-request entries.
#[derive(Default)]
pub struct NetworkStore {
    entries: HashMap<String, NetworkEntry>,
    order: Vec<String>,
}

impl NetworkStore {
    pub fn entries(&self) -> impl Iterator<Item = &NetworkEntry> {
        self.order.iter().filter_map(|id| self.entries.get(id))
    }

    /// Returns the id of the updated entry, if the event was a network event.
    pub fn apply(&mut self, ev: &CdpEvent) -> Option<String> {
        let p = &ev.params;
        let id = p.get("requestId")?.as_str()?.to_string();
        let ts = p.get("timestamp").and_then(Value::as_f64).unwrap_or(0.0);
        match ev.method.as_str() {
            "Network.requestWillBeSent" => {
                let req = p.get("request")?;
                let e = NetworkEntry {
                    id: id.clone(),
                    url: req.get("url")?.as_str()?.to_string(),
                    method: req.get("method").and_then(Value::as_str).unwrap_or("GET").to_string(),
                    request_headers: req.get("headers").cloned().unwrap_or(Value::Null),
                    request_body: req.get("postData").and_then(Value::as_str).map(String::from),
                    started_at: ts,
                    ..Default::default()
                };
                if self.entries.insert(id.clone(), e).is_none() {
                    self.order.push(id.clone());
                }
            }
            "Network.responseReceived" => {
                let e = self.entries.get_mut(&id)?;
                let r = p.get("response")?;
                e.status = r.get("status").and_then(Value::as_u64).map(|s| s as u16);
                e.mime_type = r.get("mimeType").and_then(Value::as_str).map(String::from);
                e.response_headers = r.get("headers").cloned().unwrap_or(Value::Null);
            }
            "Network.loadingFinished" => {
                let e = self.entries.get_mut(&id)?;
                e.finished_at = Some(ts);
                e.encoded_size = p.get("encodedDataLength").and_then(Value::as_f64);
            }
            "Network.loadingFailed" => {
                let e = self.entries.get_mut(&id)?;
                e.finished_at = Some(ts);
                e.error = p.get("errorText").and_then(Value::as_str).map(String::from);
            }
            _ => return None,
        }
        Some(id)
    }
}

pub async fn enable(client: &CdpClient) -> Result<()> {
    client.send("Network.enable", json!({})).await.map(|_| ())
}

pub async fn response_body(client: &CdpClient, request_id: &str) -> Result<Value> {
    client.send("Network.getResponseBody", json!({ "requestId": request_id })).await
}

/// JS heap usage in bytes: `{ usedSize, totalSize }`.
pub async fn heap_usage(client: &CdpClient) -> Result<Value> {
    client.send("Runtime.getHeapUsage", json!({})).await
}

pub async fn collect_garbage(client: &CdpClient) -> Result<Value> {
    client.send("HeapProfiler.collectGarbage", json!({})).await
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ev(method: &str, params: Value) -> CdpEvent {
        CdpEvent { method: method.into(), params }
    }

    #[test]
    fn merges_request_lifecycle() {
        let mut s = NetworkStore::default();
        s.apply(&ev("Network.requestWillBeSent", json!({"requestId":"1","timestamp":1.0,"request":{"url":"https://a.io","method":"POST"}})));
        s.apply(&ev("Network.responseReceived", json!({"requestId":"1","response":{"status":201,"mimeType":"application/json"}})));
        s.apply(&ev("Network.loadingFinished", json!({"requestId":"1","timestamp":2.0,"encodedDataLength":42.0})));
        let e = s.entries().next().unwrap();
        assert_eq!((e.method.as_str(), e.status, e.finished_at), ("POST", Some(201), Some(2.0)));
    }
}
