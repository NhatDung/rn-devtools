use futures_util::{SinkExt, StreamExt};
use rndt_core::{cdp::CdpClient, network::NetworkStore, state};
use serde_json::{json, Value};
use tokio::net::TcpListener;
use tokio_tungstenite::tungstenite::Message;

/// Mock Hermes target: answers every request, and on `Runtime.addBinding` pushes a state event
/// and a Network event so the client path is exercised end to end.
async fn mock_target() -> String {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        let (sock, _) = listener.accept().await.unwrap();
        let mut ws = tokio_tungstenite::accept_async(sock).await.unwrap();
        while let Some(Ok(Message::Text(t))) = ws.next().await {
            let req: Value = serde_json::from_str(&t).unwrap();
            let id = req["id"].clone();
            let method = req["method"].as_str().unwrap().to_string();
            let result = if method == "Runtime.evaluate" {
                json!({"result": {"value": {"n": 1}}})
            } else {
                json!({})
            };
            ws.send(Message::text(json!({"id": id, "result": result}).to_string())).await.unwrap();
            if method == "Runtime.addBinding" {
                let payload = json!({"type":"update","store":"main","state":{"n":2},"action":{"type":"inc"}}).to_string();
                for ev in [
                    json!({"method":"Runtime.bindingCalled","params":{"name":state::BINDING,"payload":payload}}),
                    json!({"method":"Network.requestWillBeSent","params":{"requestId":"7","timestamp":1.0,"request":{"url":"https://x.io","method":"GET"}}}),
                ] {
                    ws.send(Message::text(ev.to_string())).await.unwrap();
                }
            }
        }
    });
    format!("ws://{addr}")
}

#[tokio::test]
async fn emits_closed_event_when_socket_drops() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        let (sock, _) = listener.accept().await.unwrap();
        drop(tokio_tungstenite::accept_async(sock).await.unwrap());
    });
    let client = CdpClient::connect(&format!("ws://{addr}")).await.unwrap();
    let mut events = client.subscribe();
    let ev = tokio::time::timeout(std::time::Duration::from_secs(2), events.recv())
        .await
        .expect("no close event")
        .unwrap();
    assert_eq!(ev.method, rndt_core::cdp::CLOSED_EVENT);
}

#[tokio::test]
async fn client_streams_state_and_network_events() {
    let client = CdpClient::connect(&mock_target().await).await.unwrap();
    let mut events = client.subscribe();
    state::enable(&client).await.unwrap();

    let mut store = NetworkStore::default();
    let (mut got_state, mut got_net) = (false, false);
    while !(got_state && got_net) {
        let ev = tokio::time::timeout(std::time::Duration::from_secs(2), events.recv())
            .await
            .expect("timed out")
            .unwrap();
        got_net |= store.apply(&ev).is_some();
        got_state |= state::parse_event(&ev).is_some();
    }
    assert_eq!(store.entries().next().unwrap().url, "https://x.io");
    assert_eq!(state::get_state(&client, "main").await.unwrap(), json!({"n": 1}));
}
