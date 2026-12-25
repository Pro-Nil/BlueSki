//! The no-AI command grammar. Anything uncertain returns `Unknown`, and the chosen brain handles it.
use super::keys::{parse_drag, Drag, Point, Shortcut};
use super::visit::{browser_name, strip_prefix_ci, strip_suffix_ci, Visit};
use regex::Regex;
use std::sync::LazyLock;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Media { VolumeUp, VolumeDown, Mute, PlayPause, Next, Previous, BrightnessUp, BrightnessDown }

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WindowOp { Left, Right, Maximize, Minimize }

#[derive(Debug, Clone, PartialEq)]
pub enum Ink {
    Box { x: i32, y: i32, w: i32, h: i32 },
    Circle { x: i32, y: i32, r: i32 },
    Line { x1: i32, y1: i32, x2: i32, y2: i32 },
    Label { x: i32, y: i32 },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Click { Left, Double, Right }

#[derive(Debug, Clone, PartialEq)]
pub enum Command {
    Visit(Visit),
    Open(String),
    /// Click at a window position, or where the pointer is.
    ClickAt(Click, Option<Point>),
    MoveTo(Point),
    MoveBy(i32, i32),
    Drag(Drag),
    /// A control by badge number or name.
    Press(String),
    PointAt(String),
    Type(String),
    Key(Shortcut),
    /// Pixels, positive is down.
    Scroll(i32),
    /// Window heights, positive is down.
    PageScroll(f64),
    /// Repeats the last scroll, scaled.
    ScrollMore(f64),
    Wait(u64),
    Media(Media),
    Window(WindowOp),
    /// Use the search box of the page that is open.
    PageSearch(String),
    CopyLink,
    Rewind,
    Read,
    Show,
    Ask(String),
    FindText(String),
    Screenshot { window_only: bool, folder: Option<String> },
    LatestScreenshot { mv: bool, folder: String },
    CreateFolder { name: String, parent: Option<String> },
    OpenFolder(String),
    RecordScreen,
    Ink(Ink, Option<String>),
    Camera,
    /// Take a photo, then do what the request says about it.
    CameraTask(String),
    RecordFor(u64),
    Stop,
    Unknown(String),
}

pub const NOTCH: i32 = 420;

/// What the parser may assume about the moment the command was given.
pub struct Ctx<'a> {
    pub recent_scroll: bool,
    pub last_down: bool,
    pub numbers_shown: bool,
    pub host: Option<&'a str>,
    /// Whether an app by this name is installed.
    pub installed: &'a dyn Fn(&str) -> bool,
    /// Accept named controls and any literal text. For saved routines, and when there is no brain to ask.
    pub loose: bool,
}

impl Default for Ctx<'_> {
    fn default() -> Self {
        Self { recent_scroll: false, last_down: true, numbers_shown: false, host: None, installed: &|_| true, loose: false }
    }
}

const POLITE: [&str; 6] = ["could you please ", "can you please ", "would you ", "could you ", "can you ", "please "];
const ENTER_TAILS: [&str; 4] = [" and press enter", " and hit enter", " and press return", " and hit return"];
const ARTICLES: [&str; 9] = ["a", "an", "the", "some", "this", "that", "my", "your", "new"];
const TASKY: [&str; 19] = ["and", "then", "in", "into", "on", "onto", "to", "with", "for", "from", "at", "about", "after",
    "before", "until", "so", "that", "which", "if"];
const VAGUE_TARGETS: [&str; 18] = ["tab", "window", "it", "this", "that", "up", "settings", "preferences", "profile", "account",
    "notifications", "inbox", "menu", "sidebar", "history", "bookmarks", "extensions", "file"];

macro_rules! rx {
    ($name:ident, $pattern:expr) => {
        static $name: LazyLock<Regex> = LazyLock::new(|| Regex::new($pattern).expect("command pattern"));
    };
}
rx!(PAGE_SCROLL, r"^(?:scroll|go|move)\s+(up|down)\s+(?:(half\s+(?:a|an)\s+)|(?:(?:a|an|the)\s+|([0-9]+|one|two|three|four|five|six|seven|eight|nine|ten)\s+))?(?:full\s+)?(?:pages?|screens?)$");
rx!(SCROLL, r"^scroll\s+(up|down)(?:\s+(?:by\s+)?(?:([0-9]+|one|two|three|four|five|six|seven|eight|nine|ten)(?:\s*(notches?|times?|steps?|lines?|x|px|pixels?))?|(a\s+bit|a\s+little|slightly|a\s+lot|far|more)))?$");
rx!(BADGE, r"^(?:(?:click|tap|press|push|select)\s+(?:number\s+)?)?([0-9]+)$");
rx!(DRAG, r"^(?:(shift|alt|option|cmd|ctrl)\+)?drag(?:\s+from)?\s+(\d+\s*,\s*\d+)\s+(?:to|->)\s+(\d+\s*,\s*\d+)(?:\s*\|\s*([a-z+, ]+))?$");
rx!(CIRCLE, r"(?i)^circle(?:\s+at)?\s+(\d+)\s*,\s*(\d+)(?:\s*,\s*(\d+))?(?:\s+(.+))?$");
rx!(NEW_FOLDER, r#"(?i)^(?:create|make|new)\s+(?:a\s+)?(?:new\s+)?(?:folder|directory)(?:\s+(?:called|named))?\s+["“]?([^"”]+?)["”]?(?:\s+(?:in|on|inside|under)\s+(.+))?$"#);
rx!(SHOT_SAVE, r"(?i)(?:and\s+)?(?:save|copy|move|put|store)(?:\s+it)?\s+(?:to|into|in|on)\s+(.+)$");
rx!(SHOT_TO, r"(?i)(?:screenshot|capture screen)\s+(?:to|into|in)\s+(.+)$");
rx!(LATEST_SHOT, r"(?i)^(copy|move)\s+(?:the\s+|my\s+)?(?:latest\s+|last\s+|that\s+)?(?:screenshot|it)\s+(?:to|into|in|on)\s+(.+)$");
rx!(THEN, r"(?i),?\s+(?:and\s+)?then\s+");
rx!(AND, r"(?i),?\s+and\s+|,\s+");
rx!(ACTION_START, r"(?i)^(?:open|launch|visit|go to|navigate to|switch to|show controls|show numbers|press|click|double click|right click|type|insert|dictate|write|read window|scroll up|scroll down|wait|take a screenshot|take screenshot|screenshot|copy|move|create a folder|create folder|make folder)\b");

fn number(word: &str) -> Option<i32> {
    ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"]
        .iter()
        .position(|w| *w == word)
        .map(|i| i as i32)
        .or_else(|| word.parse().ok())
}

fn one_of(s: &str, set: &[&str]) -> bool {
    set.contains(&s)
}

/// A request that describes a visual typing task ("start typing the words you see"), not a literal string.
pub fn is_copy_prompt(raw: &str) -> bool {
    static R: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"(?i)\b(?:start|begin|keep|continue)\s+typing\s*[.!]?$|\btype\s+(?:out\s+)?(?:the\s+)?(?:visible|displayed|shown|on-?screen)\s+(?:words|text|passage|prompt)\b|\btype\s+(?:what|the words)\s+(?:you see|on (?:the )?(?:screen|page))").unwrap()
    });
    let lower = raw.trim().to_lowercase();
    let literal = lower.starts_with("type ") && !Regex::new(r"^type\s+(?:out\s+|the\s+|what\s+|visible)").unwrap().is_match(&lower);
    !literal && R.is_match(raw.trim())
}

