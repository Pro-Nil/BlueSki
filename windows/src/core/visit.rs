//! Turns "open github in Chrome" or "search youtube for lofi" into an address and a browser.
use regex::Regex;
use std::sync::LazyLock;
use url::Url;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Visit {
    /// Browser display name, or `None` for the active or default one.
    pub browser: Option<&'static str>,
    pub url: Url,
}

const DEFAULT: &str = "browser";
/// Longest names first, so "google chrome browser" wins over "google chrome".
const BROWSERS: &[(&str, &str)] = &[
    ("google chrome browser", "Google Chrome"), ("mozilla firefox", "Firefox"), ("default browser", DEFAULT),
    ("microsoft edge", "Microsoft Edge"), ("chrome browser", "Google Chrome"), ("google chrome", "Google Chrome"),
    ("brave browser", "Brave"), ("my browser", DEFAULT), ("firefox", "Firefox"), ("browser", DEFAULT),
    ("vivaldi", "Vivaldi"), ("chrome", "Google Chrome"), ("brave", "Brave"), ("opera", "Opera"),
    ("edge", "Microsoft Edge"), ("arc", "Arc"),
];
const SITES: &[(&str, &str)] = &[
    ("wikipedia", "www.wikipedia.org"), ("wiki pedia", "www.wikipedia.org"), ("english wikipedia", "en.wikipedia.org"),
    ("google", "www.google.com"), ("google search", "www.google.com"), ("google maps", "maps.google.com"),
    ("google docs", "docs.google.com"), ("google drive", "drive.google.com"), ("google sheets", "sheets.google.com"),
    ("google calendar", "calendar.google.com"), ("gmail", "mail.google.com"), ("g mail", "mail.google.com"),
    ("youtube", "www.youtube.com"), ("you tube", "www.youtube.com"), ("github", "github.com"), ("git hub", "github.com"),
    ("reddit", "www.reddit.com"), ("stack overflow", "stackoverflow.com"), ("stackoverflow", "stackoverflow.com"),
    ("chatgpt", "chatgpt.com"), ("chat gpt", "chatgpt.com"), ("openai", "openai.com"), ("open ai", "openai.com"),
    ("duckduckgo", "duckduckgo.com"), ("duck duck go", "duckduckgo.com"), ("wikipedia homepage", "www.wikipedia.org"),
    ("twitter", "x.com"), ("x", "x.com"), ("linkedin", "www.linkedin.com"), ("instagram", "www.instagram.com"),
    ("hacker news", "news.ycombinator.com"), ("claude", "claude.ai"), ("perplexity", "www.perplexity.ai"),
    ("netflix", "www.netflix.com"), ("amazon", "www.amazon.com"), ("huggingface", "huggingface.co"),
    ("hugging face", "huggingface.co"),
];
/// Names that are also desktop apps, so a bare "open claude" opens the app.
const ALSO_APPS: &[&str] = &["chatgpt", "chat gpt", "google drive", "google calendar", "claude"];
const TAB_PHRASES: &[&str] = &[
    " in a new tab", " in another tab", " in new tab", " on a new tab", " on new tab", " in a fresh tab",
    " in its own tab", " in a separate tab",
];

static DOMAIN: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$").unwrap());
static SPOKEN_DOT: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)\s+dot\s+([a-z]{2,12})\b").unwrap());

/// Case-insensitive prefix strip that is safe on any text.
pub fn strip_prefix_ci<'a>(s: &'a str, prefix: &str) -> Option<&'a str> {
    let head = s.get(..prefix.len())?;
    head.eq_ignore_ascii_case(prefix).then(|| &s[prefix.len()..])
}
pub fn strip_suffix_ci<'a>(s: &'a str, suffix: &str) -> Option<&'a str> {
    let at = s.len().checked_sub(suffix.len())?;
    s.get(at..)?.eq_ignore_ascii_case(suffix).then(|| &s[..at])
}

pub fn browser_name(phrase: &str) -> Option<&'static str> {
    let p = phrase.trim().to_lowercase();
    BROWSERS.iter().find(|(k, _)| *k == p).map(|(_, v)| *v)
}

/// A browser named anywhere in a longer request, e.g. "open X in my Chrome and ...".
pub fn requested_browser(request: &str) -> Option<&'static str> {
    let words: Vec<String> = request
        .to_lowercase()
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .map(str::to_owned)
        .collect();
    let padded = format!(" {} ", words.join(" "));
    BROWSERS.iter().filter(|(_, v)| *v != DEFAULT).find_map(|(name, value)| {
        ["in", "using", "with", "on", "open", "launch"]
            .iter()
            .any(|p| padded.contains(&format!(" {p} {name} ")) || padded.contains(&format!(" {p} my {name} ")))
            .then_some(*value)
    })
}

