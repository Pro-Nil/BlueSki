//! Runs live camera and window tasks. Hands and faces are found on this PC; pictures leave it only after a yes.
use crate::brain::Ask;
use crate::core::frame;
use crate::core::keys::{Point, Rect};
use crate::core::plan::parse_batch;
use crate::core::watch::{self, Marks, Rule, Sample, Source};
use crate::session::{Act, Camera, Halt, Mark, Session};
use crate::win::{capture, window};
use serde::Serialize;
use serde_json::json;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct Badge {
    pub text: String,
    /// Fractions of the picture, from the top left.
    pub x: f64,
    pub y: f64,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Shown {
    pub camera: bool,
    pub brain: String,
    pub note: String,
    pub badges: Vec<Badge>,
    /// Waiting for the user to allow pictures to be sent.
    pub asking: bool,
    pub sharing: bool,
    pub sent: u32,
}

enum News {
    Marks(Marks),
    Picture(Vec<u8>),
    Yes,
    Failed(String),
}

#[derive(Default)]
pub struct Slot(Mutex<Option<(CancellationToken, mpsc::UnboundedSender<News>)>>);

impl Slot {
    pub fn stop(&self) {
        if let Some((c, _)) = self.0.lock().unwrap().take() { c.cancel(); }
    }
    fn send(&self, n: News) {
        if let Some((_, tx)) = &*self.0.lock().unwrap() { let _ = tx.send(n); }
    }
    pub fn marks(&self, m: Marks) { self.send(News::Marks(m)); }
    pub fn picture(&self, jpeg: Vec<u8>) { self.send(News::Picture(jpeg)); }
    pub fn allow(&self) { self.send(News::Yes); }
    pub fn failed(&self, why: String) { self.send(News::Failed(why)); }
}

const FRAMES: u32 = 30;
const SHARE_FOR: Duration = Duration::from_secs(120);

impl Session {
    /// Starts a live task if that is what the words ask for.
    pub fn live_task(self: &Arc<Self>, text: &str) -> bool {
        let s = self.snapshot();
        let Some(source) = watch::source(text, s.camera.is_some(), &s.app) else { return false };
        let cfg = self.settings.read().unwrap().config();
        if let Some(p) = crate::brain::problem(&cfg) { self.warn(&p); return true; }
        if s.private || !s.mode.acts() { self.warn("Live tasks need Drive or Background mode, with Private Session off."); return true; }
        let target = self.target().filter(|t| t.alive());
        if source == Source::Window && target.as_ref().is_none_or(|t| self.is_private(t)) { self.warn("Click the window you want me to watch first."); return true; }
        self.stop("");
        let cancel = CancellationToken::new();
        let (tx, rx) = mpsc::unbounded_channel();
        *self.task.0.lock().unwrap() = Some((cancel.clone(), tx));
        let brain = cfg.kind.name().to_owned();
        self.update(|s| {
            s.answer.clear();
            s.camera = (source == Source::Camera).then(|| Camera { hint: String::new(), count: false });
            s.task = Some(Shown { camera: source == Source::Camera, note: format!("Planning with {brain}. No pictures are shared."), brain, badges: vec![], asking: false, sharing: false, sent: 0 });
        });
        let (me, text) = (self.clone(), text.to_owned());
        tokio::spawn(async move {
            let r = tokio::select! { r = me.watch(&text, source, target, rx, &cancel) => r, _ = cancel.cancelled() => return };
            let badges = me.snapshot().task.map(|t| t.badges.into_iter().map(|b| b.text).collect::<Vec<_>>().join(" · ")).unwrap_or_default();
            me.task.stop();
            me.ui.marks(None);
            me.update(|s| (s.task, s.camera) = (None, None));
            match r {
                Ok(()) => { me.update(|s| s.answer = badges); me.tell("The live task has finished."); }
                Err(h) => me.warn(&h.text()),
            }
        });
        true
    }

    fn task_note(&self, f: impl FnOnce(&mut Shown)) {
        self.update(|s| if let Some(t) = &mut s.task { f(t) });
    }

    async fn watch(self: &Arc<Self>, text: &str, source: Source, target: Option<window::Target>, mut rx: mpsc::UnboundedReceiver<News>, cancel: &CancellationToken) -> Act<()> {
        let cfg = self.settings.read().unwrap().config();
        let ask = Ask { system: watch::SPEC, context: text, schema: Some(schema(watch::ACTIONS, 4)), image: None, history: &[], chain: "live" };
        let reply = self.brains.ask(&cfg, &ask, cancel).await.map_err(Halt::Failed)?;
        let plan = parse_batch(&reply, watch::ACTIONS).ok_or_else(|| Halt::Failed(format!("{} didn’t give a usable plan. Try saying it another way.", cfg.kind.name())))?;
        if !plan.steps.iter().any(|s| s.action == "observe") {
            let rules: Vec<Rule> = plan.steps.iter().map(Rule::read).collect::<Option<_>>().ok_or_else(|| Halt::Failed("I couldn’t turn that into something to measure. Try saying it another way.".into()))?;
            let note = if plan.note.is_empty() { "Tracking on this PC".into() } else { plan.note };
            self.task_note(|t| t.note = note);
            return self.measure(rules, source, target, rx).await;
        }
        // Anything beyond hands and faces needs the brain to see pictures, so the user decides.
        let what = if source == Source::Camera { "camera" } else { "window" };
        self.task_note(|t| (t.asking, t.note) = (true, format!("Share up to {FRAMES} {what} pictures with {} over the next two minutes? Your provider’s fees and data rules apply.", cfg.kind.name())));
        let yes = async { while let Some(n) = rx.recv().await { match n { News::Yes => return Ok(()), News::Failed(w) => return Err(Halt::Failed(w)), _ => {} } } Err(Halt::Stopped) };
        tokio::time::timeout(Duration::from_secs(30), yes).await.map_err(|_| Halt::Failed("No pictures were shared, because there was no answer.".into()))??;
        self.task_note(|t| (t.asking, t.sharing, t.note) = (false, true, "Waiting for something to see…".into()));
        self.observe_live(text, source, target, rx, &cfg, cancel).await
    }

    fn still_there(&self, t: &Option<window::Target>) -> Act<(isize, Rect)> {
        let t = t.as_ref().ok_or(Halt::Stopped)?;
        // The title is read again, since a browser may have moved to a private page.
        let now = window::describe(t.hwnd).filter(|n| !self.is_private(n)).ok_or_else(|| Halt::Failed("The window I was watching has closed or changed.".into()))?;
        Ok((now.hwnd, now.rect().ok_or_else(|| Halt::Failed("The window I was watching is minimised.".into()))?))
    }

    async fn measure(&self, mut rules: Vec<Rule>, source: Source, target: Option<window::Target>, mut rx: mpsc::UnboundedReceiver<News>) -> Act<()> {
        let start = Instant::now();
        let mut last = Instant::now();
        loop {
            if source == Source::Window {
                let (hwnd, _) = self.still_there(&target)?;
                let pic = tokio::task::spawn_blocking(move || capture::window(hwnd).map(|i| capture::jpeg(&capture::shrink(&i, 800), 80))).await.ok().flatten();
                if let Some(p) = pic { self.ui.send("analyze", json!(crate::voice::encode(&p))); }
            }
            let n = match tokio::time::timeout(Duration::from_secs(4), rx.recv()).await {
                Ok(Some(n)) => n,
                Ok(None) => return Err(Halt::Stopped),
                Err(_) if last.elapsed() > Duration::from_secs(12) => return Err(Halt::Failed("The picture stopped coming. Check that no other app is using the camera.".into())),
                Err(_) => continue,
            };
            let m = match n { News::Marks(m) => m, News::Failed(w) => return Err(Halt::Failed(w)), _ => continue };
            last = Instant::now();
            let (s, t, count) = (Sample::read(&m), start.elapsed().as_secs_f64(), rules.len());
            let badges: Vec<Badge> = rules.iter_mut().enumerate().filter_map(|(i, r)| {
                let (text, at) = r.draw(&s, t)?;
                let (x, y) = at.unwrap_or(((2 * i + 1) as f64 / (2 * count) as f64, 0.18));
                Some(Badge { text, x: x.clamp(0.03, 0.97), y: y.clamp(0.025, 0.97) })
            }).collect();
            if source == Source::Window { let (h, r) = self.still_there(&target)?; self.pin(h, r, &badges); }
            self.task_note(|t| t.badges = badges);
            if source == Source::Window { tokio::time::sleep(Duration::from_millis(40)).await; }
        }
    }

    fn pin(&self, hwnd: isize, r: Rect, badges: &[Badge]) {
        let m = window::monitor(hwnd).full;
        let items = badges.iter().map(|b| Mark { kind: "pin", x: r.x - m.x + (b.x * r.w as f64) as i32, y: r.y - m.y + (b.y * r.h as f64) as i32, w: 0, h: 0, text: b.text.clone() }).collect();
        self.ui.marks(Some(crate::session::Marks { monitor: m, items, ttl: 1500 }));
    }

    async fn observe_live(&self, text: &str, source: Source, target: Option<window::Target>, mut rx: mpsc::UnboundedReceiver<News>, cfg: &crate::brain::Config, cancel: &CancellationToken) -> Act<()> {
        let (end, mut sent, mut failures, mut before) = (Instant::now() + SHARE_FOR, 0u32, 0u32, "No observations yet.".to_owned());
        let mut last: Option<Vec<u8>> = None;
        while Instant::now() < end && sent < FRAMES {
            tokio::time::sleep(Duration::from_millis(250 << failures)).await;
            let img = if source == Source::Window {
                let (hwnd, _) = self.still_there(&target)?;
                tokio::task::spawn_blocking(move || capture::window(hwnd).map(|mut i| { crate::session::scrub(&mut i); i })).await.ok().flatten()
            } else {
                self.ui.send("camera-still", json!(null));
                let wait = async { while let Some(n) = rx.recv().await { match n { News::Picture(p) => return Ok(Some(p)), News::Failed(w) => return Err(Halt::Failed(w)), _ => {} } } Ok(None) };
                let p = tokio::time::timeout(Duration::from_secs(6), wait).await.map_err(|_| Halt::Failed("The camera stopped responding.".into()))??;
                p.and_then(|p| image::load_from_memory(&p).ok()).map(|i| i.to_rgb8())
            };
            let Some(img) = img else { continue };
            let grid = frame::sample(&img);
            // Nothing new to see costs nothing.
            if last.as_ref().is_some_and(|l| frame::diff(l, &grid, 12).is_none_or(|c| c.fraction < 0.012)) { continue; }
            last = Some(grid);
            sent += 1;
            self.task_note(|t| t.sent = sent);
            let jpeg = capture::jpeg(&capture::shrink(&img, 800), 74);
            let context = format!("Goal: {}\nPrevious data: {before}", text.chars().take(1000).collect::<String>());
            let ask = Ask { system: watch::OBSERVE, context: &context, schema: Some(schema(&["label"], 4)), image: Some(&jpeg), history: &[], chain: "live" };
            let badges = self.brains.ask(cfg, &ask, cancel).await.ok().and_then(|r| parse_batch(&r, &["label"])).and_then(|b| {
                let badges = b.steps.iter().map(|s| { let (p, t) = s.argument.split_once('|')?; let p = Point::parse(p)?; Some(Badge { text: t.trim().chars().take(64).collect(), x: p.x as f64 / 1000.0, y: p.y as f64 / 1000.0 }) }).collect::<Option<Vec<_>>>()?;
                Some((badges, b.note, b.steps))
            });
            let Some((badges, note, steps)) = badges else {
                failures += 1;
                if failures > 2 { return Err(Halt::Failed(format!("{} couldn’t follow what was happening.", cfg.kind.name()))); }
                // The same scene may be tried again.
                last = None;
                continue;
            };
            failures = 0;
            before = format!("{note} {}", steps.iter().map(|s| s.argument.as_str()).collect::<Vec<_>>().join(" / "));
            if source == Source::Window { let (h, r) = self.still_there(&target)?; self.pin(h, r, &badges); }
            self.task_note(|t| (t.badges, t.note) = (badges, crate::core::redact::redact(&note)));
        }
        Ok(())
    }
}

fn schema(actions: &[&str], max: usize) -> serde_json::Value {
    let mut s = crate::core::plan::schema(actions);
    s["properties"]["steps"]["maxItems"] = json!(max);
    s
}
