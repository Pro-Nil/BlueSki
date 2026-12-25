//! Keyboard chords and window-relative coordinates.

/// One key plus modifiers, always in `ctrl, alt, shift, win` order.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Shortcut {
    pub key: &'static str,
    pub vk: u16,
    pub modifiers: Vec<&'static str>,
}

const MODIFIERS: [&str; 4] = ["ctrl", "alt", "shift", "win"];

pub const KEYS: &[(&str, u16)] = &[
    ("a", 0x41), ("b", 0x42), ("c", 0x43), ("d", 0x44), ("e", 0x45), ("f", 0x46), ("g", 0x47), ("h", 0x48),
    ("i", 0x49), ("j", 0x4A), ("k", 0x4B), ("l", 0x4C), ("m", 0x4D), ("n", 0x4E), ("o", 0x4F), ("p", 0x50),
    ("q", 0x51), ("r", 0x52), ("s", 0x53), ("t", 0x54), ("u", 0x55), ("v", 0x56), ("w", 0x57), ("x", 0x58),
    ("y", 0x59), ("z", 0x5A),
    ("0", 0x30), ("1", 0x31), ("2", 0x32), ("3", 0x33), ("4", 0x34), ("5", 0x35), ("6", 0x36), ("7", 0x37),
    ("8", 0x38), ("9", 0x39),
    ("=", 0xBB), ("-", 0xBD), ("[", 0xDB), ("]", 0xDD), ("\\", 0xDC), (";", 0xBA), ("'", 0xDE), (",", 0xBC),
    (".", 0xBE), ("/", 0xBF), ("`", 0xC0),
    ("enter", 0x0D), ("tab", 0x09), ("space", 0x20), ("backspace", 0x08), ("escape", 0x1B), ("delete", 0x2E),
    ("insert", 0x2D), ("home", 0x24), ("end", 0x23), ("pageup", 0x21), ("pagedown", 0x22),
    ("left", 0x25), ("up", 0x26), ("right", 0x27), ("down", 0x28),
    ("f1", 0x70), ("f2", 0x71), ("f3", 0x72), ("f4", 0x73), ("f5", 0x74), ("f6", 0x75), ("f7", 0x76), ("f8", 0x77),
    ("f9", 0x78), ("f10", 0x79), ("f11", 0x7A), ("f12", 0x7B), ("f13", 0x7C), ("f14", 0x7D), ("f15", 0x7E),
    ("f16", 0x7F), ("f17", 0x80), ("f18", 0x81), ("f19", 0x82), ("f20", 0x83),
];

fn alias(word: &str) -> &str {
    match word {
        // Mac wording still works: Command is the primary modifier, which is Ctrl on Windows.
        "primary" | "command" | "cmd" | "meta" | "control" => "ctrl",
        "option" | "opt" => "alt",
        "windows" | "super" => "win",
        "return" | "↩" => "enter",
        "esc" | "⎋" => "escape",
        "spacebar" => "space",
        "del" => "delete",
        "ins" => "insert",
        "↑" | "arrowup" | "uparrow" => "up",
        "↓" | "arrowdown" | "downarrow" => "down",
        "←" | "arrowleft" | "leftarrow" => "left",
        "→" | "arrowright" | "rightarrow" => "right",
        "⇥" => "tab",
        "comma" => ",",
        "period" => ".",
        "slash" => "/",
        "backslash" => "\\",
        "semicolon" => ";",
        "quote" => "'",
        "backtick" => "`",
        "minus" => "-",
        "equal" | "equals" => "=",
        "leftbracket" => "[",
        "rightbracket" => "]",
        other => other,
    }
}

pub const PLANNER_HINT: &str = "For a directional move use one matching arrow key. Reserve scroll for scrolling a page or pane. One chord with optional ctrl, alt, shift, win modifiers and one key (letter, digit, punctuation, F1-F20, arrow, tab, enter, space, escape, backspace, delete, home, end, pageup or pagedown). Join with +, e.g. ctrl+f or ctrl+shift+right. Use type for text. Unfamiliar shortcuts require approval. Never retry a blocked shortcut.";

const ARROWS: [&str; 4] = ["up", "down", "left", "right"];

impl Shortcut {
    pub fn name(&self) -> String {
        let mut parts = self.modifiers.clone();
        parts.push(self.key);
        parts.join("+")
    }

    pub fn has(&self, modifier: &str) -> bool {
        self.modifiers.contains(&modifier)
    }

    pub fn is_plain_arrow(&self) -> bool {
        self.modifiers.is_empty() && ARROWS.contains(&self.key)
    }

