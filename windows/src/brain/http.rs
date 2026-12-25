//! Direct API keys and local servers.
use super::{data_url, Ask, Config, Kind, Turn};
use futures_util::StreamExt;
use serde_json::{json, Value};
use std::time::Duration;
use tokio::sync::mpsc::UnboundedSender;

pub struct Http {
    client: reqwest::Client,
}

impl Default for Http {
    fn default() -> Self {
        // Redirects are refused, so a key can never be forwarded to another address.
        let client = reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()).timeout(Duration::from_secs(60)).build().unwrap_or_default();
        Self { client }
    }
}

fn base(cfg: &Config) -> String {
    match cfg.kind {
        Kind::OpenAi => "https://api.openai.com/v1/".into(),
        Kind::OpenRouter => "https://openrouter.ai/api/v1/".into(),
        Kind::Gemini => "https://generativelanguage.googleapis.com/v1beta/".into(),
        _ => format!("http://127.0.0.1:{}/v1/", cfg.port),
    }
}

pub fn model(cfg: &Config) -> &str {
    // Checks and small questions still need an ordinary model beside a live one.
    if cfg.model.is_empty() || cfg.live().is_some() { cfg.kind.default_model() } else { &cfg.model }
}

pub fn openai_turn(t: &Turn) -> Value {
    let mut content = vec![json!({"type": if t.user { "input_text" } else { "output_text" },"text":t.text})];
    if let Some(i) = &t.image {
        content.push(json!({"type":"input_image","image_url":data_url(i)}));
    }
    json!({"role": if t.user { "user" } else { "assistant" },"content":content})
}

/// Route and body for one question. `think` leaves the service's own thinking settings alone.
pub fn payload(cfg: &Config, ask: &Ask, think: bool) -> Result<(String, Value), String> {
    let now = Turn { user: true, text: ask.context.into(), image: ask.image.map(|i| std::sync::Arc::new(i.to_vec())) };
    let turns = || ask.history.iter().chain([&now]);
    let quick = ask.schema.is_none() && !think;
    let m = model(cfg);
    Ok(match cfg.kind {
        Kind::Gemini => {
            let m = m.trim_start_matches("models/");
            // The model name becomes part of the address, so it is checked first.
            if m.is_empty() || m.contains("..") || !m.chars().all(|c| c.is_ascii_alphanumeric() || "._-".contains(c)) {
                return Err("That Gemini model name isn’t valid.".into());
            }
            let contents: Vec<Value> = turns().map(|t| {
                let mut parts = vec![json!({"text":t.text})];
                if let Some(i) = &t.image {
                    parts.push(json!({"inline_data":{"mime_type":"image/jpeg","data":crate::voice::encode(i)}}));
                }
                json!({"role": if t.user { "user" } else { "model" },"parts":parts})
            }).collect();
            let mut gen = json!({"temperature":0.1});
            if let Some(s) = &ask.schema {
                gen["responseMimeType"] = json!("application/json");
                gen["responseSchema"] = gemini_schema(s);
            }
            if quick {
                gen["thinkingConfig"] = if m.contains("gemini-3") || m.contains("gemini-4") { json!({"thinkingLevel":"minimal"}) } else { json!({"thinkingBudget":0}) };
            }
            (format!("models/{m}:streamGenerateContent?alt=sse"), json!({"system_instruction":{"parts":[{"text":ask.system}]},"contents":contents,"generationConfig":gen}))
        }
        Kind::OpenAi => {
            let mut b = json!({"model":m,"store":false,"stream":true,"instructions":ask.system,"input":turns().map(openai_turn).collect::<Vec<_>>()});
            if let Some(s) = &ask.schema { b["text"] = json!({"format":{"type":"json_schema","name":"desktop_plan","strict":true,"schema":s}}); }
            if !ask.chain.is_empty() { b["prompt_cache_key"] = json!(ask.chain); }
            if quick { b["reasoning"] = json!({"effort":"none"}); }
            ("responses".into(), b)
        }
        _ => {
            let mut messages = vec![json!({"role":"system","content":ask.system})];
            messages.extend(turns().map(|t| {
                if !t.user { return json!({"role":"assistant","content":t.text}); }
                let mut content = vec![json!({"type":"text","text":t.text})];
                if let Some(i) = &t.image {
                    content.push(json!({"type":"image_url","image_url":{"url":data_url(i)}}));
                }
                json!({"role":"user","content":content})
            }));
            let mut b = json!({"model":m,"stream":true,"messages":messages});
            if let Some(s) = &ask.schema { b["response_format"] = json!({"type":"json_schema","json_schema":{"name":"desktop_plan","strict":true,"schema":s}}); }
            if quick && cfg.kind == Kind::OpenRouter { b["reasoning"] = json!({"effort":"none","exclude":true}); }
            ("chat/completions".into(), b)
        }
    })
}

