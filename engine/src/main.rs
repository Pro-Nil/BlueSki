//! Blueski's local stdio MCP transport. Desktop access stays in the Blueski app.
use serde_json::{json, Value};
use std::io::{self, BufRead, BufReader, Read, Write};
#[cfg(unix)]
use std::net::Shutdown;
#[cfg(unix)]
use std::os::unix::net::UnixStream;
#[cfg(unix)]
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;

#[cfg(windows)]
mod pipe;
#[cfg(unix)]
type Stream = UnixStream;
#[cfg(windows)]
type Stream = pipe::Pipe;

const VERSIONS: [&str; 5] = [
    "2026-07-28",
    "2025-11-25",
    "2025-06-18",
    "2025-03-26",
    "2024-11-05",
];
const LIMIT: usize = 65536;

fn tools() -> Vec<Value> {
    vec![
        json!({"name":"blueski_status","description":"Check if the Blueski app is listening locally. No desktop data.","inputSchema":{"type":"object","properties":{},"required":[],"additionalProperties":false}}),
        json!({"name":"blueski_page","description":"Request active app name, window title, focused role, and active browser URL. Requires local approval.","inputSchema":{"type":"object","properties":{},"required":[],"additionalProperties":false}}),
        json!({"name":"blueski_controls","description":"Request the active app name and accessible control labels with normalized @(x,y) coordinates. Requires local approval.","inputSchema":{"type":"object","properties":{},"required":[],"additionalProperties":false}}),
        json!({"name":"blueski_read","description":"Request text recognized in the front window. Requires local approval.","inputSchema":{"type":"object","properties":{},"required":[],"additionalProperties":false}}),
        json!({"name":"blueski_snapshot","description":"Request the front window as a JPEG. Only for explicit visual tasks. Requires local approval.","inputSchema":{"type":"object","properties":{},"required":[],"additionalProperties":false}}),
        json!({"name":"blueski_open","description":"Open an installed application by name, e.g. Calculator. Requires local approval.","inputSchema":{"type":"object","properties":{"app":{"type":"string","minLength":1,"maxLength":120}},"required":["app"],"additionalProperties":false}}),
        json!({"name":"blueski_visit","description":"Open an HTTPS URL directly in a browser (defaults to active or default browser). Requires local approval.","inputSchema":{"type":"object","properties":{"url":{"type":"string","minLength":8,"maxLength":1024},"browser":{"type":"string","minLength":1,"maxLength":64}},"required":["url"],"additionalProperties":false}}),
        json!({"name":"blueski_click","description":"Press a uniquely named control in the front window. Requires local approval.","inputSchema":{"type":"object","properties":{"label":{"type":"string","minLength":1,"maxLength":120}},"required":["label"],"additionalProperties":false}}),
        json!({"name":"blueski_click_xy","description":"Click at normalized 0..1000 window coordinates (0,0 top-left, 1000,1000 bottom-right). Requires local approval.","inputSchema":{"type":"object","properties":{"x":{"type":"integer","minimum":0,"maximum":1000},"y":{"type":"integer","minimum":0,"maximum":1000},"button":{"type":"string","enum":["left","right"]},"clicks":{"type":"integer","minimum":1,"maximum":2}},"required":["x","y"],"additionalProperties":false}}),
        json!({"name":"blueski_drag","description":"Click and drag between normalized 0..1000 window coordinates, optionally holding modifiers like shift (for exact circles/squares) or alt. Requires local approval.","inputSchema":{"type":"object","properties":{"x1":{"type":"integer","minimum":0,"maximum":1000},"y1":{"type":"integer","minimum":0,"maximum":1000},"x2":{"type":"integer","minimum":0,"maximum":1000},"y2":{"type":"integer","minimum":0,"maximum":1000},"modifiers":{"type":"array","maxItems":2,"items":{"type":"string","enum":["shift","alt","cmd","ctrl"]}}},"required":["x1","y1","x2","y2"],"additionalProperties":false}}),
        json!({"name":"blueski_type","description":"Insert literal single-line text into the focused field. Requires local approval.","inputSchema":{"type":"object","properties":{"text":{"type":"string","minLength":1,"maxLength":1200}},"required":["text"],"additionalProperties":false}}),
        json!({"name":"blueski_key","description":"Send one keyboard shortcut, e.g. primary+a. Requires local approval.","inputSchema":{"type":"object","properties":{"shortcut":{"type":"string","minLength":1,"maxLength":120}},"required":["shortcut"],"additionalProperties":false}}),
        json!({"name":"blueski_point","description":"Circle a location in the active window without clicking or moving the pointer. Top left is 0,0 and bottom right is 1000,1000. Requires approval.","inputSchema":{"type":"object","properties":{"x":{"type":"integer","minimum":0,"maximum":1000},"y":{"type":"integer","minimum":0,"maximum":1000}},"required":["x","y"],"additionalProperties":false}}),
        json!({"name":"blueski_wait_for_change","description":"After approval, watch the front window for up to two seconds. Returns only the changed region and elapsed time, never pixels. Cannot detect past changes or prove task completion.","inputSchema":{"type":"object","properties":{},"additionalProperties":false}}),
        json!({"name":"blueski_scroll","description":"Scroll up or down. Requires local approval.","inputSchema":{"type":"object","properties":{"direction":{"type":"string","enum":["up","down"]}},"required":["direction"],"additionalProperties":false}}),
    ]
}

