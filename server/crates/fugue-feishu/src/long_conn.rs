use crate::frame::{FeishuFragmentAssembler, FeishuFrame, FeishuFrameHeader};
use crate::inbound::{parse_inbound_payload, FeishuInboundEvent};
use anyhow::{anyhow, Result};
use base64::Engine;
use fugue_protocol::FeishuConfigDto;
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::Message;
use tracing::{info, warn};

pub type StateCallback = Arc<dyn Fn(String, Option<String>) + Send + Sync>;
/// Handles one inbound event: the parsed event and the payload as Feishu sent it. Returns a card
/// action's callback answer (its toast), if any.
pub type EventCallback = Arc<
    dyn Fn(FeishuInboundEvent, Value) -> Pin<Box<dyn Future<Output = Option<Value>> + Send>>
        + Send
        + Sync,
>;

struct BootstrapInfo {
    ws_url: String,
    service_id: i32,
    ping_interval_secs: u64,
}

pub async fn run_long_connection_loop(
    http: reqwest::Client,
    cfg: FeishuConfigDto,
    on_state: StateCallback,
    on_event: EventCallback,
) {
    let mut attempt: u32 = 0;
    let assembler = FeishuFragmentAssembler::default();
    // Messages are handled one at a time, in the order they arrived (and across reconnects), so
    // two quick messages reach their terminal in the order they were sent.
    let (messages, mut queued) = mpsc::unbounded_channel::<(FeishuInboundEvent, Value)>();
    let handle_messages = Arc::clone(&on_event);
    let _message_worker = AbortOnDrop(tokio::spawn(async move {
        while let Some((event, raw)) = queued.recv().await {
            handle_messages(event, raw).await;
        }
    }));

    loop {
        if attempt == 0 {
            on_state("connecting".to_string(), None);
        } else {
            on_state(format!("reconnecting (attempt {})", attempt + 1), None);
        }

        match connect_once(&http, &cfg, &assembler, &on_state, &on_event, &messages).await {
            Ok(()) => {
                attempt = 0;
            }
            Err(err) => {
                attempt = attempt.saturating_add(1);
                let detail = err.to_string();
                warn!(attempt, error = %detail, "Feishu long-connection cycle failed");
                on_state(
                    if attempt <= 1 {
                        "failed".to_string()
                    } else {
                        "reconnecting".to_string()
                    },
                    Some(detail),
                );
            }
        }

        let delay = (1u64 << attempt.min(5)).min(30);
        tokio::time::sleep(Duration::from_secs(delay)).await;
    }
}

/// Aborts the task when dropped (the loop that owns it ended or was aborted).
struct AbortOnDrop(tokio::task::JoinHandle<()>);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

