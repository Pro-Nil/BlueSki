//! What spoken words mean moment to moment: when a sentence is finished, stop and pause phrases,
//! dictation that types as you talk, and scrolling that starts before you finish speaking.
use super::command::is_copy_prompt;
use super::visit::strip_prefix_ci;
use regex::Regex;
use serde::{Deserialize, Serialize};
use std::sync::LazyLock;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum Pace {
    #[default]
    Quick,
    Relaxed,
    Long,
}

static NOISE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\[[^\]]*\]|\([^)]*\)|\*[^*]*\*|[♪♫]").unwrap());

/// Removes markers such as "[MUSIC]". Empty when nothing was really said.
pub fn clean(raw: &str) -> String {
    let t = NOISE.replace_all(raw, " ").split_whitespace().collect::<Vec<_>>().join(" ");
    if t.chars().any(char::is_alphanumeric) { t } else { String::new() }
}

fn plain(raw: &str) -> String {
    let t = clean(raw).to_lowercase();
    let mut q = t.trim_matches(['.', '!', '?', ',', ';', ':', ' ']);
    while let Some(r) = q.strip_prefix("please ") { q = r.trim(); }
    while let Some(r) = q.strip_suffix(" please") { q = r.trim(); }
    q.to_owned()
}
fn is(raw: &str, set: &[&str]) -> bool {
    set.contains(&plain(raw).as_str())
}

const CANCEL: &[&str] = &["cancel", "cancel it", "cancel that", "never mind", "nevermind", "abort"];
const STOP: &[&str] = &["stop", "stop it", "stop now", "stop that", "stop stop", "stop listening", "stop blueski", "stop blue ski", "stop blue sky", "microphone off", "halt", "freeze"];

pub fn is_stop(raw: &str) -> bool { is(raw, STOP) || is(raw, CANCEL) }
pub fn is_cancel(raw: &str) -> bool { is(raw, CANCEL) }
pub fn is_pause(raw: &str) -> bool {
    is(raw, &["pause", "pause it", "pause that", "pause task", "hold on", "wait", "wait a second", "wait a sec", "one second", "hang on"])
}
pub fn is_resume(raw: &str) -> bool { is(raw, &["resume", "continue", "resume task", "keep going", "go ahead", "carry on"]) }
pub fn is_status(raw: &str) -> bool {
    is(raw, &["status", "progress", "what are you doing", "how far", "how's it going", "how is it going", "where are we"])
}
/// A question to answer while a task waits, without touching the task.
pub fn is_side_question(raw: &str) -> bool {
    let q = clean(raw).to_lowercase();
    ["why ", "what did you", "what is on", "what's on", "what do you see", "how far", "how long", "which ", "where is ", "where's ", "explain ", "summarize "]
        .iter().any(|p| q.starts_with(p)) || (q.ends_with('?') && !is_resume(&q))
}
/// "Actually, make it blue" → "make it blue".
pub fn revision(raw: &str) -> Option<String> {
    let t = clean(raw);
    ["actually, ", "actually ", "instead, ", "instead "].iter().find_map(|p| strip_prefix_ci(&t, p)).map(|r| r.trim().to_owned()).filter(|r| !r.is_empty())
}
pub fn is_filler(raw: &str) -> bool {
    is(raw, &["um", "uh", "umm", "hmm", "hm", "uhh", "er", "ah", "thanks", "thank you", "okay", "ok"])
}
pub fn yes_no(raw: &str) -> Option<bool> {
    if is(raw, &["confirm", "yes", "allow", "approve", "yes do it", "do it"]) { Some(true) }
    else if is_stop(raw) || is(raw, &["no", "don't", "deny", "don't allow"]) { Some(false) }
    else { None }
}

const GESTURES: &[&str] = &["scroll down", "scroll up", "scroll down a little", "scroll up a little", "scroll down a bit", "scroll up a bit", "page down", "page up",
    "scroll down a page", "scroll up a page", "show controls", "close tab", "refresh", "reload", "next tab", "previous tab", "zoom in", "zoom out", "go back",
    "go forward", "copy", "paste", "undo", "redo", "select all", "press enter"];
