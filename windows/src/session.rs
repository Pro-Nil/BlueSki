//! Runs commands and tasks. Everything that can act on the PC goes through `act`, so mode, safety,
//! confirmation, takeover and stop are decided in one place.
use crate::brain::{self, Brains};
use crate::core::command::{self, Click, Command, Ctx, Ink, Media, WindowOp, NOTCH};
use crate::core::frame;
use crate::core::keys::{Point, Rect, Shortcut};
use crate::core::memory::Memory;
use crate::core::notes::Notes;
use crate::core::plan::{Goal, Observation};
use crate::core::reflex::{self, Reflex, Reflexes};
use crate::core::routines::Routines;
use crate::core::speech;
use crate::core::verify::Trail;
use crate::core::redact::{contains_secret, is_injection, redact};
use crate::core::safety::{evaluate, Check, Mode, Verdict};
use crate::settings::{data_dir, Settings};
use crate::voice::stt::Stt;
use crate::win::uia::Control;
use crate::win::window::{self, Target};
use crate::win::{apps, capture, files, hook, input, ocr, uia};
use serde::Serialize;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::{Arc, Mutex, MutexGuard, RwLock};
use std::time::{Duration, Instant};
use tokio::sync::oneshot;
use tokio_util::sync::CancellationToken;

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct Mark {
    pub kind: &'static str,
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
    pub text: String,
}

/// Things drawn over the screen. Positions are pixels from the monitor's corner.
#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct Marks {
    pub monitor: Rect,
    pub items: Vec<Mark>,
    pub ttl: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mic {
    /// Start sending sound to `Session::ear_audio`.
    Open,
    Close,
}

/// The visible side of the app. Tests use a recorder instead.
pub trait Ui: Send + Sync {
    fn state(&self, s: &State);
    fn marks(&self, m: Option<Marks>);
    fn speak(&self, text: &str);
    fn mic(&self, m: Mic);
    /// Lets clicks pass through Blueski's own window while it acts underneath.
    fn step_aside(&self, on: bool);
    /// Leaves Blueski out of full-screen pictures.
    fn unseen(&self, on: bool);
    fn live_audio(&self, b64: &str);
    fn live_flush(&self);
    /// Closes the live microphone and speaker in the page.
    fn live_end(&self);
    /// Moves the halo that shows where Blueski is working. `None` hides it.
    fn companion(&self, c: Option<Companion>);
    /// A soft sound: start, end, done or error.
    fn cue(&self, name: &str);
    /// Anything else the page must know, by name.
    fn send(&self, name: &str, value: serde_json::Value);
}

/// Where the halo is, in pixels from the monitor's corner.
#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct Companion {
    pub monitor: Rect,
    pub x: i32,
    pub y: i32,
    pub mood: &'static str,
    pub label: String,
}

/// The camera view in the page.
#[derive(Debug, Clone, Serialize, Default, PartialEq)]
pub struct Camera {
    pub hint: String,
    /// Take a photo by itself after a short countdown.
    pub count: bool,
}

#[derive(Debug, Clone, Serialize, Default, PartialEq)]
pub struct Approval {
    pub title: String,
    pub detail: String,
    pub agent: bool,
    pub image: Option<String>,
    pub seconds: u64,
    pub id: u64,
}

#[derive(Debug, Clone, Serialize, Default, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct State {
    pub status: String,
    pub answer: String,
    pub attention: bool,
    pub busy: bool,
    pub thinking: bool,
    pub step: usize,
    pub note: String,
    pub listening: bool,
    pub transcribing: bool,
    pub heard: String,
    pub live: bool,
    pub live_ready: bool,
    pub said: String,
    pub app: String,
    pub host: String,
    pub approval: Option<Approval>,
    pub paused: bool,
    pub mode: Mode,
    pub unleashed: bool,
    pub private: bool,
    pub vision: bool,
    pub speak: bool,
    pub brain: String,
    pub download: Option<u32>,
    pub ask: bool,
    /// Empty, "executed", "verified" or "attention".
    pub badge: &'static str,
    pub camera: Option<Camera>,
    /// The microphone stays on between requests.
    pub hands_free: bool,
    /// A brain is set up.
    pub ready: bool,
    /// Names behind the numbers on screen, in order.
    pub controls: Vec<String>,
    pub task: Option<crate::live_task::Shown>,
    /// The window in front is one Blueski never looks at.
    pub excluded: bool,
    /// Goes up whenever there is something new to show in the pill.
    pub toast: u64,
}

/// One look at the target window.
pub struct Seen {
    pub target: Target,
    pub bounds: Rect,
    pub obs: Observation,
    pub controls: Vec<Control>,
    pub lines: Vec<(String, Rect)>,
    pub grid: Option<Vec<u8>>,
    pub jpeg: Option<Vec<u8>>,
    /// The whole picture at full size, already blacked out where needed.
    pub picture: Option<Arc<image::RgbImage>>,
    pub secure: bool,
    pub focus_secure: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Halt {
    Stopped,
    TakenOver,
    /// This step was not allowed or did not fit. The brain is told and may choose something else.
    Refused(String),
    Failed(String),
}

impl Halt {
    pub fn text(&self) -> String {
        match self {
            Self::Stopped => "Stopped.".into(),
            Self::TakenOver => "Paused because you took over.".into(),
            Self::Refused(s) | Self::Failed(s) => s.clone(),
        }
    }
}

pub type Act<T> = Result<T, Halt>;

#[derive(Debug, Clone, PartialEq)]
enum Undo {
    /// The window, and the middle of the field, if known.
    Typed(isize, Option<(i32, i32)>),
    Opened,
    Focused(isize),
}

#[derive(Default)]
struct Inner {
    target: Option<Target>,
    seen: Option<Arc<Seen>>,
    numbers: bool,
    last_scroll: Option<(i32, Instant)>,
    memory: Memory,
    paused: Option<Goal>,
    journal: Vec<Undo>,
    /// The task before this one, for "rewind that".
    before: Vec<Undo>,
    trail: Trail,
    draft: Option<Arc<tokio::sync::Mutex<Option<crate::goal::Draft>>>>,
    check: Option<CancellationToken>,
    typed: Vec<String>,
    acted_at: Option<Instant>,
    halo: Option<Companion>,
    cancel: Option<CancellationToken>,
    approval: Option<oneshot::Sender<bool>>,
    approvals: u64,
}

pub struct Session {
    pub ui: Box<dyn Ui>,
    pub settings: RwLock<Settings>,
    pub brains: Brains,
    pub stt: Arc<Stt>,
    pub live: crate::live_host::Slot,
    pub notes: Notes,
    pub routines: Routines,
    pub reflexes: Reflexes,
    pub sounds: crate::sounds::Sounds,
    pub ear: crate::ear::Ear,
    pub task: crate::live_task::Slot,
    pub last_file: Mutex<Option<PathBuf>>,
    pub shutter: Mutex<Option<oneshot::Sender<Result<Vec<u8>, String>>>>,
    checks: AtomicU64,
    state: Mutex<State>,
    inner: Mutex<Inner>,
    pub running: tokio::sync::Mutex<()>,
}

/// What `act` needs to know about why it is acting.
pub struct Why<'a> {
    pub request: &'a str,
    pub seen: Option<Arc<Seen>>,
    pub cancel: &'a CancellationToken,
    /// The user already said yes to exactly this action. Outright blocks still apply.
    pub approved: bool,
}

pub async fn blocking<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> Act<T> {
    tokio::task::spawn_blocking(f).await.map_err(|_| Halt::Failed("Something went wrong inside Blueski.".into()))
}

pub fn halted(cancel: &CancellationToken) -> Act<()> {
    if cancel.is_cancelled() {
        Err(Halt::Stopped)
    } else if hook::taken_over() {
        Err(Halt::TakenOver)
    } else {
        Ok(())
    }
}

/// Turns the user's input watching on for as long as it lives, and always lets go of held keys.
struct Acting;
impl Acting {
    fn new() -> Self {
        hook::set_acting(true);
        Self
    }
}
impl Drop for Acting {
    fn drop(&mut self) {
        hook::set_acting(false);
        input::release_modifiers();
    }
}

pub fn acts(c: &Command) -> bool {
    use Command as C;
    !matches!(c, C::Read | C::Show | C::PointAt(_) | C::Ask(_) | C::FindText(_) | C::Ink(..) | C::Wait(_) | C::Stop | C::Unknown(_) | C::Camera | C::CameraTask(_))
}

fn chat_app(t: &Target) -> bool {
    let n = format!("{} {}", t.app, t.exe).to_lowercase();
    window::is_browser(&t.exe) || ["whatsapp", "messages", "slack", "discord", "telegram", "signal", "chatgpt", "claude", "messenger", "teams"].iter().any(|a| n.contains(a))
}

fn moves_pointer(c: &Command) -> bool {
    matches!(c, Command::ClickAt(..) | Command::MoveTo(_) | Command::MoveBy(..) | Command::Drag(_) | Command::Press(_) | Command::Scroll(_) | Command::PageScroll(_) | Command::ScrollMore(_) | Command::PageSearch(_))
}