fn clean_str<'a>(
    obj: &'a serde_json::Map<String, Value>,
    key: &str,
    max_len: usize,
) -> Result<&'a str, &'static str> {
    let v = obj
        .get(key)
        .and_then(|x| x.as_str())
        .ok_or("Missing string argument")?;
    if v.trim().is_empty()
        || v.chars().any(|c| {
            c.is_control()
                || matches!(c, '\u{2028}' | '\u{2029}' | '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}')
        })
        || v.chars().count() > max_len
    {
        return Err("Invalid argument");
    }
    Ok(v)
}

fn validate(p: &Value) -> Result<Value, &'static str> {
    let name = p["name"].as_str().ok_or("Missing tool name")?;
    let empty = json!({});
    let a = p
        .get("arguments")
        .unwrap_or(&empty)
        .as_object()
        .ok_or("Expected an object")?;

    let value: String = match name {
        "blueski_wait_for_change"
        | "blueski_status"
        | "blueski_page"
        | "blueski_controls"
        | "blueski_read"
        | "blueski_snapshot" => {
            if !a.is_empty() {
                return Err("Unexpected arguments");
            }
            String::new()
        }
        "blueski_open" => {
            if a.len() != 1 {
                return Err("Unexpected arguments");
            }
            let app = clean_str(a, "app", 120)?;
            if app.contains(['/', ':']) {
                return Err("Use an application name");
            }
            app.to_owned()
        }
        "blueski_visit" => {
            if a.is_empty()
                || a.len() > 2
                || !a.keys().all(|k| matches!(k.as_str(), "url" | "browser"))
            {
                return Err("Unexpected arguments");
            }
            let url = clean_str(a, "url", 1024)?;
            if !url.to_ascii_lowercase().starts_with("https://")
                || url.chars().any(|c| c.is_whitespace())
                || url.contains('|')
            {
                return Err("Use an https:// URL");
            }
            if let Some(browser_val) = a.get("browser") {
                let browser = browser_val.as_str().ok_or("Invalid browser")?;
                if browser.trim().is_empty()
                    || browser
                        .chars()
                        .any(|c| c.is_control() || matches!(c, '/' | ':' | '|'))
                    || browser.chars().count() > 64
                {
                    return Err("Invalid browser");
                }
                format!("{browser}|{url}")
            } else {
                url.to_owned()
            }
        }
        "blueski_click" => {
            if a.len() != 1 {
                return Err("Unexpected arguments");
            }
            clean_str(a, "label", 120)?.to_owned()
        }
        "blueski_click_xy" => {
            if a.len() < 2
                || a.len() > 4
                || !a
                    .keys()
                    .all(|k| matches!(k.as_str(), "x" | "y" | "button" | "clicks"))
            {
                return Err("Unexpected arguments");
            }
            let x = a.get("x").and_then(|v| v.as_i64()).ok_or("Missing x")?;
            let y = a.get("y").and_then(|v| v.as_i64()).ok_or("Missing y")?;
            if !(0..=1000).contains(&x) || !(0..=1000).contains(&y) {
                return Err("Coordinates must be 0..1000");
            }
            let button = match a.get("button") {
                None => "left",
                Some(v) => match v.as_str() {
                    Some("left") => "left",
                    Some("right") => "right",
                    _ => return Err("Use left or right"),
                },
            };
            let clicks = match a.get("clicks") {
                None => 1,
                Some(v) => match v.as_i64() {
                    Some(1) => 1,
                    Some(2) => 2,
                    _ => return Err("Use 1 or 2 clicks"),
                },
            };
            format!("{x},{y},{button},{clicks}")
        }
        "blueski_drag" => {
            if a.len() < 4
                || a.len() > 5
                || !a
                    .keys()
                    .all(|k| matches!(k.as_str(), "x1" | "y1" | "x2" | "y2" | "modifiers"))
            {
                return Err("Unexpected arguments");
            }
            let coord = |key: &str| {
                a.get(key)
                    .and_then(Value::as_u64)
                    .filter(|v| *v <= 1000)
                    .ok_or("Expected window coordinates from 0 to 1000")
            };
            let (x1, y1, x2, y2) = (coord("x1")?, coord("y1")?, coord("x2")?, coord("y2")?);
            let mut mods: Vec<&str> = Vec::new();
            if let Some(mv) = a.get("modifiers") {
                let arr = mv.as_array().ok_or("Modifiers must be an array")?;
                if arr.len() > 2 {
                    return Err("At most two modifiers allowed");
                }
                for item in arr {
                    let s = item.as_str().ok_or("Invalid modifier")?;
                    if !matches!(s, "shift" | "alt" | "cmd" | "ctrl") {
                        return Err("Allowed modifiers: shift, alt, cmd, ctrl");
                    }
                    if !mods.contains(&s) {
                        mods.push(s);
                    }
                }
            }
            if mods.is_empty() {
                format!("{x1},{y1}->{x2},{y2}")
            } else {
                format!("{x1},{y1}->{x2},{y2}|{}", mods.join("+"))
            }
        }
        "blueski_type" => {
            if a.len() != 1 {
                return Err("Unexpected arguments");
            }
            clean_str(a, "text", 1200)?.to_owned()
        }
        "blueski_key" => {
            if a.len() != 1 {
                return Err("Unexpected arguments");
            }
            clean_str(a, "shortcut", 120)?.to_owned()
        }
        "blueski_point" => {
            if a.len() != 2 {
                return Err("Expected x and y");
            }
            let coord = |key: &str| {
                a.get(key)
                    .and_then(Value::as_u64)
                    .filter(|v| *v <= 1000)
                    .ok_or("Expected window coordinates from 0 to 1000")
            };
            format!("{},{}", coord("x")?, coord("y")?)
        }
        "blueski_scroll" => {
            if a.len() != 1 {
                return Err("Unexpected arguments");
            }
            let dir = clean_str(a, "direction", 16)?;
            if !matches!(dir, "up" | "down") {
                return Err("Use up or down");
            }
            dir.to_owned()
        }
        _ => return Err("Unknown tool"),
    };

    Ok(json!({"tool":name,"value":value}))
}

