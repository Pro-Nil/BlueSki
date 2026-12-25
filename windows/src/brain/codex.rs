//! Codex through one long-running `codex app-server`, using the user's own sign-in.
use super::process::{locate, spawn, Job};
use super::{Ask, Config};
use crate::tools::{read, schemas, ToolResult, Tools};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin};
use tokio::sync::mpsc::UnboundedSender;
use tokio::sync::{mpsc, oneshot, Mutex as AsyncMutex, OnceCell};
use tokio_util::sync::CancellationToken;

#[derive(Debug, Clone)]
pub struct Model {
    pub id: String,
    default: bool,
    priority: bool,
    efforts: Vec<String>,
}

type Reply = Result<Value, String>;

struct Link {
    stdin: AsyncMutex<ChildStdin>,
    next: AtomicU64,
    pending: Mutex<HashMap<u64, oneshot::Sender<Reply>>>,
    threads: Mutex<HashMap<String, mpsc::UnboundedSender<Value>>>,
    models: AsyncMutex<Vec<Model>>,
    dead: CancellationToken,
    _child: Mutex<Child>,
    _job: Option<Job>,
}

#[derive(Default)]
pub struct Codex {
    link: AsyncMutex<Option<Arc<Link>>>,
    kill: Mutex<Option<CancellationToken>>,
    thread: Mutex<Option<Thread>>,
    current: OnceCell<bool>,
}

const EXITED: &str = "Codex stopped unexpectedly. Try again, or check that Codex is signed in.";

impl Link {
    async fn send(&self, v: Value) -> Result<(), String> {
        let mut line = v.to_string();
        line.push('\n');
        self.stdin.lock().await.write_all(line.as_bytes()).await.map_err(|_| EXITED.to_owned())
    }

    async fn call(&self, method: &str, params: Value, secs: u64) -> Reply {
        let id = self.next.fetch_add(1, Relaxed);
        let (tx, rx) = oneshot::channel();
        self.pending.lock().unwrap().insert(id, tx);
        let sent = self.send(json!({"id":id,"method":method,"params":params})).await;
        let result = match sent {
            Err(e) => Err(e),
            Ok(()) => tokio::select! {
                r = tokio::time::timeout(Duration::from_secs(secs), rx) => match r {
                    Ok(Ok(v)) => v,
                    Ok(Err(_)) => Err(EXITED.into()),
                    Err(_) => Err("Codex took too long to answer.".into()),
                },
                _ = self.dead.cancelled() => Err(EXITED.into()),
            },
        };
        self.pending.lock().unwrap().remove(&id);
        result
    }

    fn route(self: &Arc<Self>, msg: Value) {
        let id = msg["id"].clone();
        if msg["method"].is_string() {
            if !id.is_null() && msg["method"] != "item/tool/call" {
                // Codex is only used to think. Any request to run or change something is refused.
                let me = self.clone();
                tokio::spawn(async move {
                    let _ = me.send(json!({"id":id,"error":{"code":-32601,"message":"Unsupported request"}})).await;
                });
                return;
            }
            if let Some(t) = msg["params"]["threadId"].as_str() {
                let sent = self.threads.lock().unwrap().get(t).is_some_and(|tx| tx.send(msg).is_ok());
                if !sent && !id.is_null() {
                    // A call from a turn that has already ended must not act.
                    let me = self.clone();
                    tokio::spawn(async move { let _ = me.send(reply(id, ToolResult::refused("That task has ended."))).await; });
                }
            }
            return;
        }
        if let Some(tx) = id.as_u64().and_then(|i| self.pending.lock().unwrap().remove(&i)) {
            let _ = tx.send(match msg.get("error") {
                Some(e) => Err(e["message"].as_str().unwrap_or("Codex reported an error.").to_owned()),
                None => Ok(msg["result"].clone()),
            });
        }
    }
}

impl Codex {
    pub fn reset(&self) {
        if let Some(k) = self.kill.lock().unwrap().take() {
            k.cancel();
        }
    }

    pub async fn connect(&self) -> Result<(), String> {
        if !self.is_current().await { return Ok(()); }
        self.link().await.map(drop)
    }