    pub fn parse(raw: &str) -> Option<Self> {
        if raw.len() > 120 || raw.chars().any(char::is_control) {
            return None;
        }
        let mut input = raw.to_lowercase().trim().to_owned();
        for (old, new) in [
            ("⌘", "cmd "), ("⌃", "ctrl "), ("⌥", "alt "), ("⇧", "shift "),
            ("page down", "pagedown"), ("page up", "pageup"), (" plus ", "+"),
        ] {
            input = input.replace(old, new);
        }
        // Empty components are kept, so "ctrl + + a" is refused rather than guessed.
        let mut parts: Vec<String> = Vec::new();
        for group in input.split('+') {
            let words: Vec<&str> = group.split_whitespace().collect();
            if words.is_empty() {
                return None;
            }
            parts.extend(words.iter().map(|w| alias(w).to_owned()));
        }
        if parts.len() >= 2 {
            let (a, b) = (parts[parts.len() - 2].clone(), parts[parts.len() - 1].clone());
            if a == "arrow" && ARROWS.contains(&b.as_str()) {
                parts.remove(parts.len() - 2);
            } else if b == "arrow" && ARROWS.contains(&a.as_str()) {
                parts.pop();
            }
        }
        let key = parts.pop()?;
        let (key, vk) = KEYS.iter().find(|(k, _)| *k == key).copied()?;
        let modifiers: Vec<&'static str> =
            MODIFIERS.iter().copied().filter(|m| parts.iter().any(|p| p == m)).collect();
        // A repeated or unknown modifier leaves the counts unequal.
        (modifiers.len() == parts.len()).then_some(Self { key, vk, modifiers })
    }
}

/// A point in 0..=1000 within the target window, origin top-left.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Point {
    pub x: i32,
    pub y: i32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, serde::Serialize)]
pub struct Rect {
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
}

impl Rect {
    pub fn contains(&self, x: i32, y: i32) -> bool {
        x >= self.x && y >= self.y && x < self.x + self.w && y < self.y + self.h
    }
    pub fn center(&self) -> (i32, i32) {
        (self.x + self.w / 2, self.y + self.h / 2)
    }
    pub fn intersect(&self, o: &Rect) -> Option<Rect> {
        let (x, y) = (self.x.max(o.x), self.y.max(o.y));
        let (r, b) = ((self.x + self.w).min(o.x + o.w), (self.y + self.h).min(o.y + o.h));
        (r > x && b > y).then_some(Rect { x, y, w: r - x, h: b - y })
    }
}

fn strip_axis(raw: &str) -> String {
    let mut s = raw.trim().to_lowercase();
    for noise in ["(", ")", "[", "]", "x:", "y:", "x=", "y="] {
        s = s.replace(noise, "");
    }
    s
}

fn split_numbers(s: &str) -> Vec<&str> {
    s.split(|c: char| c == ',' || c.is_whitespace()).filter(|p| !p.is_empty()).collect()
}

impl Point {
    pub fn new(x: i32, y: i32) -> Option<Self> {
        ((0..=1000).contains(&x) && (0..=1000).contains(&y)).then_some(Self { x, y })
    }

    pub fn parse(raw: &str) -> Option<Self> {
        let cleaned = strip_axis(raw);
        let parts = split_numbers(&cleaned);
        if parts.len() != 2 {
            return None;
        }
        let (x, y): (f64, f64) = (parts[0].parse().ok()?, parts[1].parse().ok()?);
        if !(0.0..=1000.0).contains(&x) || !(0.0..=1000.0).contains(&y) {
            return None;
        }
        Self::new(x.round() as i32, y.round() as i32)
    }

    /// Screen pixel for this point. Kept just inside the edge so a corner never hits the next window.
    pub fn on_screen(&self, r: &Rect) -> (i32, i32) {
        let place = |v: i32, start: i32, size: i32| {
            let mut f = v as f64 / 1000.0;
            if size > 4 {
                f = f.clamp(0.002, 0.998);
            }
            start + ((size as f64 * f).floor() as i32).min(size - 1).max(0)
        };
        (place(self.x, r.x, r.w), place(self.y, r.y, r.h))
    }