#[cfg(unix)]
fn path() -> Option<PathBuf> {
    let home = std::env::var_os("HOME").filter(|v| !v.is_empty())?;
    let mut p = PathBuf::from(home);
    p.push("Library/Application Support/Blueski/agent.sock");
    Some(p)
}
#[cfg(unix)]
fn connect() -> io::Result<Stream> {
    path()
        .ok_or_else(|| io::Error::other("HOME unset"))
        .and_then(UnixStream::connect)
}
#[cfg(windows)]
fn connect() -> io::Result<Stream> {
    pipe::Pipe::connect()
}
#[cfg(unix)]
fn cancel(s: &Stream) {
    let _ = s.shutdown(Shutdown::Both);
}
#[cfg(windows)]
fn cancel(s: &Stream) {
    s.cancel();
}
fn response(id: &Value, result: Value) -> Value {
    json!({"jsonrpc":"2.0","id":id,"result":result})
}
fn error(id: &Value, code: i32, message: &str) -> Value {
    json!({"jsonrpc":"2.0","id":id,"error":{"code":code,"message":message}})
}
fn content(text: &str, bad: bool) -> Value {
    json!({"content":[{"type":"text","text":text}],"isError":bad})
}
fn emit(v: Value) {
    let mut out = io::stdout().lock();
    let _ = writeln!(out, "{v}");
    let _ = out.flush();
}
fn forward(mut s: Stream, request: Value) -> io::Result<Value> {
    s.set_read_timeout(Some(Duration::from_secs(52)))?;
    s.set_write_timeout(Some(Duration::from_secs(2)))?;
    writeln!(s, "{request}")?;
    let mut buf = String::new();
    BufReader::new(s.take(6 * 1024 * 1024)).read_line(&mut buf)?;
    let data: Value = serde_json::from_str(&buf)?;
    if let Some(image) = data["image"].as_str() {
        return Ok(
            json!({"content":[{"type":"image","data":image,"mimeType":"image/jpeg"}],"isError":false}),
        );
    }
    Ok(content(
        data["text"].as_str().unwrap_or("Missing result"),
        !data["ok"].as_bool().unwrap_or(false),
    ))
}
type Active = Arc<Mutex<Option<(Value, Stream)>>>;
fn process(msg: Value, client: &mut String, active: &Active) {
    let id = &msg["id"];
    let method = msg["method"].as_str().unwrap_or("");
    let p = &msg["params"];
    if method == "notifications/cancelled" {
        let lock = active.lock().unwrap();
        if let Some((request, s)) = &*lock {
            if *request == p["requestId"] {
                cancel(s);
            }
        }
        return;
    }
    if id.is_null() {
        return;
    }
    if msg["jsonrpc"] != "2.0" {
        emit(error(id, -32600, "Invalid request"));
        return;
    }
    let meta = &p["_meta"];
    if let Some(v) = meta["io.modelcontextprotocol/protocolVersion"].as_str() {
        if !VERSIONS.contains(&v) {
            let mut e = error(id, -32022, "Unsupported protocol version");
            e["error"]["data"] = json!({"supported":VERSIONS,"requested":v});
            emit(e);
            return;
        }
    }
    let info = json!({"name":"blueski","version":env!("CARGO_PKG_VERSION")});
    let caps = json!({"tools":{}});
    let r = match method {
        "initialize" => {
            *client = p["clientInfo"]["name"].as_str().unwrap_or("MCP").to_owned();
            let v = p["protocolVersion"]
                .as_str()
                .filter(|v| VERSIONS[1..].contains(v))
                .unwrap_or(VERSIONS[1]);
            json!({"protocolVersion":v,"serverInfo":info,"capabilities":caps})
        }
        "server/discover" => {
            json!({"resultType":"complete","supportedVersions":VERSIONS,"serverInfo":info,"capabilities":caps})
        }
        "ping" => json!({}),
        "tools/list" => json!({"tools":tools()}),
        "tools/call" => {
            let mut request = match validate(p) {
                Ok(v) => v,
                Err(e) => {
                    emit(error(id, -32602, e));
                    return;
                }
            };
            let c = meta["io.modelcontextprotocol/clientInfo"]["name"]
                .as_str()
                .unwrap_or(client);
            request["client"] = json!(c
                .chars()
                .filter(|x| x.is_ascii_alphanumeric() || " .-_".contains(*x))
                .take(48)
                .collect::<String>());
            let stream = connect();
            if request["tool"] == "blueski_status" {
                content(
                    if stream.is_ok() {
                        "Blueski is running. Desktop requests require approval in the app."
                    } else {
                        "Open Blueski and enable 'Allow agent requests via MCP' in Settings → Privacy."
                    },
                    stream.is_err(),
                )
            } else if let Ok(stream) = stream {
                let mut lock = active.lock().unwrap();
                if lock.is_some() {
                    content("A request is already in progress.", true)
                } else {
                    let Ok(handle) = stream.try_clone() else {
                        emit(error(id, -32603, "Local transport failed"));
                        return;
                    };
                    *lock = Some((id.clone(), handle));
                    drop(lock);
                    let id = id.clone();
                    let state = active.clone();
                    let modern = meta["io.modelcontextprotocol/protocolVersion"] == "2026-07-28";
                    std::thread::spawn(move || {
                        let mut reply = forward(stream, request).unwrap_or_else(|_| {
                            content("Cancelled, disconnected or timed out.", true)
                        });
                        if modern {
                            reply["resultType"] = json!("complete");
                        }
                        *state.lock().unwrap() = None;
                        emit(response(&id, reply));
                    });
                    return;
                }
            } else {
                content(
                    "Open Blueski and enable 'Allow agent requests via MCP' in Settings → Privacy.",
                    true,
                )
            }
        }
        _ => {
            emit(error(id, -32601, "Method not found"));
            return;
        }
    };
    let mut result = r;
    if meta["io.modelcontextprotocol/protocolVersion"] == "2026-07-28"
        && matches!(method, "tools/list" | "tools/call")
    {
        result["resultType"] = json!("complete")
    }
    emit(response(id, result))
}
fn main() {
    let active: Active = Arc::new(Mutex::new(None));
    let mut client = "MCP".to_string();
    let mut input = io::stdin().lock();
    loop {
        let mut line = Vec::new();
        if !matches!(input.by_ref().take(LIMIT as u64+1).read_until(b'\n',&mut line),Ok(n) if n>0) {
            break;
        }
        if line.len() > LIMIT {
            emit(error(&Value::Null, -32600, "Request too large"));
            break;
        }
        match serde_json::from_slice(&line) {
            Ok(v) => process(v, &mut client, &active),
            Err(_) => emit(error(&Value::Null, -32700, "Invalid JSON")),
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn names() {
        let list = tools();
        assert_eq!(list.len(), 15);
        for t in list {
            assert!(t["name"].as_str().unwrap().starts_with("blueski_"));
        }
    }
    #[test]
    fn invalid() {
        for p in [
            json!({"name":"blueski_point","arguments":{"x":1001,"y":2}}),
            json!({"name":"blueski_point","arguments":{"x":0,"y":1,"click":true}}),
            json!({"name":"blueski_drag","arguments":{"x1":1001,"y1":0,"x2":500,"y2":500}}),
            json!({"name":"blueski_drag","arguments":{"x1":100,"y1":100,"x2":500,"y2":500,"modifiers":["meta"]}}),
            json!({"name":"blueski_drag","arguments":{"x1":100,"y1":100,"x2":500,"y2":500,"modifiers":["shift","alt","cmd"]}}),
            json!({"name":"blueski_wait_for_change","arguments":{"seconds":60}}),
            json!({"name":"shell"}),
            json!({"name":"blueski_open","arguments":{"app":"/tmp/x"}}),
            json!({"name":"blueski_type","arguments":{"text":"a\nb"}}),
            json!({"name":"blueski_type","arguments":{"text":"hello\u{202E}world"}}),
            json!({"name":"blueski_type","arguments":{"text":"line1\u{2028}line2"}}),
            json!({"name":"blueski_scroll","arguments":{"direction":"left"}}),
            json!({"name":"blueski_controls","arguments":{"extra":0}}),
            json!({"name":"blueski_page","arguments":{"extra":1}}),
            json!({"name":"blueski_click_xy","arguments":{"x":1200,"y":500}}),
            json!({"name":"blueski_click_xy","arguments":{"x":-1,"y":10}}),
            json!({"name":"blueski_click_xy","arguments":{"x":10,"y":10,"button":"middle"}}),
            json!({"name":"blueski_click_xy","arguments":{"x":10,"y":10,"clicks":3}}),
            json!({"name":"blueski_visit","arguments":{"url":"http://example.com"}}),
            json!({"name":"blueski_visit","arguments":{"url":"file:///etc/passwd"}}),
        ] {
            assert!(validate(&p).is_err(), "expected err for {p}");
        }
    }
    #[test]
    fn literals_and_new_tools() {
        let m = json!({"name":"blueski_type","arguments":{"text":"Hi then click X 👋"}});
        assert_eq!(validate(&m).unwrap()["value"], "Hi then click X 👋");
        let xy = json!({"name":"blueski_click_xy","arguments":{"x":820,"y":65,"button":"left","clicks":2}});
        assert_eq!(validate(&xy).unwrap()["value"], "820,65,left,2");
        let xy_default = json!({"name":"blueski_click_xy","arguments":{"x":500,"y":500}});
        assert_eq!(validate(&xy_default).unwrap()["value"], "500,500,left,1");
        let visit = json!({"name":"blueski_visit","arguments":{"url":"https://www.reddit.com/chat/","browser":"Google Chrome"}});
        assert_eq!(
            validate(&visit).unwrap()["value"],
            "Google Chrome|https://www.reddit.com/chat/"
        );
        let page = json!({"name":"blueski_page","arguments":{}});
        assert_eq!(validate(&page).unwrap()["value"], "");
        let drag = json!({"name":"blueski_drag","arguments":{"x1":350,"y1":300,"x2":550,"y2":500,"modifiers":["shift"]}});
        assert_eq!(validate(&drag).unwrap()["value"], "350,300->550,500|shift");
        let drag_plain =
            json!({"name":"blueski_drag","arguments":{"x1":100,"y1":200,"x2":400,"y2":500}});
        assert_eq!(validate(&drag_plain).unwrap()["value"], "100,200->400,500");
    }
}