    async fn link(&self) -> Result<Arc<Link>, String> {
        let mut slot = self.link.lock().await;
        if let Some(l) = slot.as_ref().filter(|l| !l.dead.is_cancelled()) {
            return Ok(l.clone());
        }
        *slot = None;
        let exe = locate("codex").ok_or("Codex isn’t installed.")?;
        let (mut child, job) = spawn(&exe, &["app-server".into()])?;
        let (stdin, stdout) = (child.stdin.take().ok_or(EXITED)?, child.stdout.take().ok_or(EXITED)?);
        let dead = CancellationToken::new();
        let link = Arc::new(Link {
            stdin: AsyncMutex::new(stdin),
            next: AtomicU64::new(1),
            pending: Default::default(),
            threads: Default::default(),
            models: Default::default(),
            dead: dead.clone(),
            _child: Mutex::new(child),
            _job: job,
        });
        let weak = Arc::downgrade(&link);
        let gone = dead.clone();
        tokio::spawn(async move {
            let mut lines = BufReader::new(stdout).lines();
            while let Ok(Some(line)) = tokio::select! { l = lines.next_line() => l, _ = gone.cancelled() => Ok(None) } {
                let Some(l) = weak.upgrade() else { break };
                if let Ok(v) = serde_json::from_str(&line) {
                    l.route(v);
                }
            }
            gone.cancel();
        });
        *self.kill.lock().unwrap() = Some(dead.clone());
        let ready = async {
            link.call("initialize", json!({"clientInfo":{"name":"blueski","title":"Blueski","version":env!("CARGO_PKG_VERSION")},"capabilities":{"experimentalApi":true}}), 25).await?;
            link.send(json!({"method":"initialized","params":{}})).await?;
            let account = link.call("account/read", json!({"refreshToken":false}), 15).await?;
            if account["account"].is_null() {
                return Err("Sign in to Codex first: run “codex login” in a terminal.".to_owned());
            }
            Ok(())
        };
        if let Err(e) = ready.await {
            dead.cancel();
            return Err(e);
        }
        *slot = Some(link.clone());
        Ok(link)
    }

    /// Older versions have no `app-server`. Without readable help, assume a current one.
    pub async fn is_current(&self) -> bool {
        *self.current.get_or_init(|| async {
            // For trying the older path with a current version.
            if std::env::var_os("BLUESKI_CODEX_EXEC").is_some() { return false; }
            let Some(exe) = locate("codex") else { return true };
            let help = super::process::output(&exe, &["--help"]).await.unwrap_or_default();
            help.is_empty() || help.contains("app-server")
        }).await
    }