    pub fn from_screen(x: i32, y: i32, r: &Rect) -> Self {
        let norm = |v: i32, start: i32, size: i32| {
            ((v - start) as f64 / size.max(1) as f64 * 1000.0).round().clamp(0.0, 1000.0) as i32
        };
        Self { x: norm(x, r.x, r.w), y: norm(y, r.y, r.h) }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Drag {
    pub from: Point,
    pub to: Point,
    pub modifiers: Vec<&'static str>,
}

/// `350,300->550,500`, `350,300 to 550,500|shift+alt`.
pub fn parse_drag(raw: &str) -> Option<Drag> {
    let raw = raw.trim();
    let (coords, mods) = match raw.split_once('|') {
        Some((c, m)) => (c, m.trim()),
        None => (raw, ""),
    };
    let mut modifiers = Vec::new();
    if !mods.is_empty() {
        let lower = mods.to_lowercase();
        let words: Vec<&str> =
            lower.split(|c: char| c == '+' || c == ',' || c.is_whitespace()).filter(|w| !w.is_empty()).collect();
        if words.is_empty() || words.len() > 2 {
            return None;
        }
        for w in words {
            let m = MODIFIERS.iter().copied().find(|m| *m == alias(w) && *m != "win")?;
            if !modifiers.contains(&m) {
                modifiers.push(m);
            }
        }
    }
    let joined = coords.replace("->", "|").replace(" to ", "|").replace(" TO ", "|");
    let (a, b) = joined.split_once('|')?;
    Some(Drag { from: Point::parse(a)?, to: Point::parse(b)?, modifiers })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn k(s: &str) -> Shortcut {
        Shortcut::parse(s).unwrap_or_else(|| panic!("should parse {s}"))
    }

    #[test]
    fn mac_wording_maps_to_ctrl() {
        assert_eq!(k("cmd+a").name(), "ctrl+a");
        assert_eq!(k("primary+a"), k("ctrl+a"));
        assert_eq!(k("press command shift t".trim_start_matches("press ")).name(), "ctrl+shift+t");
        assert_eq!(k("return").key, "enter");
        assert_eq!(k("ctrl+shift+slash").vk, 0xBF);
    }

    #[test]
    fn equivalent_spellings() {
        let want = k("alt+shift+right");
        for s in ["shift + option + right", "⇧⌥→", "Option Shift Right Arrow", "shift plus alt plus arrow right",
                  "option+shift+rightarrow", "Shift+Alt+ArrowRight"] {
            assert_eq!(k(s), want, "{s}");
        }
    }

    #[test]
    fn malformed_chords_are_refused() {
        for s in ["", "ctrl", "shift+ctrl", "ctrl++a", "ctrl + + a", "ctrl+primary+b", "ctrl+k+b", "ctrl+\na",
                  "ctrl+\ta", "ctrl+f21", "shift+⇧a", "ctrl+arrow a", "ctrl+v then enter", "ctrl+run"] {
            assert!(Shortcut::parse(s).is_none(), "should refuse {s:?}");
        }
    }

    #[test]
    fn every_key_round_trips_with_every_modifier_set() {
        for mask in 0..16u8 {
            let mods: Vec<&str> =
                MODIFIERS.iter().enumerate().filter(|(i, _)| mask & (1 << i) != 0).map(|(_, m)| *m).collect();
            for (key, vk) in KEYS {
                let mut parts: Vec<&str> = mods.iter().rev().copied().collect();
                parts.push(key);
                let chord = k(&parts.join("+"));
                assert_eq!((chord.vk, &chord.modifiers), (*vk, &mods));
                assert_eq!(k(&chord.name()), chord);
            }
        }
    }

    #[test]
    fn points() {
        assert_eq!(Point::parse("(x:820, y:65)"), Point::new(820, 65));
        assert_eq!(Point::parse("1001,5"), None);
        assert_eq!(Point::parse("5"), None);
    }

    #[test]
    fn maps_onto_monitors_with_negative_origins() {
        let left_monitor = Rect { x: -2560, y: -300, w: 2560, h: 1440 };
        assert_eq!(Point { x: 500, y: 500 }.on_screen(&left_monitor), (-1280, 420));
        let (x, y) = Point { x: 1000, y: 1000 }.on_screen(&left_monitor);
        assert!(left_monitor.contains(x, y), "corner stays inside: {x},{y}");
        let (x, y) = Point { x: 0, y: 0 }.on_screen(&left_monitor);
        assert!(left_monitor.contains(x, y));
        assert_eq!(Point::from_screen(-1280, 420, &left_monitor), Point { x: 500, y: 500 });
    }

    #[test]
    fn drags() {
        let d = parse_drag("350,300->550,500|shift").unwrap();
        assert_eq!((d.from, d.to, d.modifiers), (Point { x: 350, y: 300 }, Point { x: 550, y: 500 }, vec!["shift"]));
        assert_eq!(parse_drag("1,2 to 3,4|cmd").unwrap().modifiers, vec!["ctrl"]);
        assert!(parse_drag("1,2->3,4|hyper").is_none());
        assert!(parse_drag("1,2->3,4|shift+alt+ctrl").is_none());
        assert!(parse_drag("1,2").is_none());
    }
}
