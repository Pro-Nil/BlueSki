//! Lets other AI apps ask Blueski for help over MCP. Every request needs the user's approval.
use crate::core::command::{Click, Command, Ink};
use crate::core::keys::{parse_drag, Point, Shortcut};
use crate::core::redact::sanitize;
use crate::core::safety::{self, Verdict};
use crate::core::visit::{browser_name, validate_https, Visit};
use crate::session::{Approval, Halt, Session, Why};
use crate::win::window;
use serde::Deserialize;
use serde_json::json;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::windows::named_pipe::{NamedPipeServer, ServerOptions};
use tokio_util::sync::CancellationToken;

#[derive(Debug, Clone, Deserialize)]
pub struct Request {
    pub client: String,
    pub tool: String,
    #[serde(default)]
    pub value: String,
}

/// Must match `name` in `engine/src/pipe.rs`.
pub fn pipe_name() -> String {
    use windows::Win32::System::WindowsProgramming::GetUserNameW;
    let mut buf = [0u16; 257];
    let mut len = buf.len() as u32;
    let _ = unsafe { GetUserNameW(Some(windows::core::PWSTR(buf.as_mut_ptr())), &mut len) };
    let user = String::from_utf16_lossy(&buf[..len.saturating_sub(1) as usize]).to_lowercase();
    let safe: String = user.chars().map(|c| if c.is_alphanumeric() { c } else { '_' }).collect();
    format!(r"\\.\pipe\blueski-agent-{safe}")
}

#[derive(Debug, Clone, PartialEq)]
pub enum Job {
    Page,
    Controls,
    ReadText,
    Snapshot,
    WaitForChange,
    Run(Command),
}

impl Request {
    /// What the request would do, in plain words, with the job itself. `None` refuses it.
    pub fn understand(&self) -> Option<(String, Job)> {
        let hidden = |c: char| c.is_control() || matches!(c, '\u{2028}' | '\u{2029}' | '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}');
        if self.client.chars().count() > 48 || !self.client.chars().all(|c| c.is_ascii_alphanumeric() || " .-_".contains(c)) || self.value.chars().count() > 1200 || self.value.chars().any(hidden) {
            return None;
        }
        let v = self.value.as_str();
        let bare = |text: &str, job: Job| v.is_empty().then(|| (text.to_owned(), job));
        let run = |text: String, c: Command| Some((text, Job::Run(c)));
        match self.tool.as_str() {
            "blueski_page" => bare("See the active app’s name, window title and page address", Job::Page),
            "blueski_controls" => bare("See the names and positions of controls in this window", Job::Controls),
            "blueski_read" => bare("Read the text in this window", Job::ReadText),
            "blueski_snapshot" => bare("See a picture of this whole window", Job::Snapshot),
            "blueski_wait_for_change" => bare("Watch this window for up to two seconds and report only where it changed", Job::WaitForChange),
            "blueski_open" if !v.is_empty() && !v.contains(['/', '\\', ':']) => run(format!("Open the app “{v}”"), Command::Open(v.into())),
            "blueski_visit" => {
                let (browser, address) = match v.split_once('|') {
                    Some((b, u)) => (Some(browser_name(b)?), u),
                    None => (None, v),
                };
                let url = validate_https(address, true)?;
                run(format!("Open {url}{}", browser.map(|b| format!(" in {b}")).unwrap_or_default()), Command::Visit(Visit { browser, url }))
            }
            "blueski_click" if !v.is_empty() => run(format!("Click the control named “{v}”"), Command::Press(v.into())),
            "blueski_click_xy" => {
                let p: Vec<&str> = v.split(',').collect();
                let [x, y, button, clicks] = p[..] else { return None };
                let at = Point::new(x.parse().ok()?, y.parse().ok()?)?;
                let kind = match (button, clicks) { ("left", "1") => Click::Left, ("left", "2") => Click::Double, ("right", "1" | "2") => Click::Right, _ => return None };
                let verb = match kind { Click::Left => "Click", Click::Double => "Double-click", Click::Right => "Right-click" };
                run(format!("{verb} at {x},{y} in this window"), Command::ClickAt(kind, Some(at)))
            }
            "blueski_drag" => {
                let d = parse_drag(v)?;
                run(format!("Drag from {},{} to {},{} in this window", d.from.x, d.from.y, d.to.x, d.to.y), Command::Drag(d))
            }
            "blueski_type" if !v.is_empty() => run(format!("Type this into the focused field: {v}"), Command::Type(v.into())),
            "blueski_key" => {
                let k = Shortcut::parse(v)?;
                run(format!("Press {}", k.name()), Command::Key(k))
            }
            "blueski_point" => {
                let p = Point::parse(v)?;
                run(format!("Circle {},{} without clicking", p.x, p.y), Command::Ink(Ink::Circle { x: p.x, y: p.y, r: 38 }, None))
            }
            "blueski_scroll" => {
                let px = match v { "up" => -420, "down" => 420, _ => return None };
                run(format!("Scroll {v}"), Command::Scroll(px))
            }
            _ => None,
        }
    }
}