fn split_enter(payload: &str) -> (&str, bool) {
    for t in ENTER_TAILS {
        if let Some(body) = strip_suffix_ci(payload, t) {
            if !body.trim().is_empty() {
                return (body.trim(), true);
            }
        }
    }
    (payload, false)
}

fn unquote(s: &str) -> Option<&str> {
    for q in ['"', '\''] {
        if let Some(inner) = s.strip_prefix(q).and_then(|r| r.strip_suffix(q)) {
            return (!inner.trim().is_empty()).then(|| inner.trim());
        }
    }
    let inner = s.strip_prefix('“')?.strip_suffix('”')?.trim();
    (!inner.is_empty()).then_some(inner)
}

/// Only text that is plainly literal is typed instantly. "type a poem about rain" goes to the brain.
fn literal_text(rest: &str) -> Option<String> {
    let (body, enter) = split_enter(rest);
    let finish = |t: &str| if enter { format!("{t}\n") } else { t.to_owned() };
    if let Some(inner) = unquote(body) {
        return Some(finish(inner));
    }
    let lower = body.to_lowercase();
    let words: Vec<&str> = lower.split_whitespace().collect();
    let first = words.first()?;
    if body.contains([',', ';', ':', '!', '?']) || ["it", "this", "that", "them"].contains(&lower.as_str())
        || ARTICLES.contains(first) || words.iter().any(|w| TASKY.contains(w))
    {
        return None;
    }
    Some(finish(body))
}

fn any_text(rest: &str) -> String {
    let (body, enter) = split_enter(rest);
    let body = unquote(body).unwrap_or(body);
    if enter { format!("{body}\n") } else { body.to_owned() }
}

/// "Write an email to Sam" asks for new text. "Write hello world" does not.
pub fn is_generative_write(raw: &str) -> bool {
    let low = raw.trim().to_lowercase();
    let q = POLITE.iter().find_map(|p| low.strip_prefix(p)).unwrap_or(&low).trim();
    if ["draft ", "compose ", "reply saying ", "reply with ", "respond with ", "respond saying "].iter().any(|p| q.starts_with(p)) {
        return true;
    }
    let Some(rest) = q.strip_prefix("write ").map(str::trim) else { return false };
    const NOUNS: &[&str] = &["email", "e-mail", "mail", "message", "reply", "response", "letter", "essay", "paragraph", "summary", "post", "tweet", "caption", "bio", "script", "code",
        "function", "program", "class", "poem", "story", "note", "list", "resume", "proposal", "report", "draft", "comment", "review", "readme", "speech", "introduction", "apology",
        "explanation", "plan", "outline", "agenda", "blog", "article", "regex", "query", "sql", "python", "swift", "javascript", "html", "css", "bash", "test"];
    let begins = |set: &[&str]| set.iter().any(|p| rest.starts_with(p));
    begins(&["code ", "python ", "swift ", "javascript ", "sql ", "bash ", "me a ", "me an ", "me some ", "me the "])
        || (begins(&["a ", "an ", "the ", "some ", "my ", "me "]) && NOUNS.iter().any(|n| rest.contains(n)))
        || (begins(&["a ", "an ", "me "]) && [" about ", " asking ", " saying ", " thanking ", " explaining ", " to "].iter().any(|w| rest.contains(w)))
}

fn camera_task(s: &str) -> bool {
    const TRIGGERS: &[&str] = &["open camera ", "open the camera ", "start camera ", "turn on camera ", "use camera ", "use the camera ", "with camera ", "with the camera ", "look through camera",
        "look through the camera", "what i'm holding", "what im holding", "what i am holding", "look at my diary", "read my diary", "scan my diary", "read my notebook", "scan my notebook",
        "look at my notebook", "scan my whiteboard", "read my whiteboard", "look at my whiteboard"];
    let has = |w: &[&str]| w.iter().any(|w| s.contains(w));
    has(TRIGGERS) || (has(&["holding", "holdin"]) && has(&["diary", "notebook", "paper", "whiteboard", "camera"])) || (s.contains("camera") && has(&["diary", "notebook", "whiteboard"]))
}