/// A short description, used for previews, approvals and history.
pub fn describe(c: &Command, seen: Option<&Seen>) -> String {
    use Command as C;
    let label = |q: &str| -> String {
        let n = q.parse::<usize>().ok().and_then(|n| n.checked_sub(1));
        n.and_then(|n| seen?.obs.controls.get(n).map(|c| c.0.clone())).unwrap_or_else(|| q.to_owned())
    };
    let at = |p: &Option<Point>| p.map_or("at the pointer".into(), |p| format!("at {},{}", p.x, p.y));
    match c {
        C::Visit(v) => format!("Open {}{}", v.url, v.browser.filter(|b| *b != "browser").map(|b| format!(" in {b}")).unwrap_or_default()),
        C::Open(a) => format!("Open {a}"),
        C::ClickAt(Click::Left, p) => format!("Click {}", at(p)),
        C::ClickAt(Click::Double, p) => format!("Double-click {}", at(p)),
        C::ClickAt(Click::Right, p) => format!("Right-click {}", at(p)),
        C::MoveTo(p) => format!("Move to {},{}", p.x, p.y),
        C::MoveBy(x, y) => format!("Move by {x},{y}"),
        C::Drag(d) => format!("Drag {},{} to {},{}", d.from.x, d.from.y, d.to.x, d.to.y),
        C::Press(q) => format!("Click “{}”", label(q)),
        C::PointAt(q) => format!("Point to “{}”", label(q)),
        C::Type(t) => format!("Type “{}”", t.chars().take(80).collect::<String>()),
        C::Key(k) => format!("Press {}", k.name()),
        C::Scroll(n) => format!("Scroll {}", if *n < 0 { "up" } else { "down" }),
        C::PageScroll(n) => format!("Scroll {} a page", if *n < 0.0 { "up" } else { "down" }),
        C::ScrollMore(_) => "Scroll more".into(),
        C::Wait(n) => format!("Wait {n} s"),
        C::Media(m) => format!("{m:?}"),
        C::Window(o) => format!("Window {o:?}").to_lowercase(),
        C::PageSearch(q) => format!("Search this page for “{q}”"),
        C::CopyLink => "Copy the page link".into(),
        C::Rewind => "Undo the last task".into(),
        C::Screenshot { .. } => "Take a screenshot".into(),
        C::LatestScreenshot { mv, folder } => format!("{} the latest screenshot to {folder}", if *mv { "Move" } else { "Copy" }),
        C::CreateFolder { name, .. } => format!("Create the folder “{name}”"),
        C::OpenFolder(f) => format!("Open {f}"),
        C::RecordScreen => "Open the screen recorder".into(),
        C::RecordFor(n) => format!("Record the screen for {n} s"),
        C::Ink(..) => "Highlight".into(),
        C::Read | C::Show | C::Ask(_) | C::FindText(_) | C::Stop | C::Camera | C::CameraTask(_) | C::Unknown(_) => "Look".into(),
    }
}

impl Session {
    pub fn new(ui: Box<dyn Ui>, settings: Settings) -> Arc<Self> {
        let dir = data_dir();
        let state = State { ready: brain::problem(&settings.config()).is_none(), ask: settings.ask, unleashed: settings.unleashed, mode: settings.mode, vision: settings.vision, speak: settings.speak, brain: settings.brain.name().into(), status: READY.into(), ..Default::default() };
        Arc::new(Self {
            ui,
            settings: RwLock::new(settings),
            brains: Brains::default(),
            stt: Arc::default(),
            live: Default::default(),
            notes: Notes::open(&dir),
            routines: Routines::open(&dir),
            reflexes: Reflexes::open(&dir),
            sounds: crate::sounds::Sounds::open(&dir),
            ear: Default::default(),
            task: Default::default(),
            last_file: Default::default(),
            shutter: Default::default(),
            checks: Default::default(),
            state: Mutex::new(state),
            inner: Default::default(),
            running: Default::default(),
        })
    }