/// Gemini accepts a subset of JSON Schema with upper-case type names.
fn gemini_schema(v: &Value) -> Value {
    match v {
        Value::Object(o) => o.iter().filter(|(k, _)| !["additionalProperties", "minItems", "maxItems"].contains(&k.as_str()))
            .map(|(k, v)| (k.clone(), match v { Value::String(t) if k == "type" => json!(t.to_uppercase()), v => gemini_schema(v) })).collect(),
        Value::Array(a) => a.iter().map(gemini_schema).collect(),
        v => v.clone(),
    }
}

pub fn text(kind: Kind, raw: &Value) -> Option<String> {
    let join = |parts: &Value| {
        let t: String = parts.as_array()?.iter().filter_map(|p| p["text"].as_str()).collect();
        (!t.is_empty()).then_some(t)
    };
    match kind {
        Kind::Gemini => join(&raw["candidates"][0]["content"]["parts"]),
        Kind::OpenAi => raw["output"].as_array()?.iter().find(|i| i["type"] == "message").and_then(|i| join(&i["content"])),
        _ => raw["choices"][0]["message"]["content"].as_str().map(str::to_owned),
    }
}

/// The next piece of text in one streamed message, or the error it carries.
pub fn delta(kind: Kind, v: &Value) -> Result<String, String> {
    if let Some(e) = v["error"]["message"].as_str().or(v["response"]["error"]["message"].as_str()) {
        return Err(e.to_owned());
    }
    Ok(match kind {
        Kind::Gemini => text(kind, v).unwrap_or_default(),
        Kind::OpenAi if v["type"] == "response.output_text.delta" => v["delta"].as_str().unwrap_or("").to_owned(),
        Kind::OpenAi if v["type"] == "error" => return Err(v["message"].as_str().unwrap_or("OpenAI reported an error.").to_owned()),
        Kind::OpenAi => String::new(),
        _ => v["choices"][0]["delta"]["content"].as_str().unwrap_or("").to_owned(),
    })
}

/// A service on this PC that was found by looking at its usual port.
#[derive(Debug, Clone, serde::Serialize)]
pub struct Found {
    pub name: &'static str,
    pub port: u16,
    pub on: bool,
    pub models: Vec<String>,
    pub suggested: &'static str,
}

/// Models that can see pictures come first.
fn seeing_first(mut v: Vec<String>) -> Vec<String> {
    let sees = |m: &str| { let m = m.to_lowercase(); ["vl", "vision", "minicpm", "llava", "gemma3", "gemma-3", "qwen4", "pixtral", "moondream"].iter().any(|h| m.contains(h)) };
    v.sort_by_key(|m| (!sees(m), m.to_lowercase()));
    v
}

pub async fn find_local() -> Vec<Found> {
    let Ok(c) = reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()).timeout(Duration::from_millis(1500)).build() else { return vec![] };
    let one = |name, port: u16, suggested| {
        let c = c.clone();
        async move {
            let get = |path: &'static str| { let r = c.get(format!("http://127.0.0.1:{port}{path}")).send(); async move { r.await.ok()?.error_for_status().ok()?.json::<Value>().await.ok() } };
            let names = |v: &Value, list: &str, id: &str| v[list].as_array().map(|a| a.iter().filter_map(|m| m[id].as_str().map(str::to_owned)).collect::<Vec<_>>());
            let mut models = get("/v1/models").await.and_then(|v| names(&v, "data", "id"));
            if models.as_ref().is_none_or(Vec::is_empty) && name == "Ollama" {
                models = get("/api/tags").await.and_then(|v| names(&v, "models", "name")).or(models);
            }
            Found { name, port, on: models.is_some(), models: seeing_first(models.unwrap_or_default()), suggested }
        }
    };
    let (a, b, c2) = tokio::join!(one("Ollama", 11434, "qwen3-vl:2b-instruct"), one("LM Studio", 1234, "qwen3-vl-4b-instruct"), one("vLLM", 8000, "Qwen/Qwen2.5-VL-7B-Instruct"));
    vec![a, b, c2]
}