/// The start of a longer request that is safe to do straight away, while the brain works out the rest.
pub fn lead(input: &str, ctx: &Ctx) -> Option<Command> {
    static SPLIT: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)(?:,?\s+(?:and(?:\s+then)?|then)\s+|,\s+)(?:find|look|search|read|show|summarize|summarise|explain|extract|check|tell|start|begin|type|write|create|draw|locate|play|go|open|click|select|scroll|navigate|compare)\b").unwrap());
    static OPENS: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)^(?:please )?(?:open|launch|visit|go to|navigate to|switch to) ").unwrap());
    let input = input.trim();
    let first = &input[..SPLIT.find(input)?.start()];
    if input.chars().count() > 650 || !OPENS.is_match(first) || first.contains('?') || first.to_lowercase().contains(" if ") {
        return None;
    }
    match plan(first, ctx).as_slice() {
        [Command::Visit(v)] => {
            let here = v.url.host_str().zip(ctx.host).is_some_and(|(a, b)| a.trim_start_matches("www.").eq_ignore_ascii_case(b.trim_start_matches("www.")));
            (!super::safety::is_risky_url(&v.url) && !(here && v.url.path() == "/")).then(|| Command::Visit(v.clone()))
        }
        [Command::Open(a)] if !super::safety::is_shell(a) => Some(Command::Open(a.clone())),
        _ => None,
    }
}

fn open_target(raw: &str, ctx: &Ctx) -> Option<String> {
    let mut name = raw.trim().trim_matches(['.', '!', '?']).trim();
    if name.contains([',', ';', ':', '!', '?', '/', '\\']) {
        return None;
    }
    for s in [" application", " app"] {
        name = strip_suffix_ci(name, s).map(str::trim).unwrap_or(name);
    }
    if name.is_empty() || name.chars().count() > 60 {
        return None;
    }
    let lower = name.to_lowercase();
    let words: Vec<&str> = lower.split_whitespace().collect();
    let vague = words.len() > 4 || ARTICLES.contains(&words[0]) || words.iter().any(|w| TASKY.contains(w))
        || VAGUE_TARGETS.contains(&lower.as_str());
    (!vague && (ctx.installed)(name)).then(|| name.to_owned())
}

fn parse_scroll(s: &str, ctx: &Ctx) -> Option<Command> {
    match s {
        "page up" => return Some(Command::PageScroll(-1.0)),
        "page down" => return Some(Command::PageScroll(1.0)),
        "another page" | "one more page" => {
            return Some(Command::PageScroll(if ctx.recent_scroll && !ctx.last_down { -1.0 } else { 1.0 }))
        }
        "a little more" | "a bit more" | "scroll a little more" | "scroll a bit more" => {
            return ctx.recent_scroll.then_some(Command::ScrollMore(0.5))
        }
        "again" | "once more" | "keep going" | "keep scrolling" | "scroll more" | "scroll again" | "more" | "another" | "another one" => {
            return ctx.recent_scroll.then_some(Command::ScrollMore(1.0))
        }
        _ => {}
    }
    if let Some(m) = PAGE_SCROLL.captures(s) {
        let dir = if &m[1] == "up" { -1.0 } else { 1.0 };
        if m.get(2).is_some() {
            return Some(Command::PageScroll(dir * 0.5));
        }
        let n = match m.get(3) {
            Some(t) => number(t.as_str()).filter(|n| (1..=10).contains(n))?,
            None => 1,
        };
        return Some(Command::PageScroll(dir * n as f64));
    }
    let m = SCROLL.captures(s)?;
    let dir = if &m[1] == "up" { -1 } else { 1 };
    if let Some(amount) = m.get(4) {
        let little = one_of(&amount.as_str().split_whitespace().collect::<Vec<_>>().join(" "), &["a bit", "a little", "slightly"]);
        return Some(Command::Scroll(dir * if little { 120 } else { 960 }));
    }
    let Some(token) = m.get(2) else { return Some(Command::Scroll(dir * NOTCH)) };
    let n = number(token.as_str())?;
    let unit = m.get(3).map_or("", |u| u.as_str());
    let px = if unit.starts_with('p') {
        (1..=3000).contains(&n).then_some(n)
    } else if (1..=30).contains(&n) {
        Some(n * 120)
    } else if unit.is_empty() {
        (31..=3000).contains(&n).then_some(n)
    } else {
        (31..=100).contains(&n).then_some(3600)
    }?;
    Some(Command::Scroll(dir * px))
}

fn instant_chord(s: &str) -> Option<&'static str> {
    Some(match s {
        "new tab" | "open new tab" | "open a new tab" => "ctrl+t",
        "close tab" | "close this tab" | "close the tab" | "close window" | "close this window" => "ctrl+w",
        "open incognito" | "open incognito window" | "open incognito tab" | "new incognito" | "new incognito window"
        | "incognito" | "incognito mode" | "open private window" | "new private window" => "ctrl+shift+n",
        "reopen tab" | "reopen closed tab" | "reopen last tab" | "undo close tab" => "ctrl+shift+t",
        "scroll to top" | "scroll to the top" | "top of page" => "ctrl+home",
        "scroll to bottom" | "scroll to the bottom" | "bottom of page" => "ctrl+end",
        "next window" | "switch window" | "switch app" | "next app" => "alt+tab",
        "hard refresh" | "hard reload" => "ctrl+shift+r",
        "refresh" | "reload" | "reload page" | "refresh page" | "reload this page" | "refresh this page" => "ctrl+r",
        "go back" | "navigate back" | "previous page" => "alt+left",
        "go forward" | "navigate forward" | "next page" => "alt+right",
        "copy" | "copy that" | "copy selection" => "ctrl+c",
        "paste" | "paste it" | "paste here" => "ctrl+v",
        "undo" | "undo that" => "ctrl+z",
        "redo" | "redo that" => "ctrl+y",
        "select all" => "ctrl+a",
        "save file" | "save document" => "ctrl+s",
        "new window" | "open new window" | "new note" | "new document" | "create a new note" | "create new note" => "ctrl+n",
        "address bar" | "focus address bar" | "location bar" => "ctrl+l",
        "find on page" | "search page" => "ctrl+f",
        "find next" => "f3",
        "find previous" => "shift+f3",
        "next tab" | "switch tab" => "ctrl+tab",
        "previous tab" | "prev tab" => "ctrl+shift+tab",
        "zoom in" | "make it bigger" => "ctrl+=",
        "zoom out" | "make it smaller" => "ctrl+-",
        "reset zoom" | "actual size" => "ctrl+0",
        "press enter" | "hit enter" => "enter",
        "press escape" => "escape",
        "show desktop" | "show the desktop" => "win+d",
        "skip forward" | "skip 10 seconds" | "forward 10 seconds" => "l",
        "rewind 10 seconds" | "back 10 seconds" | "go back 10 seconds" => "j",
        "toggle captions" | "captions on" | "captions off" => "c",
        _ => return None,
    })
}

