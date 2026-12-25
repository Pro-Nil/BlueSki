//! What was said and done recently, so follow-ups make sense. Kept in memory only, never on disk.
use super::redact::redact;
use std::time::{Duration, Instant};

const TURNS: usize = 24;
const CHARS: usize = 12_000;
const TTL: Duration = Duration::from_secs(1800);

#[derive(Default)]
pub struct Memory {
    turns: Vec<(String, Instant)>,
    app: String,
    host: String,
    pub file: String,
}

fn clip(s: &str, n: usize) -> String {
    redact(s.trim()).chars().take(n).collect()
}

impl Memory {
    pub fn clear(&mut self) {
        *self = Self::default();
    }
    pub fn add(&mut self, request: &str, answer: &str, app: &str, host: &str) {
        self.add_at(request, answer, app, host, Instant::now());
    }
    fn add_at(&mut self, request: &str, answer: &str, app: &str, host: &str, now: Instant) {
        self.turns.retain(|(_, at)| now.duration_since(*at) <= TTL);
        self.turns.push((format!("{} → {}", clip(request, 400), clip(answer, 1200)), now));
        if !app.is_empty() { self.app = app.into(); }
        self.host = host.into();
        while self.turns.len() > TURNS || (self.turns.len() > 1 && self.turns.iter().map(|t| t.0.chars().count()).sum::<usize>() > CHARS) {
            self.turns.remove(0);
        }
    }
    pub fn turns(&self) -> Vec<String> {
        let now = Instant::now();
        self.turns.iter().filter(|(_, at)| now.duration_since(*at) <= TTL).map(|t| t.0.clone()).collect()
    }
    /// Where the last task happened, for "do the same there" and "send that file".
    pub fn context(&self) -> String {
        if self.turns().is_empty() {
            return String::new();
        }
        let mut v = Vec::new();
        for (k, t) in [("Last app", &self.app), ("Last site", &self.host), ("Last file", &self.file)] {
            if !t.is_empty() { v.push(format!("{k}: {}", clip(t, 200))); }
        }
        v.join(". ")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stays_small_recent_and_clean() {
        let mut m = Memory::default();
        let start = Instant::now();
        m.add_at("old", "x", "Edge", "a.com", start);
        for i in 0..40 {
            m.add_at(&format!("q{i}"), &"z".repeat(3000), "Edge", "a.com", start);
        }
        let t = m.turns();
        assert!(t.len() <= TURNS && t.iter().map(|x| x.chars().count()).sum::<usize>() <= CHARS && t.last().unwrap().starts_with("q39"));
        m.add_at("key sk-proj-abcdefgh12345678", "ok", "", "", start);
        assert!(!m.turns().last().unwrap().contains("abcdefgh"));
        m.add_at("late", "ok", "Word", "", start + TTL + Duration::from_secs(1));
        assert_eq!(m.turns.len(), 1);
        assert_eq!(m.context(), "Last app: Word");
        m.clear();
        assert!(m.turns().is_empty() && m.context().is_empty());
    }
}