const ATOMIC: &[&str] = &["read window", "take a screenshot", "screenshot", "open downloads", "open desktop", "open documents", "open camera"];
const ALONE: &[&str] = &["click", "summarize", "summarise", "back", "forward", "refresh", "reload", "copy", "paste", "undo", "redo", "save", "scroll", "up", "down",
    "confirm", "stop", "cancel", "show", "yes", "no", "continue", "resume", "pause", "again", "more", "mute", "unmute", "louder", "quieter"];
const DANGLING: &[&str] = &["and", "or", "but", "then", "so", "because", "that", "which", "who", "where", "when", "while", "if", "to", "for", "in", "on", "at", "of",
    "with", "from", "by", "about", "into", "onto", "over", "under", "through", "after", "before", "as", "like", "saying", "called", "named", "the", "a", "an", "my",
    "your", "our", "this", "these", "those", "some", "any", "uh", "um", "umm", "uhh", "erm", "hmm", "well", "just", "please", "dot", "slash", "colon", "comma",
    "new", "open", "launch", "click", "tap", "press", "hit", "type", "write", "dictate", "insert", "enter", "search", "google", "find", "go", "visit", "send",
    "reply", "compose", "draft", "ask", "tell", "create", "make", "set", "change", "switch", "move", "drag", "close", "delete", "add", "put", "select",
    "highlight", "show", "read"];
const STARTERS: &[&str] = &["open chrome", "open google chrome", "open edge", "open microsoft edge", "open firefox", "open browser", "launch chrome", "open youtube", "open reddit", "open gmail"];
const WRITING: &[&str] = &["type ", "write ", "dictate ", "draft ", "compose ", "reply ", "send ", "insert "];
const ENTERS: &[&str] = &["press enter", "hit enter", "press return", "hit return"];

pub fn is_gesture(raw: &str) -> bool { is(raw, GESTURES) }

/// The sentence plainly stops in the middle.
pub fn is_incomplete(raw: &str) -> bool {
    let q = plain(raw);
    let words: Vec<&str> = q.split(' ').filter(|w| !w.is_empty()).collect();
    match words[..] {
        [] => true,
        [one] => !ALONE.contains(&one) && one.parse::<u32>().is_err(),
        _ => !ENTERS.iter().any(|e| q.ends_with(e)) && DANGLING.contains(words.last().unwrap()),
    }
}

/// Whether to act now, given seconds since the words last changed and since the last sound.
pub fn ready(text: &str, stable: f64, quiet: f64, pace: Pace) -> bool {
    let q = plain(text);
    if q.is_empty() {
        return false;
    }
    let at = |s: f64, n: f64| stable >= s && quiet >= n;
    if is_stop(text) { return at(0.24, 0.18); }
    if is_pause(text) && q != "wait" { return at(0.34, 0.24); }
    if q == "confirm" { return at(0.35, 0.25); }
    if pace == Pace::Quick && (GESTURES.contains(&q.as_str()) || ATOMIC.contains(&q.as_str())) { return at(0.55, 0.45); }
    if pace == Pace::Relaxed && GESTURES.contains(&q.as_str()) { return at(0.85, 0.65); }
    let starter = STARTERS.contains(&q.as_str());
    let writing = WRITING.iter().any(|w| q.starts_with(w));
    if pace != Pace::Quick {
        let wait = if pace == Pace::Long { 3.2 } else { 1.85 } + if is_incomplete(&q) { 1.3 } else if starter || writing { 0.6 } else { 0.0 };
        return at(wait, wait - 0.25);
    }
    if is_incomplete(&q) { return at(2.25, 1.55); }
    if writing || [" type ", " write ", " insert ", " dictate "].iter().any(|w| q.contains(w)) {
        return if ENTERS.iter().any(|e| q.ends_with(e)) { at(0.75, 0.55) } else { at(1.75, 1.25) };
    }
    if starter { return at(1.25, 0.90); }
    if q.ends_with("new tab") || q.ends_with("another tab") { return at(0.85, 0.65); }
    if q.split(' ').count() >= 6 { at(1.35, 1.0) } else { at(0.95, 0.75) }
}