fn control_name(raw: &str) -> Option<String> {
    let mut n = raw.trim();
    for p in ["on ", "the "] { n = n.strip_prefix(p).unwrap_or(n); }
    for t in [" button", " link", " tab", " icon"] { n = n.strip_suffix(t).unwrap_or(n); }
    (!n.trim().is_empty() && n.split_whitespace().count() <= 8).then(|| n.trim().to_owned())
}

/// `Some(None)` opens the recorder. `Some(Some(8))` records eight seconds.
fn parse_recording(s: &str) -> Option<Option<u64>> {
    let secs = Regex::new(r"\b(\d+)\s*(?:s|secs?|seconds?)?\b").unwrap().captures(s).and_then(|m| m[1].parse::<u64>().ok());
    if !is_recording(s) || secs.is_some_and(|n| !(1..=15).contains(&n)) { return None; }
    Some(secs)
}

fn is_recording(s: &str) -> bool {
    let tokens: Vec<&str> = s.split(|c: char| !c.is_alphanumeric()).filter(|t| !t.is_empty()).collect();
    if tokens.is_empty() || tokens.len() > 8 {
        return false;
    }
    let (mut record, mut screen, mut verb) = (false, false, false);
    for t in &tokens {
        match *t {
            "rec" | "record" | "recording" | "recorder" => record = true,
            "screen" => screen = true,
            "start" | "begin" | "open" | "launch" | "show" | "take" | "make" | "do" => verb = true,
            "for" | "a" | "an" | "the" | "my" | "s" | "sec" | "secs" | "second" | "seconds" => {}
            t if t.trim_end_matches(char::is_alphabetic).parse::<u32>().is_ok() => {}
            _ => return false,
        }
    }
    record && (screen || (verb && tokens.iter().any(|t| *t != "record" && t.starts_with("rec"))))
}

fn trimmed(m: Option<regex::Match>) -> Option<String> {
    m.map(|m| m.as_str().trim().trim_matches(['.', '!', '?']).trim().to_owned()).filter(|s| !s.is_empty())
}

fn parse_files(input: &str, s: &str) -> Option<Command> {
    let folder = match s {
        "open downloads" | "open my downloads" | "open downloads folder" | "open the downloads folder" => "Downloads",
        "open desktop" | "open my desktop" | "open desktop folder" => "Desktop",
        "open documents" | "open my documents" | "open documents folder" => "Documents",
        "open pictures" | "open my pictures" | "open pictures folder" => "Pictures",
        "open movies" | "open videos" | "open my videos" => "Videos",
        "open music" | "open my music" => "Music",
        "open home folder" => "~",
        _ => "",
    };
    if !folder.is_empty() {
        return Some(Command::OpenFolder(folder.into()));
    }
    if let Some(m) = NEW_FOLDER.captures(input) {
        // More to do after the folder is a job for the brain, not part of the folder's name.
        let place = trimmed(m.get(2));
        if place.as_ref().is_some_and(|p| p.contains(" and ") || p.contains(" then ")) || next_boundary(input).is_some() {
            return None;
        }
        if let Some(name) = trimmed(m.get(1)) {
            return Some(Command::CreateFolder { name, parent: place });
        }
    }
    let shot = s == "window screenshot"
        || ["take a screenshot", "take screenshot", "capture screen", "capture a screenshot", "take a full screenshot"].iter().any(|p| s.starts_with(p))
        || s == "screenshot"
        || s.starts_with("screenshot ");
    if shot {
        let window_only = ["this window", "window screenshot", "active window", "current window"].iter().any(|p| s.contains(p));
        if let Some(folder) = SHOT_SAVE.captures(input).or_else(|| SHOT_TO.captures(input)).and_then(|m| trimmed(m.get(1))).filter(|f| !f.contains(" and ") && !f.contains(" then ")) {
            return Some(Command::Screenshot { window_only, folder: Some(folder) });
        }
        if !s.contains(" and ") && !s.contains(" then ") {
            return Some(Command::Screenshot { window_only, folder: None });
        }
    }
    if let Some(secs) = parse_recording(s) {
        return Some(secs.map_or(Command::RecordScreen, Command::RecordFor));
    }
    let m = LATEST_SHOT.captures(input)?;
    Some(Command::LatestScreenshot { mv: m[1].eq_ignore_ascii_case("move"), folder: trimmed(m.get(2))? })
}

