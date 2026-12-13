use crate::cdp::{CdpClient, CdpEvent};
use crate::{Error, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

/// Name of the `Runtime.addBinding` channel the in-app adapter uses to talk to the devtools.
pub const BINDING: &str = "__rndt_send";
/// Global object installed by the adapter package, used for tool -> app commands.
pub const GLOBAL: &str = "globalThis.__RNDT__";

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum StateMessage {
    Register { store: String, library: String, writable: bool },
    Snapshot {
        store: String,
        state: Value,
        #[serde(default)]
        seq: Option<u64>,
    },
    Update {
        store: String,
        state: Value,
        action: Option<Value>,
        #[serde(default)]
        seq: Option<u64>,
    },
    /// Incremental update: `ops` apply on top of the state at `base_seq`.
    Patch {
        store: String,
        seq: u64,
        #[serde(rename = "baseSeq")]
        base_seq: u64,
        #[serde(default)]
        action: Option<Value>,
        ops: Value,
    },
}

pub async fn enable(client: &CdpClient) -> Result<()> {
    client.send("Runtime.enable", json!({})).await?;
    client.send("Runtime.addBinding", json!({ "name": BINDING })).await?;
    // Ask already-registered stores to (re)announce themselves, e.g. after a reload.
    eval(client, &format!("{GLOBAL}&&{GLOBAL}.announce()")).await.map(|_| ())
}

/// Parses a `Runtime.bindingCalled` event into a state message.
pub fn parse_event(ev: &CdpEvent) -> Option<StateMessage> {
    if ev.method != "Runtime.bindingCalled" || ev.params.get("name")?.as_str()? != BINDING {
        return None;
    }
    serde_json::from_str(ev.params.get("payload")?.as_str()?).ok()
}

async fn eval(client: &CdpClient, expr: &str) -> Result<Value> {
    let r = client
        .send("Runtime.evaluate", json!({ "expression": expr, "returnByValue": true }))
        .await?;
    if let Some(ex) = r.get("exceptionDetails") {
        return Err(Error::Cdp(ex.to_string()));
    }
    Ok(r.pointer("/result/value").cloned().unwrap_or(Value::Null))
}

/// Asks the adapter to send a full snapshot (resetting its patch baseline). It arrives as a `Snapshot` message.
pub async fn resync(client: &CdpClient, store: &str) -> Result<()> {
    let expr = format!("{GLOBAL}.resync({})", json!(store));
    eval(client, &expr).await.map(|_| ())
}

pub async fn get_state(client: &CdpClient, store: &str) -> Result<Value> {
    eval(client, &format!("{GLOBAL}.getState({})", json!(store))).await
}

/// Sets the value at `path` inside the store's state (injection).
pub async fn set_path(client: &CdpClient, store: &str, path: &[String], value: &Value) -> Result<()> {
    let expr = format!("{GLOBAL}.setPath({}, {}, {})", json!(store), json!(path), value);
    eval(client, &expr).await.map(|_| ())
}

pub async fn replace_state(client: &CdpClient, store: &str, state: &Value) -> Result<()> {
    eval(client, &format!("{GLOBAL}.replaceState({}, {})", json!(store), state)).await.map(|_| ())
}

pub async fn dispatch(client: &CdpClient, store: &str, action: &Value) -> Result<()> {
    eval(client, &format!("{GLOBAL}.dispatch({}, {})", json!(store), action)).await.map(|_| ())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_binding_payload() {
        let payload = json!({"type":"update","store":"main","state":{"n":1},"action":null}).to_string();
        let ev = CdpEvent {
            method: "Runtime.bindingCalled".into(),
            params: json!({"name": BINDING, "payload": payload}),
        };
        assert!(matches!(parse_event(&ev), Some(StateMessage::Update { .. })));
    }

    fn parse(v: Value) -> Option<StateMessage> {
        let ev = CdpEvent {
            method: "Runtime.bindingCalled".into(),
            params: json!({"name": BINDING, "payload": v.to_string()}),
        };
        parse_event(&ev)
    }

    #[test]
    fn legacy_snapshot_and_update_without_seq() {
        assert!(matches!(
            parse(json!({"type":"snapshot","store":"s","state":{}})),
            Some(StateMessage::Snapshot { seq: None, .. })
        ));
        assert!(matches!(
            parse(json!({"type":"update","store":"s","state":1})),
            Some(StateMessage::Update { seq: None, action: None, .. })
        ));
    }

    #[test]
    fn seq_on_full_messages() {
        assert!(matches!(
            parse(json!({"type":"update","store":"s","state":1,"action":null,"seq":7})),
            Some(StateMessage::Update { seq: Some(7), .. })
        ));
    }

    #[test]
    fn parses_patch() {
        let m = parse(json!({"type":"patch","store":"s","seq":3,"baseSeq":2,"action":{"type":"x"},
            "ops":[{"op":"replace","path":"/a~1b","value":1}]}));
        match m {
            Some(StateMessage::Patch { seq: 3, base_seq: 2, action: Some(_), ops, .. }) => {
                assert_eq!(ops[0]["path"], "/a~1b");
            }
            other => panic!("unexpected {other:?}"),
        }
    }
}