/// Learns how long this speaker pauses inside a sentence, and waits a little longer than that.
#[derive(Debug, Default, Clone)]
pub struct Rhythm {
    longest: f64,
}
impl Rhythm {
    /// A silence that turned out to be in the middle of a sentence.
    pub fn paused(&mut self, gap: f64) {
        if gap > 0.45 {
            self.longest = self.longest.max(gap.min(3.4));
        }
    }
    pub fn ready(&self, text: &str, stable: f64, quiet: f64, pace: Pace) -> bool {
        if !ready(text, stable, quiet, pace) {
            return false;
        }
        if pace == Pace::Quick || ready(text, 0.4, 0.4, Pace::Quick) || self.longest == 0.0 {
            return true;
        }
        let wait = self.longest + 0.8;
        stable >= wait && quiet >= wait - 0.25
    }
}

// ---- Dictation that types while you talk ----

#[derive(Debug, PartialEq, Clone)]
pub struct Dictation {
    pub body: String,
    pub enter: bool,
}

/// The literal words to type so far, or `None` when this isn't plain dictation (yet).
pub fn dictation(raw: &str, done: bool) -> Option<Dictation> {
    let text = clean(raw);
    let mut input = text.as_str();
    for p in ["could you please ", "can you please ", "would you ", "could you ", "can you ", "please "] {
        if let Some(r) = strip_prefix_ci(input, p) { input = r.trim(); break; }
    }
    if is_copy_prompt(input) {
        return None;
    }
    let (rest, verbatim) = match strip_prefix_ci(input, "dictate ") {
        Some(r) => (r, true),
        None => (strip_prefix_ci(input, "type ").or_else(|| strip_prefix_ci(input, "insert "))?, false),
    };
    let mut body = rest.trim().to_owned();
    let bare = body.trim_end_matches(['.', '!', '?']).to_owned();
    let low = bare.to_lowercase();
    let mut enter = false;
    let tails = [" and press enter", " and hit enter", " and press return", " and hit return", " press enter", " hit enter", " press return", " hit return"];
    let cut = |t: &str| bare[..bare.len() - t.len()].trim_end_matches([' ', ',']).to_owned();
    // Lower-casing can change the length of some letters, so only cut when it did not.
    if low.len() == bare.len() {
        if let Some(t) = tails.iter().find(|t| low.ends_with(**t) && low.len() > t.len()) {
            (body, enter) = (cut(t), true);
        } else if let Some(t) = [" and press", " and hit", " press", " hit", " and"].iter().find(|t| !done && low.ends_with(**t) && low.len() > t.len()) {
            body = cut(t);
        }
    }
    if !verbatim {
        let quoted = |a: char, b: char| body.strip_prefix(a).and_then(|b2| b2.strip_suffix(b)).map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned);
        if let Some(inner) = quoted('"', '"').or_else(|| quoted('\'', '\'')) {
            body = inner;
        } else {
            const ARTICLES: &[&str] = &["a", "an", "the", "some", "this", "that", "my", "your", "new"];
            const TASKY: &[&str] = &["and", "then", "in", "into", "on", "onto", "to", "with", "for", "from", "at", "about", "after", "before", "until", "so", "that", "which", "if"];
            let low = body.to_lowercase();
            let words: Vec<&str> = low.split_whitespace().collect();
            if body.contains([',', ';', ':', '!', '?']) || ["it", "this", "that", "them"].contains(&low.as_str()) || ARTICLES.contains(words.first()?)
                || words.iter().any(|w| TASKY.contains(w)) || (!done && words.len() < 2)
            {
                return None;
            }
        }
    }
    static LINE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)\s*\b(?:new line|next line)\b[.,]?\s*").unwrap());
    let body = LINE.replace_all(&body, "\n").into_owned();
    (!body.is_empty()).then_some(Dictation { body, enter })
}