/// The one HTTPS check used by commands, AI plans and MCP.
pub fn validate_https(raw: &str, allow_app_tld: bool) -> Option<Url> {
    let t = raw.trim();
    if t.is_empty() || t.len() > 2048 || t.contains('\\') || t.chars().any(char::is_whitespace) {
        return None;
    }
    let full = if strip_prefix_ci(t, "https://").is_some() { t.to_owned() } else { format!("https://{t}") };
    // Check the host as written: the parser would quietly convert lookalike characters.
    let written = full[8..].split(['/', '?', '#']).next()?;
    let url = Url::parse(&full).ok()?;
    let host = url.host_str()?.to_lowercase();
    let ok = url.scheme() == "https"
        && url.username().is_empty()
        && url.password().is_none()
        && url.port().is_none()
        && written.eq_ignore_ascii_case(&host)
        && host.len() <= 253
        && DOMAIN.is_match(&host)
        && ![".local", ".localhost"].iter().any(|s| host.ends_with(s))
        // "open notes.app" means the app, not a website.
        && (allow_app_tld || !(host.ends_with(".app") || host.ends_with(".exe")));
    ok.then_some(url)
}

fn resolve(text: &str, explicit: bool) -> Option<Url> {
    let q = text.to_lowercase();
    if let Some((_, site)) = SITES.iter().find(|(k, _)| *k == q) {
        if explicit || !ALSO_APPS.contains(&q.as_str()) {
            return Url::parse(&format!("https://{site}/")).ok();
        }
    }
    validate_https(&SPOKEN_DOT.replace_all(text, ".$1"), explicit)
}

const EDGE: &[char] = &[' ', '.', ',', '!', '?'];

