//! OpenAI's Responses API over one lasting WebSocket. Each new look at the screen continues the previous
//! answer, so only what changed is sent.
use super::{Ask, Config};
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::time::{Duration, Instant};
use tokio::net::TcpStream;
use tokio::sync::{mpsc::UnboundedSender, Mutex};
use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message};
use tokio_tungstenite::{MaybeTlsStream, WebSocketStream};

/// OpenAI closes these connections after an hour.
const LIFE: Duration = Duration::from_secs(55 * 60);

struct Line {
    ws: WebSocketStream<MaybeTlsStream<TcpStream>>,
    opened: Instant,
    key: String,
    chain: String,
    previous: Option<String>,
    effort: Option<&'static str>,
}

#[derive(Default)]
pub struct Responses {
    line: Mutex<Option<Line>>,
}

pub enum Failed {
    /// Nothing was sent back, so the ordinary connection can be used instead.
    Unreachable,
    Told(String),
}

pub fn frame(model: &str, ask: &Ask, previous: Option<&str>, effort: Option<&str>) -> Value {
    let mut content = vec![json!({"type":"input_text","text":ask.context})];
    if let Some(i) = ask.image {
        content.push(json!({"type":"input_image","image_url":super::data_url(i)}));
    }
    let mut input = Vec::new();
    if previous.is_none() {
        input.extend(ask.history.iter().map(super::http::openai_turn));
    }
    input.push(json!({"role":"user","content":content}));
    let mut f = json!({"type":"response.create","model":model,"store":false,"instructions":ask.system,"input":input,"prompt_cache_key":ask.chain});
    if let Some(e) = effort { f["reasoning"] = json!({"effort":e}); }
    if let Some(p) = previous { f["previous_response_id"] = json!(p); }
    f
}

impl Responses {
    pub async fn reset(&self) {
        *self.line.lock().await = None;
    }

    pub async fn ask(&self, cfg: &Config, key: &str, ask: &Ask<'_>, on: Option<&UnboundedSender<String>>) -> Result<String, Failed> {
        let url = std::env::var("BLUESKI_RESPONSES_URL").ok().filter(|u| u.starts_with("ws://127.0.0.1:")).unwrap_or_else(|| "wss://api.openai.com/v1/responses".into());
        // Taken out while in use: if this is stopped half-way, the connection is dropped rather than left mid-answer.
        let mut held = self.line.lock().await.take().filter(|l| l.opened.elapsed() < LIFE && l.key == key);
        for attempt in 0..4 {
            let mut line = match held.take() {
                Some(l) => l,
                None => {
                    let mut req = url.as_str().into_client_request().map_err(|_| Failed::Unreachable)?;
                    let auth = format!("Bearer {}", key.trim()).parse().map_err(|_| Failed::Told("That API key contains characters that aren’t allowed.".into()))?;
                    req.headers_mut().insert("authorization", auth);
                    let ws = tokio::time::timeout(Duration::from_secs(10), tokio_tungstenite::connect_async(req)).await.map_err(|_| Failed::Unreachable)?.map_err(|_| Failed::Unreachable)?.0;
                    Line { ws, opened: Instant::now(), key: key.into(), chain: String::new(), previous: None, effort: Some("none") }
                }
            };
            if line.chain != ask.chain {
                (line.chain, line.previous) = (ask.chain.to_owned(), None);
            }
            let f = frame(super::http::model(cfg), ask, line.previous.as_deref(), line.effort);
            if line.ws.send(Message::text(f.to_string())).await.is_err() {
                // An idle connection may have been closed at the other end. Open a new one, once.
                if attempt == 0 { continue; }
                return Err(Failed::Unreachable);
            }
            let mut text = String::new();
            loop {
                let m = match tokio::time::timeout(Duration::from_secs(60), line.ws.next()).await {
                    Ok(Some(Ok(m))) => m,
                    Err(_) => return Err(Failed::Told("OpenAI took too long to answer.".into())),
                    _ if text.is_empty() && attempt == 0 => break,
                    _ if text.is_empty() => return Err(Failed::Unreachable),
                    _ => return Err(Failed::Told("The OpenAI connection was lost.".into())),
                };
                let Ok(v) = m.to_text().map_err(drop).and_then(|t| serde_json::from_str::<Value>(t).map_err(drop)) else { continue };
                match v["type"].as_str().unwrap_or("") {
                    "response.output_text.delta" => {
                        let d = v["delta"].as_str().unwrap_or("");
                        text += d;
                        on.map(|t| t.send(d.to_owned()));
                    }
                    "response.completed" => {
                        line.previous = v["response"]["id"].as_str().map(str::to_owned);
                        *self.line.lock().await = Some(line);
                        return Ok(text);
                    }
                    "response.failed" | "error" => {
                        let e = [&v["response"]["error"]["message"], &v["error"]["message"], &v["message"]].iter().find_map(|m| m.as_str()).unwrap_or("OpenAI reported an error.").to_owned();
                        let low = e.to_lowercase();
                        if text.is_empty() && line.previous.is_some() && ["previous_response", "previous response", "not found", "expired"].iter().any(|w| low.contains(w)) {
                            line.previous = None;
                        } else if text.is_empty() && line.effort.is_some() && (low.contains("reasoning") || low.contains("effort")) {
                            // Not every model can answer without thinking first.
                            line.effort = if line.effort == Some("none") { Some("minimal") } else { None };
                        } else {
                            return Err(Failed::Told(e));
                        }
                        held = Some(line);
                        break;
                    }
                    _ => {}
                }
            }
        }
        Err(Failed::Unreachable)
    }
}