    fn inner(&self) -> MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }
    pub fn snapshot(&self) -> State {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }
    /// Changes what the interface shows, and tells it only when something differs.
    pub fn update(&self, f: impl FnOnce(&mut State)) {
        let mut s = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let before = s.clone();
        f(&mut s);
        if *s != before {
            self.ui.state(&s);
        }
    }
    pub fn tell(&self, text: &str) {
        self.update(|s| {
            s.status = redact(text);
            s.attention = false;
            s.toast += 1;
        });
    }
    /// Finished without needing attention: the drawer has the words, but the pill stays out of the way.
    fn whisper(&self, text: &str) {
        self.update(|s| (s.status, s.attention) = (redact(text), false));
        self.cue("done");
    }
    pub fn cue(&self, name: &str) {
        if self.settings.read().unwrap().cues {
            self.ui.cue(name);
        }
    }
    pub fn warn(&self, text: &str) {
        self.cue("error");
        self.update(|s| {
            s.status = redact(text);
            s.attention = true;
            s.toast += 1;
        });
    }
    pub fn target(&self) -> Option<Target> {
        self.inner().target.clone()
    }
    pub fn set_target(&self, t: Option<Target>) {
        let app = t.as_ref().map(|t| t.app.clone()).unwrap_or_default();
        {
            let mut i = self.inner();
            if i.target.as_ref().map(|t| t.hwnd) != t.as_ref().map(|t| t.hwnd) {
                i.numbers = false;
            }
            i.target = t;
        }
        let excluded = self.target().is_some_and(|t| self.is_private(&t));
        self.update(|s| {
            if s.app != app {
                s.host.clear();
            }
            s.excluded = excluded;
            s.app = app;
        });
    }

    /// Remembers the last ordinary window in front. Blueski's own windows do not count.
    pub fn note_foreground(&self) {
        let f = window::foreground();
        if f == 0 || window::pid(f) == std::process::id() || window::is_shell_surface(f) {
            return;
        }
        let same = self.inner().target.as_ref().is_some_and(|t| t.hwnd == f && t.title == window::title(f));
        if !same {
            if let Some(t) = window::describe(f) {
                self.set_target(Some(t));
            }
        }
    }

    pub fn is_private(&self, t: &Target) -> bool {
        !self.snapshot().unleashed && self.settings.read().unwrap().is_private(&t.app, &t.title)
    }
    /// The last look, if it is still about the window in use.
    pub fn seen(&self) -> Option<Arc<Seen>> {
        let i = self.inner();
        i.seen.clone().filter(|s| i.target.as_ref().is_some_and(|t| t.hwnd == s.target.hwnd))
    }
    /// Another window has come to the front since this one was looked at.
    pub fn moved_on(&self, seen: &Seen) -> bool {
        let f = window::foreground();
        f != 0 && f != seen.target.hwnd && window::pid(f) != std::process::id()
    }
    pub fn trail(&self, f: impl FnOnce(&mut Trail)) {
        f(&mut self.inner().trail);
    }
    /// Makes `c` the task that Stop ends.
    pub fn begin(&self, c: CancellationToken) {
        if let Some(old) = self.inner().cancel.replace(c) { old.cancel(); }
    }
    pub fn acted_recently(&self) -> bool {
        self.inner().acted_at.is_some_and(|t| t.elapsed() < Duration::from_millis(1800))
    }
    pub fn trail_copy(&self) -> Trail {
        self.inner().trail.clone()
    }
    pub fn keep_paused(&self, g: Goal) {
        if !self.snapshot().private {
            self.inner().paused = Some(g);
        }
    }
    pub fn remember_file(&self, path: &str) {
        self.inner().memory.file = path.to_owned();
    }
    /// A newer check, or a newer task, replaces an older one.
    pub fn new_check(&self, c: CancellationToken) -> u64 {
        if let Some(old) = self.inner().check.replace(c) { old.cancel(); }
        self.checks.fetch_add(1, Relaxed) + 1
    }
    pub fn is_check(&self, n: u64) -> bool {
        self.checks.load(Relaxed) == n
    }

    // ---- Stop, pause and approve ----

    pub fn stop(&self, why: &str) {
        let (cancel, approval) = {
            let mut i = self.inner();
            i.paused = None;
            i.numbers = false;
            i.draft = None;
            if let Some(c) = i.check.take() { c.cancel(); }
            (i.cancel.take(), i.approval.take())
        };
        self.shutter.lock().unwrap().take();
        self.ear.stop();
        self.task.stop();
        self.ui.companion(None);
        cancel.map(|c| c.cancel());
        drop(approval);
        input::release_modifiers();
        self.ui.marks(None);
        self.ui.mic(Mic::Close);
        self.live.stop();
        self.update(|s| {
            s.approval = None;
            (s.listening, s.paused, s.hands_free, s.camera, s.task) = (false, false, false, None, None);
        });
        self.tell(why);
    }

    pub fn answer_approval(&self, id: u64, yes: bool) {
        // The number ties the click to the question on screen, so a late click cannot approve the next one.
        if self.snapshot().approval.is_some_and(|a| a.id == id) {
            if let Some(tx) = self.inner().approval.take() {
                let _ = tx.send(yes);
            }
        }
    }

    pub async fn approve(&self, mut a: Approval, cancel: &CancellationToken) -> bool {
        let (tx, rx) = oneshot::channel();
        {
            let mut i = self.inner();
            if i.approval.is_some() {
                return false;
            }
            i.approvals += 1;
            a.id = i.approvals;
            i.approval = Some(tx);
        }
        // The user needs the mouse to answer, so moving it is not a takeover right now.
        hook::set_acting(false);
        let wait = Duration::from_secs(a.seconds);
        self.update(|s| s.approval = Some(a));
        let yes = tokio::select! {
            r = tokio::time::timeout(wait, rx) => matches!(r, Ok(Ok(true))),
            _ = cancel.cancelled() => false,
        };
        self.inner().approval = None;
        self.update(|s| s.approval = None);
        yes && !cancel.is_cancelled()
    }

    // ---- Looking ----

    pub async fn observe(&self, cancel: &CancellationToken) -> Act<Arc<Seen>> {
        halted(cancel)?;
        self.note_foreground();
        let target = self.target().filter(Target::alive).ok_or_else(|| Halt::Failed("Click the window you want to use first.".into()))?;
        if self.is_private(&target) {
            return Err(Halt::Failed(format!("Blueski doesn’t look at {}.", target.app)));
        }
        let vision = self.snapshot().vision;
        let seen = Arc::new(blocking(move || look(target, vision)).await?.map_err(Halt::Failed)?);
        halted(cancel)?;
        {
            let mut i = self.inner();
            i.seen = Some(seen.clone());
            i.trail.looked_after = i.trail.acted;
        }
        let host = url::Url::parse(&seen.obs.url).ok().and_then(|u| u.host_str().map(|h| h.trim_start_matches("www.").to_owned())).unwrap_or_default();
        self.update(|s| s.host = host);
        Ok(seen)
    }

    /// Waits for the window to react and then hold still. Returns what changed.
    async fn settle(&self, before: Option<&Seen>, long: bool, cancel: &CancellationToken) -> Act<Option<frame::Change>> {
        let base = before.and_then(|s| s.grid.clone().map(|g| (s.target.hwnd, g)));
        let Some((hwnd, base)) = base else {
            tokio::time::sleep(Duration::from_millis(if long { 1200 } else { 350 })).await;
            halted(cancel)?;
            return Ok(None);
        };
        let (react, total) = if long { (2500, 5000) } else { (500, 1600) };
        let start = Instant::now();
        let mut last = base.clone();
        let (mut change, mut still) = (None, 0);
        loop {
            tokio::time::sleep(Duration::from_millis(70)).await;
            halted(cancel)?;
            let now_hwnd = window::foreground();
            if now_hwnd != hwnd && now_hwnd != 0 && window::pid(now_hwnd) != std::process::id() {
                tokio::time::sleep(Duration::from_millis(400)).await;
                return Ok(Some(frame::Change { x: 0, y: 0, w: 1000, h: 1000, fraction: 1.0 }));
            }
            let Some(grid) = blocking(move || capture::window(hwnd).map(|i| frame::sample(&i))).await? else { return Ok(change) };
            still = if frame::diff(&last, &grid, 8).is_none() { still + 1 } else { 0 };
            if let Some(c) = frame::diff(&base, &grid, 8) {
                change = Some(c);
            }
            last = grid;
            let ms = start.elapsed().as_millis();
            if (change.is_some() && still >= 2) || (change.is_none() && ms > react) || ms > total {
                return Ok(change);
            }
        }
    }

    // ---- Acting ----

    async fn ready(&self, t: &Target) -> Act<()> {
        if !t.alive() {
            return Err(Halt::Refused("That window has closed.".into()));
        }
        let front = window::foreground();
        // Never pull the old window back over one the user or the app just opened.
        if !t.in_front() && front != 0 && window::pid(front) != std::process::id() && !window::is_shell_surface(front) {
            return Err(Halt::Refused("A different window is in front now.".into()));
        }
        if !t.in_front() {
            let hwnd = t.hwnd;
            if !blocking(move || window::focus(hwnd)).await? {
                return Err(Halt::Refused(format!("Windows wouldn’t bring {} forward.", t.app)));
            }
        }
        Ok(())
    }

    pub async fn act(&self, cmd: Command, why: &Why<'_>) -> Act<String> {
        // Someone starting to speak may be about to say "wait". A short pause lets that arrive first.
        while self.ear.hesitating() {
            halted(why.cancel)?;
            tokio::time::sleep(Duration::from_millis(12)).await;
        }
        let cmd = self.pin_down(cmd, why).await?;
        let seen = why.seen.clone().or_else(|| self.inner().seen.clone());
        let result = self.act_now(cmd.clone(), why).await;
        if acts(&cmd) && self.snapshot().mode.acts() {
            let step = seen.as_ref().and_then(|s| reflex::distil(&cmd, &s.obs)).or_else(|| reflex::distil(&cmd, &Observation::default()));
            let opened = if matches!(cmd, Command::Open(_)) { self.target().map(|t| t.hwnd) } else { None };
            let words = describe(&cmd, seen.as_deref());
            self.inner().acted_at = Some(Instant::now());
            self.trail(|t| match &result {
                Ok(_) => {
                    (t.acted, t.looked_after, t.opened) = (true, false, opened);
                    t.log.push(words);
                    match step { Some(s) => t.steps.push(s), None => t.unsuitable = true }
                }
                Err(_) => t.failed = true,
            });
        }
        result
    }

    /// When a named control isn't in the window's own list, an optional pointer helper may find it in the picture.
    async fn pin_down(&self, cmd: Command, why: &Why<'_>) -> Act<Command> {
        let Command::Press(q) = &cmd else { return Ok(cmd) };
        let (url, model) = { let s = self.settings.read().unwrap(); (s.pointer_url(), s.pointer_model.clone()) };
        if url.is_empty() || q.parse::<usize>().is_ok() || !self.snapshot().vision { return Ok(cmd); }
        let seen = match why.seen.clone() { Some(s) => s, None => self.observe(why.cancel).await? };
        let labels: Vec<String> = seen.controls.iter().map(|c| c.label.clone()).collect();
        let Some(pic) = seen.picture.clone().filter(|_| command::matches(q, &labels).is_empty()) else { return Ok(cmd) };
        let small = blocking(move || capture::shrink(&pic, 1366)).await?;
        let size = (small.width(), small.height());
        let jpeg = blocking(move || capture::jpeg(&small, 80)).await?;
        let what = format!("Click the {q}");
        tokio::select! {
            r = brain::pointer::locate(&url, &model, &what, &jpeg, size) => Ok(r.map_or(cmd, |p| Command::ClickAt(Click::Left, Some(p)))),
            _ = why.cancel.cancelled() => Err(Halt::Stopped),
        }
    }

    async fn act_now(&self, cmd: Command, why: &Why<'_>) -> Act<String> {
        use Command as C;
        halted(why.cancel)?;
        let mode = self.snapshot().mode;
        let what = describe(&cmd, why.seen.as_deref());
        let seen = why.seen.clone().or_else(|| self.inner().seen.clone());
        if acts(&cmd) {
            match mode {
                Mode::Guide => return Err(Halt::Failed(format!("Guide mode only points things out. Switch to Drive to let Blueski do this: {what}."))),
                Mode::DryRun => {
                    self.preview(&cmd, seen.as_deref());
                    return Ok(format!("Preview only: {what}"));
                }
                _ => {}
            }
        }
        let needs_window = !matches!(cmd, C::Visit(_) | C::Open(_) | C::Media(_) | C::Screenshot { window_only: false, .. } | C::LatestScreenshot { .. }
            | C::CreateFolder { .. } | C::OpenFolder(_) | C::RecordScreen | C::RecordFor(_) | C::Wait(_) | C::Stop | C::Rewind);
        let target = self.target().filter(Target::alive);
        if needs_window && target.is_none() {
            return Err(Halt::Failed("Click the window you want to use first.".into()));
        }

        // Work out exactly what will be touched, so the safety check sees the real thing.
        let mut control: Option<Control> = None;
        let mut spot: Option<(i32, i32)> = None;
        let mut label: Option<String> = None;
        let mut secure = false;
        match &cmd {
            C::Press(q) | C::PointAt(q) => {
                let c = self.find_control(q, seen.as_deref(), why.cancel).await?;
                let cc = c.clone();
                let (r, s) = blocking(move || (cc.current_rect(), cc.is_secure())).await?;
                let r = r.ok_or_else(|| Halt::Refused(format!("“{}” isn’t there any more.", c.label)))?;
                let visible = target.as_ref().and_then(|t| t.rect()).and_then(|b| r.intersect(&b));
                spot = Some(visible.ok_or_else(|| Halt::Refused(format!("“{}” is scrolled out of view.", c.label)))?.center());
                (label, secure, control) = (Some(c.label.clone()), s, Some(c));
            }
            C::ClickAt(_, p) => {
                let at = match p {
                    Some(p) => p.on_screen(&target.as_ref().and_then(Target::rect).ok_or_else(|| Halt::Refused("That window is minimised.".into()))?),
                    // Where the pointer was when the words were finished, not where it has drifted to since.
                    None => self.ear.take_pointer().unwrap_or_else(input::cursor),
                };
                spot = Some(at);
                if let Some(u) = blocking(move || uia::under(at.0, at.1)).await? {
                    (label, secure) = (Some(u.label), u.secure);
                }
            }
            C::Drag(d) => {
                let r = target.as_ref().and_then(Target::rect).ok_or_else(|| Halt::Refused("That window is minimised.".into()))?;
                let (a, b) = (d.from.on_screen(&r), d.to.on_screen(&r));
                let unders = blocking(move || [uia::under(a.0, a.1), uia::under(b.0, b.1)]).await?;
                secure = unders.iter().flatten().any(|u| u.secure);
                spot = Some(a);
            }
            // Focus is checked again right before the first letter.
            C::Type(_) | C::Key(_) => secure = matches!(cmd, C::Type(_)) && self.focus_is_secure(seen.as_deref()).await?,
            _ => {}
        }
        if acts(&cmd) {
            let check = Check {
                label: label.as_deref().filter(|_| !matches!(cmd, C::ClickAt(Click::Right, _))),
                url: if let C::Visit(v) = &cmd { Some(&v.url) } else { None },
                shortcut: if let C::Key(k) = &cmd { Some(k) } else { None },
                text: if let C::Type(t) = &cmd { Some(t) } else { None },
                app: if let C::Open(a) = &cmd { Some(a) } else { None },
                secure_field: secure,
                request: why.request,
                injection: seen.as_ref().is_some_and(|s| s.obs.injection),
            };
            match evaluate(&check, self.snapshot().unleashed) {
                Verdict::Allow if self.snapshot().ask && !self.snapshot().unleashed && !why.approved && !matches!(cmd, C::Rewind) => {
                    self.confirm(&what, "Ask first is on.", spot, target.as_ref(), why.cancel).await?;
                }
                Verdict::Allow => {}
                Verdict::Deny(r) => return Err(Halt::Refused(r)),
                Verdict::Confirm(_) if why.approved => {}
                Verdict::Confirm(reason) => {
                    let title = label.as_ref().filter(|l| !l.is_empty()).filter(|_| matches!(cmd, C::ClickAt(..))).map_or(what.clone(), |l| format!("{what} · “{l}”"));
                    self.confirm(&title, &reason, spot, target.as_ref(), why.cancel).await?;
                }
            }
        }
        if mode == Mode::Background && acts(&cmd) {
            if let Some(done) = self.act_in_background(&cmd, control.as_ref(), spot, seen.as_deref(), target.as_ref()).await? {
                return Ok(done);
            }
        } else if acts(&cmd) && needs_window && !matches!(cmd, C::Window(_) | C::CopyLink | C::Screenshot { .. }) {
            self.ready(target.as_ref().unwrap()).await?;
        }
        halted(why.cancel)?;
        let aside = moves_pointer(&cmd);
        if aside {
            self.ui.step_aside(true);
        }
        let result = self.perform(cmd, control, spot, target, seen, why).await;
        if aside {
            self.ui.step_aside(false);
        }
        result
    }

    async fn confirm(&self, title: &str, reason: &str, spot: Option<(i32, i32)>, target: Option<&Target>, cancel: &CancellationToken) -> Act<()> {
        self.trail(|t| t.asked = true);
        if let Some((x, y)) = spot { self.fly(x, y, "hovering", title); }
        let area = spot.zip(target.and_then(|t| t.rect().map(|r| (t.hwnd, r))));
        let crop = |(x, y): (i32, i32), (hwnd, r): (isize, Rect)| {
            move || {
                let img = capture::window(hwnd)?;
                let (cx, cy) = ((x - r.x - 120).max(0) as u32, (y - r.y - 54).max(0) as u32);
                let (w, h) = (240.min(img.width().saturating_sub(cx)), 108.min(img.height().saturating_sub(cy)));
                (w > 10 && h > 10).then(|| image::imageops::crop_imm(&img, cx, cy, w, h).to_image())
            }
        };
        let before = match area { Some((s, w)) => blocking(crop(s, w)).await?, None => None };
        let image = before.as_ref().map(|i| crate::voice::encode(&capture::jpeg(i, 82)));
        let a = Approval { title: title.into(), detail: reason.into(), image, seconds: 20, ..Default::default() };
        if !self.approve(a, cancel).await {
            return Err(if cancel.is_cancelled() { Halt::Stopped } else { Halt::Refused(format!("You didn’t approve this: {title}.")) });
        }
        hook::set_acting(true);
        // The thing under the pointer must still be what was shown.
        if let (Some(old), Some((s, w))) = (before, area) {
            let new = blocking(crop(s, w)).await?;
            let moved = new.is_none_or(|n| frame::diff(&frame::sample(&old), &frame::sample(&n), 24).is_some_and(|c| c.fraction > 0.2));
            if moved {
                return Err(Halt::Refused("That spot changed while waiting, so nothing was clicked.".into()));
            }
        }
        Ok(())
    }

    async fn focus_is_secure(&self, seen: Option<&Seen>) -> Act<bool> {
        let known = blocking(uia::focus_is_secure).await?;
        // When Windows cannot tell, a password field anywhere in the window is enough to refuse.
        Ok(known.unwrap_or_else(|| seen.is_none_or(|s| s.secure || s.focus_secure)))
    }

    async fn find_control(&self, q: &str, seen: Option<&Seen>, cancel: &CancellationToken) -> Act<Control> {
        let fresh;
        let seen = match seen {
            Some(s) if self.target().is_some_and(|t| t.hwnd == s.target.hwnd) => s,
            _ => {
                fresh = self.observe(cancel).await?;
                &fresh
            }
        };
        let labels: Vec<String> = seen.controls.iter().map(|c| c.label.clone()).collect();
        match command::matches(q, &labels)[..] {
            [i] => Ok(seen.controls[i].clone()),
            [] => Err(Halt::Refused(format!("I couldn’t find “{q}”. Try “show controls”."))),
            _ => Err(Halt::Refused(format!("Several things match “{q}”. Say “show controls” and pick a number."))),
        }
    }

    async fn act_in_background(&self, cmd: &Command, control: Option<&Control>, spot: Option<(i32, i32)>, seen: Option<&Seen>, target: Option<&Target>) -> Act<Option<String>> {
        use Command as C;
        let cant = |what: &str| Err(Halt::Refused(format!("Background mode can’t {what} without taking over. Switch to Drive for this.")));
        match cmd {
            C::Press(_) | C::ClickAt(Click::Left, Some(_)) => {
                let found = control.cloned().or_else(|| {
                    let (x, y) = spot?;
                    seen?.controls.iter().filter(|c| c.rect.contains(x, y)).min_by_key(|c| c.rect.w as i64 * c.rect.h as i64).cloned()
                });
                let Some(c) = found else { return cant("click there") };
                let name = c.label.clone();
                if blocking(move || c.press()).await? { Ok(Some(format!("Pressed “{name}”"))) } else { cant(&format!("press “{name}”")) }
            }
            C::Type(text) => {
                let field = seen.and_then(|s| {
                    let mut fields = s.controls.iter().filter(|c| c.is_text());
                    let one = fields.next().cloned();
                    one.filter(|_| fields.next().is_none())
                });
                let Some(f) = field else { return cant("tell which field to type in") };
                let (f2, t) = (f.clone(), text.clone());
                let ok = blocking(move || !f2.is_secure() && f2.set_text(&(f2.text().unwrap_or_default() + &t))).await?;
                if ok { Ok(Some(format!("Typed into “{}”", f.label))) } else { cant("type in that field") }
            }
            C::Scroll(px) => self.background_scroll(*px as f64 / 700.0, target).await,
            C::PageScroll(p) => self.background_scroll(*p, target).await,
            C::ClickAt(..) => cant("do that kind of click"),
            C::PageSearch(_) => cant("search inside a page"),
            C::Key(_) => cant("press keys"),
            C::Drag(_) => cant("drag"),
            C::MoveTo(_) | C::MoveBy(..) => cant("move the pointer"),
            C::ScrollMore(_) | C::Rewind => cant("do that"),
            _ => Ok(None),
        }
    }

    async fn background_scroll(&self, pages: f64, target: Option<&Target>) -> Act<Option<String>> {
        let hwnd = target.map_or(0, |t| t.hwnd);
        if blocking(move || uia::scroll(hwnd, pages)).await? {
            Ok(Some("Scrolled".into()))
        } else {
            Err(Halt::Refused("This window can’t be scrolled in Background mode. Switch to Drive for this.".into()))
        }
    }

    async fn perform(&self, cmd: Command, control: Option<Control>, spot: Option<(i32, i32)>, target: Option<Target>, seen: Option<Arc<Seen>>, why: &Why<'_>) -> Act<String> {
        use Command as C;
        let cancel = why.cancel.clone();
        let ok = move || !cancel.is_cancelled() && !hook::taken_over();
        let blocked = || Halt::Failed("Windows blocked that input. The app may be running as administrator.".into());
        // Something else may be covering the spot, such as a notification.
        let covered = |x: i32, y: i32| {
            let at = window::at_point(x, y);
            target.as_ref().is_some_and(|t| at != t.hwnd && window::pid(at) != t.pid && window::pid(at) != std::process::id())
        };
        match cmd {
            C::Visit(v) => {
                let before = target.as_ref().map(|t| t.hwnd);
                let name = v.url.host_str().unwrap_or("").trim_start_matches("www.").to_owned();
                let opened = blocking(move || apps::visit(&v, target.as_ref())).await?.map_err(Halt::Failed)?;
                self.journal(before.map(Undo::Focused));
                self.journal(Some(Undo::Opened));
                if opened.is_some() { self.set_target(opened); }
                Ok(format!("Opened {name}"))
            }
            C::Open(app) => {
                let before = target.map(|t| t.hwnd);
                let name = app.clone();
                let opened = blocking(move || apps::launch(&app)).await?.map_err(Halt::Failed)?;
                self.journal(before.map(Undo::Focused));
                match opened {
                    Some(t) => {
                        let said = format!("Opened {}", if t.app.is_empty() { &name } else { &t.app });
                        self.set_target(Some(t));
                        Ok(said)
                    }
                    None => Ok(format!("Started {name}. Its window hasn’t appeared yet")),
                }
            }
            C::Press(_) => {
                let (c, (x, y)) = (control.unwrap(), spot.unwrap());
                self.fly(x, y, "working", &c.label);
                let name = c.label.clone();
                let is_covered = covered(x, y);
                let done = blocking(move || if is_covered { c.press() } else { input::glide(x, y, &ok) && ok() && input::click(Click::Left) }).await?;
                halted(why.cancel)?;
                self.flash(x, y);
                if done { Ok(format!("Clicked “{name}”")) } else { Err(blocked()) }
            }
            C::ClickAt(kind, _) => {
                let (x, y) = spot.unwrap();
                if covered(x, y) {
                    return Err(Halt::Refused("Another window is covering that spot.".into()));
                }
                self.fly(x, y, "working", "Click");
                let done = blocking(move || input::glide(x, y, &ok) && ok() && input::click(kind)).await?;
                halted(why.cancel)?;
                self.flash(x, y);
                if done { Ok("Clicked".into()) } else { Err(blocked()) }
            }
            C::MoveTo(p) => {
                let r = target.and_then(|t| t.rect()).ok_or_else(|| Halt::Refused("That window is minimised.".into()))?;
                let (x, y) = p.on_screen(&r);
                blocking(move || input::glide(x, y, &ok)).await?;
                Ok("Moved".into())
            }
            C::MoveBy(dx, dy) => {
                let r = target.and_then(|t| t.rect()).ok_or_else(|| Halt::Refused("That window is minimised.".into()))?;
                let (cx, cy) = input::cursor();
                blocking(move || input::glide(cx + dx * r.w / 1000, cy + dy * r.h / 1000, &ok)).await?;
                Ok("Moved".into())
            }
            C::Drag(d) => {
                let r = target.as_ref().and_then(|t| t.rect()).ok_or_else(|| Halt::Refused("That window is minimised.".into()))?;
                let (a, b) = (d.from.on_screen(&r), d.to.on_screen(&r));
                if covered(a.0, a.1) || covered(b.0, b.1) {
                    return Err(Halt::Refused("Another window is covering that spot.".into()));
                }
                let done = blocking(move || input::drag(a, b, &d.modifiers, &ok)).await?;
                halted(why.cancel)?;
                if done { Ok("Dragged".into()) } else { Err(blocked()) }
            }
            C::Type(text) => {
                if self.focus_is_secure(seen.as_deref()).await? {
                    return Err(Halt::Refused("Blueski won’t interact with a password or secure field.".into()));
                }
                let text = if !self.snapshot().unleashed && command::is_copy_prompt(why.request) { self.visible_words(&text, why.cancel).await? } else { text };
                let (t, total, body) = (target.unwrap(), text.chars().count(), text.clone());
                let typed_in = Undo::Typed(t.hwnd, blocking(uia::focused_spot).await?);
                // Checked between every few letters: if focus moves, typing stops.
                let sent = blocking(move || input::type_text(&body, &|| ok() && t.in_front())).await?;
                if sent > 0 {
                    self.journal(Some(typed_in));
                }
                halted(why.cancel)?;
                if sent < total {
                    let typed: String = text.chars().take(sent).collect();
                    return Err(Halt::Failed(format!("I stopped after typing “{typed}” because the window changed.")));
                }
                Ok(format!("Typed “{}”", text.chars().take(60).collect::<String>()))
            }
            C::Key(k) => {
                let name = k.name();
                if !blocking(move || input::chord(&k)).await? { return Err(blocked()); }
                Ok(format!("Pressed {name}"))
            }
            C::Scroll(px) => self.scroll(px, target, seen, why).await,
            C::PageScroll(p) => {
                let h = target.as_ref().and_then(|t| t.rect()).map_or(700, |r| r.h);
                self.scroll((p * h as f64 * 0.8) as i32, target, seen, why).await
            }
            C::ScrollMore(f) => {
                let last = self.inner().last_scroll.map_or(NOTCH, |l| l.0);
                self.scroll((last as f64 * f) as i32, target, seen, why).await
            }
            C::Wait(n) => {
                tokio::select! { _ = tokio::time::sleep(Duration::from_secs(n)) => {}, _ = why.cancel.cancelled() => return Err(Halt::Stopped) }
                Ok("Waited".into())
            }
            C::Media(m) => self.media(m).await,
            C::Window(op) => {
                let hwnd = target.unwrap().hwnd;
                if !blocking(move || window::arrange(hwnd, op)).await? {
                    return Err(Halt::Failed("Windows couldn’t move that window.".into()));
                }
                Ok(match op { WindowOp::Left => "Snapped left", WindowOp::Right => "Snapped right", WindowOp::Maximize => "Maximised", WindowOp::Minimize => "Minimised" }.into())
            }
            C::PageSearch(q) => self.search_page(&q, target.unwrap(), why).await,
            C::CopyLink => {
                let hwnd = target.unwrap().hwnd;
                let url = blocking(move || uia::scan(hwnd).map(|s| s.url).unwrap_or_default()).await?;
                if url.is_empty() { return Err(Halt::Failed("I couldn’t find a page address in this window.".into())); }
                if blocking(move || apps::write_clipboard(&url)).await? { Ok("Copied the link".into()) } else { Err(Halt::Failed("The clipboard is busy. Try again.".into())) }
            }
            C::Rewind => self.rewind(why).await,
            C::PointAt(_) => {
                let c = control.unwrap();
                let r = c.current_rect().unwrap_or(c.rect);
                self.show_marks(&target.unwrap(), vec![("box", r, c.label.clone())], 6000);
                Ok(format!("There’s “{}”", c.label))
            }
            C::Ink(ink, text) => {
                let t = target.unwrap();
                let r = t.rect().ok_or_else(|| Halt::Refused("That window is minimised.".into()))?;
                let at = |x, y| Point { x, y }.on_screen(&r);
                let text = text.unwrap_or_default();
                let mark = match ink {
                    Ink::Box { x, y, w, h } => { let (a, b) = (at(x, y), at((x + w).min(1000), (y + h).min(1000))); ("box", Rect { x: a.0, y: a.1, w: b.0 - a.0, h: b.1 - a.1 }, text) }
                    Ink::Circle { x, y, r: rad } => { let c = at(x, y); let p = (rad * r.w.min(r.h) / 1000).max(16); ("circle", Rect { x: c.0 - p, y: c.1 - p, w: p * 2, h: p * 2 }, text) }
                    Ink::Line { x1, y1, x2, y2 } => { let (a, b) = (at(x1, y1), at(x2, y2)); ("line", Rect { x: a.0, y: a.1, w: b.0 - a.0, h: b.1 - a.1 }, text) }
                    Ink::Label { x, y } => { let c = at(x, y); ("label", Rect { x: c.0, y: c.1, w: 0, h: 0 }, text) }
                };
                self.show_marks(&t, vec![mark], 7000);
                Ok("Highlighted".into())
            }
            C::Show => {
                let s = self.observe(why.cancel).await?;
                if s.controls.is_empty() { return Err(Halt::Failed("This window doesn’t share its controls. You can still ask a question about it.".into())); }
                let items = s.controls.iter().enumerate().map(|(i, c)| ("badge", c.rect, (i + 1).to_string())).collect();
                self.show_marks(&s.target, items, 12_000);
                self.inner().numbers = true;
                let names = s.controls.iter().map(|c| c.label.clone()).collect();
                self.update(|s| s.controls = names);
                Ok(format!("{} controls. Say a number to click it", s.controls.len()))
            }
            C::Read | C::FindText(_) => {
                let s = self.observe(why.cancel).await?;
                if s.lines.is_empty() {
                    return Err(Halt::Failed(if self.snapshot().vision { "I couldn’t find any text in this window." } else { "Turn on Vision to read this window." }.into()));
                }
                if let C::FindText(q) = cmd {
                    let hits: Vec<_> = s.lines.iter().filter(|(t, _)| t.to_lowercase().contains(&q.to_lowercase())).map(|(_, r)| ("box", *r, String::new())).take(30).collect();
                    if hits.is_empty() { return Err(Halt::Failed(format!("“{q}” isn’t visible in this window."))); }
                    let n = hits.len();
                    self.show_marks(&s.target, hits, 8000);
                    return Ok(format!("Found {n} match{}", if n == 1 { "" } else { "es" }));
                }
                let text = s.lines.iter().map(|(t, _)| t.as_str()).collect::<Vec<_>>().join("\n");
                self.update(|st| st.answer = text);
                Ok("Read the window".into())
            }
            C::Screenshot { window_only, folder } => {
                let hwnd = target.as_ref().map_or(0, |t| t.hwnd);
                let name = format!("Blueski {}", timestamp());
                self.ui.unseen(true);
                tokio::time::sleep(Duration::from_millis(60)).await;
                let saved = blocking(move || {
                    let img = if window_only { capture::window(hwnd) } else { capture::screen(hwnd) }.ok_or("I couldn’t capture that.")?;
                    apps::write_clipboard_image(&img);
                    files::save_screenshot(&img, folder.as_deref(), &name)
                }).await;
                self.ui.unseen(false);
                let p = saved?.map_err(Halt::Failed)?;
                *self.last_file.lock().unwrap() = Some(p.clone());
                self.remember_file(&p.to_string_lossy());
                Ok(format!("Saved to {}", p.parent().and_then(|d| d.file_name()).unwrap_or_default().to_string_lossy()))
            }
            C::LatestScreenshot { mv, folder } => {
                let f = folder.clone();
                blocking(move || files::transfer_latest_screenshot(&f, mv)).await?.map_err(Halt::Failed)?;
                Ok(format!("{} the screenshot to {folder}", if mv { "Moved" } else { "Copied" }))
            }
            C::CreateFolder { name, parent } => {
                let n = name.clone();
                blocking(move || files::create_folder(&n, parent.as_deref())).await?.map_err(Halt::Failed)?;
                Ok(format!("Created “{name}”"))
            }
            C::OpenFolder(f) => {
                let p = files::resolve(&f).map_err(Halt::Failed)?;
                if blocking(move || p.is_dir() && apps::open_path(&p)).await? { Ok(format!("Opened {}", if f == "~" { "your home folder" } else { &f })) } else { Err(Halt::Failed("That folder couldn’t be opened.".into())) }
            }
            C::RecordScreen => {
                blocking(|| apps::open_uri("ms-screenclip:?type=recording")).await?;
                Ok("Opened the Windows screen recorder".into())
            }
            C::RecordFor(secs) => {
                let hwnd = target.as_ref().map_or(0, |t| t.hwnd);
                let p = files::unique(&files::resolve("Videos").map_err(Halt::Failed)?.join(format!("Blueski recording {}.mp4", timestamp())));
                self.update(|s| s.note = format!("Recording for {secs} s…"));
                self.ui.unseen(true);
                let to = p.clone();
                let done = blocking(move || crate::win::record::screen(hwnd, &to, secs, &ok)).await;
                self.ui.unseen(false);
                halted(why.cancel)?;
                done?.map_err(Halt::Failed)?;
                self.remember_file(&p.to_string_lossy());
                Ok("Saved the recording to Videos".into())
            }
            C::Camera => {
                self.update(|s| s.camera = Some(Camera { hint: "Hold something up, or press Read and do it".into(), count: false }));
                Ok("The camera is on".into())
            }
            C::CameraTask(_) => Err(Halt::Failed("That needs an AI brain.".into())),
            C::Stop => { Err(Halt::Stopped) }
            C::Ask(_) | C::Unknown(_) => Err(Halt::Failed("That needs an AI brain.".into())),
        }
    }

    async fn scroll(&self, px: i32, target: Option<Target>, seen: Option<Arc<Seen>>, why: &Why<'_>) -> Act<String> {
        let cancel = why.cancel.clone();
        let t = target.unwrap();
        let r = t.rect().ok_or_else(|| Halt::Refused("That window is minimised.".into()))?;
        drop(seen);
        self.inner().last_scroll = Some((px, Instant::now()));
        let ok = move || !cancel.is_cancelled() && !hook::taken_over();
        blocking(move || {
            // Stay where the pointer is if it is already over the window: the user may mean that pane.
            let (cx, cy) = input::cursor();
            if window::at_point(cx, cy) != t.hwnd {
                let (x, y) = (r.x + r.w / 2, r.y + r.h * 55 / 100);
                input::glide(x, y, &ok);
            }
            input::scroll(px, &ok)
        }).await?;
        halted(why.cancel)?;
        Ok(format!("Scrolled {}", if px < 0 { "up" } else { "down" }))
    }

    async fn media(&self, m: Media) -> Act<String> {
        let up = match m { Media::BrightnessUp => 15, Media::BrightnessDown => -15, _ => 0 };
        if up != 0 {
            // Only built-in laptop screens answer this.
            let script = format!("$m=Get-CimInstance -Namespace root/WMI -ClassName WmiMonitorBrightness -ErrorAction Stop|Select -First 1;$v=[Math]::Max(0,[Math]::Min(100,$m.CurrentBrightness+({up})));Get-CimInstance -Namespace root/WMI -ClassName WmiMonitorBrightnessMethods|Invoke-CimMethod -MethodName WmiSetBrightness -Arguments @{{Timeout=[uint32]1;Brightness=[byte]$v}}|Out-Null");
            let mut c = tokio::process::Command::new("powershell.exe");
            let r = c.args(["-NoProfile", "-NonInteractive", "-Command", &script]).creation_flags(0x0800_0000).output().await;
            return if r.is_ok_and(|o| o.status.success()) { Ok("Changed the brightness".into()) } else { Err(Halt::Failed("Windows can’t change this screen’s brightness. Use the monitor’s own buttons.".into())) };
        }
        blocking(move || input::media(m)).await?;
        Ok(match m { Media::VolumeUp => "Volume up", Media::VolumeDown => "Volume down", Media::Mute => "Muted or unmuted", Media::Next => "Next track", Media::Previous => "Previous track", _ => "Play or pause" }.into())
    }

    fn journal(&self, u: Option<Undo>) {
        self.inner().journal.extend(u);
    }

    async fn rewind(&self, why: &Why<'_>) -> Act<String> {
        let steps = std::mem::take(&mut self.inner().before);
        if steps.is_empty() {
            return Err(Halt::Failed("There’s nothing recent to undo.".into()));
        }
        let mut undone = 0;
        for u in steps.into_iter().rev() {
            halted(why.cancel)?;
            match u {
                Undo::Typed(hwnd, spot) => {
                    // Undo goes to the field that was typed in, or nowhere.
                    let back = blocking(move || window::exists(hwnd) && window::focus(hwnd) && spot.map_or_else(uia::focus_takes_text, |(x, y)| uia::focus_field_at(x, y))).await?;
                    if back && blocking(|| input::chord(&Shortcut::parse("ctrl+z").unwrap())).await? { undone += 1; }
                }
                Undo::Opened => {
                    let Some(t) = self.target().filter(|t| window::is_browser(&t.exe)) else { continue };
                    self.ready(&t).await?;
                    if blocking(|| input::chord(&Shortcut::parse("ctrl+w").unwrap())).await? { undone += 1; }
                }
                Undo::Focused(h) => {
                    if window::exists(h) {
                        blocking(move || window::focus(h)).await?;
                        undone += 1;
                    }
                }
            }
            tokio::time::sleep(Duration::from_millis(150)).await;
        }
        self.note_foreground();
        // Clicks can't be taken back, so this never claims more than it did.
        if undone == 0 { return Err(Halt::Failed("I couldn’t undo that. The window or field it used is gone.".into())); }
        Ok("Undid the typing and windows from the last task".into())
    }

    // ---- Drawing ----

    fn show_marks(&self, t: &Target, items: Vec<(&'static str, Rect, String)>, ttl: u64) {
        let m = window::monitor(t.hwnd).full;
        let items = items.into_iter().map(|(kind, r, text)| Mark { kind, x: r.x - m.x, y: r.y - m.y, w: r.w, h: r.h, text: redact(&text) }).collect();
        self.ui.marks(Some(Marks { monitor: m, items, ttl }));
    }
    /// Shows the halo gliding to a spot, so the user can see what is about to happen.
    pub fn fly(&self, x: i32, y: i32, mood: &'static str, label: &str) {
        if !self.settings.read().unwrap().companion { return; }
        let m = window::monitor(self.target().map_or(0, |t| t.hwnd)).full;
        let c = Companion { monitor: m, x: x - m.x, y: y - m.y, mood, label: redact(label).chars().take(32).collect() };
        self.inner().halo = Some(c.clone());
        self.ui.companion(Some(c));
    }

    /// Types into the window, checking all the while that it is still in front and not a password field.
    pub async fn type_live(&self, t: &Target, back: usize, text: &str, cancel: &CancellationToken) -> Act<()> {
        if self.focus_is_secure(None).await? {
            return Err(Halt::Refused("Blueski won’t interact with a password or secure field.".into()));
        }
        if crate::core::safety::is_dangerous_shell(text) && !self.snapshot().unleashed {
            return Err(Halt::Refused("Blocked a potentially destructive command.".into()));
        }
        let (t, text, c, soft) = (t.clone(), text.to_owned(), cancel.clone(), chat_app(t));
        let spot = blocking(uia::focused_spot).await?;
        self.journal(Some(Undo::Typed(t.hwnd, spot)));
        self.trail(|t| (t.acted, t.unsuitable) = (true, true));
        let ok = blocking(move || input::type_live(back, &text, soft, &|| !c.is_cancelled() && !hook::taken_over() && t.in_front())).await?;
        halted(cancel)?;
        if ok { Ok(()) } else { Err(Halt::Failed("I stopped typing because the window changed.".into())) }
    }

    /// "Type the words you see": they must be on one line of the window right now, and each line is typed once.
    async fn visible_words(&self, text: &str, cancel: &CancellationToken) -> Act<String> {
        let seen = self.observe(cancel).await?;
        let lines: Vec<String> = seen.lines.iter().map(|l| l.0.clone()).collect();
        let words = crate::core::passage::find(text, &lines).ok_or_else(|| Halt::Refused("Those words aren’t on one visible line. Look again and choose 2 to 6 exact words.".into()))?;
        let mut i = self.inner();
        if i.typed.iter().any(|t| t == words.trim()) {
            return Err(Halt::Refused("Those words were already typed.".into()));
        }
        i.typed.push(words.trim().to_owned());
        Ok(words)
    }

    /// Uses the page's own search box, in the same tab.
    async fn search_page(&self, q: &str, t: Target, why: &Why<'_>) -> Act<String> {
        let seen = self.observe(why.cancel).await?;
        let boxes: Vec<&Control> = seen.controls.iter().filter(|c| matches!(c.kind, "text field" | "dropdown") && c.label.to_lowercase().contains("search") && !c.label.to_lowercase().contains("address")).collect();
        let [field] = boxes[..] else { return Err(Halt::Failed("I couldn’t find one search box on this page.".into())) };
        let (f, stop) = (field.clone(), why.cancel.clone());
        blocking(move || { let (x, y) = f.rect.center(); input::glide(x, y, &|| !stop.is_cancelled() && !hook::taken_over()) && input::click(Click::Left) }).await?;
        tokio::time::sleep(Duration::from_millis(120)).await;
        if !blocking(uia::focus_takes_text).await? { return Err(Halt::Failed("The search box didn’t take the cursor.".into())); }
        halted(why.cancel)?;
        blocking(|| input::chord(&Shortcut::parse("ctrl+a").unwrap())).await?;
        self.type_live(&t, 0, q, why.cancel).await?;
        blocking(|| input::chord(&Shortcut::parse("enter").unwrap())).await?;
        Ok(format!("Searched for “{q}”"))
    }

    fn flash(&self, x: i32, y: i32) {
        if let Some(t) = self.target() {
            self.show_marks(&t, vec![("ring", Rect { x, y, w: 0, h: 0 }, String::new())], 500);
        }
    }
    fn preview(&self, cmd: &Command, seen: Option<&Seen>) {
        let (Some(t), Some(s)) = (self.target(), seen) else { return };
        let r = match cmd {
            Command::Press(q) => q.parse::<usize>().ok().and_then(|n| s.controls.get(n.wrapping_sub(1))).map(|c| c.rect),
            Command::ClickAt(_, Some(p)) => t.rect().map(|b| { let (x, y) = p.on_screen(&b); Rect { x: x - 20, y: y - 20, w: 40, h: 40 } }),
            _ => None,
        };
        if let Some(r) = r {
            self.show_marks(&t, vec![("box", r, describe(cmd, seen))], 6000);
        }
    }

    // ---- Running requests ----

    /// Handles anything typed or spoken.
    pub async fn submit(self: &Arc<Self>, text: String) {
        let text = text.trim().chars().take(4000).collect::<String>();
        if text.is_empty() {
            return;
        }
        let paused = self.inner().paused.clone();
        if self.snapshot().busy {
            if speech::is_pause(&text) { return self.pause(); }
            if speech::is_status(&text) {
                let n = self.trail_copy().log.len();
                return self.tell(&format!("Working · {n} step{} done", if n == 1 { "" } else { "s" }));
            }
            if let Some(change) = speech::revision(&text) {
                // Keep what is done so far, and carry on with the change.
                self.pause();
                for _ in 0..200 {
                    if !self.snapshot().busy { break; }
                    tokio::time::sleep(Duration::from_millis(20)).await;
                }
                if self.inner().paused.is_some() { return Box::pin(self.submit(format!("actually {change}"))).await; }
                return Box::pin(self.submit(change)).await;
            }
        } else if let Some(g) = &paused {
            if speech::is_cancel(&text) || matches!(text.to_lowercase().trim_end_matches('.'), "discard" | "cancel task" | "discard task") {
                self.inner().paused = None;
                self.update(|s| s.paused = false);
                return self.tell("The paused task was dropped.");
            }
            if speech::is_status(&text) {
                let n = g.history.len();
                return self.tell(&format!("Paused after {n} step{}. Say “continue”, or ask a question.", if n == 1 { "" } else { "s" }));
            }
        } else if speech::is_pause(&text) {
            return self.tell("There’s nothing to pause.");
        }
        self.note_foreground();
        if self.live_task(&text) || self.sound_rule(&text) {
            return;
        }
        let private = self.snapshot().private;
        let (work, seen) = self.understand(&text, paused.as_ref());
        if matches!(&work, Work::Steps(s, _) if matches!(s[..], [Command::Stop])) {
            return self.stop("Stopped.");
        }
        if let Work::Say(t) = work {
            return self.warn(&t);
        }
        // A new request replaces whatever is running.
        let cancel = CancellationToken::new();
        {
            let mut i = self.inner();
            if let Some(c) = i.cancel.replace(cancel.clone()) {
                c.cancel();
            }
            i.numbers = false;
            // A question on the side leaves the paused task where it is.
            if !matches!(&work, Work::Goal(g, _) if g.read_only) { i.paused = None; }
        }
        let _one = self.running.lock().await;
        if cancel.is_cancelled() {
            return;
        }
        if let Some(c) = self.inner().check.take() { c.cancel(); }
        self.ui.marks(None);
        self.update(|s| {
            (s.busy, s.paused, s.attention, s.step, s.badge) = (true, false, false, 0, "");
            s.controls.clear();
            s.answer.clear();
            s.note.clear();
            s.status = "Working…".into();
        });
        {
            let mut i = self.inner();
            let done = std::mem::take(&mut i.journal);
            if !done.is_empty() { i.before = done; }
            i.trail = Trail::default();
            i.typed.clear();
        }
        let result = {
            let _acting = Acting::new();
            self.run(work, seen, &text, &cancel).await
        };
        let halo = self.inner().halo.take();
        if let Some(h) = halo.filter(|_| !cancel.is_cancelled()) {
            self.ui.companion(Some(Companion { mood: match &result { Ok(_) => "done", Err(Halt::TakenOver) => "paused", Err(_) => "error" }, label: String::new(), ..h }));
        }
        self.ui.companion(None);
        self.finish(&text, result, &cancel, private);
    }

    async fn run(self: &Arc<Self>, work: Work, seen: Option<Arc<Seen>>, text: &str, cancel: &CancellationToken) -> Act<String> {
        match work {
            Work::Say(t) => Err(Halt::Failed(t)),
            Work::Steps(steps, name) => {
                if let Some(n) = name { self.update(|s| s.status = format!("Routine · {n}")); }
                self.run_steps(steps, seen, text, cancel).await
            }
            Work::Replay(r, steps) => {
                // A saved shortcut can go stale. Then it is forgotten, and the brain does the task.
                match self.run_steps(steps, None, text, cancel).await {
                    Err(Halt::Refused(_) | Halt::Failed(_)) => {
                        self.reflexes.forget(&r.id);
                        let mut g = self.goal(text);
                        g.hint = "A remembered way of doing this no longer works. Look at the screen and do it afresh.".into();
                        self.run_goal(g, cancel).await
                    }
                    r => r,
                }
            }
            Work::Write(g) => match self.write_live(&g, cancel).await {
                Some(r) => r,
                None => self.run_goal(g, cancel).await,
            },
            Work::Goal(mut g, lead) => {
                if let Some(c) = lead {
                    let what = describe(&c, None);
                    self.update(|s| (s.step, s.note) = (1, what.clone()));
                    if self.act(c, &Why { request: text, seen: None, cancel, approved: false }).await.is_ok() {
                        g.history.push(what);
                        tokio::time::sleep(Duration::from_millis(500)).await;
                    }
                    halted(cancel)?;
                }
                self.run_goal(g, cancel).await
            }
        }
    }

    /// Decides how a request will be handled, without doing anything yet.
    fn understand(&self, text: &str, paused: Option<&Goal>) -> (Work, Option<Arc<Seen>>) {
        if let Some(p) = paused {
            let mut g = p.clone();
            if speech::is_resume(text) {
                g.hint = "The task was paused and the user may have changed things. Look again before acting, and only do what is left.".into();
                return (Work::Goal(g, None), None);
            }
            if let Some(change) = speech::revision(text) {
                g.request = format!("{}\nUser update: {change}", g.request);
                g.hint = "Apply the user’s update from here. Never repeat finished steps.".into();
                return (Work::Goal(g, None), None);
            }
            if speech::is_side_question(text) {
                let mut q = self.goal(text);
                (q.read_only, q.learnable) = (true, false);
                q.about = format!("{}\nThe question is about a paused task: {} (done so far: {})", q.about, clip(&p.request), if p.history.is_empty() { "nothing".into() } else { p.history.join("; ") });
                return (Work::Goal(q, None), None);
            }
        }
        let (set, now) = (self.settings.read().unwrap().clone(), self.snapshot());
        let no_brain = brain::problem(&set.config());
        let (numbers, seen, recent, target) = {
            let i = self.inner();
            (i.numbers, i.seen.clone(), i.last_scroll.filter(|(_, at)| at.elapsed() < Duration::from_secs(15)), i.target.clone())
        };
        let here = seen.as_ref().filter(|s| target.as_ref().is_some_and(|t| t.hwnd == s.target.hwnd && t.title == s.target.title));
        let host = here.and_then(|s| url::Url::parse(&s.obs.url).ok()).and_then(|u| u.host_str().map(str::to_owned));
        let installed = |n: &str| apps::find(n).is_some();
        let ctx = |loose| Ctx { recent_scroll: recent.is_some(), last_down: recent.is_none_or(|(p, _)| p > 0), numbers_shown: numbers, host: host.as_deref(), installed: &installed, loose };
        match self.routines.find(text, &ctx(true)) {
            Some(Ok((name, steps))) => return (Work::Steps(steps, Some(name)), None),
            Some(Err(e)) => return (Work::Say(e), None),
            None => {}
        }
        let mut steps = command::plan(text, &ctx(false));
        if steps.is_empty() && no_brain.is_some() { steps = command::plan(text, &ctx(true)); }
        if let [Command::CameraTask(q)] = &steps[..] {
            return match no_brain { Some(p) => (Work::Say(p), None), None => (Work::Steps(vec![Command::CameraTask(q.clone())], None), None) };
        }
        if !steps.is_empty() {
            return (Work::Steps(steps, None), seen.filter(|_| numbers));
        }
        let app = target.as_ref().map_or("", |t| t.app.as_str());
        if set.learn && !now.private && now.mode.acts() {
            let h = host.as_deref().unwrap_or("").trim_start_matches("www.");
            if let Some((r, c)) = self.reflexes.find(text, app, h).and_then(|r| r.commands().map(|c| (r, c))) {
                return (Work::Replay(r, c), None);
            }
        }
        if let Some(p) = no_brain { return (Work::Say(p), None); }
        let g = self.goal(text);
        if command::is_generative_write(text) {
            return (Work::Write(g), None);
        }
        let lead = if now.mode == Mode::Drive && !set.ask { command::lead(text, &ctx(false)) } else { None };
        (Work::Goal(g, lead), None)
    }

    fn goal(&self, request: &str) -> Goal {
        let private = self.snapshot().private;
        let host = self.snapshot().host;
        let i = self.inner();
        let app = i.target.as_ref().map(|t| (t.app.clone(), t.exe.clone())).unwrap_or_default();
        let mut about = Vec::new();
        if !private {
            if let Some(n) = self.notes.get(&app.1) { about.push(format!("The user’s note about {}: {}", app.0, n.chars().take(400).collect::<String>())); }
            let c = i.memory.context();
            if !c.is_empty() { about.push(c); }
        }
        Goal {
            request: request.to_owned(),
            previous: if private { vec![] } else { i.memory.turns() },
            about: about.join("\n"),
            start: (app.0, host),
            learnable: !private && !command::is_copy_prompt(request) && !command::is_generative_write(request),
            ..Default::default()
        }
    }

    fn finish(&self, request: &str, result: Act<String>, cancel: &CancellationToken, private: bool) {
        {
            let mut i = self.inner();
            // A newer request may already own this slot.
            if !cancel.is_cancelled() {
                i.cancel = None;
            }
        }
        self.update(|s| (s.busy, s.thinking, s.note, s.camera) = (false, false, String::new(), s.camera.take().filter(|c| !c.count)));
        let waiting = self.inner().paused.is_some();
        match result {
            Ok(said) => {
                let now = self.snapshot();
                let answer = if now.answer.is_empty() { &said } else { &now.answer };
                if !private && !now.private {
                    self.inner().memory.add(request, answer, &now.app, &now.host);
                }
                let trail = self.trail_copy();
                let quiet = self.settings.read().unwrap().quiet && now.answer.is_empty() && trail.acted && !trail.failed && speech::quiet_reply(request, &said);
                if quiet { self.whisper(&said) } else { self.tell(&said) }
                if now.speak && !quiet {
                    self.ui.speak(answer);
                }
                if waiting { self.update(|s| s.paused = true); }
            }
            Err(Halt::Stopped) => {
                if !cancel.is_cancelled() {
                    self.tell("Stopped.");
                }
            }
            Err(Halt::TakenOver) => {
                self.update(|s| s.paused = waiting);
                self.tell(if waiting { "Paused because you took over. Say “continue” to carry on." } else { "Stopped because you took over." });
            }
            Err(h) => {
                let t = h.text();
                self.warn(&t);
                self.update(|s| (s.badge, s.paused) = (if s.badge.is_empty() { "" } else { "attention" }, waiting));
                if self.snapshot().speak { self.ui.speak(&t); }
            }
        }
    }

    pub fn pause(&self) {
        // Handled like a takeover: the task is kept and can continue.
        hook::take_over();
    }

    pub fn clear_controls(&self) {
        self.inner().numbers = false;
        self.ui.marks(None);
        self.update(|s| s.controls.clear());
        self.tell("Labels cleared.");
    }

    /// Does what is written in a photo the user has just taken.
    pub async fn read_photo(self: &Arc<Self>, jpeg: Vec<u8>) {
        self.stop("");
        let cancel = CancellationToken::new();
        self.begin(cancel.clone());
        let _one = self.running.lock().await;
        let text = "Read and do the tasks written in what I am holding.";
        self.update(|s| {
            (s.busy, s.step, s.badge, s.camera) = (true, 0, "", None);
            s.answer.clear();
            s.status = "Reading the photo…".into();
        });
        {
            let mut i = self.inner();
            i.trail = Trail::default();
            i.typed.clear();
        }
        let mut g = self.goal(text);
        (g.photo, g.learnable) = (Some(Arc::new(jpeg)), false);
        let private = self.snapshot().private;
        let cfg = self.settings.read().unwrap().config();
        let result = match brain::problem(&cfg) {
            Some(p) => Err(Halt::Failed(p)),
            None => {
                let _acting = Acting::new();
                self.run_goal(g, &cancel).await
            }
        };
        self.ui.companion(None);
        self.finish(text, result, &cancel, private);
    }

    pub async fn save_photo(&self, jpeg: Vec<u8>) -> Result<(), String> {
        let saved = tokio::task::spawn_blocking(move || {
            let img = image::load_from_memory(&jpeg).map_err(|_| "The photo couldn’t be read.")?.to_rgb8();
            let to = files::unique(&files::resolve("Pictures")?.join(format!("Blueski photo {}.png", timestamp())));
            img.save(&to).map_err(|_| "The photo couldn’t be saved.")?;
            apps::write_clipboard_image(&img);
            Ok::<_, String>(to)
        }).await.map_err(|_| "The photo couldn’t be saved.")??;
        *self.last_file.lock().unwrap() = Some(saved.clone());
        self.remember_file(&saved.to_string_lossy());
        self.update(|s| s.camera = None);
        self.tell("Saved the photo to Pictures and copied it.");
        Ok(())
    }

    pub fn set_private(&self, on: bool) {
        if on {
            let mut i = self.inner();
            i.memory.clear();
            i.paused = None;
        }
        self.update(|s| s.private = on);
    }

    async fn run_steps(self: &Arc<Self>, steps: Vec<Command>, mut seen: Option<Arc<Seen>>, request: &str, cancel: &CancellationToken) -> Act<String> {
        let mut said = String::new();
        let count = steps.len();
        for (n, c) in steps.into_iter().enumerate() {
            self.update(|s| (s.step, s.note) = (n + 1, describe(&c, seen.as_deref())));
            match c {
                Command::Ask(q) => return self.run_goal(self.goal(&q), cancel).await,
                Command::CameraTask(q) => {
                    let mut g = self.goal(&q);
                    g.learnable = false;
                    g.photo = Some(Arc::new(self.photo("Hold it steady", cancel).await?));
                    return self.run_goal(g, cancel).await;
                }
                _ => {}
            }
            let opens = matches!(c, Command::Open(_) | Command::Visit(_));
            said = self.act(c, &Why { request, seen: seen.take(), cancel, approved: false }).await?;
            if n + 1 < count {
                tokio::time::sleep(Duration::from_millis(if opens { 900 } else { 180 })).await;
            }
        }
        Ok(said)
    }

    /// Prepares the first reply for a request the user is still speaking. Looks, but never acts.
    pub fn draft(self: &Arc<Self>, request: String) {
        let set = self.settings.read().unwrap().clone();
        let cfg = set.config();
        let now = self.snapshot();
        let quick = set.continuous && cfg.kind.runs_lines() && now.mode == Mode::Drive && !now.ask && !now.busy && now.approval.is_none() && self.inner().paused.is_none();
        if !quick || brain::problem(&cfg).is_some() || request.split_whitespace().count() < 3 || speech::is_incomplete(&request) || command::is_generative_write(&request)
            || !matches!(self.understand(&request, None).0, Work::Goal(_, None))
        {
            return;
        }
        let key = crate::goal::draft_key(&request);
        let slot = Arc::new(tokio::sync::Mutex::new(None));
        // Locked before anyone can find it, so a request that arrives early waits for the answer.
        let Ok(mut out) = slot.clone().try_lock_owned() else { return };
        self.inner().draft = Some(slot.clone());
        let me = self.clone();
        tokio::spawn(async move {
            let cancel = CancellationToken::new();
            let mine = |me: &Arc<Self>| me.inner().draft.as_ref().is_some_and(|d| Arc::ptr_eq(d, &slot));
            let work = async {
                let seen = me.observe(&cancel).await.ok()?;
                let goal = me.goal(&request);
                let read_only = crate::core::plan::is_question(&request);
                let (system, prompt) = (crate::goal::lines_system(&set.preferences, now.unleashed, read_only), crate::goal::first_prompt(&goal, &seen));
                let ask = brain::Ask { system: &system, context: &prompt, schema: None, image: seen.jpeg.as_deref(), history: &[], chain: "draft" };
                let allowed: &[&str] = if read_only { &["done", "answer"] } else { crate::core::dsl::ACTIONS };
                let raw = me.brains.ask(&cfg, &ask, &cancel).await.ok()?;
                let mut l = crate::core::dsl::Lines::new(allowed);
                let mut items = l.feed(&raw);
                items.extend(l.finish());
                items.truncate(6);
                (!items.is_empty()).then(|| crate::goal::Draft { key, seen, prompt, raw, items, at: Instant::now() })
            };
            // Given up as soon as the user says something else.
            let gone = async { while mine(&me) { tokio::time::sleep(Duration::from_millis(40)).await; } };
            tokio::select! { d = work => *out = d, _ = gone => {} }
        });
    }

    pub async fn take_draft(&self, request: &str) -> Option<crate::goal::Draft> {
        let slot = self.inner().draft.clone()?;
        // Left in place while waiting, since removing it would cancel the work.
        let d = tokio::time::timeout(Duration::from_secs(8), slot.lock()).await.ok()?.take();
        self.inner().draft = None;
        d.filter(|d| d.key == crate::goal::draft_key(request) && d.at.elapsed() < Duration::from_secs(8) && self.target().is_some_and(|t| t.hwnd == d.seen.target.hwnd && t.title == d.seen.target.title))
    }

    // ---- For live voice and MCP ----

    /// Runs one approved MCP action or a set of live steps, one at a time with everything else.
    pub async fn exclusively<T>(&self, cancel: &CancellationToken, f: impl std::future::Future<Output = T>) -> Act<T> {
        let _one = tokio::select! { l = self.running.lock() => l, _ = cancel.cancelled() => return Err(Halt::Stopped) };
        self.update(|s| s.busy = true);
        let r = {
            let _acting = Acting::new();
            f.await
        };
        self.update(|s| (s.busy, s.note) = (false, String::new()));
        Ok(r)
    }

    pub async fn after(&self, seen: Option<&Seen>, long: bool, cancel: &CancellationToken) -> Act<Option<frame::Change>> {
        self.settle(seen, long, cancel).await
    }
}

