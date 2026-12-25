//! An optional second model that only answers "where is it?". Used when a named control isn't in the window's own list.
use crate::core::keys::Point;
use crate::win::secrets;
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::time::Duration;
use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message};
use url::Url;

fn loopback(u: &Url) -> bool {
    matches!(u.host_str(), Some("127.0.0.1" | "localhost" | "[::1]" | "::1"))
}

/// This PC, or an encrypted address. No sign-in details, query or fragment.
pub fn address(raw: &str) -> Option<Url> {
    let u = Url::parse(raw.trim()).ok()?;
    let plain_ok = loopback(&u) || std::env::var("BLUESKI_POINTER_ALLOW_CLEARTEXT").is_ok_and(|v| v == "1");
    let scheme = match u.scheme() { "https" | "wss" => true, "http" | "ws" => plain_ok, _ => false };
    (scheme && u.host_str().is_some_and(|h| !h.is_empty()) && u.username().is_empty() && u.password().is_none() && u.query().is_none() && u.fragment().is_none()).then_some(u)
}

/// The key belongs to one address, so changing the address never sends it somewhere new.
pub fn account(u: &Url) -> String {
    format!("Pointer {}", u.origin().ascii_serialization())
}
fn key(u: &Url) -> String {
    if matches!(u.scheme(), "http" | "ws") && !loopback(u) { return String::new(); }
    let from_env = || {
        let e = address(&std::env::var("BLUESKI_POINTER_URL").ok()?)?;
        (account(&e) == account(u)).then(|| std::env::var("BLUESKI_POINTER_KEY").ok())?
    };
    secrets::load(&account(u)).or_else(from_env).unwrap_or_default()
}

/// Reads `{"x":420,"y":610}` as thousandths, fractions, or pixels of the picture.
pub fn point(text: &str, w: u32, h: u32) -> Option<Point> {
    let v: Value = serde_json::from_str(text.trim()).ok().or_else(|| serde_json::from_str(&text[text.find('{')?..=text.rfind('}')?]).ok())?;
    let n = |v: &Value| v.as_f64().or_else(|| v.as_str()?.trim().parse().ok()).filter(|n: &f64| n.is_finite() && *n >= 0.0);
    let (x, y) = (n(&v["x"]).or_else(|| n(&v["point"][0]))?, n(&v["y"]).or_else(|| n(&v["point"][1]))?);
    let thousandths = v["normalized"].as_bool().unwrap_or(x <= 1000.0 && y <= 1000.0);
    let (x, y) = if x <= 1.0 && y <= 1.0 { (x * 1000.0, y * 1000.0) }
        else if thousandths { (x, y) }
        else { (x / w.max(1) as f64 * 1000.0, y / h.max(1) as f64 * 1000.0) };
    Point::new(x.round() as i32, y.round() as i32)
}

