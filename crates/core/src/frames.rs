use crate::cdp::{CdpClient, CLOSED_EVENT};
use crate::{Error, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::time::Duration;
use tokio::sync::broadcast::error::RecvError;

pub const CATEGORIES: &str =
    "disabled-by-default-devtools.timeline.frame,disabled-by-default-devtools.screenshot,devtools.timeline";
pub const MAX_FRAMES: usize = 5000;
pub const MAX_SCREENSHOTS: usize = 300;
pub const MAX_RAW_SCREENSHOTS: usize = 1200;
pub const MAX_SCREENSHOT_BYTES: usize = 40 * 1024 * 1024;
const STOP_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Debug, Clone, PartialEq)]
pub struct Frame {
    pub seq: u64,
    pub start_us: f64,
    pub duration_ms: f64,
    pub has_screenshot: bool,
    pub idle: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Screenshot {
    pub seq: u64,
    pub ts: f64,
    pub bytes: Vec<u8>,
}

#[derive(Debug, Clone, Default)]
pub struct Recording {
    pub frames: Vec<Frame>,
    pub screenshots: Vec<Screenshot>,
    pub start_us: f64,
    pub end_us: f64,
    pub data_loss: bool,
    pub truncated: bool,
}

/// Accumulates Chrome trace events (`Tracing.dataCollected`) into frames and screenshots.
#[derive(Default)]
pub struct Collector {
    shots: Vec<(f64, u64, Vec<u8>)>,
    begin: HashMap<u64, f64>,
    draw: HashMap<u64, f64>,
    shot_bytes: usize,
    truncated: bool,
}

fn field<'a>(ev: &'a Value, key: &str) -> Option<&'a Value> {
    ev.pointer(&format!("/args/data/{key}"))
        .or_else(|| ev.pointer(&format!("/args/{key}")))
        .or_else(|| ev.get(key))
}

fn num(v: Option<&Value>) -> Option<f64> {
    let n = match v? {
        Value::Number(n) => n.as_u64().map(|u| u as f64).or_else(|| n.as_i64().map(|i| i as f64)).or_else(|| n.as_f64()),
        Value::String(s) => s.trim().parse::<f64>().ok(),
        _ => None,
    }?;
    n.is_finite().then_some(n)
}

fn seq_of(v: Option<&Value>) -> Option<u64> {
    let n = num(v)?;
    (n >= 0.0 && n.is_finite()).then_some(n as u64)
}

pub fn detect_mime(bytes: &[u8]) -> &'static str {
    if bytes.starts_with(&[0x89, 0x50, 0x4E, 0x47]) {
        "image/png"
    } else {
        "image/jpeg"
    }
}

fn even_indices(n: usize, k: usize) -> Vec<usize> {
    if k == 0 || n == 0 {
        return Vec::new();
    }
    if k >= n {
        return (0..n).collect();
    }
    if k == 1 {
        return vec![0];
    }
    (0..k).map(|i| i * (n - 1) / (k - 1)).collect()
}

impl Collector {
    pub fn push(&mut self, ev: &Value) {
        let Some(name) = ev.get("name").and_then(Value::as_str) else { return };
        match name {
            "BeginFrame" | "DrawFrame" => {
                let (Some(ts), Some(seq)) = (num(ev.get("ts")), seq_of(field(ev, "frameSeqId"))) else { return };
                let map = if name == "BeginFrame" { &mut self.begin } else { &mut self.draw };
                map.entry(seq).and_modify(|t| *t = t.min(ts)).or_insert(ts);
            }
            "Screenshot" => {
                let Some(ts) = num(ev.get("ts")) else { return };
                let Some(snap) = field(ev, "snapshot").and_then(Value::as_str) else { return };
                let Some(seq) = seq_of(field(ev, "frame_sequence")) else { return };
                let est = snap.len() / 4 * 3;
                if self.shots.len() >= MAX_RAW_SCREENSHOTS || self.shot_bytes + est > MAX_SCREENSHOT_BYTES {
                    self.truncated = true;
                    return;
                }
                let Ok(bytes) = STANDARD.decode(snap) else { return };
                self.shot_bytes += bytes.len();
                self.shots.push((ts, seq, bytes));
            }
            _ => {}
        }
    }