/// What a request turned out to be.
enum Work {
    Steps(Vec<Command>, Option<String>),
    Replay(Reflex, Vec<Command>),
    Goal(Goal, Option<Command>),
    Write(Goal),
    Say(String),
}

pub const READY: &str = "Describe a task or ask about this window.";

pub fn clip(s: &str) -> String {
    s.chars().take(170).collect()
}

pub fn empty_view() -> Seen {
    let target = Target { hwnd: 0, pid: 0, title: String::new(), exe: String::new(), app: "Desktop".into() };
    Seen { target, bounds: Rect::default(), obs: Observation { app: "Desktop".into(), ..Default::default() }, controls: vec![], lines: vec![], grid: None, jpeg: None, picture: None, secure: false, focus_secure: false }
}

pub fn timestamp() -> String {
    let t = unsafe { windows::Win32::System::SystemInformation::GetLocalTime() };
    format!("{}-{:02}-{:02} {:02}.{:02}.{:02}", t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond)
}

/// Blacks out secrets and planted instructions. Returns the ordinary lines, and whether any instructions were found.
pub fn scrub(img: &mut image::RgbImage) -> (Vec<ocr::Line>, bool) {
    let mut injection = false;
    let mut kept = Vec::new();
    for l in ocr::read(img).unwrap_or_default() {
        let bad = is_injection(&l.text);
        injection |= bad;
        if bad || contains_secret(&l.text) {
            capture::black_out(img, Rect { x: l.rect.x - 3, y: l.rect.y - 3, w: l.rect.w + 6, h: l.rect.h + 6 });
        } else {
            kept.push(l);
        }
    }
    (kept, injection)
}