pub async fn locate(at: &str, model: &str, what: &str, jpeg: &[u8], size: (u32, u32)) -> Result<Point, String> {
    let u = address(at).ok_or("The pointer address must be on this PC, or start with https:// or wss://.")?;
    let image = crate::voice::encode(jpeg);
    let (w, h) = size;
    let body = json!({"instruction":what,"image_base64":image,"width":w,"height":h});
    let lost = |_| "The pointer helper didn’t answer.".to_owned();
    let auth = key(&u);
    let text = if matches!(u.scheme(), "ws" | "wss") {
        let mut req = u.as_str().into_client_request().map_err(|e| lost(e.to_string()))?;
        if !auth.is_empty() { req.headers_mut().insert("authorization", format!("Bearer {auth}").parse().map_err(|_| "That key isn’t valid.")?); }
        let run = async {
            let (mut ws, _) = tokio_tungstenite::connect_async(req).await.map_err(|e| lost(e.to_string()))?;
            ws.send(Message::text(body.to_string())).await.map_err(|e| lost(e.to_string()))?;
            while let Some(Ok(m)) = ws.next().await {
                if let Ok(t) = m.to_text() { if t.contains('{') { return Ok(t.to_owned()); } }
            }
            Err(lost(String::new()))
        };
        tokio::time::timeout(Duration::from_secs(12), run).await.map_err(|e| lost(e.to_string()))??
    } else {
        let chat = u.path().contains("/v1") || !model.is_empty();
        let base = u.as_str().trim_end_matches('/');
        let (to, body) = if chat {
            let to = if base.ends_with("/chat/completions") { base.to_owned() } else { format!("{base}{}", if u.path().contains("/v1") { "/chat/completions" } else { "/v1/chat/completions" }) };
            (to, json!({"model": if model.is_empty() { "qwen3-vl:2b-instruct" } else { model }, "temperature":0, "messages":[
                {"role":"system","content":"Return ONLY a JSON object {\"x\":int,\"y\":int} in 0..1000 normalized coordinates pointing to the center of the requested UI element."},
                {"role":"user","content":[{"type":"text","text":what},{"type":"image_url","image_url":{"url":format!("data:image/jpeg;base64,{image}")}}]}]}))
        } else { (base.to_owned(), body) };
        let client = reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()).timeout(Duration::from_secs(12)).build().map_err(|e| e.to_string())?;
        let mut req = client.post(to).json(&body);
        if !auth.is_empty() { req = req.bearer_auth(auth); }
        let r = req.send().await.map_err(|e| lost(e.to_string()))?;
        if !r.status().is_success() { return Err(format!("The pointer helper returned an error ({}).", r.status().as_u16())); }
        let raw: Value = r.json().await.map_err(|e| lost(e.to_string()))?;
        if chat { raw["choices"][0]["message"]["content"].as_str().unwrap_or("").to_owned() } else { raw.to_string() }
    };
    point(&text, w, h).ok_or_else(|| "The pointer helper couldn’t find that.".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn addresses() {
        for ok in ["http://127.0.0.1:11434/v1", "ws://localhost:9/point", "https://x.example/p", "wss://x.example"] { assert!(address(ok).is_some(), "{ok}"); }
        for bad in ["", "http://x.example", "ws://10.0.0.2", "https://a:b@x.example", "https://x.example/?k=1", "file:///c:/x", "http://127.0.0.1.evil.com"] { assert!(address(bad).is_none(), "{bad}"); }
    }

    #[test]
    fn answers() {
        let p = |t: &str| point(t, 2000, 1000).map(|p| (p.x, p.y));
        assert_eq!(p(r#"{"x":420,"y":610}"#), Some((420, 610)));
        assert_eq!(p(r#"Here: {"x":"0.5","y":0.25}"#), Some((500, 250)));
        assert_eq!(p(r#"{"point":[1500,500]}"#), Some((750, 500)));
        for bad in ["", "}{", r#"{"x":5}"#, r#"{"x":-1,"y":3}"#, r#"{"x":9000,"y":3}"#] { assert_eq!(p(bad), None, "{bad}"); }
    }

    #[tokio::test]
    async fn asks_over_both_kinds_of_connection() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let at = l.local_addr().unwrap();
        tokio::spawn(async move {
            let (mut s, _) = l.accept().await.unwrap();
            let mut buf = vec![0; 65536];
            let n = s.read(&mut buf).await.unwrap();
            assert!(String::from_utf8_lossy(&buf[..n]).starts_with("POST /v1/chat/completions"));
            let body = r#"{"choices":[{"message":{"content":"{\"x\":10,\"y\":20}"}}]}"#;
            s.write_all(format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
            let (s, _) = l.accept().await.unwrap();
            let mut ws = tokio_tungstenite::accept_async(s).await.unwrap();
            assert!(ws.next().await.unwrap().unwrap().to_text().unwrap().contains("the bell"));
            ws.send(Message::text(r#"{"x":0.5,"y":0.5}"#)).await.unwrap();
        });
        assert_eq!(locate(&format!("http://{at}/v1"), "", "the bell", b"x", (10, 10)).await, Ok(Point { x: 10, y: 20 }));
        assert_eq!(locate(&format!("ws://{at}"), "", "the bell", b"x", (10, 10)).await, Ok(Point { x: 500, y: 500 }));
    }
}