type Reply = Result<(String, Option<Vec<u8>>), String>;

impl Session {
    pub async fn agent_request(self: &Arc<Self>, r: Request, cancel: CancellationToken) -> Reply {
        let (what, job) = r.understand().ok_or("Blueski didn’t recognise that request.")?;
        let now = self.snapshot();
        if now.busy || now.live || now.listening || now.approval.is_some() {
            return Err("Blueski is busy. Try again in a moment.".into());
        }
        if let Job::Run(c) = &job {
            if crate::session::acts(c) && !now.mode.acts() {
                return Err("Blueski is in a look-only mode. The user can switch it to Drive.".into());
            }
        } else if now.private && job != Job::WaitForChange {
            return Err("Private Session is on, so window contents aren’t shared.".into());
        }
        if matches!(job, Job::Snapshot | Job::ReadText | Job::WaitForChange) && !now.vision {
            return Err("Vision is off in Blueski.".into());
        }
        self.note_foreground();
        let target = self.target().filter(|t| t.alive());
        // Blocked actions are refused before the user is asked. Risky ones say why.
        let risk = match &job {
            Job::Run(Command::Key(k)) => safety::shortcut(k),
            Job::Run(Command::Type(t)) if safety::is_dangerous_shell(t) => Verdict::Deny("Blocked a potentially destructive command.".into()),
            Job::Run(Command::Press(l)) if safety::is_risky_label(l) => Verdict::Confirm("This may be hard to undo".into()),
            Job::Run(Command::Open(a)) if safety::is_shell(a) => Verdict::Confirm("This app can run commands".into()),
            _ => Verdict::Allow,
        };
        let mut detail = target.as_ref().map(|t| format!("In {}. ", t.app)).unwrap_or_default();
        match risk {
            Verdict::Deny(d) => return Err(d),
            Verdict::Confirm(c) => detail += &format!("{c}. "),
            Verdict::Allow => {}
        }
        detail += &format!("Asked by an app calling itself “{}”.", if r.client.trim().is_empty() { "MCP" } else { &r.client });
        let ask = Approval { title: what, detail, agent: true, seconds: 45, ..Default::default() };
        if !self.approve(ask, &cancel).await {
            return Err("The user declined, or didn’t answer in time.".into());
        }
        let work = async {
            // The window the user approved for must still be the one in front.
            if let Some(t) = &target {
                if !t.alive() || self.target().is_none_or(|n| n.hwnd != t.hwnd) {
                    return Err(Halt::Failed("The window changed before the request could run.".into()));
                }
                let hwnd = t.hwnd;
                let _ = tokio::task::spawn_blocking(move || window::focus(hwnd)).await;
            }
            self.agent_job(job, &cancel).await
        };
        let out = self.exclusively(&cancel, work).await.and_then(|r| r).map_err(|h| h.text());
        match &out {
            Ok(_) => self.tell("Finished one approved request."),
            Err(e) => self.tell(e),
        }
        out
    }

