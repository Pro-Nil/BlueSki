//! Claude Code through its command-line tool, using the user's own sign-in.
use super::process::{locate, spawn, Job};
use super::{Ask, Config, Kind};
use base64::Engine;
use serde_json::{json, Value};
use std::sync::Mutex;
use std::time::Duration;
use tokio::sync::mpsc::UnboundedSender;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::Child;

struct Ready {
    child: Child,
    _job: Option<Job>,
    key: String,
}

/// Keeps one started process waiting. Each answers a single question, so no old screen stays in its memory.
#[derive(Default)]
pub struct Claude {
    ready: Mutex<Option<Ready>>,
}

fn model(cfg: &Config) -> &str {
    if cfg.model.is_empty() { Kind::Claude.default_model() } else { &cfg.model }
}

fn start(cfg: &Config, system: &str) -> Result<Ready, String> {
    let exe = locate("claude").ok_or("Claude Code isn’t installed.")?;
    // A file, because long text with quotes and line breaks does not survive a Windows command line.
    let dir = crate::settings::data_dir().join("workspace");
    let _ = std::fs::create_dir_all(&dir);
    let prompt = dir.join(format!("claude-instructions-{}.txt", system.len()));
    std::fs::write(&prompt, system).map_err(|e| e.to_string())?;
    let args = [
        "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--system-prompt-file", &prompt.to_string_lossy(),
        // No tools, plugins, hooks or project settings: it only thinks.
        "--tools", "", "--strict-mcp-config", "--setting-sources", "", "--disable-slash-commands", "--no-session-persistence", "--include-partial-messages", "--effort", "low", "--model", model(cfg),
    ]
    .map(String::from);
    let (child, job) = spawn(&exe, &args)?;
    Ok(Ready { child, _job: job, key: format!("{}\n{system}", model(cfg)) })
}

impl Claude {
    pub fn reset(&self) {
        self.ready.lock().unwrap().take();
    }

    pub async fn warm(&self, cfg: &Config, system: &str) {
        let key = format!("{}\n{system}", model(cfg));
        let have = self.ready.lock().unwrap().as_ref().is_some_and(|r| r.key == key);
        if !have {
            if let Ok(r) = start(cfg, system) {
                *self.ready.lock().unwrap() = Some(r);
            }
        }
    }

    pub async fn ask(&self, cfg: &Config, ask: &Ask<'_>, on: Option<&UnboundedSender<String>>) -> Result<String, String> {
        let key = format!("{}\n{}", model(cfg), ask.system);
        // A one-off question leaves the waiting process for the next real task.
        let waiting = { let mut r = self.ready.lock().unwrap(); if r.as_ref().is_some_and(|r| r.key == key) { r.take() } else { None } };
        let waiting = waiting.and_then(|mut r| matches!(r.child.try_wait(), Ok(None)).then_some(r));
        let mut ready = match waiting {
            Some(r) => r,
            None => start(cfg, ask.system)?,
        };
        let mut content = Vec::new();
        if let Some(i) = ask.image {
            content.push(json!({"type":"image","source":{"type":"base64","media_type":"image/jpeg","data":base64::engine::general_purpose::STANDARD.encode(i)}}));
        }
        content.push(json!({"type":"text","text":ask.context}));
        let line = format!("{}\n", json!({"type":"user","message":{"role":"user","content":content}}));
        let mut stdin = ready.child.stdin.take().ok_or("Claude Code didn’t start.")?;
        let stdout = ready.child.stdout.take().ok_or("Claude Code didn’t start.")?;
        stdin.write_all(line.as_bytes()).await.map_err(|_| "Claude Code closed early. Check that it is signed in.")?;
        drop(stdin);
        let mut lines = BufReader::new(stdout).lines();
        let mut text = String::new();
        let read = async {
            while let Ok(Some(l)) = lines.next_line().await {
                let Ok(v) = serde_json::from_str::<Value>(&l) else { continue };
                match v["type"].as_str() {
                    Some("stream_event") => {
                        if let Some(d) = v["event"]["delta"]["text"].as_str().filter(|_| v["event"]["delta"]["type"] == "text_delta") {
                            on.map(|t| t.send(d.to_owned()));
                        }
                    }
                    Some("assistant") => {
                        for part in v["message"]["content"].as_array().into_iter().flatten() {
                            text += part["text"].as_str().unwrap_or("");
                        }
                    }
                    Some("result") => {
                        let out = v["result"].as_str().unwrap_or("").to_owned();
                        return if v["is_error"] == true {
                            Err(if out.is_empty() { "Claude Code couldn’t finish that.".into() } else { out })
                        } else {
                            Ok(if out.is_empty() { text } else { out })
                        };
                    }
                    _ => {}
                }
            }
            Err("Claude Code closed without answering. Check that it is signed in.".to_owned())
        };
        let result = tokio::time::timeout(Duration::from_secs(90), read).await.unwrap_or_else(|_| Err("Claude Code took too long to answer.".into()));
        if result.is_ok() && ask.chain.is_empty() {
            self.warm(cfg, ask.system).await;
        }
        result
    }
}
