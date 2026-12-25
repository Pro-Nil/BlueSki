//! Antigravity (`agy`) through the Agent Client Protocol, using the user's own sign-in.
//! Older versions without it are used through their JSON stream instead.
use super::process::{locate, spawn, Job};
use super::{Ask, Config, Kind};
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Mutex as Lock;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::process::{Child, ChildStdin, ChildStdout};
use tokio::sync::{mpsc::UnboundedSender, Mutex, OnceCell};
use tokio_util::sync::CancellationToken;

pub const MODELS: &[&str] = &["gemini-4-hydrogen-low", "gemini-4-neon-low", "gemini-4-carbon-low", "claude-sonnet-5-5-low", "claude-opus-5-5-low"];
const GONE: &str = "Antigravity closed unexpectedly. Check that it is signed in.";
/// Old pictures slow later answers down, so a conversation is replaced after a few turns.
const MAX_TURNS: u32 = 4;

struct Link {
    stdin: ChildStdin,
    out: Lines<BufReader<ChildStdout>>,
    next: u64,
    images: bool,
    session: String,
    chain: String,
    model: String,
    turns: u32,
    _child: Child,
    _job: Option<Job>,
}

#[derive(Default)]
pub struct Antigravity {
    link: Mutex<Option<Link>>,
    help: OnceCell<(String, String)>,
    /// Cancelled when the user picks another brain or quits.
    kill: Lock<CancellationToken>,
}

fn model(cfg: &Config) -> &str {
    if cfg.model.is_empty() { Kind::Antigravity.default_model() } else { &cfg.model }
}
fn exe() -> Result<PathBuf, String> {
    locate("agy").ok_or_else(|| "Antigravity isn’t installed.".into())
}
fn thought(model: &str) -> &'static str {
    let m = model.trim().to_lowercase();
    ["xhigh", "high", "medium"].into_iter().find(|t| m.ends_with(&format!("-{t}"))).unwrap_or("low")
}

async fn output(args: &[&str]) -> Option<String> {
    super::process::output(&exe().ok()?, args).await
}

/// `Ok(None)`: a message about something else.
#[derive(Debug, PartialEq)]
pub enum Event {
    Delta(String),
    Done(Value),
    Cancelled,
    Error(String),
    /// Antigravity wants permission or a file. It is only used to think, so the answer is always no.
    Asks(Value, String),
    Other,
}
pub fn read(v: &Value, id: u64, session: &str) -> Event {
    if let Some(m) = v["method"].as_str() {
        let u = &v["params"]["update"];
        if m == "session/update" && v["params"]["sessionId"] == session && u["sessionUpdate"] == "agent_message_chunk" {
            return u["content"]["text"].as_str().filter(|t| !t.is_empty()).map_or(Event::Other, |t| Event::Delta(t.into()));
        }
        return if v["id"].is_null() { Event::Other } else { Event::Asks(v["id"].clone(), m.into()) };
    }
    if v["id"].as_u64() != Some(id) { return Event::Other; }
    if let Some(e) = v.get("error") {
        let detail = e["data"]["details"].as_str().unwrap_or("");
        return Event::Error(format!("{} {detail}", e["message"].as_str().unwrap_or("Antigravity reported an error.")).trim().to_owned());
    }
    if v["result"]["stopReason"] == "cancelled" { Event::Cancelled } else { Event::Done(v["result"].clone()) }
}

impl Link {
    async fn send(&mut self, v: Value) -> Result<(), String> {
        self.stdin.write_all(format!("{v}\n").as_bytes()).await.map_err(|_| GONE.to_owned())
    }
    async fn call(&mut self, method: &str, params: Value, secs: u64, on: Option<&UnboundedSender<String>>) -> Result<(Value, String), String> {
        self.next += 1;
        let (id, session) = (self.next, params["sessionId"].as_str().unwrap_or("").to_owned());
        self.send(json!({"jsonrpc":"2.0","id":id,"method":method,"params":params})).await?;
        let run = async {
            let mut text = String::new();
            loop {
                let line = self.out.next_line().await.ok().flatten().ok_or(GONE)?;
                let Ok(v) = serde_json::from_str::<Value>(&line) else { continue };
                match read(&v, id, &session) {
                    Event::Delta(d) => {
                        text += &d;
                        on.map(|t| t.send(d));
                    }
                    Event::Done(r) => return Ok((r, text)),
                    Event::Cancelled => return Err(super::CANCELLED.into()),
                    Event::Error(e) => return Err(e),
                    Event::Asks(id, m) => {
                        let no = if m == "session/request_permission" { json!({"jsonrpc":"2.0","id":id,"result":{"outcome":{"outcome":"cancelled"}}}) }
                            else { json!({"jsonrpc":"2.0","id":id,"error":{"code":-32601,"message":"Method not found"}}) };
                        self.stdin.write_all(format!("{no}\n").as_bytes()).await.map_err(|_| GONE)?;
                    }
                    Event::Other => {}
                }
            }
        };
        tokio::time::timeout(Duration::from_secs(secs), run).await.unwrap_or_else(|_| Err("Antigravity took too long to answer.".into()))
    }
}