    /// One question to an older version. Slower, because it starts Codex each time.
    async fn exec(&self, cfg: &Config, ask: &Ask<'_>) -> Result<String, String> {
        let exe = locate("codex").ok_or("Codex isn’t installed.")?;
        let dir = crate::settings::data_dir().join("workspace").join(crate::core::store::id());
        std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
        struct Gone(std::path::PathBuf);
        impl Drop for Gone { fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.0); } }
        let _gone = Gone(dir.clone());
        let help = super::process::output(&exe, &["exec", "--help"]).await.unwrap_or_default();
        let path = |n: &str| dir.join(n).to_string_lossy().into_owned();
        let mut args: Vec<String> = vec!["exec".into(), "--skip-git-repo-check".into(), "-s".into(), "read-only".into(), "-c".into(), "model_reasoning_effort=low".into(), "-o".into(), path("answer.txt")];
        args.extend(["--ephemeral", "--ignore-user-config"].iter().filter(|f| help.contains(*f)).map(|f| f.to_string()));
        if !cfg.model.is_empty() { args.extend(["-m".into(), cfg.model.clone()]); }
        if let Some(s) = ask.schema.as_ref().filter(|_| help.contains("--output-schema")) {
            std::fs::write(path("schema.json"), s.to_string()).map_err(|e| e.to_string())?;
            args.extend(["--output-schema".into(), path("schema.json")]);
        }
        if let Some(i) = ask.image {
            std::fs::write(path("window.jpg"), i).map_err(|e| e.to_string())?;
            args.extend(["-i".into(), path("window.jpg")]);
        }
        args.push("-".into());
        let (mut child, _job) = spawn(&exe, &args)?;
        let mut stdin = child.stdin.take().ok_or(EXITED)?;
        stdin.write_all(ask.flat().as_bytes()).await.map_err(|_| EXITED)?;
        drop(stdin);
        // Its progress is read and dropped, or a full pipe would stop it.
        let mut out = child.stdout.take().ok_or(EXITED)?;
        let done = async { let _ = tokio::io::copy(&mut out, &mut tokio::io::sink()).await; child.wait().await };
        tokio::time::timeout(Duration::from_secs(90), done).await.map_err(|_| "Codex took too long to answer.")?.map_err(|_| EXITED)?;
        std::fs::read_to_string(path("answer.txt")).ok().filter(|t| !t.trim().is_empty()).ok_or_else(|| EXITED.into())
    }

    pub async fn models(&self) -> Result<Vec<Model>, String> {
        if !self.is_current().await { return Ok(vec![]); }
        let link = self.link().await?;
        let mut cached = link.models.lock().await;
        if cached.is_empty() {
            let r = link.call("model/list", json!({}), 15).await?;
            *cached = r["data"].as_array().or(r["models"].as_array()).map(|a| a.iter().filter_map(read_model).collect()).unwrap_or_default();
        }
        Ok(cached.clone())
    }

    /// The model to use, and the settings that make it answer quickest.
    async fn pick(&self, cfg: &Config) -> (Option<String>, Value) {
        let models = self.models().await.unwrap_or_default();
        let model = models.iter().find(|m| m.id == cfg.model).or_else(|| models.iter().find(|m| m.default)).or_else(|| models.first());
        let mut turn = json!({});
        if let Some(m) = model {
            // The quickest thinking level the model offers: desktop steps are small.
            if let Some(e) = ["none", "minimal", "low"].iter().find(|e| m.efforts.iter().any(|x| x == *e)) {
                turn["effort"] = json!(e);
            }
            if cfg.fast && m.priority {
                turn["serviceTierForTurn"] = json!("priority");
            }
        }
        (model.map(|m| m.id.clone()), turn)
    }

    async fn open(link: &Link, model: Option<&str>, system: &str, tools: Vec<Value>) -> Result<String, String> {
        let mut start = json!({"ephemeral":true,"cwd":crate::settings::data_dir().join("workspace"),"sandbox":"read-only","approvalPolicy":"never","environments":[],"dynamicTools":tools,"baseInstructions":system});
        if let Some(m) = model {
            start["model"] = json!(m);
        }
        Ok(link.call("thread/start", start, 25).await?["thread"]["id"].as_str().ok_or("Codex didn’t open a thread.")?.to_owned())
    }

    pub async fn ask(&self, cfg: &Config, ask: &Ask<'_>, on: Option<&UnboundedSender<String>>, cancel: &CancellationToken) -> Result<String, String> {
        if !self.is_current().await { return self.exec(cfg, ask).await; }
        let link = self.link().await?;
        let (model, mut turn) = self.pick(cfg).await;
        // A new short-lived thread each time: the full state is in the question, so nothing old can leak in.
        let thread = Self::open(&link, model.as_deref(), ask.system, vec![]).await?;
        turn["input"] = input(ask.context, ask.image.as_slice());
        if let Some(s) = &ask.schema {
            turn["outputSchema"] = s.clone();
        }
        run_turn(&link, &thread, turn, None, on, cancel).await.map(|r| r.0)
    }

    pub async fn agent(&self, cfg: &Config, system: &str, text: &str, images: &[&[u8]], tools: Arc<dyn Tools>, on: Option<&UnboundedSender<String>>, cancel: &CancellationToken) -> Result<(String, u32), String> {
        let link = self.link().await?;
        let (model, mut turn) = self.pick(cfg).await;
        let key = format!("{}\n{system}", model.as_deref().unwrap_or(""));
        // Follow-ups share a thread so Codex remembers the task. A stopped or failed one is never reused.
        let kept = self.thread.lock().unwrap().take().filter(|t| t.key == key && t.turns < 6 && t.link == Arc::as_ptr(&link) as usize);
        let mut t = match kept {
            Some(t) => t,
            None => {
                let defs = schemas().into_iter().map(|(n, d, s)| json!({"type":"function","name":n,"description":d,"inputSchema":s})).collect();
                Thread { id: Self::open(&link, model.as_deref(), system, defs).await?, key, turns: 0, link: Arc::as_ptr(&link) as usize }
            }
        };
        turn["input"] = input(text, images);
        let r = run_turn(&link, &t.id, turn, Some(tools), on, cancel).await?;
        t.turns += 1;
        // Screenshots pile up in the thread, so a busy one is replaced sooner.
        if r.1 < 10 {
            *self.thread.lock().unwrap() = Some(t);
        }
        Ok(r)
    }
}

struct Thread {
    id: String,
    key: String,
    turns: u32,
    link: usize,
}

fn input(text: &str, images: &[&[u8]]) -> Value {
    let mut v: Vec<Value> = images.iter().map(|i| json!({"type":"image","url":super::data_url(i)})).collect();
    v.push(json!({"type":"text","text":text,"text_elements":[]}));
    json!(v)
}

const MAX_CALLS: u32 = 24;