/// Controls, text and a picture of the window, with passwords, secrets and planted instructions blacked out.
fn look(target: Target, vision: bool) -> Result<Seen, String> {
    let bounds = target.rect().ok_or("That window is minimised.")?;
    let hwnd = target.hwnd;
    let (scan, image) = std::thread::scope(|s| {
        let scan = s.spawn(move || uia::scan(hwnd).unwrap_or_default());
        let image = if vision { capture::window(hwnd) } else { None };
        (scan.join().unwrap_or_default(), image)
    });
    let mut lines = Vec::new();
    let mut injection = scan.controls.iter().any(|c| is_injection(&c.label));
    let (mut grid, mut jpeg, mut picture) = (None, None, None);
    let labels: Vec<(String, Point)> = scan.controls.iter().map(|c| (c.label.clone(), c.at)).collect();
    // While a password field has focus, no picture is kept at all.
    if let Some(mut img) = image.filter(|_| !scan.focus_secure) {
        grid = Some(frame::sample(&img));
        for r in &scan.secure {
            capture::black_out(&mut img, Rect { x: r.x - bounds.x - 2, y: r.y - bounds.y - 2, w: r.w + 4, h: r.h + 4 });
        }
        let (kept, bad) = scrub(&mut img);
        injection |= bad;
        lines.extend(kept.into_iter().map(|l| (l.text, Rect { x: l.rect.x + bounds.x, y: l.rect.y + bounds.y, ..l.rect })));
        jpeg = Some(capture::jpeg(&capture::annotate(&capture::shrink(&img, 1366), &labels), 72));
        picture = Some(Arc::new(img));
    }
    let texts = lines.iter().map(|(t, r)| { let (x, y) = r.center(); (t.clone(), Point::from_screen(x, y, &bounds)) }).collect();
    let focus = if scan.focus_secure { "password field".into() } else { scan.focus };
    let obs = Observation { app: target.app.clone(), title: target.title.clone(), url: scan.url, focus, controls: labels, texts, has_image: jpeg.is_some(), injection };
    Ok(Seen { target, bounds, obs, controls: scan.controls, lines, grid, jpeg, picture, secure: !scan.secure.is_empty(), focus_secure: scan.focus_secure })
}