    async fn agent_job(self: &Arc<Self>, job: Job, cancel: &CancellationToken) -> Result<(String, Option<Vec<u8>>), Halt> {
        let hidden = || Halt::Failed("That window can’t be pictured right now.".into());
        Ok(match job {
            Job::Page => {
                let s = self.observe(cancel).await?;
                (format!("App: {}\nTitle: {}\nURL: {}\nFocus: {}", s.obs.app, sanitize(&s.obs.title), if s.obs.url.is_empty() { "none".into() } else { sanitize(&s.obs.url) }, s.obs.focus), None)
            }
            Job::Controls => {
                let s = self.observe(cancel).await?;
                let lines: Vec<String> = s.obs.controls.iter().enumerate().map(|(i, (l, p))| format!("{} {} @({},{})", i + 1, sanitize(l), p.x, p.y)).collect();
                (format!("{}\n{}", s.obs.app, lines.join("\n")), None)
            }
            Job::ReadText => {
                let s = self.observe(cancel).await?;
                if s.jpeg.is_none() { return Err(hidden()); }
                (s.lines.iter().map(|(t, _)| sanitize(t)).collect::<Vec<_>>().join("\n").chars().take(16_000).collect(), None)
            }
            Job::Snapshot => {
                let s = self.observe(cancel).await?;
                ("Image".into(), Some(s.jpeg.clone().ok_or_else(hidden)?))
            }
            Job::WaitForChange => {
                let s = self.observe(cancel).await?;
                if s.grid.is_none() { return Err(hidden()); }
                let start = std::time::Instant::now();
                let c = self.after(Some(&s), true, cancel).await?;
                (format!("{} in {} ms", c.map_or("No visible change detected".into(), |c| c.summary()), start.elapsed().as_millis()), None)
            }
            Job::Run(c) => {
                let seen = if matches!(c, Command::Press(_) | Command::ClickAt(..) | Command::Type(_)) { self.observe(cancel).await.ok() } else { None };
                let acts = crate::session::acts(&c);
                let said = self.act(c, &Why { request: "", seen: seen.clone(), cancel, approved: true }).await?;
                let change = if acts && seen.is_some() { self.after(seen.as_deref(), false, cancel).await.ok().flatten() } else { None };
                (change.map_or(said.clone(), |c| format!("{said} · {}", c.summary())), None)
            }
        })
    }
}

/// Only this Windows account may connect, and never over the network.
fn server(name: &str, first: bool) -> std::io::Result<NamedPipeServer> {
    use windows::core::PCWSTR;
    use windows::Win32::Foundation::{LocalFree, HLOCAL};
    use windows::Win32::Security::Authorization::{ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1};
    use windows::Win32::Security::{PSECURITY_DESCRIPTOR, SECURITY_ATTRIBUTES};
    let mut sd = PSECURITY_DESCRIPTOR::default();
    // Protected list with one entry: full access for the owner, who is the current user.
    let text = crate::win::wide(&format!("D:P(A;;GA;;;{})", user_sid()?));
    unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(PCWSTR(text.as_ptr()), SDDL_REVISION_1, &mut sd, None)?;
        let mut attrs = SECURITY_ATTRIBUTES { nLength: size_of::<SECURITY_ATTRIBUTES>() as u32, lpSecurityDescriptor: sd.0, bInheritHandle: false.into() };
        let r = ServerOptions::new().first_pipe_instance(first).reject_remote_clients(true).create_with_security_attributes_raw(name, &mut attrs as *mut _ as *mut _);
        let _ = LocalFree(Some(HLOCAL(sd.0)));
        r
    }
}

fn user_sid() -> std::io::Result<String> {
    use windows::core::PWSTR;
    use windows::Win32::Foundation::{CloseHandle, LocalFree, HANDLE, HLOCAL};
    use windows::Win32::Security::Authorization::ConvertSidToStringSidW;
    use windows::Win32::Security::{GetTokenInformation, TokenUser, TOKEN_QUERY, TOKEN_USER};
    use windows::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};
    unsafe {
        let mut token = HANDLE::default();
        OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token)?;
        let mut buf = [0u64; 64];
        let mut n = 0;
        let r = GetTokenInformation(token, TokenUser, Some(buf.as_mut_ptr() as *mut _), size_of_val(&buf) as u32, &mut n);
        let _ = CloseHandle(token);
        r?;
        let mut s = PWSTR::null();
        ConvertSidToStringSidW((*(buf.as_ptr() as *const TOKEN_USER)).User.Sid, &mut s)?;
        let out = s.to_string().unwrap_or_default();
        let _ = LocalFree(Some(HLOCAL(s.0 as *mut _)));
        Ok(out)
    }
}

