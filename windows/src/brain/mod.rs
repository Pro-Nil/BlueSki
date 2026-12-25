//! The AI services Blueski can ask. Each takes one question and returns raw reply text.
pub mod antigravity;
pub mod claude;
pub mod codex;
pub mod http;
pub mod pointer;
pub mod process;
pub mod responses;

use serde::{Deserialize, Serialize};
use crate::tools::Tools;
use std::sync::Arc;
use tokio::sync::mpsc::UnboundedSender;
use tokio_util::sync::CancellationToken;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "kebab-case")]
pub enum Kind {
    #[default]
    Codex,
    Claude,
    Antigravity,
    OpenAi,
    Gemini,
    OpenRouter,
    Local,
}

impl Kind {
    pub const ALL: [Kind; 7] = [Self::Codex, Self::Claude, Self::Antigravity, Self::OpenAi, Self::Gemini, Self::OpenRouter, Self::Local];
    pub fn name(self) -> &'static str {
        match self {
            Self::Codex => "Codex",
            Self::Claude => "Claude Code",
            Self::Antigravity => "Antigravity",
            Self::OpenAi => "OpenAI",
            Self::Gemini => "Gemini",
            Self::OpenRouter => "OpenRouter",
            Self::Local => "Local server",
        }
    }
    pub fn needs_key(self) -> bool {
        matches!(self, Self::OpenAi | Self::Gemini | Self::OpenRouter)
    }
    /// Can stream short command lines quickly enough for the continuous loop.
    pub fn runs_lines(self) -> bool {
        matches!(self, Self::OpenAi | Self::Gemini | Self::OpenRouter | Self::Local | Self::Antigravity)
    }
    /// Shown before the real list has been fetched.
    pub fn suggestions(self) -> &'static [&'static str] {
        match self {
            Self::Codex | Self::Local => &[],
            Self::Claude => &["sonnet", "haiku", "opus", "fable"],
            Self::Antigravity => antigravity::MODELS,
            Self::OpenAi => &["gpt-4.1-mini", "gpt-4.1", "gpt-4o-mini", "gpt-realtime-2.1"],
            Self::Gemini => &["gemini-2.5-flash", "gemini-2.5-pro", "gemini-live-1"],
            Self::OpenRouter => &["google/gemini-2.5-flash", "anthropic/claude-sonnet-4", "openai/gpt-4.1-mini"],
        }
    }
    /// Empty means "ask the service for its own default".
    pub fn default_model(self) -> &'static str {
        match self {
            Self::Claude => "sonnet",
            Self::Antigravity => "gemini-4-hydrogen-low",
            Self::OpenAi => "gpt-4.1-mini",
            Self::Gemini => "gemini-2.5-flash",
            Self::OpenRouter => "google/gemini-2.5-flash",
            Self::Codex | Self::Local => "",
        }
    }
}

impl Config {
    /// The live service to use, when the chosen model only works over a live connection.
    pub fn live(&self) -> Option<crate::settings::LiveProvider> {
        use crate::settings::LiveProvider as P;
        let m = self.model.to_lowercase();
        let live = m.contains("realtime") || m.split(['-', '/']).any(|p| p == "live");
        match self.kind {
            Kind::OpenAi if live => Some(P::OpenAi),
            Kind::Gemini if live => Some(P::Gemini),
            Kind::OpenRouter if live || m.contains("grok-voice") => Some(P::OpenRouter),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct Config {
    pub kind: Kind,
    pub model: String,
    pub port: u16,
    pub fast: bool,
}

pub struct Ask<'a> {
    pub system: &'a str,
    pub context: &'a str,
    /// The shape of the answer, or `None` for plain text and command lines.
    pub schema: Option<serde_json::Value>,
    pub image: Option<&'a [u8]>,
    /// Earlier turns of the same task.
    pub history: &'a [Turn],
    /// The same for every question in one task, so a service can continue instead of starting over.
    pub chain: &'a str,
}

#[derive(Debug, Clone, Default)]
pub struct Turn {
    pub user: bool,
    pub text: String,
    pub image: Option<Arc<Vec<u8>>>,
}

impl Ask<'_> {
    /// Everything in one text, for services that take a single message.
    fn flat(&self) -> String {
        let past: String = self.history.iter().rev().take(4).rev().map(|t| format!("{}: {}\n", if t.user { "USER" } else { "ASSISTANT" }, t.text)).collect();
        let shape = self.schema.as_ref().map(|s| format!("\nReply with ONLY a JSON object matching this schema: {s}")).unwrap_or_default();
        format!("{}{shape}\n{past}{}", self.system, self.context)
    }
}

fn data_url(jpeg: &[u8]) -> String {
    format!("data:image/jpeg;base64,{}", crate::voice::encode(jpeg))
}

#[derive(Default)]
pub struct Brains {
    codex: codex::Codex,
    claude: claude::Claude,
    antigravity: antigravity::Antigravity,
    responses: responses::Responses,
    http: http::Http,
}

pub const CANCELLED: &str = "Stopped.";

impl Brains {
    /// Starts the chosen service early so the first question is quick.
    pub async fn warm(&self, cfg: &Config, system: &str) {
        match cfg.kind {
            Kind::Codex => drop(self.codex.connect().await),
            Kind::Claude => self.claude.warm(cfg, system).await,
            Kind::Antigravity => self.antigravity.warm(cfg).await,
            _ => {}
        }
    }