impl Http {
    async fn open(&self, cfg: &Config, route: &str, body: Option<Value>) -> Result<reqwest::Response, String> {
        let url = base(cfg) + route;
        let mut req = match &body {
            Some(b) => self.client.post(&url).json(b),
            None => self.client.get(&url),
        };
        let key = if cfg.kind.needs_key() {
            crate::win::secrets::load(cfg.kind.name()).ok_or_else(|| format!("Add your {} API key in Settings.", cfg.kind.name()))?
        } else {
            String::new()
        };
        req = match cfg.kind {
            Kind::Gemini => req.header("x-goog-api-key", &key),
            Kind::Local => req,
            _ => req.bearer_auth(&key),
        };
        let r = req.send().await.map_err(|e| {
            if e.is_timeout() { format!("{} took too long to answer.", cfg.kind.name()) }
            else if cfg.kind == Kind::Local { format!("No server answered on port {}.", cfg.port) }
            else { format!("Couldn’t reach {}. Check your connection.", cfg.kind.name()) }
        })?;
        let status = r.status().as_u16();
        if r.status().is_success() {
            return Ok(r);
        }
        let raw = r.text().await.unwrap_or_default();
        match status {
            401 | 403 => Err(format!("{} refused the API key. Check it in Settings.", cfg.kind.name())),
            429 => Err(format!("{} says you’ve reached a rate or usage limit.", cfg.kind.name())),
            _ => {
                let detail = serde_json::from_str::<Value>(&raw).ok().and_then(|v| v["error"]["message"].as_str().map(str::to_owned)).unwrap_or_default();
                let detail: String = crate::core::redact::redact_with(&detail, &[&key]).chars().take(240).collect();
                Err(format!("{} returned an error ({status}). {detail}", cfg.kind.name()).trim().to_owned())
            }
        }
    }

    async fn get(&self, cfg: &Config, route: &str) -> Result<Value, String> {
        self.open(cfg, route, None).await?.json().await.map_err(|_| "The reply wasn’t readable.".into())
    }

    pub async fn stream(&self, cfg: &Config, ask: &Ask<'_>, on: Option<&UnboundedSender<String>>) -> Result<String, String> {
        let (route, body) = payload(cfg, ask, false)?;
        let r = match self.open(cfg, &route, Some(body)).await {
            // Some models refuse to skip thinking. Ask again without that setting.
            Err(e) if ask.schema.is_none() && ["think", "reason", "effort"].iter().any(|w| e.to_lowercase().contains(w)) => {
                let (route, body) = payload(cfg, ask, true)?;
                self.open(cfg, &route, Some(body)).await?
            }
            r => r?,
        };
        let cut = |_| "The reply was cut off.".to_owned();
        let streams = r.headers().get("content-type").and_then(|v| v.to_str().ok()).is_some_and(|t| t.contains("event-stream"));
        let whole = if streams {
            let (mut out, mut line, mut body) = (String::new(), Vec::new(), r.bytes_stream());
            while let Some(chunk) = body.next().await {
                line.extend_from_slice(&chunk.map_err(|e| cut(e.to_string()))?);
                // Split on whole lines only, so letters are never cut in half.
                while let Some(n) = line.iter().position(|b| *b == b'\n') {
                    let one: Vec<u8> = line.drain(..=n).collect();
                    let Some(v) = std::str::from_utf8(&one).ok().and_then(|l| l.trim().strip_prefix("data:")).and_then(|d| serde_json::from_str::<Value>(d.trim()).ok()) else { continue };
                    let d = delta(cfg.kind, &v)?;
                    if !d.is_empty() {
                        out += &d;
                        on.map(|t| t.send(d));
                    }
                }
            }
            out
        } else {
            // A local server that ignores streaming.
            let raw: Value = r.json().await.map_err(|e| cut(e.to_string()))?;
            let t = text(cfg.kind, &raw).unwrap_or_default();
            on.map(|s| s.send(t.clone()));
            t
        };
        if whole.trim().is_empty() { Err(format!("{} sent an empty reply.", cfg.kind.name())) } else { Ok(whole) }
    }