    pub fn finish(self, data_loss: bool) -> Recording {
        let mut truncated = self.truncated;

        let mut shots = self.shots;
        shots.sort_by(|a, b| a.0.total_cmp(&b.0));
        // Dedupe by seq, keeping the last (latest ts).
        let mut seen = HashSet::new();
        let mut deduped: Vec<_> = shots.into_iter().rev().filter(|s| seen.insert(s.1)).collect();
        deduped.reverse();
        let total = |v: &[(f64, u64, Vec<u8>)]| v.iter().map(|s| s.2.len()).sum::<usize>();
        let n = deduped.len();
        let mut picked: Vec<usize> = (0..n).collect();
        if n > MAX_SCREENSHOTS || total(&deduped) > MAX_SCREENSHOT_BYTES {
            let mut k = n.min(MAX_SCREENSHOTS);
            picked = even_indices(n, k);
            truncated = true;
            while picked.iter().map(|&i| deduped[i].2.len()).sum::<usize>() > MAX_SCREENSHOT_BYTES && k >= 2 {
                k = (k - 1).min(k * 4 / 5);
                picked = even_indices(n, k);
            }
        }
        let keep: HashSet<usize> = picked.into_iter().collect();
        let screenshots: Vec<Screenshot> = deduped
            .into_iter()
            .enumerate()
            .filter(|(i, _)| keep.contains(i))
            .map(|(_, (ts, seq, bytes))| Screenshot { seq, ts, bytes })
            .collect();
        let shot_seqs: HashSet<u64> = screenshots.iter().map(|s| s.seq).collect();

        let mut frames: Vec<Frame> = self
            .begin
            .iter()
            .map(|(&seq, &start)| {
                let has_screenshot = shot_seqs.contains(&seq);
                match self.draw.get(&seq) {
                    Some(&d) if d >= start => Frame {
                        seq,
                        start_us: start,
                        duration_ms: (d - start) / 1000.0,
                        has_screenshot,
                        idle: false,
                    },
                    _ => Frame { seq, start_us: start, duration_ms: 0.0, has_screenshot, idle: true },
                }
            })
            .collect();
        frames.sort_by(|a, b| a.start_us.total_cmp(&b.start_us).then(a.seq.cmp(&b.seq)));
        if frames.len() > MAX_FRAMES {
            frames.truncate(MAX_FRAMES);
            truncated = true;
        }
        let start_us = frames.first().map_or(0.0, |f| f.start_us);
        let end_us = frames.iter().map(|f| f.start_us + f.duration_ms * 1000.0).fold(0.0, f64::max);
        Recording { frames, screenshots, start_us, end_us, data_loss, truncated }
    }
}

pub fn parse_trace(events: &[Value], data_loss: bool) -> Recording {
    let mut c = Collector::default();
    for ev in events {
        c.push(ev);
    }
    c.finish(data_loss)
}

pub fn explain_start_error(raw: &str) -> Option<&'static str> {
    if raw.contains("-32601") || raw.contains("not found") || raw.contains("wasn't found") {
        Some("Frame recording needs RN with Fusebox Tracing (frame timings stable in 0.89; earlier behind fuseboxFrameRecordingEnabled)")
    } else if raw.contains("already been started") {
        Some("Tracing has already been started (another recording or DevTools session is active)")
    } else {
        None
    }
}

pub async fn start(client: &CdpClient) -> Result<()> {
    client.send("Tracing.start", json!({ "categories": CATEGORIES })).await.map(|_| ())
}

/// Sends `Tracing.end` and gathers the trace RN emits afterwards (response first, then data).
pub async fn stop_and_collect(client: &CdpClient) -> Result<Recording> {
    let mut events = client.subscribe();
    client.send("Tracing.end", json!({})).await?;
    let mut collector = Collector::default();
    let mut data_loss = false;
    let gather = async {
        loop {
            match events.recv().await {
                Ok(ev) => match ev.method.as_str() {
                    "Tracing.dataCollected" => {
                        if let Some(items) = ev.params.get("value").and_then(Value::as_array) {
                            items.iter().for_each(|i| collector.push(i));
                        }
                    }
                    "Tracing.tracingComplete" => {
                        data_loss |= ev.params.get("dataLossOccurred").and_then(Value::as_bool).unwrap_or(false);
                        return Ok(());
                    }
                    CLOSED_EVENT => return Err(Error::Closed),
                    _ => {}
                },
                Err(RecvError::Lagged(_)) => data_loss = true,
                Err(RecvError::Closed) => return Err(Error::Closed),
            }
        }
    };
    match tokio::time::timeout(STOP_TIMEOUT, gather).await {
        Ok(r) => r?,
        Err(_) => data_loss = true,
    }
    Ok(collector.finish(data_loss))
}