async fn serve(session: Arc<Session>, mut pipe: NamedPipeServer, cancel: CancellationToken) {
    let mut line = Vec::new();
    let read = async {
        let mut b = [0u8; 4096];
        while !line.contains(&b'\n') && line.len() <= 65_536 {
            match pipe.read(&mut b).await {
                Ok(n) if n > 0 => line.extend_from_slice(&b[..n]),
                _ => return false,
            }
        }
        line.len() <= 65_536
    };
    // A status check connects and leaves without sending anything.
    if !matches!(tokio::time::timeout(Duration::from_secs(2), read).await, Ok(true)) {
        return;
    }
    let reply = match serde_json::from_slice::<Request>(&line) {
        Err(_) => Err("Blueski didn’t recognise that request.".to_owned()),
        Ok(r) => {
            let token = cancel.child_token();
            let work = session.agent_request(r, token.clone());
            tokio::pin!(work);
            let mut b = [0u8; 1];
            tokio::select! {
                r = &mut work => r,
                // The other app gave up: withdraw the question and stop.
                _ = pipe.read(&mut b) => {
                    token.cancel();
                    let _ = work.await;
                    return;
                }
            }
        }
    };
    let v = match reply {
        Ok((text, image)) => json!({"ok":true,"text":text,"image":image.map(|i| crate::voice::encode(&i))}),
        Err(e) => json!({"ok":false,"text":e}),
    };
    let _ = pipe.write_all(format!("{v}\n").as_bytes()).await;
    let _ = pipe.flush().await;
    // Closing at once could discard the reply, so wait for the reader to finish.
    let _ = tokio::time::timeout(Duration::from_secs(2), pipe.read(&mut [0u8; 1])).await;
}

/// Runs until cancelled. Fails at once if another program already holds the name.
pub async fn listen(session: Arc<Session>, cancel: CancellationToken) -> std::io::Result<()> {
    let name = pipe_name();
    let mut next = server(&name, true)?;
    loop {
        tokio::select! {
            _ = cancel.cancelled() => return Ok(()),
            r = next.connect() => {
                let current = std::mem::replace(&mut next, server(&name, false)?);
                if r.is_ok() {
                    tokio::spawn(serve(session.clone(), current, cancel.clone()));
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn requests_are_described_or_refused() {
        let r = |t: &str, v: &str| Request { client: "Test".into(), tool: t.into(), value: v.into() }.understand();
        assert_eq!(r("blueski_click_xy", "820,65,left,2").unwrap().1, Job::Run(Command::ClickAt(Click::Double, Some(Point { x: 820, y: 65 }))));
        assert_eq!(r("blueski_visit", "Google Chrome|https://www.reddit.com/chat/").unwrap().0, "Open https://www.reddit.com/chat/ in Google Chrome");
        assert_eq!(r("blueski_drag", "350,300->550,500|shift").unwrap().0, "Drag from 350,300 to 550,500 in this window");
        assert_eq!(r("blueski_key", "primary+a").unwrap().0, "Press ctrl+a");
        for (t, v) in [("shell", "x"), ("blueski_page", "x"), ("blueski_open", "C:\\x.exe"), ("blueski_visit", "http://a.com"), ("blueski_type", ""),
            ("blueski_type", "a\nb"), ("blueski_type", "a\u{202E}b"), ("blueski_click_xy", "1,2,left"), ("blueski_click_xy", "1,2000,left,1"), ("blueski_scroll", "left")] {
            assert!(r(t, v).is_none(), "{t} {v:?}");
        }
        assert!(Request { client: "Bad<b>".into(), tool: "blueski_page".into(), value: String::new() }.understand().is_none());
    }
}