/// How to turn what was typed into what is wanted: letters to delete, then text to add.
pub fn patch(typed: &str, wanted: &str) -> (usize, String) {
    let (a, b): (Vec<char>, Vec<char>) = (typed.chars().collect(), wanted.chars().collect());
    let same = a.iter().zip(&b).take_while(|(x, y)| x == y).count();
    (a.len() - same, b[same..].iter().collect())
}

// ---- Scrolling that starts mid-sentence ----

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Amount { Small, Normal, Large, Extreme }
impl Amount {
    pub fn pixels(self) -> i32 {
        match self { Self::Small => 160, Self::Normal => 360, Self::Large => 760, Self::Extreme => 3200 }
    }
}
/// `down` and how far.
pub type Pulse = (bool, Amount);

/// Every scroll asked for so far. `None` unless the words are only about scrolling.
/// `flow` is the last direction, given while the user is in the middle of scrolling.
pub fn scrolls(raw: &str, flow: Option<bool>) -> Option<Vec<Pulse>> {
    use Amount::*;
    let low = format!(" {} ", raw.to_lowercase().replace('’', "'"));
    const TALK: &[&str] = &[" if i ", " if you ", " when you ", " when someone ", " whenever ", " he said ", " she said ", " they said ", " for example ", " imagine ",
        " used to ", " told me to ", " i didn't say ", " do not say ", " don't say ", " don't scroll ", " do not scroll ", " never scroll ", " stop scrolling ",
        " before scrolling ", " without scrolling "];
    if TALK.iter().any(|t| low.contains(t)) {
        return None;
    }
    let words: Vec<&str> = low.split_whitespace().map(|w| w.trim_matches(|c: char| !c.is_alphanumeric())).filter(|w| !w.is_empty()).collect();
    let at = |i: usize, p: &str| -> Option<usize> {
        let p: Vec<&str> = p.split(' ').collect();
        (words.get(i..i + p.len())? == p).then_some(i + p.len())
    };
    let any = |i: usize, ps: &[&str]| ps.iter().find_map(|p| at(i, p));
    let modifier = |i: usize| -> Option<(Amount, usize)> {
        for (p, m) in [("all the way", Extreme), ("quite a lot", Large), ("a whole lot", Large), ("quite a bit", Large), ("a little bit", Small), ("a tiny bit", Small),
            ("a little", Small), ("little bit", Small), ("a bit", Small), ("a lot", Large), ("a bunch", Large), ("so much", Large), ("really far", Large)] {
            if let Some(n) = at(i, p) { return Some((m, n)); }
        }
        match *words.get(i)? {
            "slightly" | "little" | "bit" | "tiny" => Some((Small, i + 1)),
            "way" | "far" | "fast" | "much" | "lot" | "tons" => Some((Large, i + 1)),
            _ => None,
        }
    };
    let dir = |i: usize| any(i, &["back down", "down"]).map(|n| (true, n)).or_else(|| any(i, &["back up", "up"]).map(|n| (false, n)));
    let mut i = 0;
    while i < words.len() {
        i = match any(i, &["can you", "could you", "would you"]) {
            Some(n) => n,
            None if ["please", "hey", "okay", "ok", "just"].contains(&words[i]) => i + 1,
            None => break,
        };
    }
    let mut out: Vec<Pulse> = Vec::new();
    let mut way = flow;
    while i < words.len() {
        if !out.is_empty() && ["and", "then", "please", "now", "just"].contains(&words[i]) { i += 1; continue; }
        if let Some((d, n)) = at(i, "page down").map(|n| (true, n)).or(at(i, "page up").map(|n| (false, n))) {
            way = Some(d); out.push((d, Large)); i = n; continue;
        }
        let keep = at(i, "keep scrolling");
        if keep.is_some() || ["scroll", "scrolling"].contains(&words[i]) {
            let v = keep.unwrap_or(i + 1);
            if let Some((d, n)) = any(v, &["to the top", "to top"]).map(|n| (false, n)).or(any(v, &["to the bottom", "to bottom"]).map(|n| (true, n))) {
                way = Some(d); out.push((d, Extreme)); i = n; continue;
            }
            let before = modifier(v);
            if let Some((d, n)) = dir(before.map_or(v, |b| b.1)) {
                way = Some(d);
                let (m, next) = match (before, modifier(n)) {
                    (Some((m, _)), _) => (m, n),
                    (None, Some((m, n2))) if !words.get(n2).is_some_and(|w| ["more", "again", "further"].contains(w)) => (m, n2),
                    _ => (Normal, n),
                };
                out.push((d, m)); i = next; continue;
            }
            match (keep, way) {
                (Some(n), Some(d)) => { out.push((d, Normal)); i = n; continue; }
                _ => return None,
            }
        }
        let d = way.filter(|_| flow.is_some() || !out.is_empty())?;
        if let Some(n) = any(i, &["keep going", "continue"]) { out.push((d, Normal)); i = n; continue; }
        if let Some((m, n)) = modifier(i) {
            match words.get(n).copied() {
                Some("more" | "again" | "further") => { out.push((d, m)); i = n + 1; continue; }
                Some(w @ ("down" | "up")) => { way = Some(w == "down"); out.push((w == "down", m)); i = n + 1; continue; }
                _ if !out.is_empty() => { out.push((d, m)); i = n; continue; }
                _ => return None,
            }
        }
        if ["more", "again", "further"].contains(&words[i]) { out.push((d, Normal)); i += 1; continue; }
        let (d, n) = dir(i)?;
        way = Some(d); out.push((d, Normal)); i = n;
    }
    (!out.is_empty()).then_some(out)
}