    pub async fn ask(&self, cfg: &Config, ask: &Ask<'_>, cancel: &CancellationToken) -> Result<String, String> {
        self.stream(cfg, ask, None, cancel).await
    }

    /// Sends each piece of the answer to `on` as it arrives, and returns the whole of it.
    pub async fn stream(&self, cfg: &Config, ask: &Ask<'_>, on: Option<&UnboundedSender<String>>, cancel: &CancellationToken) -> Result<String, String> {
        let work = async {
            match cfg.kind {
                Kind::Codex => self.codex.ask(cfg, ask, on, cancel).await,
                Kind::Claude => self.claude.ask(cfg, ask, on).await,
                Kind::Antigravity => self.antigravity.ask(cfg, ask, on, cancel).await,
                Kind::OpenAi if ask.schema.is_none() => {
                    let key = crate::win::secrets::load(cfg.kind.name()).unwrap_or_default();
                    match self.responses.ask(cfg, &key, ask, on).await {
                        Err(responses::Failed::Unreachable) => self.http.stream(cfg, ask, on).await,
                        Err(responses::Failed::Told(e)) => Err(e),
                        Ok(t) => Ok(t),
                    }
                }
                _ => self.http.stream(cfg, ask, on).await,
            }
        };
        tokio::select! {
            r = work => r.map_err(|e| crate::core::redact::redact(&e)),
            _ = cancel.cancelled() => Err(CANCELLED.into()),
        }
    }

    /// Whether Codex can work through a task by itself. Older versions only answer questions.
    pub async fn codex_is_current(&self) -> bool {
        self.codex.is_current().await
    }

    /// Lets Codex work through a whole task, calling the tools itself. Returns its closing words and how often it used a tool.
    pub async fn agent(&self, cfg: &Config, system: &str, text: &str, images: &[&[u8]], tools: Arc<dyn Tools>, on: Option<&UnboundedSender<String>>, cancel: &CancellationToken) -> Result<(String, u32), String> {
        self.codex.agent(cfg, system, text, images, tools, on, cancel).await.map_err(|e| crate::core::redact::redact(&e))
    }

    pub async fn models(&self, cfg: &Config) -> Result<Vec<String>, String> {
        match cfg.kind {
            Kind::Codex => self.codex.models().await.map(|m| m.into_iter().map(|m| m.id).collect()),
            Kind::Claude => Ok(cfg.kind.suggestions().iter().map(|s| s.to_string()).collect()),
            Kind::Antigravity => self.antigravity.models().await,
            _ => self.http.models(cfg).await.map_err(|e| crate::core::redact::redact(&e)),
        }
    }

    pub fn shutdown(&self) {
        self.codex.reset();
        self.claude.reset();
        self.antigravity.reset();
    }
}

/// Why this brain cannot be used yet, if anything.
pub fn problem(cfg: &Config) -> Option<String> {
    match cfg.kind {
        Kind::Codex if process::locate("codex").is_none() => Some("Codex isn’t installed. Install it and sign in, or choose another brain.".into()),
        Kind::Claude if process::locate("claude").is_none() => Some("Claude Code isn’t installed. Install it and sign in, or choose another brain.".into()),
        Kind::Antigravity if process::locate("agy").is_none() => Some("Antigravity isn’t installed. Install it and sign in, or choose another brain.".into()),
        Kind::Local if cfg.model.is_empty() => Some("Choose a model from your local server in Settings.".into()),
        k if k.needs_key() && crate::win::secrets::load(k.name()).is_none() => Some(format!("Add your {} API key in Settings.", k.name())),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::settings::LiveProvider as P;

    #[test]
    fn live_models_are_recognised() {
        let c = |kind, m: &str| Config { kind, model: m.into(), ..Default::default() };
        for (kind, m, want) in [(Kind::Gemini, "gemini-live-1", Some(P::Gemini)), (Kind::Gemini, "gemini-2.5-flash", None), (Kind::OpenAi, "gpt-realtime-2.1", Some(P::OpenAi)), (Kind::OpenAi, "", None),
            (Kind::OpenRouter, "google/gemini-3.8-live", Some(P::OpenRouter)), (Kind::OpenRouter, "x-ai/grok-voice", Some(P::OpenRouter)), (Kind::OpenRouter, "some/olive-1", None), (Kind::Local, "my-live-model", None)] {
            assert_eq!(c(kind, m).live(), want, "{m}");
        }
        assert_eq!(http::model(&c(Kind::Gemini, "gemini-live-1")), Kind::Gemini.default_model());
    }
}
