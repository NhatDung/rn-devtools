use crate::cdp::CdpEvent;
use serde::Serialize;
use serde_json::Value;

#[derive(Debug, Clone, Serialize)]
pub struct ConsoleEntry {
    pub level: String,
    pub text: String,
    pub timestamp: f64,
    pub stack: Option<String>,
}

fn render(arg: &Value) -> String {
    if let Some(v) = arg.get("value") {
        return match v {
            Value::String(s) => s.clone(),
            other => other.to_string(),
        };
    }
    if let Some(u) = arg.get("unserializableValue").and_then(Value::as_str) {
        return u.to_string();
    }
    arg.get("description")
        .or_else(|| arg.get("className"))
        .and_then(Value::as_str)
        .map(String::from)
        .unwrap_or_else(|| arg.get("type").and_then(Value::as_str).unwrap_or("").to_string())
}

fn stack_of(trace: Option<&Value>) -> Option<String> {
    let frames = trace?.get("callFrames")?.as_array()?;
    let lines: Vec<String> = frames
        .iter()
        .map(|f| {
            format!(
                "{} ({}:{}:{})",
                f.get("functionName").and_then(Value::as_str).filter(|s| !s.is_empty()).unwrap_or("<anonymous>"),
                f.get("url").and_then(Value::as_str).unwrap_or(""),
                f.get("lineNumber").and_then(Value::as_u64).unwrap_or(0) + 1,
                f.get("columnNumber").and_then(Value::as_u64).unwrap_or(0) + 1,
            )
        })
        .collect();
    (!lines.is_empty()).then(|| lines.join("\n"))
}

/// Converts `Runtime.consoleAPICalled` and `Runtime.exceptionThrown` events into console entries.
pub fn parse_event(ev: &CdpEvent) -> Option<ConsoleEntry> {
    let p = &ev.params;
    match ev.method.as_str() {
        "Runtime.consoleAPICalled" => {
            let text = p.get("args")?.as_array()?.iter().map(render).collect::<Vec<_>>().join(" ");
            Some(ConsoleEntry {
                level: p.get("type").and_then(Value::as_str).unwrap_or("log").to_string(),
                text,
                timestamp: p.get("timestamp").and_then(Value::as_f64).unwrap_or(0.0),
                stack: stack_of(p.get("stackTrace")),
            })
        }
        "Runtime.exceptionThrown" => {
            let d = p.get("exceptionDetails")?;
            let text = d
                .pointer("/exception/description")
                .or_else(|| d.get("text"))
                .and_then(Value::as_str)
                .unwrap_or("Uncaught exception")
                .to_string();
            Some(ConsoleEntry {
                level: "error".into(),
                text,
                timestamp: p.get("timestamp").and_then(Value::as_f64).unwrap_or(0.0),
                stack: stack_of(d.get("stackTrace")),
            })
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn formats_console_args() {
        let ev = CdpEvent {
            method: "Runtime.consoleAPICalled".into(),
            params: json!({"type":"warn","timestamp":5.0,"args":[{"type":"string","value":"hi"},{"type":"number","value":3},{"type":"object","description":"Object"}]}),
        };
        let e = parse_event(&ev).unwrap();
        assert_eq!((e.level.as_str(), e.text.as_str()), ("warn", "hi 3 Object"));
    }
}