#[cfg(test)]
mod tests {
    use super::*;

    const PNG_B64: &str = "iVBORw0KGgo="; // 89 50 4E 47 0D 0A 1A 0A
    const JPG_B64: &str = "/9j/4AAQ"; // FF D8 FF E0 00 10

    fn begin(seq: Value, ts: u64) -> Value {
        json!({"name":"BeginFrame","ts":ts,"args":{"frameSeqId":seq}})
    }
    fn draw(seq: u64, ts: u64) -> Value {
        json!({"name":"DrawFrame","ts":ts,"args":{"frameSeqId":seq}})
    }
    fn shot(seq: u64, ts: u64, b64: &str) -> Value {
        json!({"name":"Screenshot","ts":ts,"args":{"snapshot":b64,"frame_sequence":seq}})
    }

    #[test]
    fn begin_and_draw() {
        let r = parse_trace(&[begin(json!(1), 1_000_000), draw(1, 1_016_000)], false);
        assert_eq!(r.frames.len(), 1);
        let f = &r.frames[0];
        assert_eq!((f.duration_ms, f.start_us, f.idle), (16.0, 1_000_000.0, false));
        assert_eq!((r.start_us, r.end_us), (1_000_000.0, 1_016_000.0));
    }

    #[test]
    fn begin_without_draw_is_idle() {
        let r = parse_trace(&[begin(json!(1), 5)], false);
        assert!(r.frames[0].idle);
        assert_eq!(r.frames[0].duration_ms, 0.0);
    }

    #[test]
    fn draw_without_begin_dropped() {
        assert!(parse_trace(&[draw(1, 5)], false).frames.is_empty());
    }

    #[test]
    fn duplicate_begin_keeps_earliest() {
        let r = parse_trace(&[begin(json!(1), 20), begin(json!(1), 10), draw(1, 30)], false);
        assert_eq!(r.frames.len(), 1);
        assert_eq!(r.frames[0].start_us, 10.0);
    }

    #[test]
    fn seq_locations() {
        let evs = [
            begin(json!(1), 1),
            json!({"name":"BeginFrame","ts":2,"args":{"data":{"frameSeqId":2}}}),
            begin(json!("3"), 3),
        ];
        let r = parse_trace(&evs, false);
        assert_eq!(r.frames.iter().map(|f| f.seq).collect::<Vec<_>>(), vec![1, 2, 3]);
    }

    #[test]
    fn screenshots_and_mime() {
        let evs = [begin(json!(1), 1), begin(json!(2), 2), shot(1, 3, PNG_B64), shot(9, 4, JPG_B64)];
        let r = parse_trace(&evs, false);
        assert_eq!(r.screenshots.len(), 2);
        assert_eq!(r.screenshots[0].bytes, STANDARD.decode(PNG_B64).unwrap());
        assert_eq!(detect_mime(&r.screenshots[0].bytes), "image/png");
        assert_eq!(detect_mime(&r.screenshots[1].bytes), "image/jpeg");
        assert!(r.frames[0].has_screenshot);
        assert!(!r.frames[1].has_screenshot);
    }

    #[test]
    fn bad_screenshots_skipped() {
        let evs = [
            shot(1, 1, "!!!not base64"),
            json!({"name":"Screenshot","ts":2,"args":{"snapshot":PNG_B64}}),
        ];
        assert!(parse_trace(&evs, false).screenshots.is_empty());
    }

