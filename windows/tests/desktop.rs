//! Drives a real window. These move the mouse for a few seconds, so they only run when asked:
//! `cargo test --test desktop -- --ignored --test-threads=1`
use blueski::core::command::{self, Command, Ctx};
use blueski::core::safety::Mode;
use blueski::session::{Halt, Marks, Mic, Session, State, Ui, Why};
use blueski::settings::Settings;
use blueski::win::{self, uia, window};
use std::io::{BufRead, BufReader, Write};
use std::process::{Child, Command as Proc, Stdio};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;
use tokio_util::sync::CancellationToken;

/// Answers approvals the way the test asks, and keeps what was drawn.
#[derive(Default)]
struct Recorder {
    session: OnceLock<Arc<Session>>,
    say_yes: Mutex<bool>,
    asked: Mutex<Vec<String>>,
    marks: Mutex<Vec<Marks>>,
}
struct Hand(Arc<Recorder>);
impl Ui for Hand {
    fn state(&self, s: &State) {
        let Some(a) = s.approval.clone() else { return };
        let mut asked = self.0.asked.lock().unwrap();
        if asked.len() as u64 >= a.id {
            return;
        }
        asked.push(format!("{} | {} | image {}", a.title, a.detail, a.image.is_some()));
        let (me, yes) = (self.0.clone(), *self.0.say_yes.lock().unwrap());
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(150));
            me.session.get().unwrap().answer_approval(a.id, yes);
        });
    }
    fn marks(&self, m: Option<Marks>) {
        self.0.marks.lock().unwrap().extend(m);
    }
    fn speak(&self, _: &str) {}
    fn mic(&self, _: Mic) {}
    fn step_aside(&self, _: bool) {}
    fn unseen(&self, _: bool) {}
    fn live_audio(&self, _: &str) {}
    fn live_flush(&self) {}
    fn live_end(&self) {}
    fn companion(&self, _: Option<blueski::session::Companion>) {}
    fn cue(&self, _: &str) {}
    fn send(&self, _: &str, _: serde_json::Value) {}
}