// ---- Acting on part of a sentence ----

/// Hands over each new part of a sentence once, even when earlier words are corrected.
#[derive(Debug, Default, Clone, PartialEq)]
pub struct Chunks {
    pub used: String,
}
impl Chunks {
    pub fn next(&mut self, text: &str, flush: bool) -> Option<String> {
        let now: Vec<&str> = text.split_whitespace().collect();
        let old: Vec<&str> = self.used.split_whitespace().collect();
        let bare = |w: &str| w.trim_matches(|c: char| !c.is_alphanumeric()).to_lowercase();
        let same = old.iter().zip(&now).take_while(|(a, b)| bare(a) == bare(b)).count();
        if same >= now.len() {
            return None;
        }
        let new = now[same..].join(" ");
        let cue = ["stop", "cancel", "scroll up", "scroll down"].contains(&new.to_lowercase().as_str());
        if flush || new.contains(['.', '!', '?', ',', ';']) || now.len() - same >= 3 || cue {
            self.used = now.join(" ");
            return Some(new);
        }
        None
    }
}

// ---- Replies ----

/// A finished routine action needs no announcement. Answers, questions and problems always do.
pub fn quiet_reply(request: &str, reply: &str) -> bool {
    static WANTS: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\b(?:tell me|let me know|show me|read|what|how|why|which|summari\w*|explain|describe|report back|compare|list|find|give me|answer|translate|transcribe|extract|respond|say|notify)\b").unwrap());
    let (q, a) = (request.to_lowercase(), reply.to_lowercase().replace('’', "'"));
    let issue = ["couldn't", "can't", "could not", "unable", "uncertain", "blocked", "approval", "permission", "warning", "failed", "error", "attention", "not sure", "please "];
    !q.contains('?') && !a.contains('?') && !WANTS.is_match(&q) && !super::plan::is_locate(request) && !issue.iter().any(|i| a.contains(i))
}

#[cfg(test)]
mod tests {
    use super::*;
    use Amount::*;

    #[test]
    fn phrases() {
        assert!(is_stop("Please stop.") && is_stop("never mind") && !is_stop("stop the music"));
        assert!(is_pause("hold on") && is_resume("Keep going!") && is_status("How far?"));
        assert_eq!(revision("Actually, open Edge").as_deref(), Some("open Edge"));
        assert_eq!(clean("[BLANK_AUDIO] ♪ (music)"), "");
        assert_eq!(clean("open  Edge (laughs)"), "open Edge");
        assert!(is_side_question("why did you do that") && !is_side_question("open Edge"));
        assert_eq!((yes_no("Confirm."), yes_no("no"), yes_no("open Edge")), (Some(true), Some(false), None));
    }