fn parse_positions(input: &str, s: &str) -> Option<Command> {
    for (prefix, click) in [("double click at ", Click::Double), ("double-click at ", Click::Double),
        ("right click at ", Click::Right), ("right-click at ", Click::Right), ("click at ", Click::Left)]
    {
        if let Some(p) = s.strip_prefix(prefix).and_then(Point::parse) {
            return Some(Command::ClickAt(click, Some(p)));
        }
    }
    if let Some(rest) = s.strip_prefix("move at ").or_else(|| s.strip_prefix("move ")) {
        if let Some((dx, dy)) = parse_relative(rest) {
            return Some(Command::MoveBy(dx, dy));
        }
        if let Some(p) = Point::parse(rest) {
            return Some(Command::MoveTo(p));
        }
    }
    if let Some(m) = DRAG.captures(s) {
        let mods: Vec<&str> = [m.get(1), m.get(4)].into_iter().flatten().map(|x| x.as_str()).collect();
        let tail = if mods.is_empty() { String::new() } else { format!("|{}", mods.join("+")) };
        return parse_drag(&format!("{}->{}{tail}", &m[2], &m[3])).map(Command::Drag);
    }
    if let Some(m) = CIRCLE.captures(input) {
        let p = Point::parse(&format!("{},{}", &m[1], &m[2]))?;
        let r = m.get(3).and_then(|r| r.as_str().parse::<i32>().ok()).unwrap_or(60).clamp(15, 400);
        return Some(Command::Ink(Ink::Circle { x: p.x, y: p.y, r }, trimmed(m.get(4))));
    }
    None
}

/// `+120,-40`: a move relative to the pointer, in window thousandths.
pub fn parse_relative(raw: &str) -> Option<(i32, i32)> {
    let cleaned = raw.replace(['(', ')'], "");
    let parts: Vec<&str> = cleaned.split(|c: char| c == ',' || c.is_whitespace()).filter(|p| !p.is_empty()).collect();
    if parts.len() != 2 || !parts.iter().any(|p| p.starts_with(['+', '-'])) {
        return None;
    }
    let (dx, dy) = (parts[0].parse::<i32>().ok()?, parts[1].parse::<i32>().ok()?);
    (dx.abs() <= 1000 && dy.abs() <= 1000).then_some((dx, dy))
}

pub fn parse(raw: &str, ctx: &Ctx) -> Command {
    let input = raw.trim().trim_start_matches(['.', '!', '?']).trim();
    let unknown = || Command::Unknown(input.to_owned());
    for p in POLITE {
        if let Some(rest) = strip_prefix_ci(input, p) {
            return match parse(rest, ctx) {
                Command::Unknown(_) => unknown(),
                c => c,
            };
        }
    }
    let lower = input.to_lowercase();
    let s = lower.trim_matches(['.', '!', '?']);

    // Dictation comes first so its words are never read as another command.
    if let Some(rest) = strip_prefix_ci(input, "dictate ").map(str::trim).filter(|r| !r.is_empty()) {
        return Command::Type(rest.to_owned());
    }
    for p in ["type ", "insert "] {
        if let Some(rest) = strip_prefix_ci(input, p).map(str::trim).filter(|r| !r.is_empty()) {
            return literal_text(rest).or_else(|| ctx.loose.then(|| any_text(rest))).map_or_else(unknown, Command::Type);
        }
    }
    if ctx.loose && !is_generative_write(input) {
        if let Some(rest) = strip_prefix_ci(input, "write ").map(str::trim).filter(|r| !r.is_empty()) {
            return Command::Type(any_text(rest));
        }
    }
    if let Some(q) = strip_prefix_ci(input, "ask ") {
        return Command::Ask(q.trim().to_owned());
    }
    if let Some(q) = strip_prefix_ci(input, "find text ") {
        return Command::FindText(q.trim().to_owned());
    }
    if let Some(c) = parse_files(input, s).or_else(|| parse_positions(input, s)) {
        return c;
    }
    use Command as C;
    match s {
        "open camera" | "open the camera" | "start camera" | "turn on camera" | "show camera" | "launch camera" | "camera" => return C::Camera,
        "read screen" | "read window" | "read this window" | "read my screen" | "what's on screen" | "what is on my screen" | "read the screen" => return C::Read,
        "summarize" | "summarise" | "summarize this" | "summarize window" | "summarize screen" | "summarize this window" => {
            return C::Ask("Summarize this window in three short bullet points.".into())
        }
        "double click" | "double-click" | "double click here" | "double click there" | "double click it" | "double click that" => return C::ClickAt(Click::Double, None),
        "right click" | "right-click" | "right click here" | "right click there" | "right click it" | "right click that" => return C::ClickAt(Click::Right, None),
        "click" | "click here" | "click there" | "click it" | "click that" | "click at pointer" | "click mouse" => return C::ClickAt(Click::Left, None),
        "stop" | "stop it" | "stop now" | "stop that" | "stop stop" | "stop listening" | "stop blueski" | "stop blue ski" | "stop blue sky"
        | "microphone off" | "cancel" | "cancel it" | "cancel that" | "never mind" | "nevermind" | "abort" | "halt" | "freeze"
        | "hide labels" | "clear labels" | "clear annotations" => return C::Stop,
        "show" | "show controls" | "show numbers" | "what can i click" | "scan" | "show buttons" => return C::Show,
        "undo all of that" | "rewind that" | "undo what you just did" | "undo everything" | "rewind last task" | "undo that task" => return C::Rewind,
        "copy link" | "copy url" | "copy the link" | "copy the url" | "copy page url" => return C::CopyLink,
        "tile left" | "tile window left" | "snap left" | "snap window left" | "move window left" | "tile left half" | "window left half" => return C::Window(WindowOp::Left),
        "tile right" | "tile window right" | "snap right" | "snap window right" | "move window right" | "tile right half" | "window right half" => return C::Window(WindowOp::Right),
        "maximize" | "maximise" | "maximize window" | "maximize this window" | "fill screen" => return C::Window(WindowOp::Maximize),
        "minimize" | "minimise" | "minimize window" | "minimize this window" | "hide app" | "hide window" => return C::Window(WindowOp::Minimize),
        "volume up" | "turn it up" | "louder" | "increase volume" => return C::Media(Media::VolumeUp),
        "volume down" | "turn it down" | "quieter" | "decrease volume" => return C::Media(Media::VolumeDown),
        "mute" | "mute audio" | "mute sound" | "unmute" | "unmute audio" => return C::Media(Media::Mute),
        "brightness up" | "brighter" | "increase brightness" | "screen brighter" => return C::Media(Media::BrightnessUp),
        "brightness down" | "dimmer" | "decrease brightness" | "dim screen" | "screen dimmer" => return C::Media(Media::BrightnessDown),
        "pause video" | "resume video" | "play video" | "unpause video" | "pause music" | "resume music" | "play music" | "pause playback"
        | "resume playback" | "play or pause" | "play pause" => return C::Media(Media::PlayPause),
        "next track" | "next song" | "skip track" | "skip song" => return C::Media(Media::Next),
        "previous track" | "previous song" | "last track" | "last song" => return C::Media(Media::Previous),
        _ => {}
    }
    if let Some(rest) = s.strip_prefix("wait ") {
        let digits = rest.trim_end_matches(|c: char| c.is_alphabetic() || c.is_whitespace());
        if let Some(n) = digits.parse::<u64>().ok().filter(|n| (1..=3).contains(n)) {
            return C::Wait(n);
        }
    }
    if camera_task(s) {
        return C::CameraTask(input.to_owned());
    }
    if ctx.numbers_shown || ctx.loose {
        if let Some(m) = BADGE.captures(s) {
            return C::Press(m[1].to_owned());
        }
    }
    if let Some(chord) = instant_chord(s).and_then(Shortcut::parse) {
        return C::Key(chord);
    }
    if let Some(rest) = s.strip_prefix("press ").or_else(|| s.strip_prefix("hit ")) {
        // A period can itself be the key, as in "press ctrl+.".
        if ctx.loose {
            if let Some(name) = Shortcut::parse(rest).is_none().then(|| control_name(rest)).flatten() {
                return C::Press(name);
            }
        }
        let chord = if lower.ends_with("+.") { format!("{rest}.") } else { rest.to_owned() };
        return Shortcut::parse(&chord).map_or_else(unknown, C::Key);
    }
    if let Some(c) = parse_scroll(s, ctx) {
        return c;
    }
    if ctx.loose {
        for (p, point) in [("click on ", false), ("click ", false), ("tap ", false), ("select ", false), ("point to ", true), ("point at ", true), ("where is ", true)] {
            if let Some(name) = s.strip_prefix(p).and_then(control_name) {
                return if point { C::PointAt(name) } else { C::Press(name) };
            }
        }
    }
    if let Some(text) = strip_prefix_ci(input, "label ").map(str::trim).filter(|t| !t.is_empty()) {
        return C::Ink(Ink::Label { x: 500, y: 400 }, Some(text.to_owned()));
    }
    for p in ["open ", "launch ", "switch to "] {
        if let Some(rest) = strip_prefix_ci(input, p) {
            return open_target(rest, ctx).map_or_else(unknown, C::Open);
        }
    }
    unknown()
}

