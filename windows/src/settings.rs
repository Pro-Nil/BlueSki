//! Preferences saved between runs. API keys are never part of this file.
use crate::brain::{Config, Kind};
use crate::core::safety::Mode;
use crate::core::speech::Pace;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::PathBuf;

pub fn data_dir() -> PathBuf {
    if let Some(d) = std::env::var_os("BLUESKI_HOME") {
        return d.into();
    }
    std::env::var_os("LOCALAPPDATA").map(PathBuf::from).unwrap_or_else(std::env::temp_dir).join("Blueski")
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "kebab-case")]
pub enum LiveProvider {
    #[default]
    Gemini,
    OpenAi,
    OpenRouter,
}

impl LiveProvider {
    pub fn key_name(self) -> &'static str {
        match self {
            Self::Gemini => Kind::Gemini.name(),
            Self::OpenAi => Kind::OpenAi.name(),
            Self::OpenRouter => Kind::OpenRouter.name(),
        }
    }
    pub fn default_model(self) -> &'static str {
        match self {
            Self::Gemini => "gemini-live-1",
            Self::OpenAi => "gpt-realtime-2.1",
            Self::OpenRouter => "google/gemini-3.8-live",
        }
    }
    pub fn suggestions(self) -> &'static [&'static str] {
        match self {
            Self::Gemini => &["gemini-live-1", "gemini-4-live", "gemini-live-duplex-1", "gemini-2.5-flash-live"],
            Self::OpenAi => &["gpt-realtime-2.1", "gpt-realtime-2.1-mini"],
            Self::OpenRouter => &["google/gemini-3.8-live", "google/gemini-live-duplex-1", "openai/gpt-realtime-2.1", "x-ai/grok-voice"],
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Settings {
    pub brain: Kind,
    pub models: BTreeMap<String, String>,
    pub port: u16,
    pub fast: bool,
    pub preferences: String,
    pub hotkey: String,
    pub mode: Mode,
    /// Lets the brain see pictures of the window.
    pub vision: bool,
    /// Reads answers aloud.
    pub speak: bool,
    pub mcp: bool,
    pub live_provider: LiveProvider,
    pub live_model: String,
    /// The user agreed that live voice sends audio and window pictures to the provider.
    pub live_consent: bool,
    /// Extra apps whose windows are never read or pictured.
    pub excluded: Vec<String>,
    pub position: Option<(i32, i32)>,
    pub welcomed: bool,
    /// Confirm before every click, key press and typing.
    pub ask: bool,
    /// Skip every confirmation and limit.
    pub unleashed: bool,
    /// Stream short commands instead of small plans, with brains that can.
    pub continuous: bool,
    /// Act on each phrase while the user is still talking.
    pub chunks: bool,
    /// Wait for a separate check before saying a task is done.
    pub strict: bool,
    /// Ask again if the window changes while the brain is thinking.
    pub watch: bool,
    /// Remember checked tasks and replay them.
    pub learn: bool,
    /// Do not announce routine actions.
    pub quiet: bool,
    pub cues: bool,
    pub companion: bool,
    pub pace: Pace,
    /// Wait longer when a sentence sounds unfinished.
    pub smart_pauses: bool,
    /// Two letters, such as `en` or `hi`.
    pub language: String,
    /// Windows' own speech recognition instead of the one inside Blueski.
    pub windows_speech: bool,
    pub pointer_url: String,
    pub pointer_model: String,
    pub sounds: bool,
    /// Use the browser engine's own real-time connection for OpenAI.
    pub webrtc: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            brain: Kind::Codex, models: BTreeMap::new(), port: 11434, fast: true, preferences: String::new(), hotkey: "alt+space".into(),
            mode: Mode::Drive, vision: true, speak: false, mcp: false, live_provider: LiveProvider::Gemini, live_model: String::new(),
            live_consent: false, excluded: Vec::new(), position: None, welcomed: false,
            ask: false, unleashed: false, continuous: true, chunks: true, strict: false, watch: false, learn: true, quiet: true, cues: true, companion: true,
            pace: Pace::Quick, smart_pauses: true, language: "en".into(), windows_speech: false, pointer_url: String::new(), pointer_model: String::new(), sounds: false, webrtc: true,
        }
    }
}

const PRIVATE_APPS: &[&str] = &["1password", "bitwarden", "keepass", "lastpass", "dashlane", "proton pass", "protonpass", "nordpass", "enpass", "windows security", "credential manager"];

impl Settings {
    pub fn load() -> Self {
        std::fs::read_to_string(data_dir().join("settings.json")).ok().and_then(|s| serde_json::from_str(&s).ok()).unwrap_or_default()
    }

    /// Written to a second file first, so a crash cannot leave half a settings file.
    pub fn save(&self) -> std::io::Result<()> {
        let dir = data_dir();
        std::fs::create_dir_all(&dir)?;
        let tmp = dir.join("settings.json.tmp");
        std::fs::write(&tmp, serde_json::to_string_pretty(self)?)?;
        std::fs::rename(tmp, dir.join("settings.json"))
    }

    pub fn config(&self) -> Config {
        self.config_for(self.brain)
    }
    pub fn config_for(&self, kind: Kind) -> Config {
        Config { kind, model: self.models.get(kind.name()).cloned().unwrap_or_default(), port: self.port, fast: self.fast }
    }
    pub fn live_model(&self) -> &str {
        if self.live_model.trim().is_empty() { self.live_provider.default_model() } else { self.live_model.trim() }
    }

    pub fn pointer_account(&self) -> Option<String> {
        crate::brain::pointer::address(&self.pointer_url()).map(|u| crate::brain::pointer::account(&u))
    }

    /// The pointer helper's address, if one is set and allowed.
    pub fn pointer_url(&self) -> String {
        let raw = if self.pointer_url.trim().is_empty() { std::env::var("BLUESKI_POINTER_URL").unwrap_or_default() } else { self.pointer_url.clone() };
        if crate::brain::pointer::address(&raw).is_some() { raw } else { String::new() }
    }

    /// Password managers and the user's own list are never read or shared.
    pub fn is_private(&self, app: &str, title: &str) -> bool {
        let hay = format!("{app} {title}").to_lowercase();
        PRIVATE_APPS.iter().any(|p| hay.contains(p)) || self.excluded.iter().any(|p| !p.trim().is_empty() && hay.contains(&p.trim().to_lowercase()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn old_or_partial_files_still_load() {
        let s: Settings = serde_json::from_str(r#"{"brain":"gemini","somethingNew":1}"#).unwrap();
        assert_eq!((s.brain, s.port, s.vision, s.mcp), (Kind::Gemini, 11434, true, false));
    }

    #[test]
    fn private_apps() {
        let s = Settings { excluded: vec!["Banking".into(), " ".into()], ..Default::default() };
        assert!(s.is_private("KeePassXC", "") && s.is_private("Google Chrome", "My banking - Chrome"));
        assert!(!s.is_private("Notepad", "list"));
    }
}