async fn connect_once(
    http: &reqwest::Client,
    cfg: &FeishuConfigDto,
    assembler: &FeishuFragmentAssembler,
    on_state: &StateCallback,
    on_event: &EventCallback,
    messages: &mpsc::UnboundedSender<(FeishuInboundEvent, Value)>,
) -> Result<()> {
    let boot = fetch_ws_endpoint(http, cfg).await?;
    let (ws, _) = tokio_tungstenite::connect_async(&boot.ws_url).await?;
    let (mut sink, mut stream) = ws.split();

    // Verify with initial protobuf ping
    let ping = make_ping_frame(boot.service_id);
    sink.send(Message::Binary(ping.encode().into())).await?;
    info!(service_id = boot.service_id, "Feishu long-connection established");
    on_state("connected".to_string(), None);

    let mut ping_ticker =
        tokio::time::interval(Duration::from_secs(boot.ping_interval_secs.max(15)));
    ping_ticker.tick().await;
    // Card actions are answered in their acknowledgement, once handled (within Feishu's 3 s).
    let (acks, mut ready_acks) = mpsc::unbounded_channel::<FeishuFrame>();

    loop {
        tokio::select! {
            _ = ping_ticker.tick() => {
                let p = make_ping_frame(boot.service_id);
                sink.send(Message::Binary(p.encode().into())).await?;
            }
            Some(ack) = ready_acks.recv() => {
                sink.send(Message::Binary(ack.encode().into())).await?;
            }
            msg = stream.next() => {
                let Some(msg) = msg else { break; };
                let msg = msg?;
                let raw = match msg {
                    Message::Binary(b) => b.to_vec(),
                    Message::Text(t) => t.as_bytes().to_vec(),
                    Message::Close(_) => break,
                    _ => continue,
                };
                let Ok(frame) = FeishuFrame::decode(&raw) else { continue; };
                if frame.method == 1 && frame.header("type") == Some("event") {
                    if let Some(payload) = frame.payload.clone() {
                        let sum: usize = frame.header("sum").and_then(|s| s.parse().ok()).unwrap_or(1);
                        let seq: usize = frame.header("seq").and_then(|s| s.parse().ok()).unwrap_or(0);
                        let msg_id = frame.header("message_id");
                        let Some(full) = assembler.ingest(msg_id, sum, seq, payload) else {
                            continue;
                        };
                        let raw: Value = serde_json::from_slice(&full).unwrap_or(Value::Null);
                        match parse_inbound_payload(&full) {
                            Some(ev @ FeishuInboundEvent::CardAction(_)) => {
                                let on_event = Arc::clone(on_event);
                                let acks = acks.clone();
                                tokio::spawn(async move {
                                    let answer = on_event(ev, raw).await;
                                    let _ = acks.send(make_ack_frame(&frame, answer.as_ref()));
                                });
                            }
                            parsed => {
                                // A message is acknowledged at once and handled after: Feishu
                                // delivers it again when the acknowledgement is late.
                                let ack = make_ack_frame(&frame, None);
                                sink.send(Message::Binary(ack.encode().into())).await?;
                                if let Some(ev) = parsed {
                                    let _ = messages.send((ev, raw));
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    Ok(())
}

async fn fetch_ws_endpoint(http: &reqwest::Client, cfg: &FeishuConfigDto) -> Result<BootstrapInfo> {
    let base = cfg.domain.api_base_url();
    let url = format!("{base}/callback/ws/endpoint");
    let resp = http
        .post(&url)
        .header("locale", "zh")
        .json(&json!({
            "AppID": cfg.app_id.trim(),
            "AppSecret": cfg.app_secret.trim(),
            "ClientAssertion": "",
        }))
        .send()
        .await?;
    let status = resp.status();
    let val: Value = resp.json().await?;
    let code = val.get("code").and_then(|v| v.as_i64()).unwrap_or(-1);
    if !status.is_success() || code != 0 {
        let msg = val.get("msg").and_then(|v| v.as_str()).unwrap_or("bootstrap error");
        return Err(anyhow!("Feishu WS bootstrap failed ({code}): {msg}"));
    }
    let data = val
        .get("data")
        .ok_or_else(|| anyhow!("missing data in WS bootstrap"))?;
    let ws_url = data
        .get("URL")
        .or_else(|| data.get("url"))
        .and_then(|v| v.as_str())
        .ok_or_else(|| anyhow!("missing WS URL"))?
        .to_string();

    let service_id = ws_url
        .split('?')
        .nth(1)
        .and_then(|q| {
            q.split('&').find_map(|pair| {
                let mut kv = pair.splitn(2, '=');
                if kv.next() == Some("service_id") {
                    kv.next()?.parse::<i32>().ok()
                } else {
                    None
                }
            })
        })
        .unwrap_or(0);

    let ping_interval_secs = data
        .pointer("/ClientConfig/PingInterval")
        .and_then(|v| v.as_u64())
        .unwrap_or(90);

    Ok(BootstrapInfo {
        ws_url,
        service_id,
        ping_interval_secs,
    })
}

fn make_ping_frame(service_id: i32) -> FeishuFrame {
    FeishuFrame {
        sequence_id: 0,
        log_id: 0,
        service: service_id,
        method: 0,
        headers: vec![FeishuFrameHeader {
            key: "type".to_string(),
            value: "ping".to_string(),
        }],
        payload_encoding: None,
        payload_type: None,
        payload: None,
        log_id_new: None,
    }
}

fn make_ack_frame(original: &FeishuFrame, response_payload: Option<&Value>) -> FeishuFrame {
    let mut ack_body = json!({ "code": 200 });
    if let Some(val) = response_payload {
        if let Ok(bytes) = serde_json::to_vec(val) {
            ack_body["data"] = json!(base64::engine::general_purpose::STANDARD.encode(bytes));
        }
    }
    let mut ack = original.clone();
    ack.set_header("biz_rt", "1");
    ack.payload = serde_json::to_vec(&ack_body).ok();
    ack
}