/// "Search for lamps", with no other place named.
fn page_query(raw: &str) -> Option<String> {
    static ASKS: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)^(?:(?:can you|could you|please)\s+)*search\s+(?:for\s+)?").unwrap());
    static ELSEWHERE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)^(?:(?:the )?(?:web|internet|page)|for)(?:\s|$)|\b(?:new|another|separate)\s+(?:tab|window)\b|\b(?:on|using)\s+\S+$").unwrap());
    let q = &raw.trim()[ASKS.find(raw.trim())?.end()..];
    (Visit::parse_search(raw.trim(), None).is_none() && !q.is_empty() && q.chars().count() <= 250 && !ELSEWHERE.is_match(q)).then(|| q.trim_end_matches(['.', '!', '?']).to_owned())
}

/// Splits only where a new action clearly begins, never on "and" inside a name or dictated text.
fn next_boundary(rest: &str) -> Option<(usize, usize)> {
    let then = THEN.find(rest).map(|m| (m.start(), m.end()));
    let and = AND.find_iter(rest).find(|m| ACTION_START.is_match(&rest[m.end()..])).map(|m| (m.start(), m.end()));
    match (then, and) {
        (Some(a), Some(b)) => Some(if b.0 < a.0 { b } else { a }),
        (a, b) => a.or(b),
    }
}

/// The full local plan for a request, or an empty list when any part needs a brain.
pub fn plan(input: &str, ctx: &Ctx) -> Vec<Command> {
    let mut rest = input.trim();
    if is_copy_prompt(rest) {
        return vec![Command::Ask(rest.to_owned())];
    }
    let mut steps: Vec<Command> = Vec::new();
    while !rest.is_empty() && steps.len() <= 6 {
        let host = match steps.last() {
            None => ctx.host.map(str::to_owned),
            Some(Command::Visit(v)) => v.url.host_str().map(str::to_owned),
            _ => None,
        };
        match parse(rest, ctx) {
            Command::Type(text) => {
                match text.strip_suffix('\n') {
                    Some(body) => {
                        steps.push(Command::Type(body.to_owned()));
                        steps.extend(Shortcut::parse("enter").map(Command::Key));
                    }
                    None => steps.push(Command::Type(text)),
                }
                break;
            }
            c @ (Command::Ask(_) | Command::Screenshot { .. } | Command::LatestScreenshot { .. } | Command::CreateFolder { .. }
            | Command::OpenFolder(_) | Command::RecordScreen | Command::RecordFor(_) | Command::Ink(..) | Command::Camera | Command::CameraTask(_)) => {
                steps.push(c);
                break;
            }
            _ => {}
        }
        if ctx.loose && host.is_some() && next_boundary(rest).is_none() {
            if let Some(q) = page_query(rest) {
                steps.push(Command::PageSearch(q));
                break;
            }
        }
        if let Some(v) = Visit::parse(rest, host.as_deref()) {
            push_visit(&mut steps, v);
            break;
        }
        let Some((start, end)) = next_boundary(rest) else {
            steps.push(parse(rest, ctx));
            break;
        };
        let clause = rest[..start].trim_matches([',', ' ']);
        match Visit::parse(clause, host.as_deref()) {
            Some(v) => push_visit(&mut steps, v),
            None => steps.push(parse(clause, ctx)),
        }
        rest = rest[end..].trim_start();
    }
    if steps.iter().any(|s| matches!(s, Command::Unknown(_))) {
        return Vec::new();
    }
    steps
}