fn split_browser_suffix(text: &str) -> Option<(&str, &'static str)> {
    let mut best: Option<(&str, &'static str)> = None;
    for (name, value) in BROWSERS {
        for link in [" in ", " on ", " using ", " with ", " in my ", " on my ", " using my "] {
            if let Some(head) = strip_suffix_ci(text, &format!("{link}{name}")) {
                if best.is_none_or(|(b, _)| head.len() < b.len()) {
                    best = Some((head, value));
                }
            }
        }
    }
    best
}

impl Visit {
    pub fn parse(raw: &str, current_host: Option<&str>) -> Option<Self> {
        let mut rest = raw.trim().trim_matches(EDGE);
        if rest.is_empty() || rest.len() > 2200 {
            return None;
        }
        for polite in ["could you please ", "can you please ", "would you please ", "please ", "could you ", "can you ", "would you "] {
            if let Some(r) = strip_prefix_ci(rest, polite) {
                rest = r.trim_start();
                break;
            }
        }
        let mut selected = None;
        let mut tab = false;
        for (name, value) in BROWSERS {
            if let Some(r) = strip_prefix_ci(rest, &format!("in {name}")).filter(|r| r.starts_with([',', ' '])) {
                selected = Some(*value);
                rest = r.trim_matches(EDGE);
                break;
            }
        }
        if let Some(v) = Self::parse_search(rest, selected) {
            return Some(v);
        }
        rest = ["open up ", "open ", "launch ", "go to ", "navigate to ", "visit ", "take me to ", "pull up ", "load "]
            .iter()
            .find_map(|p| strip_prefix_ci(rest, p))?
            .trim_start();
        if selected.is_none() {
            for (name, value) in BROWSERS {
                if let Some(r) = strip_prefix_ci(rest, &format!("{name} and ")) {
                    selected = Some(*value);
                    rest = ["open up ", "open ", "go to ", "navigate to ", "visit ", "load ", "take me to "]
                        .iter()
                        .find_map(|p| strip_prefix_ci(r, p))
                        .unwrap_or(r)
                        .trim_start();
                    break;
                }
            }
        }
        for p in ["a new tab and go to ", "a new tab and open ", "a new tab for ", "a new tab with ", "a new tab to "] {
            if let Some(r) = strip_prefix_ci(rest, p) {
                rest = r.trim_start();
                tab = true;
                break;
            }
        }
        rest = strip_suffix_ci(rest, " please").unwrap_or(rest).trim_matches(EDGE);
        for _ in 0..2 {
            if !tab {
                if let Some(r) = TAB_PHRASES.iter().find_map(|p| strip_suffix_ci(rest, p)) {
                    rest = r.trim_matches(EDGE);
                    tab = true;
                    continue;
                }
            }
            if selected.is_none() {
                if let Some((head, browser)) = split_browser_suffix(rest) {
                    selected = Some(browser);
                    rest = head.trim_matches(EDGE);
                    continue;
                }
            }
            break;
        }
        if let Some(r) = strip_prefix_ci(rest, "the ") {
            if SITES.iter().any(|(k, _)| k.eq_ignore_ascii_case(r)) {
                rest = r;
            }
        }
        if !rest.eq_ignore_ascii_case("messages") || selected.is_some() {
            if let Some(url) = site_section(rest, current_host) {
                return Some(Self { browser: selected, url });
            }
        }
        resolve(rest, tab || selected.is_some()).map(|url| Self { browser: selected, url })
    }

    /// Direct searches on a named site, with no model involved.
    pub fn parse_search(raw: &str, browser: Option<&'static str>) -> Option<Self> {
        let mut text = raw.trim();
        let mut selected = browser;
        if let Some((head, b)) = split_browser_suffix(text) {
            selected = selected.or(Some(b));
            text = head.trim();
        }
        const ROUTES: &[(&str, &str, &str)] = &[
            ("search youtube for ", "https://www.youtube.com/results", "search_query"),
            ("youtube search ", "https://www.youtube.com/results", "search_query"),
            ("search reddit for ", "https://www.reddit.com/search/", "q"),
            ("reddit search ", "https://www.reddit.com/search/", "q"),
            ("search wikipedia for ", "https://en.wikipedia.org/w/index.php", "search"),
            ("wikipedia search ", "https://en.wikipedia.org/w/index.php", "search"),
            ("search github for ", "https://github.com/search", "q"),
            ("github search ", "https://github.com/search", "q"),
            ("search google for ", "https://www.google.com/search", "q"),
            ("google search ", "https://www.google.com/search", "q"),
            ("google ", "https://www.google.com/search", "q"),
        ];
        let (query, base, param) =
            ROUTES.iter().find_map(|(p, b, q)| strip_prefix_ci(text, p).map(|r| (r.trim(), *b, *q)))?;
        if query.is_empty() || query.chars().count() > 250 {
            return None;
        }
        Some(Self { browser: selected, url: Url::parse_with_params(base, [(param, query)]).ok()? })
    }

    pub fn web_search(query: &str) -> Option<Self> {
        Url::parse_with_params("https://www.google.com/search", [("q", query)]).ok().map(|url| Self { browser: None, url })
    }
}

fn section_site(q: &mut String) -> Option<&'static str> {
    const ALIASES: &[(&str, &[&str], &[&str])] = &[
        ("reddit", &[" on reddit", " in reddit", " on reddit.com", " in reddit.com"], &["reddit ", "reddit's ", "reddit’s "]),
        ("github", &[" on github", " in github", " on github.com", " in github.com"], &["github ", "github's ", "github’s "]),
        ("youtube", &[" on youtube", " in youtube", " on youtube.com", " in youtube.com"], &["youtube ", "youtube's ", "youtube’s "]),
        ("gmail", &[" on gmail", " in gmail", " in mail", " on mail.google.com"], &["gmail ", "gmail's ", "gmail’s "]),
        ("x", &[" on x", " in x", " on twitter", " in twitter", " on x.com"], &["twitter ", "x "]),
    ];
    for (site, suffixes, prefixes) in ALIASES {
        if let Some(r) = suffixes.iter().find_map(|s| q.strip_suffix(s)).or_else(|| prefixes.iter().find_map(|p| q.strip_prefix(p))) {
            *q = r.to_owned();
            return Some(site);
        }
    }
    None
}