    #[test]
    fn frames_sorted_and_empty() {
        let r = parse_trace(&[begin(json!(2), 50), begin(json!(1), 10), draw(1, 20)], true);
        assert_eq!(r.frames.iter().map(|f| f.seq).collect::<Vec<_>>(), vec![1, 2]);
        assert!(r.data_loss);
        assert_eq!((r.start_us, r.end_us), (10.0, 50.0));
        let e = parse_trace(&[], false);
        assert_eq!((e.start_us, e.end_us, e.data_loss), (0.0, 0.0, false));
    }

    #[test]
    fn frame_cap() {
        let evs: Vec<Value> = (0..5001u64).map(|i| begin(json!(i), i)).collect();
        let r = parse_trace(&evs, false);
        assert_eq!(r.frames.len(), MAX_FRAMES);
        assert!(r.truncated);
    }

    #[test]
    fn screenshot_cap() {
        let evs: Vec<Value> = (0..301u64).map(|i| shot(i, i, PNG_B64)).collect();
        let r = parse_trace(&evs, false);
        assert!(r.screenshots.len() <= MAX_SCREENSHOTS);
        assert!(r.truncated);
        assert_eq!(r.screenshots.first().unwrap().seq, 0);
        assert_eq!(r.screenshots.last().unwrap().seq, 300);
    }

    #[test]
    fn start_errors() {
        assert!(explain_start_error("cdp error: -32601 nope").unwrap().contains("Fusebox"));
        assert!(explain_start_error("Tracing wasn't found").unwrap().contains("Fusebox"));
        assert!(explain_start_error("has already been started").unwrap().contains("already"));
        assert!(explain_start_error("boom").is_none());
    }

    #[test]
    fn even_indices_edges() {
        assert!(even_indices(0, 5).is_empty());
        assert!(even_indices(5, 0).is_empty());
        assert_eq!(even_indices(5, 1), vec![0]);
        assert_eq!(even_indices(3, 10), vec![0, 1, 2]);
        assert_eq!(even_indices(10, 2), vec![0, 9]);
        let v = even_indices(301, 300);
        assert_eq!((v.len(), v[0], *v.last().unwrap()), (300, 0, 300));
        assert!(v.windows(2).all(|w| w[0] < w[1]));
    }

    #[test]
    fn nan_and_inf_ts_do_not_panic() {
        let evs = [
            begin(json!("NaN"), 1),
            json!({"name":"BeginFrame","ts":"NaN","args":{"frameSeqId":2}}),
            json!({"name":"BeginFrame","ts":"inf","args":{"frameSeqId":3}}),
            json!({"name":"Screenshot","ts":"NaN","args":{"snapshot":PNG_B64,"frame_sequence":2}}),
            json!({"name":"Screenshot","ts":1,"args":{"snapshot":PNG_B64,"frame_sequence":3}}),
        ];
        let _ = parse_trace(&evs, false);
    }

    #[test]
    fn duplicate_screenshot_seq_keeps_latest() {
        let evs = [shot(1, 5, PNG_B64), shot(1, 9, JPG_B64), shot(2, 1, PNG_B64)];
        let r = parse_trace(&evs, false);
        assert_eq!(r.screenshots.len(), 2);
        let s1 = r.screenshots.iter().find(|s| s.seq == 1).unwrap();
        assert_eq!(s1.ts, 9.0);
        assert_eq!(detect_mime(&s1.bytes), "image/jpeg");
    }

    #[test]
    fn raw_screenshot_cap_1200() {
        let evs: Vec<Value> = (0..1300u64).map(|i| shot(i, i, PNG_B64)).collect();
        let r = parse_trace(&evs, false);
        assert!(r.truncated);
        assert_eq!(r.screenshots.len(), MAX_SCREENSHOTS);
    }

    #[test]
    fn byte_cap_drops_over_40mib() {
        let big = STANDARD.encode(vec![0xFFu8; 1024 * 1024]);
        let evs: Vec<Value> = (0..45u64).map(|i| shot(i, i, &big)).collect();
        let r = parse_trace(&evs, false);
        assert!(r.truncated);
        let total: usize = r.screenshots.iter().map(|s| s.bytes.len()).sum();
        assert!(total <= MAX_SCREENSHOT_BYTES);
    }

    #[test]
    fn draw_before_begin_is_idle() {
        let r = parse_trace(&[begin(json!(1), 100), draw(1, 50)], false);
        assert!(r.frames[0].idle);
    }
}