impl Antigravity {
    pub fn reset(&self) {
        let old = std::mem::take(&mut *self.kill.lock().unwrap());
        old.cancel();
        if let Ok(mut l) = self.link.try_lock() { *l = None; }
    }

    async fn help(&self) -> &(String, String) {
        self.help.get_or_init(|| async {
            let top = output(&["--help"]).await.unwrap_or_default().to_lowercase();
            let sub = if top.contains("acp") { output(&["acp", "--help"]).await.unwrap_or_default().to_lowercase() } else { String::new() };
            (top, sub)
        }).await
    }
    async fn speaks_acp(&self) -> bool {
        let h = self.help().await;
        // Without readable help, assume a current version.
        h.0.is_empty() || (h.0.contains("acp") && (h.1.is_empty() || h.1.contains("--stdio")))
    }

    async fn connect(&self) -> Result<Link, String> {
        let sub = &self.help().await.1;
        let mut args = vec!["acp".to_owned()];
        args.extend(["--stdio", "--include-default-customizations=false", "--disable-telemetry"].iter().filter(|a| sub.is_empty() || sub.contains(a.split('=').next().unwrap())).map(|a| a.to_string()));
        let (mut child, job) = spawn(&exe()?, &args)?;
        let (stdin, stdout) = (child.stdin.take().ok_or(GONE)?, child.stdout.take().ok_or(GONE)?);
        let mut l = Link { stdin, out: BufReader::new(stdout).lines(), next: 0, images: false, session: String::new(), chain: String::new(), model: String::new(), turns: 0, _child: child, _job: job };
        let r = l.call("initialize", json!({"protocolVersion":1,"clientCapabilities":{},"clientInfo":{"name":"blueski","version":env!("CARGO_PKG_VERSION")}}), 15, None).await?.0;
        l.images = r["agentCapabilities"]["promptCapabilities"]["image"] == true;
        Ok(l)
    }

    async fn open(&self, l: &mut Link, model: &str, chain: &str) -> Result<(), String> {
        let cwd = crate::settings::data_dir().join("workspace");
        let r = l.call("session/new", json!({"cwd":cwd,"mcpServers":[]}), 25, None).await?.0;
        let s = r["sessionId"].as_str().filter(|s| !s.is_empty()).ok_or("Antigravity didn’t start a conversation.")?.to_owned();
        // Settings an older version lacks are not worth failing over.
        let _ = l.call("session/set_model", json!({"sessionId":s,"modelId":model}), 15, None).await;
        for (k, v) in [("thought_level", thought(model)), ("mode", "plan")] {
            let _ = l.call("session/set_config_option", json!({"sessionId":s,"configId":k,"value":v}), 15, None).await;
        }
        (l.session, l.model, l.chain, l.turns) = (s, model.into(), chain.into(), 0);
        Ok(())
    }

    pub async fn warm(&self, cfg: &Config) {
        if !self.speaks_acp().await { return; }
        let mut slot = self.link.lock().await;
        if slot.is_none() {
            if let Ok(mut l) = self.connect().await {
                if self.open(&mut l, model(cfg), "").await.is_ok() { *slot = Some(l); }
            }
        }
    }