/// Well-known pages on popular sites, by name or from the site already open.
pub fn site_section(destination: &str, current_host: Option<&str>) -> Option<Url> {
    let mut q = destination.to_lowercase().split_whitespace().collect::<Vec<_>>().join(" ");
    for p in ["my ", "the "] {
        if let Some(r) = q.strip_prefix(p) {
            q = r.to_owned();
        }
    }
    let site = match section_site(&mut q) {
        Some(s) => s,
        None if q.contains(" on ") || q.contains(" in ") => return None,
        None => {
            let h = current_host?.to_lowercase();
            let on = |d: &str| h == d || h.ends_with(&format!(".{d}"));
            if on("reddit.com") { "reddit" }
            else if on("github.com") { "github" }
            else if on("youtube.com") { "youtube" }
            else if h == "mail.google.com" { "gmail" }
            else if on("x.com") || on("twitter.com") { "x" }
            else { return None }
        }
    };
    let link = match (site, q.as_str()) {
        ("reddit", "messages" | "chat" | "chats" | "direct messages" | "dms" | "private messages") => "https://www.reddit.com/chat/",
        ("reddit", "inbox" | "notifications" | "alerts") => "https://www.reddit.com/notifications",
        ("reddit", "settings" | "preferences") => "https://www.reddit.com/settings/",
        ("reddit", "popular") => "https://www.reddit.com/r/popular/",
        ("github", "notifications" | "inbox") => "https://github.com/notifications",
        ("github", "pull requests" | "pulls" | "prs") => "https://github.com/pulls",
        ("github", "issues") => "https://github.com/issues",
        ("github", "settings") => "https://github.com/settings/profile",
        ("github", "stars" | "starred" | "starred repos") => "https://github.com/stars",
        ("youtube", "subscriptions" | "subs") => "https://www.youtube.com/feed/subscriptions",
        ("youtube", "history" | "watch history") => "https://www.youtube.com/feed/history",
        ("youtube", "watch later") => "https://www.youtube.com/playlist?list=WL",
        ("youtube", "liked videos" | "likes") => "https://www.youtube.com/playlist?list=LL",
        ("youtube", "library" | "you") => "https://www.youtube.com/feed/you",
        ("gmail", "inbox") => "https://mail.google.com/mail/u/0/#inbox",
        ("gmail", "sent" | "sent mail" | "sent messages") => "https://mail.google.com/mail/u/0/#sent",
        ("gmail", "drafts") => "https://mail.google.com/mail/u/0/#drafts",
        ("gmail", "starred") => "https://mail.google.com/mail/u/0/#starred",
        ("gmail", "compose" | "new email" | "new message") => "https://mail.google.com/mail/u/0/#inbox?compose=new",
        ("x", "messages" | "dms" | "direct messages" | "chat") => "https://x.com/messages",
        ("x", "notifications") => "https://x.com/notifications",
        ("x", "bookmarks") => "https://x.com/i/bookmarks",
        ("x", "home" | "feed") => "https://x.com/home",
        _ => return None,
    };
    Url::parse(link).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn v(s: &str) -> (Option<&'static str>, String) {
        let v = Visit::parse(s, None).unwrap_or_else(|| panic!("should parse {s}"));
        (v.browser, v.url.to_string())
    }

    #[test]
    fn sites_and_browsers() {
        let wiki = "https://www.wikipedia.org/".to_owned();
        for s in ["Open Wikipedia in a new tab in Chrome", "In Google Chrome, open Wikipedia in another tab",
                  "open google chrome and open wikipedia in a new tab", "Open Wikipedia in my Google Chrome please"] {
            assert_eq!(v(s), (Some("Google Chrome"), wiki.clone()), "{s}");
        }
        assert_eq!(v("go to github"), (None, "https://github.com/".into()));
        assert_eq!(v("open example dot com"), (None, "https://example.com/".into()));
        assert_eq!(v("open example.com in my Chrome").0, Some("Google Chrome"));
        assert_eq!(requested_browser("open a website using Firefox"), Some("Firefox"));
        assert_eq!(requested_browser("open a website in my browser"), None);
    }

    #[test]
    fn apps_are_not_mistaken_for_sites() {
        for s in ["open claude", "open Notepad", "open notepad.exe", "open chatgpt", "type github.com", "open"] {
            assert!(Visit::parse(s, None).is_none(), "{s}");
        }
        assert_eq!(v("open claude in a new tab").1, "https://claude.ai/");
    }

    #[test]
    fn searches() {
        assert_eq!(v("search youtube for lofi beats"), (None, "https://www.youtube.com/results?search_query=lofi+beats".into()));
        assert_eq!(v("google rust & tauri in edge"), (Some("Microsoft Edge"), "https://www.google.com/search?q=rust+%26+tauri".into()));
    }

    #[test]
    fn sections_follow_the_open_site() {
        assert_eq!(v("open my pull requests on github").1, "https://github.com/pulls");
        assert_eq!(Visit::parse("open watch later", Some("www.youtube.com")).unwrap().url.as_str(), "https://www.youtube.com/playlist?list=WL");
        assert!(Visit::parse("open watch later", None).is_none());
        assert!(Visit::parse("open settings", Some("notgithub.com")).is_none());
    }

    #[test]
    fn unsafe_addresses_are_refused() {
        for s in ["http://example.com", "https://user:pw@example.com", "https://example.com:8080", "https://localhost",
                  "https://printer.local", "file:///c:/x", "https://127.0.0.1", "javascript:alert(1)", "https://exаmple.com",
                  "https://a b.com", "https://example.com\\@evil.com", ""] {
            assert!(validate_https(s, true).is_none(), "{s}");
        }
        assert!(validate_https("example.com/path?q=1", false).is_some());
    }

    #[test]
    fn odd_text_does_not_panic() {
        for s in ["é", "open é", "in é", "👋 open 👋", "google 👋 in é"] {
            let _ = Visit::parse(s, None);
        }
    }
}