/// "Open Chrome then go to Wikipedia" is one visit in Chrome.
fn push_visit(steps: &mut Vec<Command>, mut v: Visit) {
    if v.browser.is_none() {
        match steps.last() {
            Some(Command::Open(name)) => {
                if let Some(b) = browser_name(name) {
                    steps.pop();
                    v.browser = Some(b);
                }
            }
            Some(Command::Visit(prev)) => v.browser = prev.browser,
            _ => {}
        }
    }
    steps.push(Command::Visit(v));
}

/// Controls whose name matches: exact, then partial, then a common synonym.
pub fn matches(query: &str, labels: &[String]) -> Vec<usize> {
    let q = query.trim().to_lowercase();
    if let Some(n) = number(&q) {
        return if n > 0 && n as usize <= labels.len() { vec![n as usize - 1] } else { vec![] };
    }
    if one_of(&q, &["it", "that", "that one"]) {
        return if labels.len() == 1 { vec![0] } else { vec![] };
    }
    let lower: Vec<String> = labels.iter().map(|l| l.to_lowercase()).collect();
    let find = |f: &dyn Fn(&str) -> bool| lower.iter().enumerate().filter(|(_, l)| f(l)).map(|(i, _)| i).collect::<Vec<_>>();
    let exact = find(&|l| l == q);
    if !exact.is_empty() {
        return exact;
    }
    let partial = find(&|l| l.contains(&q));
    if !partial.is_empty() {
        return partial;
    }
    let alternatives: &[&str] = match q.as_str() {
        "messages" | "message" | "dms" => &["chat", "direct messages", "dm", "inbox"],
        "chat" => &["messages", "direct messages", "dm"],
        "notifications" => &["alerts", "bell", "inbox", "activity"],
        "bell" => &["notifications", "alerts"],
        "settings" => &["preferences", "gear", "options"],
        "preferences" => &["settings", "options"],
        "search" => &["find", "search bar", "query"],
        "compose" => &["new message", "new email", "new post", "create", "write"],
        "profile" => &["account", "avatar", "user menu"],
        "close" => &["dismiss", "cancel", "exit"],
        _ => &[],
    };
    alternatives.iter().map(|a| find(&|l| l.contains(a))).find(|h| !h.is_empty()).unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn p(s: &str) -> Command { parse(s, &Ctx::default()) }
    fn go(s: &str) -> Vec<Command> { plan(s, &Ctx::default()) }
    fn unknown(s: &str) -> Command { Command::Unknown(s.into()) }
    fn key(s: &str) -> Command { Command::Key(Shortcut::parse(s).unwrap()) }
    fn open(s: &str) -> Command { Command::Open(s.into()) }
    fn typed(s: &str) -> Command { Command::Type(s.into()) }

    #[test]
    fn chains() {
        assert_eq!(go("Open Notepad, then show controls"), vec![open("Notepad"), Command::Show]);
        assert_eq!(go("Open Notepad then type \"A then B\""), vec![open("Notepad"), typed("A then B")]);
        assert_eq!(go("Open Notepad and then press primary+n then type \"Hello then goodbye!\""),
            vec![open("Notepad"), key("ctrl+n"), typed("Hello then goodbye!")]);
        assert_eq!(go("type hello world and press enter"), vec![typed("hello world"), key("enter")]);
        assert!(go(" ").is_empty());
        assert!(go("open Notepad and find my checklist").is_empty(), "the second half needs a brain");
    }

    #[test]
    fn chrome_then_site_is_one_visit() {
        for s in ["Open Chrome then go to Wikipedia", "Open Google Chrome, and open Wikipedia in a new tab."] {
            let steps = go(s);
            assert!(matches!(&steps[..], [Command::Visit(v)] if v.browser == Some("Google Chrome") && v.url.as_str() == "https://www.wikipedia.org/"), "{s}: {steps:?}");
        }
    }

    #[test]
    fn typing_is_literal_only_when_plain() {
        assert_eq!(go("Type \"Hello then goodbye!\""), vec![typed("Hello then goodbye!")]);
        assert!(go("Type Hello then goodbye!").is_empty());
        assert!(go("type a poem about rain").is_empty());
        assert_eq!(p("dictate open the door, then run!"), typed("open the door, then run!"));
        let multi = "Open Monkeytype in my Google Chrome and start typing";
        assert_eq!(go(multi), vec![Command::Ask(multi.into())]);
        assert!(!is_copy_prompt("type hello and start typing"));
        assert!(!is_copy_prompt("start typing hello"));
        assert!(is_copy_prompt("Type the visible words"));
    }

    #[test]
    fn scrolling() {
        for (s, px) in [("scroll up", -NOTCH), ("scroll down", NOTCH), ("scroll up 400", -400), ("scroll down 800", 800),
            ("scroll down 3 times", 360), ("scroll down a bit", 120), ("scroll up a lot", -960), ("scroll down five", 600)] {
            assert_eq!(p(s), Command::Scroll(px), "{s}");
        }
        assert_eq!(p("scroll down 90000"), unknown("scroll down 90000"));
        assert_eq!(p("scroll down half a page"), Command::PageScroll(0.5));
        assert_eq!(p("go up two pages"), Command::PageScroll(-2.0));
        assert_eq!(p("more"), unknown("more"));
        let recent = Ctx { recent_scroll: true, last_down: false, ..Ctx::default() };
        assert_eq!(parse("keep going", &recent), Command::ScrollMore(1.0));
        assert_eq!(parse("another page", &recent), Command::PageScroll(-1.0));
    }

    #[test]
    fn direct_commands() {
        assert_eq!(p("what can I click?"), Command::Show);
        assert_eq!(p("Cancel."), Command::Stop);
        assert_eq!(p("Could you please read my screen?"), Command::Read);
        assert_eq!(p("find text Hello"), Command::FindText("Hello".into()));
        assert_eq!(p("Ask when is the meeting?"), Command::Ask("when is the meeting?".into()));
        assert_eq!(p("click"), Command::ClickAt(Click::Left, None));
        assert_eq!(p("double click here"), Command::ClickAt(Click::Double, None));
        assert_eq!(p("right click at 20, 30"), Command::ClickAt(Click::Right, Some(Point { x: 20, y: 30 })));
        assert_eq!(p("move +20,-30"), Command::MoveBy(20, -30));
        assert_eq!(p("snap left"), Command::Window(WindowOp::Left));
        assert_eq!(p("louder"), Command::Media(Media::VolumeUp));
        assert_eq!(p("go back"), key("alt+left"));
        assert_eq!(p("wait 2 seconds"), Command::Wait(2));
        assert_eq!(p("start screen recording"), Command::RecordScreen);
        assert_eq!(p("record the meeting on Friday"), unknown("record the meeting on Friday"));
    }

    #[test]
    fn shortcuts_by_voice() {
        assert_eq!(go("press ctrl+."), vec![key("ctrl+period")]);
        assert_eq!(p("press cmd+f."), key("ctrl+f"));
        assert_eq!(p("press control shift t"), key("ctrl+shift+t"));
        assert_eq!(p("press Save"), unknown("press Save"));
        assert_eq!(p("press the blue button"), unknown("press the blue button"));
    }

    #[test]
    fn named_targets_go_to_the_brain() {
        for s in ["Point to Reload.", "please click on Mail", "click on the Save button.", "Where is the mute button?", "run arbitrary code", "open settings", "open the file I saved"] {
            assert_eq!(p(s), unknown(s), "{s}");
        }
        assert_eq!(p("click number 3"), unknown("click number 3"));
        assert_eq!(parse("click number 3", &Ctx { numbers_shown: true, ..Ctx::default() }), Command::Press("3".into()));
        let none = |_: &str| false;
        assert_eq!(parse("open Nonexistent", &Ctx { installed: &none, ..Ctx::default() }), unknown("open Nonexistent"));
    }

    #[test]
    fn files() {
        assert_eq!(p("create a folder called Physics on Desktop"), Command::CreateFolder { name: "Physics".into(), parent: Some("Desktop".into()) });
        assert_eq!(p("create a folder called Salt and Pepper"), Command::CreateFolder { name: "Salt and Pepper".into(), parent: None });
        for s in ["create a folder called Trips in Downloads and write a list of places in it", "take a screenshot and save it to Documents and email it to Sam"] {
            assert!(matches!(p(s), Command::Unknown(_)), "{s}");
        }
        assert_eq!(p("take a screenshot of this window and save it to Documents"), Command::Screenshot { window_only: true, folder: Some("Documents".into()) });
        assert_eq!(p("screenshot"), Command::Screenshot { window_only: false, folder: None });
        assert_eq!(p("move the latest screenshot to Pictures"), Command::LatestScreenshot { mv: true, folder: "Pictures".into() });
        assert_eq!(p("open my downloads"), Command::OpenFolder("Downloads".into()));
    }

    #[test]
    fn loose_and_camera_and_leads() {
        let loose = Ctx { loose: true, ..Ctx::default() };
        assert_eq!(parse("click on the Save button", &loose), Command::Press("save".into()));
        assert_eq!(parse("press ctrl+s", &loose), key("ctrl+s"));
        assert_eq!(parse("type hello, a world!", &loose), typed("hello, a world!"));
        assert_eq!(parse("write hello world", &loose), typed("hello world"));
        assert!(is_generative_write("write an email to Sam") && is_generative_write("please draft a reply") && !is_generative_write("write hello world"));
        assert!(matches!(p("Look at what I'm holding and add it to my list"), Command::CameraTask(_)));
        assert!(matches!(go("read my diary and do the tasks")[..], [Command::CameraTask(_)]));
        assert_eq!((p("record the screen for 8 seconds"), p("record screen for 90 seconds")), (Command::RecordFor(8), unknown("record screen for 90 seconds")));
        assert_eq!(lead("open Notepad and write a poem", &Ctx::default()), Some(open("Notepad")));
        assert!(matches!(lead("go to youtube and find lofi", &Ctx::default()), Some(Command::Visit(_))));
        assert_eq!(lead("go to youtube and find lofi", &Ctx { host: Some("www.youtube.com"), ..Ctx::default() }), None, "already there");
        assert_eq!(lead("open PowerShell and type dir", &Ctx::default()), None);
        assert_eq!(lead("click it and open Notepad", &Ctx::default()), None);
    }

    #[test]
    fn label_matching() {
        let l: Vec<String> = ["Save", "Save as", "Close", "Close"].map(String::from).into();
        assert_eq!(matches("save", &l), [0]);
        assert_eq!(matches("sav", &l), [0, 1]);
        assert_eq!(matches("Close", &l), [2, 3]);
        assert_eq!(matches("two", &l), [1]);
        assert!(matches("5", &l).is_empty() && matches("0", &l).is_empty() && matches("it", &l).is_empty());
        assert_eq!(matches("it", &l[..1]), [0]);
    }

    #[test]
    fn odd_input_does_not_panic() {
        for s in ["", "é", "type é", "open 👋", "press ", "wait é", "scroll", "“”", "\"", "circle 1,2,3 é", "…then…"] {
            let _ = go(s);
        }
    }
}