/// Runs one turn to its end. Returns the closing words and how many tool calls were made.
async fn run_turn(link: &Arc<Link>, thread: &str, mut turn: Value, tools: Option<Arc<dyn Tools>>, on: Option<&UnboundedSender<String>>, cancel: &CancellationToken) -> Result<(String, u32), String> {
    let (tx, mut rx) = mpsc::unbounded_channel();
    link.threads.lock().unwrap().insert(thread.to_owned(), tx);
    turn["threadId"] = json!(thread);
    // Whatever ends the turn also ends the tool it was running.
    let scope = cancel.child_token();
    let (done_tx, mut done) = mpsc::unbounded_channel::<()>();
    let run = async {
        let started = link.call("turn/start", turn, 25).await?;
        let id = started["turn"]["id"].as_str().unwrap_or("").to_owned();
        let stop = || async { let _ = link.send(json!({"id":link.next.fetch_add(1, Relaxed),"method":"turn/interrupt","params":{"threadId":thread,"turnId":id}})).await; };
        let (mut text, mut calls, mut busy) = (String::new(), 0u32, 0u32);
        loop {
            let m = tokio::select! {
                m = rx.recv() => m.ok_or(EXITED)?,
                Some(()) = done.recv() => { busy -= 1; continue; }
                // While a tool runs, Codex is waiting for us, not the other way round.
                _ = tokio::time::sleep(Duration::from_secs(60)), if busy == 0 => { stop().await; return Err("Codex stopped responding.".into()); }
                _ = link.dead.cancelled() => return Err(EXITED.into()),
                _ = cancel.cancelled() => { stop().await; return Err(super::CANCELLED.into()); }
            };
            let p = &m["params"];
            match m["method"].as_str().unwrap_or("") {
                "item/tool/call" => {
                    calls += 1;
                    let args = match &p["arguments"] { Value::String(s) => serde_json::from_str(s).unwrap_or(Value::Null), v => v.clone() };
                    let call = if calls > MAX_CALLS { Err(format!("Refused: {MAX_CALLS} tool calls is the most for one task.")) }
                        else if busy > 0 { Err("Refused: wait for the previous call.".into()) }
                        else { read(p["tool"].as_str().unwrap_or(""), &args) };
                    let (link, rid) = (link.clone(), m["id"].clone());
                    match (call, &tools) {
                        (Ok(c), Some(t)) => {
                            busy += 1;
                            let (work, done) = (t.call(c, scope.clone()), done_tx.clone());
                            tokio::spawn(async move {
                                let r = work.await;
                                let _ = link.send(reply(rid, r)).await;
                                let _ = done.send(());
                            });
                        }
                        (Err(e), _) => link.send(reply(rid, ToolResult::refused(e))).await?,
                        (_, None) => link.send(reply(rid, ToolResult::refused("Refused: no tools here."))).await?,
                    }
                }
                "item/agentMessage/delta" => {
                    let d = p["delta"].as_str().unwrap_or("");
                    text += d;
                    on.map(|t| t.send(d.to_owned()));
                }
                // Only the last message is the answer. Earlier ones are remarks between steps.
                "item/started" if p["item"]["type"] == "agentMessage" => text.clear(),
                "item/completed" if p["item"]["type"] == "agentMessage" => {
                    if let Some(t) = p["item"]["text"].as_str().filter(|t| !t.is_empty()) {
                        text = t.to_owned();
                    }
                }
                "error" if p["willRetry"] != true => return Err(p["error"]["message"].as_str().unwrap_or("Codex reported an error.").to_owned()),
                "turn/completed" => {
                    return match p["turn"]["status"].as_str() {
                        Some("completed") | None => Ok((text, calls)),
                        Some("interrupted") => Err(super::CANCELLED.into()),
                        _ => Err(p["turn"]["error"]["message"].as_str().unwrap_or("Codex couldn’t finish that.").to_owned()),
                    };
                }
                _ => {}
            }
        }
    };
    let result = run.await;
    scope.cancel();
    link.threads.lock().unwrap().remove(thread);
    result
}

fn reply(id: Value, r: ToolResult) -> Value {
    let mut items = vec![json!({"type":"inputText","text": if r.text.is_empty() { "Done" } else { &r.text }})];
    if let Some(i) = &r.image {
        items.push(json!({"type":"inputImage","imageUrl":super::data_url(i)}));
    }
    json!({"id":id,"result":{"success":r.ok,"contentItems":items}})
}

fn read_model(m: &Value) -> Option<Model> {
    if m["hidden"] == true || m["inputModalities"].as_array().is_some_and(|a| !a.iter().any(|x| x == "image")) {
        return None;
    }
    let list = |v: &Value, key: &str| v.as_array().map(|a| a.iter().filter_map(|e| e[key].as_str().or(e.as_str()).map(str::to_owned)).collect::<Vec<_>>()).unwrap_or_default();
    Some(Model {
        id: m["id"].as_str().or(m["model"].as_str())?.to_owned(),
        default: m["isDefault"] == true,
        priority: list(&m["serviceTiers"], "id").iter().any(|t| t == "priority"),
        efforts: list(&m["supportedReasoningEfforts"], "reasoningEffort"),
    })
}