struct Form {
    child: Child,
    hwnd: isize,
}
impl Drop for Form {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
const SCRIPT: &str = r#"
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type 'using System.Runtime.InteropServices; public class D { [DllImport("user32.dll")] public static extern bool SetProcessDPIAware(); }'
[void][D]::SetProcessDPIAware()
$f = New-Object Windows.Forms.Form -Property @{ Text='TITLE'; Width=640; Height=460; StartPosition='CenterScreen'; Font=(New-Object Drawing.Font 'Segoe UI', 12) }
$script:n = 0
function Add($t, $x, $y, $w, $props) { $c = New-Object "Windows.Forms.$t" -Property (@{ Left=$x; Top=$y; Width=$w; Height=36 } + $props); $f.Controls.Add($c); $c }
$name = Add TextBox 30 30 320 @{ AccessibleName='Full name' }
$pw = Add TextBox 30 90 320 @{ AccessibleName='Password'; UseSystemPasswordChar=$true; Text='hunter2secret' }
$count = Add Label 30 150 400 @{ Text='Presses 0' }
$press = Add Button 30 200 160 @{ Text='Press me' }
$press.Add_Click({ $script:n++; $count.Text = "Presses $script:n" })
$del = Add Button 220 200 160 @{ Text='Delete' }
$del.Add_Click({ $script:n += 100; $count.Text = "Presses $script:n" })
$note = Add Label 30 260 560 @{ Text='Total due: 42 pounds' }
$key = Add Label 30 310 580 @{ Text='sk-proj-abcdefgh12345678' }
$f.Add_Shown({ $f.Activate(); [Console]::Out.WriteLine([int64]$f.Handle); [Console]::Out.Flush() })
[void]$f.ShowDialog()
"#;

fn form(title: &str) -> Form {
    let mut child = Proc::new("powershell.exe").args(["-NoProfile", "-STA", "-Command", "-"]).stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
    // One line, because PowerShell runs piped input statement by statement.
    let encoded: Vec<u8> = SCRIPT.replace("TITLE", title).encode_utf16().flat_map(u16::to_le_bytes).collect();
    let line = format!("Invoke-Expression ([Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('{}')))\n", blueski::voice::encode(&encoded));
    child.stdin.take().unwrap().write_all(line.as_bytes()).unwrap();
    let mut out = String::new();
    BufReader::new(child.stdout.take().unwrap()).read_line(&mut out).unwrap();
    let hwnd = out.trim().parse().unwrap_or_else(|_| panic!("no window handle: {out:?}"));
    std::thread::sleep(Duration::from_millis(500));
    assert!(window::focus(hwnd), "the test window could not come forward");
    Form { child, hwnd }
}

fn rig(form: &Form) -> (Arc<Session>, Arc<Recorder>) {
    win::dpi_aware();
    let r = Arc::new(Recorder::default());
    let s = Session::new(Box::new(Hand(r.clone())), Settings::default());
    let _ = r.session.set(s.clone());
    s.set_target(window::describe(form.hwnd));
    (s, r)
}

async fn act(s: &Arc<Session>, c: Command) -> Result<String, Halt> {
    let cancel = CancellationToken::new();
    s.exclusively(&cancel, async { s.act(c, &Why { request: "", seen: None, cancel: &cancel, approved: false }).await }).await?
}
fn press(l: &str) -> Command {
    Command::Press(l.into())
}
fn typed(t: &str) -> Command {
    Command::Type(t.into())
}
fn field(hwnd: isize, label: &str) -> String {
    uia::scan(hwnd).unwrap().controls.iter().find(|c| c.label == label).and_then(|c| c.text()).unwrap_or_default()
}
async fn presses(s: &Arc<Session>) -> String {
    tokio::time::sleep(Duration::from_millis(150)).await;
    let seen = s.observe(&CancellationToken::new()).await.unwrap();
    // Text recognition reads a lone zero as the letter O.
    seen.lines.iter().find(|(t, _)| t.starts_with("Presses")).map(|l| l.0.replace("O", "0")).unwrap_or_default()
}

#[tokio::test(flavor = "multi_thread")]
#[ignore]
async fn sees_and_acts_on_a_real_window() {
    win::dpi_aware();
    let f = form("Blueski test one");
    let (s, r) = rig(&f);
    let cancel = CancellationToken::new();

    let seen = s.observe(&cancel).await.unwrap();
    let labels: Vec<&str> = seen.controls.iter().map(|c| c.label.as_str()).collect();
    println!("controls {labels:?}\ntext {:?}", seen.lines.iter().map(|l| &l.0).collect::<Vec<_>>());
    assert!(labels.contains(&"Full name") && labels.contains(&"Press me") && labels.contains(&"Delete"));
    assert!(!labels.contains(&"Password"), "password fields are never offered");
    assert!(seen.secure);
    assert!(seen.lines.iter().any(|l| l.0.contains("42")), "text is read");
    assert!(!seen.lines.iter().any(|l| l.0.contains("abcdefgh")), "secrets are not");
    if let Some(d) = std::env::var_os("BLUESKI_TEST_OUT") {
        std::fs::write(std::path::Path::new(&d).join("seen.jpg"), seen.jpeg.as_ref().unwrap()).unwrap();
    }

    act(&s, press("Full name")).await.unwrap();
    act(&s, typed("Zoë & 日本 👋 ok")).await.unwrap();
    assert_eq!(field(f.hwnd, "Full name"), "Zoë & 日本 👋 ok");

    act(&s, press("Press me")).await.unwrap();
    assert_eq!(presses(&s).await, "Presses 1");

    // Deleting asks first. No means nothing happens; yes means it does.
    assert!(matches!(act(&s, press("Delete")).await, Err(Halt::Refused(_))));
    assert_eq!(presses(&s).await, "Presses 1");
    *r.say_yes.lock().unwrap() = true;
    act(&s, press("Delete")).await.unwrap();
    assert_eq!(presses(&s).await, "Presses 101");
    let asked = r.asked.lock().unwrap().clone();
    assert_eq!(asked.len(), 2, "{asked:?}");
    assert!(asked[0].contains("Delete") && asked[0].ends_with("image true"), "{asked:?}");

    // The password field: neither clicking nor typing.
    let p = uia::scan(f.hwnd).unwrap().secure[0];
    let at = blueski::core::keys::Point::from_screen(p.center().0, p.center().1, &window::rect(f.hwnd).unwrap());
    assert!(matches!(act(&s, Command::ClickAt(command::Click::Left, Some(at))).await, Err(Halt::Refused(m)) if m.contains("password")));
    let tab = command::parse("press tab", &Ctx::default());
    act(&s, press("Full name")).await.unwrap();
    act(&s, tab).await.unwrap();
    assert!(matches!(act(&s, typed("oops")).await, Err(Halt::Refused(m)) if m.contains("password")));
    assert!(s.observe(&cancel).await.unwrap().jpeg.is_none(), "no picture while a password field has focus");
    s.stop("");
}

#[tokio::test(flavor = "multi_thread")]
#[ignore]
async fn modes_and_missing_windows() {
    win::dpi_aware();
    let f = form("Blueski test two");
    let (s, r) = rig(&f);
    for mode in [Mode::Guide, Mode::DryRun] {
        s.update(|x| x.mode = mode);
        let out = act(&s, press("Press me")).await;
        assert!(if mode == Mode::Guide { out.is_err() } else { out.unwrap().starts_with("Preview only") });
        let _ = act(&s, typed("nope")).await;
    }
    assert_eq!(presses(&s).await, "Presses 0");
    assert_eq!(field(f.hwnd, "Full name"), "");

    // Background mode presses and types without moving the pointer.
    s.update(|x| x.mode = Mode::Background);
    let before = win::input::cursor();
    act(&s, press("Press me")).await.unwrap();
    s.observe(&CancellationToken::new()).await.unwrap();
    act(&s, typed("quiet")).await.unwrap();
    assert_eq!(win::input::cursor(), before);
    assert_eq!(presses(&s).await, "Presses 1");
    assert_eq!(field(f.hwnd, "Full name"), "quiet");
    assert!(matches!(act(&s, command::parse("press ctrl+a", &Ctx::default())).await, Err(Halt::Refused(_))));
    s.update(|x| x.mode = Mode::Drive);

    // Numbers on screen, then a number.
    act(&s, Command::Show).await.unwrap();
    assert!(r.marks.lock().unwrap().iter().any(|m| m.items.iter().filter(|i| i.kind == "badge").count() >= 3));

    act(&s, Command::Window(command::WindowOp::Left)).await.unwrap();
    tokio::time::sleep(Duration::from_millis(300)).await;
    let (w, m) = (window::rect(f.hwnd).unwrap(), window::monitor(f.hwnd).work);
    assert!((w.x - m.x).abs() <= 1 && (w.w - m.w / 2).abs() <= 2 && (w.h - m.h).abs() <= 2, "{w:?} in {m:?}");

    // A different window in front is never typed into, and a closed one is refused.
    let other = form("Blueski test three");
    let t = window::describe(f.hwnd);
    s.set_target(t);
    assert!(matches!(act(&s, typed("wrong window")).await, Err(Halt::Refused(m)) if m.contains("different window")));
    assert_eq!(field(other.hwnd, "Full name"), "");
    let gone = f.hwnd;
    drop(f);
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(!window::exists(gone));
    assert!(act(&s, typed("nobody")).await.is_err());
    assert_eq!(field(other.hwnd, "Full name"), "");
    s.stop("");
}

#[tokio::test(flavor = "multi_thread")]
#[ignore]
async fn mcp_from_end_to_end() {
    win::dpi_aware();
    let engine = std::env::var("BLUESKI_MCP").expect("BLUESKI_MCP: path to blueski-mcp.exe");
    let f = form("Blueski test four");
    let (s, r) = rig(&f);
    let mut mcp = Proc::new(engine).stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
    let mut tx = mcp.stdin.take().unwrap();
    let mut rx = BufReader::new(mcp.stdout.take().unwrap());
    let mut id = 0;
    let mut send = move |tool: &str, args: serde_json::Value| {
        id += 1;
        writeln!(tx, "{}", serde_json::json!({"jsonrpc":"2.0","id":id,"method":"tools/call","params":{"name":tool,"arguments":args,"_meta":{"io.modelcontextprotocol/clientInfo":{"name":"Test Client"}}}})).unwrap();
        tx.flush().unwrap();
        id
    };
    let mut read = || {
        let mut l = String::new();
        rx.read_line(&mut l).unwrap();
        serde_json::from_str::<serde_json::Value>(&l).unwrap()["result"].clone()
    };
    send("blueski_status", serde_json::json!({}));
    assert_eq!(read()["isError"], true, "nothing is listening yet");

    let cancel = CancellationToken::new();
    let server = tokio::spawn(blueski::bridge::listen(s.clone(), cancel.clone()));
    tokio::time::sleep(Duration::from_millis(200)).await;
    send("blueski_status", serde_json::json!({}));
    assert_eq!(read()["isError"], false);

    send("blueski_click", serde_json::json!({"label":"Press me"}));
    let no = read();
    assert!(no["isError"] == true && no.to_string().contains("declined"), "{no}");
    assert_eq!(presses(&s).await, "Presses 0");

    *r.say_yes.lock().unwrap() = true;
    send("blueski_click", serde_json::json!({"label":"Press me"}));
    let yes = read();
    assert_eq!(yes["isError"], false, "{yes}");
    assert_eq!(presses(&s).await, "Presses 1");
    send("blueski_controls", serde_json::json!({}));
    let c = read().to_string();
    assert!(c.contains("Press me @(") && !c.contains("Password"), "{c}");
    send("blueski_snapshot", serde_json::json!({}));
    assert_eq!(read()["content"][0]["mimeType"], "image/jpeg");
    send("blueski_key", serde_json::json!({"shortcut":"alt+f4"}));
    assert_eq!(read()["isError"], true, "blocked without asking");
    let asked = r.asked.lock().unwrap().clone();
    assert_eq!(asked.len(), 4, "{asked:?}");
    assert!(asked[0].contains("Test Client"), "{asked:?}");
    cancel.cancel();
    server.await.unwrap().unwrap();
    let _ = mcp.kill();
    let _ = mcp.wait();
    s.stop("");
}
