use rndt_core::{cdp::CdpClient, discovery, network, state};

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let metro = std::env::args().nth(1).unwrap_or_else(|| "http://localhost:8081".into());
    let targets = discovery::list_targets(&metro).await?;
    for (i, t) in targets.iter().enumerate() {
        println!("[{i}] {} ({}) {}", t.title, t.device_name, t.description);
    }
    let index = std::env::var("RNDT_INDEX").ok().and_then(|s| s.parse::<usize>().ok()).unwrap_or(0);
    let target = targets.get(index).ok_or("no such target")?;
    println!("using [{index}] {}", target.id);
    let client = CdpClient::connect(&target.ws_url).await?;
    client.identify().await;
    let mut events = client.subscribe();

    // Spike questions: does this RN/Hermes emit Network.*, and does Runtime.addBinding work?
    match network::enable(&client).await {
        Ok(()) => println!("Network.enable: supported"),
        Err(e) => println!("Network.enable: NOT supported ({e}) -> need JS interceptor fallback"),
    }
    match state::enable(&client).await {
        Ok(()) => println!("Runtime.addBinding: supported"),
        Err(e) => println!("Runtime.addBinding: failed ({e})"),
    }

    let mut store = network::NetworkStore::default();
    if let Ok(expr) = std::env::var("RNDT_EVAL") {
        let r = client.send("Runtime.evaluate", serde_json::json!({ "expression": expr, "returnByValue": true })).await;
        println!("eval -> {r:?}");
    }
    let deadline = std::env::var("RNDT_SECS").ok().and_then(|s| s.parse::<u64>().ok());
    let started = std::time::Instant::now();
    loop {
        let ev = match deadline {
            Some(secs) => {
                let left = std::time::Duration::from_secs(secs).saturating_sub(started.elapsed());
                match tokio::time::timeout(left, events.recv()).await {
                    Ok(Ok(ev)) => ev,
                    _ => break,
                }
            }
            None => match events.recv().await {
                Ok(ev) => ev,
                Err(_) => break,
            },
        };
        if std::env::var("RNDT_RAW").is_ok() {
            println!("event {}", ev.method);
        }
        if let Some(id) = store.apply(&ev) {
            if let Some(e) = store.entries().find(|e| e.id == id) {
                println!("net  {} {} -> {:?}", e.method, e.url, e.status);
            }
        } else if let Some(msg) = state::parse_event(&ev) {
            println!("state {}", serde_json::to_string(&msg)?);
        } else if let Some(c) = rndt_core::console::parse_event(&ev) {
            println!("console[{}] {}", c.level, c.text);
        }
    }
    Ok(())
}
