//! "Whenever I clap, pause the music": commands run when this PC hears a chosen sound.
//! The page recognises sounds on this PC. Only their names come here.
use crate::core::store::{id, File};
use crate::session::Session;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant};

/// The names the sound model knows, one per line.
static NAMES: LazyLock<Vec<&'static str>> = LazyLock::new(|| include_str!("sounds.txt").lines().collect());
const COOLDOWN: Duration = Duration::from_secs(4);
pub const SURE: f32 = 0.65;

pub fn names() -> &'static [&'static str] {
    &NAMES
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Rule {
    pub id: String,
    pub sound: String,
    pub action: String,
    pub sure: f32,
    pub on: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Wish {
    Add(&'static str, String),
    /// It sounds like a trigger, but no known sound matches.
    Unknown(String),
    Off,
    Clear,
}

const SKIP: &[&str] = &["a", "an", "the", "my", "your", "i", "me", "we", "you", "he", "she", "it", "make", "makes", "making", "do", "does", "give", "play", "sound", "sounds", "hear", "heard",
    "there", "is", "are", "of", "on", "in", "at", "to", "for", "with", "someone"];

fn alike(a: &str, b: &str) -> f64 {
    let (short, long) = (a.chars().count().min(b.chars().count()), a.chars().count().max(b.chars().count()));
    if a == b { return 1.0; }
    let same = a.chars().zip(b.chars()).take_while(|(x, y)| x == y).count();
    let ratio = |n: usize| n as f64 / long as f64;
    if short >= 3 && same == short { 0.72 + 0.23 * ratio(short) }
    else if short >= 4 && same >= 4 && same as f64 / short as f64 >= 0.75 { 0.70 + 0.25 * ratio(same) }
    // "snap" and "snapping" share a start; "clap" and "clapping" too.
    else { 0.0 }
}

/// The known sound a phrase means, compared word by word.
pub fn find(phrase: &str) -> Option<&'static str> {
    let split = |s: &str| s.to_lowercase().split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()).map(str::to_owned).collect::<Vec<_>>();
    let said: Vec<String> = split(phrase).into_iter().filter(|w| !SKIP.contains(&w.as_str())).collect();
    if said.is_empty() { return None; }
    let mut best: Option<(f64, f64, &'static str)> = None;
    for name in names() {
        // "Dog" and "Slap, smack": each part between commas is another name for the same sound.
        for part in name.split(',') {
            let words: Vec<String> = split(part).into_iter().filter(|w| !SKIP.contains(&w.as_str())).collect();
            if words.is_empty() { continue; }
            let mut used = std::collections::HashSet::new();
            let mut hit = 0.0;
            for w in &words {
                let top = said.iter().enumerate().map(|(i, s)| (alike(w, s), i)).fold((0.0, 0), |a, b| if b.0 > a.0 { b } else { a });
                if top.0 > 0.0 { used.insert(top.1); hit += top.0; }
            }
            let (cover, ours) = (hit / words.len() as f64, used.len() as f64 / said.len() as f64);
            if hit < 0.8 || cover < 0.55 || ours < 0.5 { continue; }
            let score = hit * 0.5 + cover * 1.5;
            if best.is_none_or(|b| score > b.0 + 0.001 || ((score - b.0).abs() <= 0.001 && cover > b.1)) {
                best = Some((score, cover, name));
            }
        }
    }
    best.map(|b| b.2)
}

pub fn parse(raw: &str) -> Option<Wish> {
    let text = raw.trim();
    let low = text.to_lowercase();
    let bare = low.trim_matches(['.', '!', '?']);
    if ["clear sound triggers", "delete all sound triggers", "remove all sound triggers"].contains(&bare) { return Some(Wish::Clear); }
    if ["stop sound triggers", "disable sound triggers", "turn off sound triggers"].contains(&bare) { return Some(Wish::Off); }
    const LEADS: &[&str] = &["whenever you hear ", "when you hear ", "every time you hear ", "anytime you hear ", "whenever i ", "when i ", "every time i ", "anytime i ",
        "whenever there is ", "when there is ", "whenever someone ", "when someone "];
    const BREAKS: &[&str] = &[" you've to ", " you’ve to ", " you have to ", " you should ", " you need to ", " you must ", " then ", " please ", " always ", ", ", ": ", " - ", " — "];
    let rest = LEADS.iter().find_map(|l| crate::core::visit::strip_prefix_ci(text, l))?;
    let low = rest.to_lowercase();
    if low.len() != rest.len() { return None; }
    let (at, len) = BREAKS.iter().filter_map(|b| low.find(b).map(|i| (i, b.len()))).min()?;
    let edge = |c: char| c.is_whitespace() || ",:".contains(c);
    let sound = rest[..at].trim_matches(edge);
    let mut action = rest[at + len..].trim_matches(edge);
    action = crate::core::visit::strip_prefix_ci(action, "to ").unwrap_or(action).trim();
    if sound.is_empty() || action.chars().count() < 2 { return None; }
    Some(find(sound).map_or_else(|| Wish::Unknown(sound.to_owned()), |s| Wish::Add(s, action.to_owned())))
}

pub struct Sounds {
    file: File,
    rules: Mutex<Vec<Rule>>,
    fired: Mutex<HashMap<String, Instant>>,
    pub last: Mutex<Option<(String, f32)>>,
}

impl Sounds {
    pub fn open(dir: &Path) -> Self {
        let file = File::new(dir, "sound-triggers.json");
        let rules = file.load();
        Self { file, rules: Mutex::new(rules), fired: Default::default(), last: Default::default() }
    }
    pub fn all(&self) -> Vec<Rule> {
        self.rules.lock().unwrap().clone()
    }
    pub fn add(&self, sound: &str, action: &str) -> Result<(), String> {
        let action = action.trim();
        if !names().contains(&sound) || action.is_empty() {
            return Err("Choose a sound and write what to do.".into());
        }
        let mut r = self.rules.lock().unwrap();
        r.push(Rule { id: id(), sound: sound.into(), action: action.into(), sure: SURE, on: true });
        self.file.save(&*r)
    }
    pub fn change(&self, id: &str, on: Option<bool>) -> Result<(), String> {
        let mut r = self.rules.lock().unwrap();
        match on {
            Some(on) => r.iter_mut().filter(|x| x.id == id).for_each(|x| x.on = on),
            None => r.retain(|x| x.id != id),
        }
        self.file.save(&*r)
    }
    pub fn clear(&self) {
        let mut r = self.rules.lock().unwrap();
        r.clear();
        let _ = self.file.save(&*r);
    }
    /// The rule to run now, if any. Each waits a few seconds before it can run again.
    fn fire(&self, heard: &[(String, f32)], now: Instant) -> Option<Rule> {
        let rules = self.rules.lock().unwrap();
        let mut fired = self.fired.lock().unwrap();
        let r = rules.iter().filter(|r| r.on).find(|r| heard.iter().any(|(n, p)| *n == r.sound && *p >= r.sure) && fired.get(&r.id).is_none_or(|t| now.duration_since(*t) >= COOLDOWN))?;
        fired.insert(r.id.clone(), now);
        Some(r.clone())
    }
}

impl Session {
    /// Whether the page should be listening for sounds right now.
    pub fn wants_sounds(&self) -> bool {
        self.settings.read().unwrap().sounds && self.sounds.all().iter().any(|r| r.on)
    }
    pub fn sync_sounds(&self) {
        self.ui.send("sounds", serde_json::json!(self.wants_sounds()));
    }

    /// Names and certainty from the page, most likely first.
    pub fn heard_sounds(self: &Arc<Self>, heard: Vec<(String, f32)>) {
        if let Some(top) = heard.first().filter(|t| t.1 >= 0.25) { *self.sounds.last.lock().unwrap() = Some(top.clone()); }
        let s = self.snapshot();
        if !self.wants_sounds() || s.busy || s.listening || s.live || s.private || s.approval.is_some() || s.camera.is_some() || s.task.is_some() { return; }
        if let Some(r) = self.sounds.fire(&heard, Instant::now()) {
            self.tell(&format!("Heard {} · {}", r.sound.to_lowercase(), r.action));
            let me = self.clone();
            tokio::spawn(async move { me.submit(r.action).await });
        }
    }

    /// Handles "whenever I clap, …" and turning sound triggers off. False when the words are about something else.
    pub fn sound_rule(&self, text: &str) -> bool {
        let set = |on| {
            let mut s = self.settings.write().unwrap();
            s.sounds = on;
            let _ = s.save();
        };
        match parse(text) {
            None => return false,
            Some(Wish::Unknown(s)) => self.warn(&format!("I don’t know the sound “{s}”. Settings → Voice lists the ones I can hear.")),
            Some(Wish::Add(sound, action)) => match self.sounds.add(sound, &action) {
                Ok(()) => { set(true); self.tell(&format!("When I hear {}: {action}", sound.to_lowercase())); }
                Err(e) => self.warn(&e),
            },
            Some(Wish::Off) => { set(false); self.tell("Sound triggers are off."); }
            Some(Wish::Clear) => { self.sounds.clear(); set(false); self.tell("Sound triggers cleared."); }
        }
        self.sync_sounds();
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn understands_everyday_wording() {
        for (s, want) in [("clap", "Clapping"), ("snap my fingers", "Finger snapping"), ("barking", "Bark"), ("a dog barking", "Dog"), ("the doorbell", "Doorbell"), ("whistle", "Whistle"), ("a train whistle", "Train whistle"), ("cough", "Cough")] {
            assert_eq!(find(s), Some(want), "{s}");
        }
        assert_eq!(find("purple"), None);
        assert_eq!(parse("Whenever I clap, pause the music"), Some(Wish::Add("Clapping", "pause the music".into())));
        assert_eq!(parse("when you hear a doorbell you should to tell me").map(|w| matches!(w, Wish::Add("Doorbell", a) if a == "tell me")), Some(true));
        assert!(matches!(parse("whenever I xyzzy, open Notepad"), Some(Wish::Unknown(_))));
        assert_eq!(parse("Turn off sound triggers."), Some(Wish::Off));
        for no in ["open Notepad", "when is lunch", "whenever I clap", "when i, x"] { assert_eq!(parse(no), None, "{no}"); }
    }

    #[test]
    fn fires_once_and_then_waits() {
        let dir = std::env::temp_dir().join(format!("bsk-sounds-{}", id()));
        let s = Sounds::open(&dir);
        s.add("Clapping", "scroll down").unwrap();
        assert!(s.add("Nonsense", "x").is_err() && s.add("Clapping", " ").is_err());
        let (now, h) = (Instant::now(), |p| vec![("Speech".to_owned(), 0.9), ("Clapping".to_owned(), p)]);
        assert!(s.fire(&h(0.5), now).is_none());
        assert!(s.fire(&h(0.8), now).is_some() && s.fire(&h(0.8), now + Duration::from_secs(2)).is_none() && s.fire(&h(0.8), now + Duration::from_secs(5)).is_some());
        let again = Sounds::open(&dir);
        again.change(&again.all()[0].id, Some(false)).unwrap();
        assert!(again.fire(&h(0.9), now).is_none());
        again.change(&again.all()[0].id, None).unwrap();
        assert!(again.all().is_empty());
        std::fs::remove_dir_all(dir).unwrap();
    }
}
