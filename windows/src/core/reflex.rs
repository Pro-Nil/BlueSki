//! Learned shortcuts: a task the brain finished and checked is replayed next time without asking it.
//! Only navigation is kept. Typed text, personal details and risky actions never are.
use super::command::{is_generative_write, Click, Command};
use super::keys::{Point, Shortcut};
use super::plan::Observation;
use super::redact::contains_secret;
use super::safety::{self, Verdict};
use super::store::{id, now, File};
use super::visit::{validate_https, Visit};
use regex::Regex;
use serde::{Deserialize, Serialize};
use std::path::Path;
use std::sync::{LazyLock, Mutex};

const TTL: u64 = 14 * 24 * 3600;
const MAX: usize = 200;
pub const MAX_STEPS: usize = 4;
const POLITE: &[&str] = &["please", "can", "could", "would", "you", "me", "hey", "blueski", "just", "the", "a", "an", "my", "now", "really"];
const SECRET_WORDS: &[&str] = &["password", "passcode", "otp", "pin code", "cvv", "ssn", "social security", "credit card", "debit card", "api key",
    "secret key", "bearer ", "private key", "bank account", "routing number"];
static PERSONAL: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}|\p{N}{5,}").unwrap());

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Step {
    pub kind: String,
    pub value: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Reflex {
    pub id: String,
    pub app: String,
    pub host: String,
    pub intent: String,
    pub words: Vec<String>,
    pub steps: Vec<Step>,
    pub hits: u32,
    pub used: u64,
}

pub fn sensitive(raw: &str) -> bool {
    let low = raw.to_lowercase();
    SECRET_WORDS.iter().any(|w| low.contains(w)) || PERSONAL.is_match(raw) || contains_secret(raw)
}

fn normalize(raw: &str) -> String {
    let edge = |c: char| c.is_whitespace() || (!c.is_alphanumeric() && c.is_ascii_punctuation()) || "“”’‘…".contains(c);
    raw.to_lowercase().trim_matches(edge).split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Every name, number and place is kept, so "message Alice" can never match "message Bob".
fn words(norm: &str) -> Vec<String> {
    let all: Vec<String> = norm.split(' ').map(|w| w.trim_matches(|c: char| c.is_ascii_punctuation() || "“”’‘…".contains(c)).to_owned()).filter(|w| !w.is_empty()).collect();
    let kept: Vec<String> = all.iter().filter(|w| !POLITE.contains(&w.as_str())).cloned().collect();
    if kept.is_empty() { all } else { kept }
}

/// The meaning depends on what is on screen or was said before, so it is never replayed.
pub fn depends_on_context(raw: &str) -> bool {
    const VAGUE: &[&str] = &["this", "that", "it", "these", "those", "here", "there", "them", "again", "same", "last", "previous", "latest", "newest", "first", "next"];
    normalize(raw).split(' ').any(|w| VAGUE.contains(&w.trim_matches(|c: char| c.is_ascii_punctuation())))
}

/// `None` when the step must not be remembered.
pub fn distil(cmd: &Command, seen: &Observation) -> Option<Step> {
    let s = |kind: &str, value: String| Some(Step { kind: kind.into(), value });
    match cmd {
        Command::Open(a) => s("open", a.clone()),
        Command::Visit(v) => s("visit", v.url.to_string()),
        // The name, never the number: numbers change whenever the window does.
        Command::Press(q) => {
            let name = &seen.controls.get(q.parse::<usize>().ok()?.checked_sub(1)?)?.0;
            let same = seen.controls.iter().filter(|c| c.0.eq_ignore_ascii_case(name)).count();
            (same == 1 && !name.trim().is_empty() && name.trim().parse::<i32>().is_err()).then(|| s("click", name.clone()))?
        }
        Command::ClickAt(k, Some(p)) => s(match k { Click::Left => "click_xy", Click::Double => "double_xy", Click::Right => "right_xy" }, format!("{},{}", p.x, p.y)),
        Command::Key(k) => s("key", k.name()),
        Command::Scroll(px) => s("scroll", px.to_string()),
        _ => None,
    }
}

fn safe(s: &Step) -> bool {
    if sensitive(&s.value) && !matches!(s.kind.as_str(), "scroll") {
        return false;
    }
    match s.kind.as_str() {
        "open" => !safety::is_shell(&s.value),
        "visit" => validate_https(&s.value, true).is_some_and(|u| !safety::is_risky_url(&u)),
        "click" => !safety::is_risky_label(&s.value),
        "key" => Shortcut::parse(&s.value).is_some_and(|k| matches!(safety::shortcut(&k), Verdict::Allow)),
        "click_xy" | "double_xy" | "right_xy" => Point::parse(&s.value).is_some(),
        "scroll" => s.value.parse::<i32>().is_ok(),
        _ => false,
    }
}

impl Reflex {
    pub fn commands(&self) -> Option<Vec<Command>> {
        self.steps.iter().map(|s| {
            let at = |k| Point::parse(&s.value).map(|p| Command::ClickAt(k, Some(p)));
            match s.kind.as_str() {
                _ if !safe(s) => None,
                "open" => Some(Command::Open(s.value.clone())),
                "visit" => Some(Command::Visit(Visit { browser: None, url: validate_https(&s.value, true)? })),
                "click" => Some(Command::Press(s.value.clone())),
                "click_xy" => at(Click::Left),
                "double_xy" => at(Click::Double),
                "right_xy" => at(Click::Right),
                "key" => Shortcut::parse(&s.value).map(Command::Key),
                "scroll" => s.value.parse().ok().map(Command::Scroll),
                _ => None,
            }
        }).collect::<Option<Vec<_>>>().filter(|v| !v.is_empty())
    }
}

pub struct Reflexes {
    file: File,
    items: Mutex<Vec<Reflex>>,
}

impl Reflexes {
    pub fn open(dir: &Path) -> Self {
        let file = File::new(dir, "reflexes.json");
        let mut items: Vec<Reflex> = file.load();
        items.retain(|r| keep(r, now()));
        Self { file, items: Mutex::new(items) }
    }

    pub fn all(&self) -> Vec<Reflex> {
        let mut v = self.items.lock().unwrap();
        v.retain(|r| keep(r, now()));
        v.sort_by_key(|r| std::cmp::Reverse(r.used));
        v.clone()
    }

    pub fn find(&self, request: &str, app: &str, host: &str) -> Option<Reflex> {
        self.find_at(request, app, host, now())
    }
    fn find_at(&self, request: &str, app: &str, host: &str, now: u64) -> Option<Reflex> {
        let norm = normalize(request);
        if norm.chars().count() < 3 || sensitive(request) || depends_on_context(request) {
            return None;
        }
        let want = words(&norm);
        let mut v = self.items.lock().unwrap();
        let r = v.iter_mut().find(|r| keep(r, now) && r.app.eq_ignore_ascii_case(app) && r.host.eq_ignore_ascii_case(host) && r.words == want)?;
        r.hits += 1;
        r.used = now;
        let hit = r.clone();
        let _ = self.file.save(&*v);
        Some(hit)
    }

    pub fn learn(&self, request: &str, app: &str, host: &str, steps: Vec<Step>) -> bool {
        self.learn_at(request, app, host, steps, now())
    }
    fn learn_at(&self, request: &str, app: &str, host: &str, steps: Vec<Step>, now: u64) -> bool {
        let norm = normalize(request);
        if norm.chars().count() < 3 || steps.is_empty() || steps.len() > MAX_STEPS || sensitive(request) || depends_on_context(request)
            || is_generative_write(request) || !steps.iter().all(safe)
        {
            return false;
        }
        let r = Reflex { id: id(), app: app.to_lowercase(), host: host.to_lowercase(), words: words(&norm), intent: norm, steps, hits: 1, used: now };
        let mut v = self.items.lock().unwrap();
        v.retain(|o| keep(o, now) && !(o.app == r.app && o.host == r.host && o.words == r.words));
        v.push(r);
        v.sort_by_key(|r| std::cmp::Reverse(r.used));
        v.truncate(MAX);
        self.file.save(&*v).is_ok()
    }

    pub fn forget(&self, id: &str) {
        let mut v = self.items.lock().unwrap();
        v.retain(|r| r.id != id);
        let _ = self.file.save(&*v);
    }
    pub fn clear(&self) {
        let mut v = self.items.lock().unwrap();
        v.clear();
        let _ = self.file.save(&*v);
    }
}

fn keep(r: &Reflex, now: u64) -> bool {
    now.saturating_sub(r.used) <= TTL && !sensitive(&r.intent) && r.steps.iter().all(safe)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn store() -> (Reflexes, std::path::PathBuf) {
        let dir = std::env::temp_dir().join(format!("bsk-reflex-{}", id()));
        (Reflexes::open(&dir), dir)
    }
    fn st(k: &str, v: &str) -> Vec<Step> { vec![Step { kind: k.into(), value: v.into() }] }

    #[test]
    fn matches_only_the_same_request_in_the_same_place() {
        let (r, dir) = store();
        assert!(r.learn_at("Open my messages with Alice", "Chrome", "reddit.com", st("click", "Chat"), 100));
        let hit = r.find_at("please open the messages with alice!", "chrome", "reddit.com", 200).unwrap();
        assert_eq!(hit.commands().unwrap(), vec![Command::Press("Chat".into())]);
        for (q, app, host, t) in [("open my messages with Bob", "chrome", "reddit.com", 200), ("open my messages with Alice", "chrome", "x.com", 200),
            ("open my messages with Alice", "edge", "reddit.com", 200), ("open my messages with Alice", "chrome", "reddit.com", 201 + TTL)] {
            assert!(r.find_at(q, app, host, t).is_none(), "{q} {app} {host} {t}");
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn never_learns_private_or_risky_things() {
        let (r, dir) = store();
        for (q, steps) in [("open account 12345678", st("click", "Chat")), ("email a@b.com", st("click", "Chat")), ("open my password list", st("click", "Chat")),
            ("open this", st("click", "Chat")), ("write an email to Sam", st("click", "Chat")), ("say hello", st("type", "hello")),
            ("finish the order", st("click", "Place order")), ("open the terminal", st("open", "PowerShell")), ("shut the app", st("key", "alt+f4")), ("nothing", vec![])] {
            assert!(!r.learn_at(q, "a", "", steps, 1), "{q}");
        }
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn numbers_become_names() {
        let p = Point { x: 1, y: 1 };
        let o = Observation { controls: vec![("Inbox".into(), p), ("Save".into(), p), ("Save".into(), p)], ..Default::default() };
        assert_eq!(distil(&Command::Press("1".into()), &o), Some(Step { kind: "click".into(), value: "Inbox".into() }));
        assert_eq!(distil(&Command::Press("2".into()), &o), None, "two controls share that name");
        assert_eq!(distil(&Command::Type("x".into()), &o), None);
    }
}