    #[test]
    fn waits_for_the_end_of_the_sentence() {
        let r = |t: &str, s: f64, p| ready(t, s, s, p);
        assert!(r("stop", 0.3, Pace::Long) && r("scroll down", 0.6, Pace::Quick));
        assert!(!r("open Edge and", 1.5, Pace::Quick) && r("open Edge and", 2.3, Pace::Quick));
        assert!(!r("open Chrome", 1.0, Pace::Quick) && r("open Chrome", 1.3, Pace::Quick));
        assert!(!r("write a note to Sam", 1.3, Pace::Quick) && r("find the invoice from March please", 1.4, Pace::Quick));
        assert!(!r("find the invoice", 1.7, Pace::Relaxed) && r("find the invoice", 1.9, Pace::Relaxed) && !r("find the invoice", 3.0, Pace::Long));
        let mut slow = Rhythm::default();
        slow.paused(1.6);
        assert!(!slow.ready("find the invoice", 2.0, 2.0, Pace::Relaxed) && slow.ready("find the invoice", 2.5, 2.5, Pace::Relaxed));
        assert!(!is_incomplete("7") && is_incomplete("Edge") && is_incomplete("search for") && !is_incomplete("open notes and press enter"));
    }

    #[test]
    fn dictation_streams_only_plain_words() {
        let d = |t: &str, done| dictation(t, done).map(|d| (d.body, d.enter));
        assert_eq!(d("type hello world", false), Some(("hello world".into(), false)));
        assert_eq!(d("type hello world and press", false), Some(("hello world".into(), false)));
        assert_eq!(d("type hello world and press enter.", true), Some(("hello world".into(), true)));
        assert_eq!(d("dictate dear Sam, new line how are you", false), Some(("dear Sam,\nhow are you".into(), false)));
        for t in ["type", "type hello", "type a poem about rain", "type the visible words", "open Edge", "type \"é"] { assert_eq!(d(t, false), None, "{t}"); }
        assert_eq!(patch("hello word", "hello world é"), (1, "ld é".into()));
        assert_eq!(patch("abc", "abc"), (0, String::new()));
    }

    #[test]
    fn scroll_pulses() {
        assert_eq!(scrolls("scroll down", None), Some(vec![(true, Normal)]));
        assert_eq!(scrolls("please scroll down a little more and then back up", None), Some(vec![(true, Normal), (true, Small), (false, Normal)]));
        assert_eq!(scrolls("scroll all the way up", None), Some(vec![(false, Extreme)]));
        assert_eq!(scrolls("scroll to the bottom", None), Some(vec![(true, Extreme)]));
        assert_eq!(scrolls("more", Some(false)), Some(vec![(false, Normal)]));
        assert_eq!(scrolls("keep going a lot", Some(true)), Some(vec![(true, Normal), (true, Large)]));
        for t in ["more", "scroll down and open Edge", "don’t scroll down", "scroll", "if you scroll down it breaks", ""] { assert_eq!(scrolls(t, None), None, "{t}"); }
    }

    #[test]
    fn chunks_are_handed_over_once() {
        let mut c = Chunks::default();
        assert_eq!(c.next("click the", false), None);
        assert_eq!(c.next("click the blue button", false).as_deref(), Some("click the blue button"));
        assert_eq!(c.next("Click the blue button. No, wait,", false).as_deref(), Some("No, wait,"));
        assert_eq!(c.next("Click the blue button. No, wait,", true), None);
        assert_eq!(c.next("Click the blue button. No, wait, red", true).as_deref(), Some("red"));
    }

    #[test]
    fn which_replies_stay_quiet() {
        assert!(quiet_reply("open the report", "Opened Word"));
        assert!(!quiet_reply("tell me the total", "£42") && !quiet_reply("open it", "I couldn’t find it") && !quiet_reply("open it", "Which one?"));
    }
}