    pub async fn ask(&self, cfg: &Config, ask: &Ask<'_>, on: Option<&UnboundedSender<String>>, cancel: &CancellationToken) -> Result<String, String> {
        exe()?;
        if !self.speaks_acp().await {
            return self.stream(cfg, ask, on).await;
        }
        let kill = self.kill.lock().unwrap().clone();
        let mut slot = self.link.lock().await;
        let mut l = match slot.take() { Some(l) => l, None => self.connect().await? };
        if ask.image.is_some() && !l.images {
            *slot = Some(l);
            drop(slot);
            return self.stream(cfg, ask, on).await;
        }
        // A question that continues the last one sends only what is new.
        let continues = !ask.chain.is_empty() && l.chain == ask.chain && l.model == model(cfg) && l.turns > 0 && l.turns < MAX_TURNS;
        let unused = l.turns == 0 && l.chain.is_empty() && l.model == model(cfg) && !l.session.is_empty();
        if !continues && !unused { self.open(&mut l, model(cfg), ask.chain).await?; }
        l.chain = ask.chain.into();
        l.turns += 1;
        let text = if continues { ask.context.to_owned() } else { ask.flat() };
        let mut blocks: Vec<Value> = ask.image.map(|i| json!({"type":"image","mimeType":"image/jpeg","data":crate::voice::encode(i)})).into_iter().collect();
        blocks.push(json!({"type":"text","text":format!("Do NOT call any tools or read any files. Everything you need is in this message.\n{text}")}));
        let session = l.session.clone();
        // The connection goes back only after a complete answer, so a stopped one can never leak into the next.
        let done = tokio::select! {
            r = l.call("session/prompt", json!({"sessionId":session,"prompt":blocks}), 75, on) => Some(r),
            _ = cancel.cancelled() => None,
            _ = kill.cancelled() => None,
        };
        match done {
            Some(Ok((_, t))) => { *slot = Some(l); Ok(t) }
            Some(Err(e)) => Err(e),
            None => { let _ = l.send(json!({"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":session}})).await; Err(super::CANCELLED.into()) }
        }
    }

    /// One question to a version without the protocol. The picture is passed as a file it may read.
    async fn stream(&self, cfg: &Config, ask: &Ask<'_>, on: Option<&UnboundedSender<String>>) -> Result<String, String> {
        let dir = crate::settings::data_dir().join("workspace").join(crate::core::store::id());
        std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
        struct Gone(PathBuf);
        impl Drop for Gone { fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.0); } }
        let _gone = Gone(dir.clone());
        let mut text = ask.flat();
        if let Some(i) = ask.image {
            let p = dir.join("window.jpg");
            std::fs::write(&p, i).map_err(|e| e.to_string())?;
            text += &format!("\nThe current screenshot is at {}. Read that image first, then reply. Do not use any other tool.", p.display());
        }
        let (top, m) = (&self.help().await.0, model(cfg));
        let mut args = vec![format!("--model={m}"), "--mode=auto".into(), format!("--add-dir={}", dir.display()), "--input-format=stream-json".into(), "--output-format=stream-json".into()];
        let has_effort = ["-none", "-low", "-medium", "-high", "-xhigh", "-max"].iter().any(|e| m.ends_with(e));
        if !has_effort && top.contains("--effort") { args.push("--effort=low".into()); }
        if top.contains("--disable-slash-commands") { args.push("--disable-slash-commands".into()); }
        let (mut child, _job) = spawn(&exe()?, &args)?;
        let mut stdin = child.stdin.take().ok_or(GONE)?;
        stdin.write_all(format!("{}\n", json!({"event":"user","message":{"content":text}})).as_bytes()).await.map_err(|_| GONE)?;
        let mut out = BufReader::new(child.stdout.take().ok_or(GONE)?).lines();
        let run = async {
            while let Ok(Some(l)) = out.next_line().await {
                let Ok(v) = serde_json::from_str::<Value>(&l) else { continue };
                if v["event"] == "result" {
                    let r = &v["result"];
                    if r["status"] != "SUCCESS" { return Err(r["error"].as_str().unwrap_or("Antigravity couldn’t finish that.").to_owned()); }
                    let t = r["response"].as_str().unwrap_or("").to_owned();
                    on.map(|s| s.send(t.clone()));
                    return Ok(t);
                }
            }
            Err(GONE.into())
        };
        tokio::time::timeout(Duration::from_secs(90), run).await.unwrap_or_else(|_| Err("Antigravity took too long to answer.".into()))
    }

    pub async fn models(&self) -> Result<Vec<String>, String> {
        exe()?;
        let found: Vec<String> = output(&["models"]).await.unwrap_or_default().lines().map(str::trim).filter(|l| !l.to_lowercase().starts_with("fetching"))
            .filter_map(|l| l.split_whitespace().next()).filter(|s| s.contains('-') && !s.starts_with('-')).map(str::to_owned).collect();
        Ok(if found.is_empty() { MODELS.iter().map(|m| m.to_string()).collect() } else { found })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_protocol_messages() {
        let up = |s: &str, k: &str| json!({"method":"session/update","params":{"sessionId":s,"update":{"sessionUpdate":k,"content":{"text":"hi"}}}});
        assert_eq!(read(&up("s", "agent_message_chunk"), 3, "s"), Event::Delta("hi".into()));
        assert_eq!(read(&up("other", "agent_message_chunk"), 3, "s"), Event::Other);
        assert_eq!(read(&up("s", "agent_thought_chunk"), 3, "s"), Event::Other);
        assert_eq!(read(&json!({"id":3,"result":{"stopReason":"end_turn"}}), 3, "s"), Event::Done(json!({"stopReason":"end_turn"})));
        assert_eq!(read(&json!({"id":3,"result":{"stopReason":"cancelled"}}), 3, "s"), Event::Cancelled);
        assert_eq!(read(&json!({"id":2,"result":{}}), 3, "s"), Event::Other);
        assert_eq!(read(&json!({"id":3,"error":{"message":"No.","data":{"details":"Sign in"}}}), 3, "s"), Event::Error("No. Sign in".into()));
        assert_eq!(read(&json!({"id":"p","method":"session/request_permission"}), 3, "s"), Event::Asks(json!("p"), "session/request_permission".into()));
        assert_eq!((thought("a-low"), thought("a-high"), thought("a-xhigh"), thought("a")), ("low", "high", "xhigh", "low"));
    }
}