    pub async fn models(&self, cfg: &Config) -> Result<Vec<String>, String> {
        let r = self.get(cfg, "models").await?;
        let mut out: Vec<String> = if cfg.kind == Kind::Gemini {
            r["models"].as_array().into_iter().flatten()
                .filter(|m| m["supportedGenerationMethods"].as_array().is_some_and(|a| a.iter().any(|x| x == "generateContent")))
                .filter_map(|m| m["name"].as_str().map(|n| n.trim_start_matches("models/").to_owned())).collect()
        } else {
            r["data"].as_array().into_iter().flatten().filter_map(|m| m["id"].as_str().map(str::to_owned)).collect()
        };
        out.sort();
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::core::plan::{parse_batch, schema};

    fn body(kind: Kind) -> (String, Value) {
        let ask = Ask { system: "SYS", context: "CTX", schema: Some(schema(&["click"])), image: Some(b"img"), history: &[], chain: "" };
        payload(&Config { kind, port: 1234, ..Default::default() }, &ask, false).unwrap()
    }

    #[test]
    fn request_shapes() {
        let (route, b) = body(Kind::OpenAi);
        assert_eq!((route.as_str(), &b["input"][0]["content"][1]["image_url"]), ("responses", &json!("data:image/jpeg;base64,aW1n")));
        assert_eq!((&b["store"], &b["text"]["format"]["strict"]), (&json!(false), &json!(true)));
        let (route, b) = body(Kind::Gemini);
        assert_eq!(route, "models/gemini-2.5-flash:streamGenerateContent?alt=sse");
        let s = &b["generationConfig"]["responseSchema"];
        assert_eq!((&s["type"], &s["properties"]["steps"]["items"]["properties"]["action"]["enum"][0]), (&json!("OBJECT"), &json!("click")));
        assert!(!s.to_string().contains("additionalProperties"));
        let (route, b) = body(Kind::OpenRouter);
        assert_eq!((route.as_str(), &b["messages"][0]["content"]), ("chat/completions", &json!("SYS")));
        assert!(payload(&Config { kind: Kind::Gemini, model: "../x".into(), ..Default::default() }, &Ask { system: "", context: "", schema: None, image: None, history: &[], chain: "" }, false).is_err());
    }

    #[test]
    fn earlier_turns_and_no_thinking() {
        let h = [Turn { user: true, text: "a".into(), image: Some(std::sync::Arc::new(b"i".to_vec())) }, Turn { user: false, text: "click 1".into(), image: None }];
        let ask = Ask { system: "S", context: "now", schema: None, image: None, history: &h, chain: "c" };
        let b = |kind, think| payload(&Config { kind, ..Default::default() }, &ask, think).unwrap().1;
        let o = b(Kind::OpenAi, false);
        assert_eq!((&o["input"][1]["content"][0]["type"], &o["input"][2]["content"][0]["text"], &o["reasoning"]["effort"]), (&json!("output_text"), &json!("now"), &json!("none")));
        assert!(b(Kind::OpenAi, true)["reasoning"].is_null());
        assert_eq!(b(Kind::Gemini, false)["contents"][1]["role"], "model");
        assert_eq!(b(Kind::OpenRouter, false)["messages"][2], json!({"role":"assistant","content":"click 1"}));
        assert_eq!(seeing_first(vec!["llama".into(), "qwen3-vl:2b".into(), "Alpha".into()]), ["qwen3-vl:2b", "Alpha", "llama"]);
    }

    /// Answers one request with an event stream, cut at awkward places.
    #[tokio::test]
    async fn streams_from_a_local_server() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = l.local_addr().unwrap().port();
        tokio::spawn(async move {
            let (mut s, _) = l.accept().await.unwrap();
            let _ = s.read(&mut vec![0; 65536]).await.unwrap();
            let body = "data: {\"choices\":[{\"delta\":{\"content\":\"click \"}}]}\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"4\\né\"}}]}\n\ndata: [DONE]\n\n".as_bytes();
            s.write_all(format!("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\n\r\n", body.len()).as_bytes()).await.unwrap();
            for c in body.chunks(7) { s.write_all(c).await.unwrap(); s.flush().await.unwrap(); tokio::time::sleep(Duration::from_millis(1)).await; }
        });
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let ask = Ask { system: "", context: "", schema: None, image: None, history: &[], chain: "" };
        let cfg = Config { kind: Kind::Local, model: "m".into(), port, fast: false };
        assert_eq!(Http::default().stream(&cfg, &ask, Some(&tx)).await.unwrap(), "click 4\né");
        assert_eq!((rx.recv().await.unwrap(), rx.recv().await.unwrap()), ("click ".into(), "4\né".into()));
    }

    #[test]
    fn reads_every_reply_shape() {
        let plan = r#"{"note":"","steps":[{"action":"click","argument":"1"}]}"#;
        for (k, raw) in [
            (Kind::OpenAi, json!({"output":[{"type":"reasoning"},{"type":"message","content":[{"type":"output_text","text":plan}]}]})),
            (Kind::Gemini, json!({"candidates":[{"content":{"parts":[{"text":&plan[..10]},{"text":&plan[10..]}]}}]})),
            (Kind::Local, json!({"choices":[{"message":{"content":plan}}]})),
        ] {
            assert!(parse_batch(&text(k, &raw).unwrap(), &["click"]).is_some(), "{k:?}");
        }
        assert_eq!(text(Kind::Gemini, &json!({"promptFeedback":{}})), None);
    }
}
