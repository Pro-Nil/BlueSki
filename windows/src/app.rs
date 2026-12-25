//! The visible app: windows, tray, talk key and the commands the interface may call.
use crate::brain::Kind;
use crate::bridge;
use crate::core::keys::{Rect, Shortcut};
use crate::core::plan;
use crate::core::safety::Mode;
use crate::session::{Companion, Marks, Mic, Session, State, Ui};
use crate::settings::{data_dir, LiveProvider, Settings};
use crate::voice::stt::{self, Model};
use crate::{sounds, update};
use crate::win::{self, hook, input, secrets, window};
use serde::Serialize;
use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, AtomicIsize, AtomicU64, Ordering::Relaxed};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tauri::menu::{Menu, MenuItem, PredefinedMenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Emitter, Manager, PhysicalPosition, WebviewUrl, WebviewWindow, WebviewWindowBuilder};
use tokio_util::sync::CancellationToken;
use windows::Win32::Foundation::HWND;
use windows::Win32::UI::WindowsAndMessaging::*;

const WIDTH: f64 = 500.0;
const HEIGHT: f64 = 720.0;
const BROWSER_ARGS: &str = "--disable-features=msWebOOUI,msPdfOOUI,msSmartScreenProtection --autoplay-policy=no-user-gesture-required";

/// Window handles and hit areas, shared with the pointer watcher.
#[derive(Default)]
struct Shell {
    main: AtomicIsize,
    overlay: AtomicIsize,
    /// Parts of the main window that react to the mouse, in window pixels.
    hits: Mutex<Vec<Rect>>,
    aside: AtomicBool,
    marks: AtomicU64,
    marks_on: AtomicBool,
    halo_on: AtomicBool,
    halo: AtomicU64,
    /// Dragging the tray panel away or clicking elsewhere closes it.
    popover: AtomicIsize,
    drawer: AtomicBool,
    mcp: Mutex<Option<CancellationToken>>,
}

struct Desktop {
    app: AppHandle,
    shell: Arc<Shell>,
}

fn handle(v: isize) -> HWND {
    HWND(v as *mut _)
}

fn set_style(hwnd: isize, add: u32, remove: u32) {
    unsafe {
        let old = GetWindowLongPtrW(handle(hwnd), GWL_EXSTYLE);
        let new = (old | add as isize) & !(remove as isize);
        if new != old {
            SetWindowLongPtrW(handle(hwnd), GWL_EXSTYLE, new);
        }
    }
}

/// Alt on its own asks a window to open its menu. Ours has none, and would sit waiting for one, frozen.
fn no_menu(hwnd: isize) {
    use windows::Win32::Foundation::{LPARAM, LRESULT, WPARAM};
    use windows::Win32::UI::Shell::{DefSubclassProc, SetWindowSubclass};
    unsafe extern "system" fn proc(w: HWND, m: u32, wp: WPARAM, lp: LPARAM, _: usize, _: usize) -> LRESULT {
        if m == WM_SYSCOMMAND && (wp.0 & 0xFFF0) as u32 == SC_KEYMENU { LRESULT(0) } else { DefSubclassProc(w, m, wp, lp) }
    }
    unsafe {
        let _ = SetWindowSubclass(handle(hwnd), Some(proc), 1, 0);
    }
}

impl Desktop {
    fn emit(&self, name: &str, payload: impl Serialize + Clone) {
        let _ = self.app.emit(name, payload);
    }
    fn cover(&self, r: Rect) {
        unsafe {
            let _ = SetWindowPos(handle(self.shell.overlay.load(Relaxed)), Some(HWND_TOPMOST), r.x, r.y, r.w, r.h, SWP_NOACTIVATE | SWP_SHOWWINDOW);
        }
    }
}

impl Shell {
    /// The overlay stays only while it has something to show.
    fn uncover(&self) {
        if !self.marks_on.load(Relaxed) && !self.halo_on.load(Relaxed) {
            unsafe {
                let _ = ShowWindow(handle(self.overlay.load(Relaxed)), SW_HIDE);
            }
        }
    }
}

impl Ui for Desktop {
    fn state(&self, s: &State) {
        self.emit("state", s);
    }

    fn marks(&self, m: Option<Marks>) {
        let id = self.shell.marks.fetch_add(1, Relaxed) + 1;
        self.shell.marks_on.store(m.is_some(), Relaxed);
        let Some(m) = m else {
            self.emit("marks", Value::Null);
            return self.shell.uncover();
        };
        let ttl = m.ttl;
        self.cover(m.monitor);
        self.emit("marks", m);
        let (app, shell) = (self.app.clone(), self.shell.clone());
        tauri::async_runtime::spawn(async move {
            tokio::time::sleep(Duration::from_millis(ttl)).await;
            // Only the newest set of marks may hide the overlay.
            if shell.marks.load(Relaxed) == id {
                shell.marks_on.store(false, Relaxed);
                let _ = app.emit("marks", Value::Null);
                shell.uncover();
            }
        });
    }

    fn companion(&self, c: Option<Companion>) {
        let id = self.shell.halo.fetch_add(1, Relaxed) + 1;
        if let Some(c) = c {
            self.shell.halo_on.store(true, Relaxed);
            self.cover(c.monitor);
            return self.emit("halo", c);
        }
        if !self.shell.halo_on.load(Relaxed) { return; }
        let (app, shell) = (self.app.clone(), self.shell.clone());
        tauri::async_runtime::spawn(async move {
            // Left a moment, so its last colour can be seen.
            tokio::time::sleep(Duration::from_millis(900)).await;
            if shell.halo.load(Relaxed) == id {
                shell.halo_on.store(false, Relaxed);
                let _ = app.emit("halo", Value::Null);
                shell.uncover();
            }
        });
    }

    fn cue(&self, name: &str) {
        self.emit("cue", name.to_owned());
    }
    fn send(&self, name: &str, value: Value) {
        self.emit(name, value);
    }

    fn speak(&self, text: &str) {
        self.emit("speak", text.to_owned());
    }

    fn mic(&self, m: Mic) {
        self.emit("mic", matches!(m, Mic::Open));
    }

    fn step_aside(&self, on: bool) {
        self.shell.aside.store(on, Relaxed);
        if on {
            set_style(self.shell.main.load(Relaxed), WS_EX_TRANSPARENT.0, 0);
        }
    }

    fn unseen(&self, on: bool) {
        for w in [&self.shell.main, &self.shell.overlay] {
            unsafe {
                let _ = SetWindowDisplayAffinity(handle(w.load(Relaxed)), if on { WDA_EXCLUDEFROMCAPTURE } else { WDA_NONE });
            }
        }
    }

    fn live_audio(&self, b64: &str) {
        self.emit("live-audio", b64.to_owned());
    }
    fn live_flush(&self) {
        self.emit("live-flush", ());
    }
    fn live_end(&self) {
        self.emit("live-end", ());
    }
}

type S<'a> = tauri::State<'a, Arc<Session>>;
type W<'a> = tauri::State<'a, Arc<Shell>>;

#[tauri::command]
fn state(s: S) -> State {
    s.snapshot()
}

#[tauri::command]
async fn submit(s: S<'_>, text: String) -> Result<(), ()> {
    // While talking live, typed text joins the conversation.
    if s.snapshot().live && s.live.text(text.clone()) {
        return Ok(());
    }
    s.submit(text).await;
    Ok(())
}

#[tauri::command]
fn stop(s: S) {
    s.stop("Stopped.");
}

#[tauri::command]
fn approve(s: S, id: u64, yes: bool) {
    s.answer_approval(id, yes);
}

#[tauri::command]
fn mic(s: S) {
    s.microphone();
}

#[tauri::command]
fn mic_audio(s: S, pcm: String) {
    s.ear.audio(&crate::voice::decode(&pcm));
}

/// Blueski's own voice must not be taken for the user's.
#[tauri::command]
fn speaking(s: S, on: bool) {
    s.ear.mute(on);
}

#[tauri::command]
fn mic_failed(s: S, reason: String) {
    let text = match reason.as_str() {
        "NotAllowedError" => "Windows blocked the microphone. Allow it in Settings → Privacy & security → Microphone, including for desktop apps.",
        "NotFoundError" => "No microphone was found. Plug one in and try again.",
        "NotReadableError" => "Another app is using the microphone.",
        _ => "The microphone couldn’t be started.",
    };
    s.voice_failed(text);
}

/// Returns the sample rate the page should record at.
#[tauri::command]
async fn live(s: S<'_>) -> Result<Option<u32>, String> {
    if s.snapshot().live {
        s.stop("Live voice ended.");
        return Ok(None);
    }
    s.live_start().await.map(Some)
}

#[tauri::command]
fn live_audio(s: S, pcm: String) {
    s.live.audio(pcm);
}

#[tauri::command]
fn rtc(s: S, kind: String, data: String) {
    s.live.rtc(&kind, data);
}

/// A photo from the page: for a waiting request, to act on, or to save.
#[tauri::command]
async fn camera_photo(s: S<'_>, jpeg: String, use_for: String) -> Result<(), String> {
    let bytes = crate::voice::decode(&jpeg);
    match use_for.as_str() {
        "read" => s.read_photo(bytes).await,
        "save" => return s.save_photo(bytes).await,
        "live" => s.task.picture(bytes),
        _ => {
            let waiting = s.shutter.lock().unwrap().take();
            if let Some(tx) = waiting { let _ = tx.send(Ok(bytes)); }
        }
    }
    Ok(())
}

#[tauri::command]
fn camera_closed(s: S, reason: String) {
    let why = match reason.as_str() {
        "" => String::new(),
        "NotAllowedError" => "Windows blocked the camera. Allow it in Settings → Privacy & security → Camera, including for desktop apps.".into(),
        "NotFoundError" => "No camera was found.".into(),
        "NotReadableError" => "Another app is using the camera.".into(),
        "model" => "Hand and face tracking couldn’t start on this PC.".into(),
        _ => "The camera couldn’t be started.".to_owned(),
    };
    if s.snapshot().task.is_some() {
        if why.is_empty() { s.stop("The live task was ended."); } else { s.task.failed(why); }
        return;
    }
    let waiting = s.shutter.lock().unwrap().take();
    s.update(|x| x.camera = None);
    match waiting {
        Some(tx) => { let _ = tx.send(Err(if why.is_empty() { "The photo was cancelled.".into() } else { why })); }
        None if why.is_empty() => s.tell("Camera closed."),
        None => s.warn(&why),
    }
}

/// Where hands and faces are, found by the page.
#[tauri::command]
fn landmarks(s: S, marks: crate::core::watch::Marks) {
    s.task.marks(marks);
}

#[tauri::command]
fn task_allow(s: S) {
    s.task.allow();
}

#[tauri::command]
fn heard_sounds(s: S, heard: Vec<(String, f32)>) {
    s.heard_sounds(heard);
}

/// Automation that is saved at once, apart from the Save button.
#[tauri::command]
fn automation(s: S, op: String, a: String, b: String, c: String) -> Result<Value, String> {
    match op.as_str() {
        "note" => s.notes.set(&a, &b, &c)?,
        "routine" => drop(s.routines.save(&a, &b.split(['\n', ';']).map(str::to_owned).collect::<Vec<_>>())?),
        "routine-remove" => s.routines.remove(&a)?,
        "reflex-forget" => s.reflexes.forget(&a),
        "reflex-clear" => s.reflexes.clear(),
        "sound" => s.sounds.add(&a, &b)?,
        "sound-on" => s.sounds.change(&a, Some(b == "true"))?,
        "sound-remove" => s.sounds.change(&a, None)?,
        "sound-heard" => {}
        _ => return Err("Unknown request.".into()),
    }
    if op.starts_with("sound") { s.sync_sounds(); }
    Ok(lists(&s))
}

fn lists(s: &Session) -> Value {
    json!({
        "notes": s.notes.all(),
        "routines": s.routines.all(),
        "reflexes": s.reflexes.all().iter().map(|r| json!({"id":r.id,"app":r.app,"host":r.host,"intent":r.intent,"steps":r.steps.len(),"hits":r.hits})).collect::<Vec<_>>(),
        "soundRules": s.sounds.all(),
        "lastSound": *s.sounds.last.lock().unwrap(),
        "target": s.target().map(|t| json!({"app":t.app,"exe":t.exe})),
    })
}

#[tauri::command]
async fn local_servers() -> Vec<crate::brain::http::Found> {
    crate::brain::http::find_local().await
}

/// What Windows allows, for the welcome steps.
#[tauri::command]
fn checks() -> Value {
    json!({ "microphone": win::allowed("microphone"), "camera": win::allowed("webcam"), "speech": win::online_speech() })
}

/// Leaves the app that is in front out of everything, or lets it back in.
#[tauri::command]
fn exclude(s: S, on: bool) {
    let Some(t) = s.target() else { return };
    s.stop("");
    {
        let mut set = s.settings.write().unwrap();
        set.excluded.retain(|x| !x.eq_ignore_ascii_case(&t.app));
        if on { set.excluded.push(t.app.clone()); }
        let _ = set.save();
    }
    s.note_foreground();
    s.update(|x| x.excluded = on);
    s.tell(&if on { format!("Blueski won’t look at {}.", t.app) } else { format!("Blueski can look at {} again.", t.app) });
}

#[tauri::command]
fn copy_answer(s: S) -> bool {
    win::apps::write_clipboard(&s.snapshot().answer)
}

#[tauri::command]
fn clear_controls(s: S) {
    s.clear_controls();
}

#[tauri::command]
async fn check_update() -> Result<Option<update::Manifest>, String> {
    update::check().await
}

/// Opens the release that the last signed check offered. The page cannot choose the address.
#[tauri::command]
async fn open_update() -> Result<(), String> {
    let m = update::check().await?.ok_or("Blueski is up to date.")?;
    win::apps::open_web(&m.url).then_some(()).ok_or_else(|| "The release page couldn’t be opened.".into())
}

#[tauri::command]
fn demo(s: S) {
    s.demo();
}

/// Something typed or pressed in the tray panel. The panel closes first, so the user's window is in front again.
#[tauri::command]
async fn from_tray(app: AppHandle, s: S<'_>, w: W<'_>, action: String, text: String) -> Result<(), ()> {
    hide_popover(&w);
    if let Some(t) = s.target().filter(|t| t.alive()) {
        let _ = tokio::task::spawn_blocking(move || window::focus(t.hwnd)).await;
    }
    tokio::time::sleep(Duration::from_millis(120)).await;
    match action.as_str() {
        "run" => submit(s, text).await?,
        "mic" => s.microphone(),
        "demo" => s.demo(),
        "open" => drop(app.emit("open-drawer", ())),
        "setup" => drop(app.emit("open-setup", ())),
        _ => {}
    }
    Ok(())
}

#[tauri::command]
fn set_mode(s: S, mode: Mode) {
    s.settings.write().unwrap().mode = mode;
    let _ = s.settings.read().unwrap().save();
    s.update(|x| x.mode = mode);
}

#[tauri::command]
fn toggle(s: S, name: String, on: bool) {
    match name.as_str() {
        // Private Session lasts until Blueski closes. The rest is kept.
        "unleashed" => {
            s.settings.write().unwrap().unleashed = on;
            if on { s.settings.write().unwrap().ask = false; }
            s.update(|x| (x.unleashed, x.ask) = (on, x.ask && !on));
        }
        "ask" => {
            let mut set = s.settings.write().unwrap();
            (set.ask, set.unleashed) = (on, set.unleashed && !on);
            drop(set);
            s.update(|x| (x.ask, x.unleashed) = (on, x.unleashed && !on));
        }
        "companion" => {
            s.settings.write().unwrap().companion = on;
            if !on { s.ui.companion(None); }
        }
        "sounds" => {
            s.settings.write().unwrap().sounds = on;
            s.sync_sounds();
        }
        "private" => {
            if on { s.live.stop(); }
            s.set_private(on);
        }
        "vision" => {
            s.settings.write().unwrap().vision = on;
            s.update(|x| x.vision = on);
        }
        "speak" => {
            s.settings.write().unwrap().speak = on;
            s.update(|x| x.speak = on);
        }
        _ => return,
    }
    let _ = s.settings.read().unwrap().save();
}

/// Short codes for Whisper. Regions only matter to Windows' own recognition.
const LANGUAGES: &[(&str, &str)] = &[("en", "English (US)"), ("en-IN", "English (India)"), ("en-GB", "English (UK)"), ("en-AU", "English (Australia)"), ("hi", "Hindi"), ("es", "Spanish"),
    ("fr", "French"), ("de", "German"), ("ja", "Japanese"), ("ko", "Korean"), ("zh", "Chinese")];

#[tauri::command]
fn get_settings(s: S) -> Value {
    let set = s.settings.read().unwrap().clone();
    let keys: serde_json::Map<String, Value> = Kind::ALL.iter().filter(|k| k.needs_key()).map(|k| (k.name().into(), json!(secrets::load(k.name()).is_some()))).collect();
    let live = [LiveProvider::Gemini, LiveProvider::OpenAi, LiveProvider::OpenRouter].map(|p| json!({"id":p,"account":p.key_name(),"model":p.default_model(),"suggestions":p.suggestions()}));
    json!({
        "settings": set,
        // Only whether a key exists. The key itself is never sent to the page.
        "keys": keys,
        "brains": Kind::ALL.map(|k| json!({"id":k,"name":k.name(),"key":k.needs_key(),"model":set.config_for(k).model,"defaultModel":k.default_model(),"problem":crate::brain::problem(&set.config_for(k)),"suggestions":k.suggestions()})),
        "live": live,
        "speechModels": {"english": Model::for_language("en").installed(), "many": Model::for_language("hi").installed()},
        "languages": LANGUAGES,
        "pointerKey": s.settings.read().unwrap().pointer_account().is_some_and(|a| secrets::load(&a).is_some()),
        "soundNames": sounds::names(),
        "lists": lists(&s),
        "mcpPath": mcp_path(),
        "version": env!("CARGO_PKG_VERSION"),
    })
}

fn mcp_path() -> String {
    std::env::current_exe().ok().and_then(|p| p.parent().map(|d| d.join("blueski-mcp.exe"))).filter(|p| p.exists()).map(|p| p.to_string_lossy().into_owned()).unwrap_or_default()
}

#[tauri::command]
fn save_settings(app: AppHandle, s: S, w: W, settings: Settings) -> Result<(), String> {
    let key = Shortcut::parse(&settings.hotkey).filter(|k| !k.modifiers.is_empty() || k.key.starts_with('f')).ok_or("Use a shortcut with Ctrl, Alt, Shift or Win, such as ctrl+alt+b.")?;
    let (old_mcp, old) = {
        let mut cur = s.settings.write().unwrap();
        let old = cur.clone();
        // These change elsewhere, so an open settings page cannot put old values back.
        *cur = Settings { mode: old.mode, vision: old.vision, speak: old.speak, position: old.position, ask: old.ask, unleashed: old.unleashed, companion: old.companion, sounds: old.sounds, hotkey: key.name(), ..settings.clone() };
        if !cur.pointer_url.trim().is_empty() && cur.pointer_url().is_empty() {
            *cur = old;
            return Err("The pointer helper needs an https, wss or 127.0.0.1 address.".into());
        }
        cur.save().map_err(|e| format!("Settings couldn’t be saved: {e}"))?;
        (old.mcp, old)
    };
    hook::set_hotkey(&key);
    let ready = crate::brain::problem(&settings.config()).is_none();
    s.update(|x| (x.brain, x.ready) = (settings.brain.name().into(), ready));
    s.sync_sounds();
    if old_mcp != settings.mcp {
        set_mcp(&app, &s, &w, settings.mcp);
    }
    if old.config().kind != settings.config().kind || old.config().model != settings.config().model || old.preferences != settings.preferences {
        warm(s.inner().clone());
    }
    Ok(())
}

#[tauri::command]
fn set_key(s: S, account: String, key: String) -> Result<(), String> {
    let account = if account == "pointer" { s.settings.read().unwrap().pointer_account().ok_or("Save the pointer helper’s address first.")? } else { account };
    if !account.starts_with("Pointer") && !Kind::ALL.iter().any(|k| k.needs_key() && k.name() == account) {
        return Err("Unknown service.".into());
    }
    if key.trim().chars().any(|c| c.is_whitespace() || c.is_control()) {
        return Err("That doesn’t look like an API key.".into());
    }
    if !secrets::save(&account, &key) { return Err("Windows couldn’t store the key.".into()); }
    let ready = crate::brain::problem(&s.settings.read().unwrap().config()).is_none();
    s.update(|x| x.ready = ready);
    Ok(())
}

#[tauri::command]
async fn list_models(s: S<'_>, brain: Kind) -> Result<Vec<String>, String> {
    let cfg = s.settings.read().unwrap().config_for(brain);
    s.brains.models(&cfg).await
}

#[tauri::command]
async fn download_speech(s: S<'_>, language: String) -> Result<(), String> {
    let m = Model::for_language(&language);
    if s.snapshot().download.is_some() {
        return Ok(());
    }
    s.update(|x| x.download = Some(0));
    let me = s.inner().clone();
    let r = stt::download(&m.url(), m.sha256, m.path(), move |p| me.update(|x| x.download = Some(p))).await;
    s.update(|x| x.download = None);
    r
}

#[tauri::command]
fn set_hits(w: W, rects: Vec<[f64; 4]>, scale: f64) {
    let px = |v: f64| (v * scale).round() as i32;
    *w.hits.lock().unwrap() = rects.into_iter().map(|[x, y, wd, h]| Rect { x: px(x), y: px(y), w: px(wd), h: px(h) }).collect();
}

/// `focus` is false when the drawer opens by itself to show an answer.
#[tauri::command]
fn drawer(s: S, w: W, open: bool, focus: bool) {
    w.drawer.store(open, Relaxed);
    let main = w.main.load(Relaxed);
    if open && focus {
        std::thread::spawn(move || window::focus(main));
    } else if !open && window::foreground() == main {
        // Hand the keyboard back to the window the user was in.
        if let Some(t) = s.target().filter(|t| t.alive()) {
            std::thread::spawn(move || window::focus(t.hwnd));
        }
    }
}

#[tauri::command]
fn drag(window: WebviewWindow) {
    let _ = window.start_dragging();
}

#[tauri::command]
fn open_settings_page(page: String) {
    let uri = match page.as_str() {
        "microphone" => "ms-settings:privacy-microphone",
        "camera" => "ms-settings:privacy-webcam",
        "speech" => "ms-settings:privacy-speech",
        _ => return,
    };
    win::apps::open_uri(uri);
}

#[tauri::command]
fn quit(app: AppHandle) {
    app.exit(0);
}

fn warm(s: Arc<Session>) {
    tauri::async_runtime::spawn(async move {
        let (cfg, prefs) = {
            let set = s.settings.read().unwrap();
            (set.config(), set.preferences.clone())
        };
        s.brains.warm(&cfg, &plan::system_prompt(&prefs)).await;
    });
}

fn set_mcp(_app: &AppHandle, s: &Arc<Session>, shell: &Arc<Shell>, on: bool) {
    let mut slot = shell.mcp.lock().unwrap();
    if let Some(c) = slot.take() {
        c.cancel();
    }
    if on {
        let c = CancellationToken::new();
        *slot = Some(c.clone());
        let s = s.clone();
        tauri::async_runtime::spawn(async move {
            if bridge::listen(s.clone(), c).await.is_err() {
                s.tell("MCP access couldn’t start because another program is using its name.");
            }
        });
    }
}

/// Follows the pointer so only the visible parts of the window catch clicks, and notes which app is in front.
fn watch(s: Arc<Session>, shell: Arc<Shell>, app: AppHandle) {
    let main = shell.main.load(Relaxed);
    let (mut last_front, mut tick) = (0u32, 0u32);
    let mut pos: Option<(i32, i32)> = None;
    let mut was_down = false;
    loop {
        std::thread::sleep(Duration::from_millis(20));
        let Some(r) = window::outer_rect(main) else { continue };
        let down = unsafe { windows::Win32::UI::Input::KeyboardAndMouse::GetAsyncKeyState(1) } < 0;
        if down && !was_down {
            let (x, y) = input::cursor();
            let on_page = shell.hits.lock().unwrap().iter().any(|h| h.contains(x - r.x, y - r.y));
            if shell.drawer.load(Relaxed) && !on_page && !hook::is_acting() { let _ = app.emit("click-away", ()); }
        }
        was_down = down;
        let pop = shell.popover.load(Relaxed);
        if pop != 0 && window::foreground() != pop && unsafe { IsWindowVisible(handle(pop)) }.as_bool() { hide_popover(&shell); }
        if !shell.aside.load(Relaxed) {
            let (x, y) = input::cursor();
            // A held button means a drag is in progress: do not let go of it.
            let over = shell.hits.lock().unwrap().iter().any(|h| h.contains(x - r.x, y - r.y));
            if over {
                set_style(main, 0, WS_EX_TRANSPARENT.0);
            } else if unsafe { windows::Win32::UI::Input::KeyboardAndMouse::GetAsyncKeyState(1) } >= 0 {
                set_style(main, WS_EX_TRANSPARENT.0, 0);
            }
        }
        tick += 1;
        if tick - last_front >= 10 {
            last_front = tick;
            s.note_foreground();
        }
        if tick % 100 == 0 {
            // Saved once the orb has stopped moving.
            let now = (r.x, r.y);
            if pos == Some(now) && s.settings.read().unwrap().position != Some(now) {
                let mut set = s.settings.write().unwrap();
                set.position = Some(now);
                let _ = set.save();
            }
            pos = Some(now);
        }
    }
}

async fn talk_key(s: Arc<Session>, app: AppHandle, mut rx: tokio::sync::mpsc::UnboundedReceiver<hook::Event>) {
    let mut talking = false;
    while let Some(e) = rx.recv().await {
        match e {
            hook::Event::HotkeyDown => {
                // Held: talk. Tapped: open or close the drawer.
                match tokio::time::timeout(Duration::from_millis(200), rx.recv()).await {
                    Err(_) => {
                        let now = s.snapshot();
                        if now.busy || now.live || now.hands_free || now.approval.is_some() { continue; }
                        talking = true;
                        s.listen(true);
                    }
                    Ok(Some(hook::Event::Emergency)) => s.stop("Stopped."),
                    Ok(Some(_)) => {
                        let now = s.snapshot();
                        if now.busy || now.hands_free { s.stop("Stopped."); } else { let _ = app.emit("toggle-drawer", ()); }
                    }
                    Ok(None) => return,
                }
            }
            hook::Event::HotkeyUp => {
                if std::mem::take(&mut talking) {
                    s.release();
                }
            }
            hook::Event::Emergency => {
                talking = false;
                s.stop("Stopped.");
            }
            hook::Event::Takeover => {}
        }
    }
}

fn place(w: &WebviewWindow, saved: Option<(i32, i32)>) {
    let visible = |x: i32, y: i32, wd: i32| {
        w.available_monitors().unwrap_or_default().iter().any(|m| {
            let (p, s) = (m.position(), m.size());
            // The orb sits at the top middle, so that is the part that must be on a screen.
            x + wd / 2 > p.x && x + wd / 2 < p.x + s.width as i32 && y >= p.y - 10 && y + 60 < p.y + s.height as i32
        })
    };
    let width = w.outer_size().map(|s| s.width as i32).unwrap_or(500);
    let at = saved.filter(|(x, y)| visible(*x, *y, width)).or_else(|| {
        let m = w.primary_monitor().ok()??;
        let a = m.work_area();
        Some((a.position.x + (a.size.width as i32 - width) / 2, a.position.y + 4))
    });
    if let Some((x, y)) = at {
        let _ = w.set_position(PhysicalPosition::new(x, y));
    }
}

/// Lets only Blueski's own page use the microphone and camera, and nothing else.
fn allow_devices(w: &WebviewWindow) {
    use webview2_com::Microsoft::Web::WebView2::Win32::*;
    use webview2_com::PermissionRequestedEventHandler;
    let _ = w.with_webview(|v| unsafe {
        let Ok(core) = v.controller().CoreWebView2() else { return };
        let handler = PermissionRequestedEventHandler::create(Box::new(|_, args| {
            if let Some(a) = args {
                let mut kind = COREWEBVIEW2_PERMISSION_KIND::default();
                a.PermissionKind(&mut kind)?;
                let mut uri = windows::core::PWSTR::null();
                a.Uri(&mut uri)?;
                let from = webview2_com::take_pwstr(uri);
                let ours = from.starts_with("http://tauri.localhost") || from.starts_with("https://tauri.localhost");
                a.SetState(if ours && matches!(kind, COREWEBVIEW2_PERMISSION_KIND_MICROPHONE | COREWEBVIEW2_PERMISSION_KIND_CAMERA) { COREWEBVIEW2_PERMISSION_STATE_ALLOW } else { COREWEBVIEW2_PERMISSION_STATE_DENY })?;
            }
            Ok(())
        }));
        let mut token = 0;
        let _ = core.add_PermissionRequested(&handler, &mut token);
    });
}

fn build_window(app: &tauri::App, label: &str, page: &str, w: f64, h: f64) -> tauri::Result<WebviewWindow> {
    WebviewWindowBuilder::new(app, label, WebviewUrl::App(page.into()))
        .title("Blueski")
        .inner_size(w, h)
        .transparent(true)
        .decorations(false)
        .shadow(false)
        .resizable(false)
        .always_on_top(true)
        .skip_taskbar(true)
        .visible(false)
        .focused(false)
        .data_directory(data_dir().join("webview"))
        .additional_browser_args(BROWSER_ARGS)
        .build()
}

fn hide_popover(shell: &Shell) {
    unsafe {
        let _ = ShowWindow(handle(shell.popover.load(Relaxed)), SW_HIDE);
    }
}

/// Opens the tray panel just above the icon, inside the screen.
fn show_popover(app: &AppHandle, at: (f64, f64)) {
    let shell = app.state::<Arc<Shell>>();
    let pop = shell.popover.load(Relaxed);
    if unsafe { IsWindowVisible(handle(pop)) }.as_bool() {
        return hide_popover(&shell);
    }
    let Some(r) = window::outer_rect(pop) else { return };
    let m = window::monitor_at(at.0 as i32, at.1 as i32).work;
    let (x, y) = ((at.0 as i32 - r.w / 2).clamp(m.x + 6, (m.x + m.w - r.w - 6).max(m.x + 6)), if at.1 as i32 > m.y + m.h / 2 { m.y + m.h - r.h - 6 } else { m.y + 6 });
    unsafe {
        let _ = SetWindowPos(handle(pop), Some(HWND_TOPMOST), x, y, 0, 0, SWP_NOSIZE | SWP_SHOWWINDOW);
        let _ = SetForegroundWindow(handle(pop));
    }
    let _ = app.emit("tray-open", ());
}

fn tray(app: &tauri::App) -> tauri::Result<()> {
    let item = |id: &str, text: &str| MenuItem::with_id(app, id, text, true, None::<&str>);
    let menu = Menu::with_items(app, &[&item("open", "Open Blueski")?, &item("stop", "Stop everything")?, &item("settings", "Settings")?, &item("demo", "Safe demo")?, &item("setup", "Set up again")?, &PredefinedMenuItem::separator(app)?, &item("quit", "Quit")?])?;
    let mut b = TrayIconBuilder::with_id("tray").tooltip("Blueski").menu(&menu).show_menu_on_left_click(false);
    if let Some(i) = app.default_window_icon() {
        b = b.icon(i.clone());
    }
    b.on_menu_event(|app, e| match e.id().as_ref() {
        "open" => drop(app.emit("open-drawer", ())),
        "settings" => drop(app.emit("open-settings", ())),
        "setup" => drop(app.emit("open-setup", ())),
        "demo" => app.state::<Arc<Session>>().demo(),
        "stop" => app.state::<Arc<Session>>().stop("Stopped."),
        "quit" => app.exit(0),
        _ => {}
    })
    .on_tray_icon_event(|t, e| {
        if let TrayIconEvent::Click { button: MouseButton::Left, button_state: MouseButtonState::Up, position, .. } = e {
            show_popover(t.app_handle(), (position.x, position.y));
        }
    })
    .build(app)?;
    Ok(())
}

/// True when this is the only copy running. A second copy asks the first to open and then exits.
fn first_copy() -> Option<windows::Win32::Foundation::HANDLE> {
    use windows::core::w;
    use windows::Win32::Foundation::{GetLastError, ERROR_ALREADY_EXISTS};
    use windows::Win32::System::Threading::{CreateEventW, SetEvent};
    unsafe {
        let e = CreateEventW(None, false, false, w!("Local\\BlueskiOpen")).ok()?;
        if GetLastError() == ERROR_ALREADY_EXISTS {
            let _ = SetEvent(e);
            return None;
        }
        Some(e)
    }
}

pub fn run() {
    let Some(open) = first_copy() else { return };
    let open = open.0 as isize;
    // Commands from the page run on this thread, and some of them start background work.
    let runtime = tauri::async_runtime::handle();
    let _on_runtime = runtime.inner().enter();
    win::full_speed();
    let settings = Settings::load();
    let shell = Arc::new(Shell::default());
    let app = tauri::Builder::default()
        // Without this, the talk key and double Esc stop working while Blueski's own window has the keyboard.
        .device_event_filter(tauri::DeviceEventFilter::Always)
        .invoke_handler(tauri::generate_handler![
            state, submit, stop, approve, mic, mic_audio, mic_failed, speaking, live, live_audio, rtc, camera_photo, camera_closed, landmarks, task_allow, heard_sounds,
            automation, local_servers, checks, exclude, copy_answer, clear_controls, check_update, open_update, demo, from_tray, set_mode, toggle, get_settings, save_settings, set_key, list_models,
            download_speech, set_hits, drawer, drag, open_settings_page, quit
        ])
        .setup(move |app| {
            let session = Session::new(Box::new(Desktop { app: app.handle().clone(), shell: shell.clone() }), settings.clone());
            app.manage(session.clone());
            app.manage(shell.clone());
            let main = match build_window(app, "main", "index.html", WIDTH, HEIGHT) {
                Ok(w) => w,
                Err(e) => start_again(open, &e.to_string()),
            };
            let overlay = build_window(app, "overlay", "overlay.html", WIDTH, HEIGHT)?;
            let pop = build_window(app, "tray", "tray.html", 316.0, 330.0)?;
            let p = pop.hwnd()?.0 as isize;
            shell.popover.store(p, Relaxed);
            set_style(p, WS_EX_TOOLWINDOW.0, 0);
            let (m, o) = (main.hwnd()?.0 as isize, overlay.hwnd()?.0 as isize);
            shell.main.store(m, Relaxed);
            shell.overlay.store(o, Relaxed);
            set_style(m, (WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW).0, 0);
            set_style(o, (WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE).0, 0);
            [m, o, p].into_iter().for_each(no_menu);
            allow_devices(&main);
            place(&main, settings.position);
            unsafe {
                let _ = ShowWindow(handle(m), SW_SHOWNOACTIVATE);
            }
            tray(app)?;
            if let Some(k) = Shortcut::parse(&settings.hotkey) {
                hook::set_hotkey(&k);
            }
            let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
            hook::start(tx);
            tauri::async_runtime::spawn(talk_key(session.clone(), app.handle().clone(), rx));
            set_mcp(app.handle(), &session, &shell, settings.mcp);
            warm(session.clone());
            let (s, sh, a) = (session.clone(), shell.clone(), app.handle().clone());
            std::thread::spawn(move || watch(s, sh, a));
            extras(app.handle(), &session, &shell);
            std::thread::spawn(win::apps::refresh);
            let handle = app.handle().clone();
            std::thread::spawn(move || loop {
                use windows::Win32::System::Threading::{WaitForSingleObject, INFINITE};
                unsafe { WaitForSingleObject(windows::Win32::Foundation::HANDLE(open as *mut _), INFINITE) };
                let _ = handle.emit("open-drawer", ());
            });
            Ok(())
        })
        .build(tauri::generate_context!());
    match app {
        Ok(app) => app.run(|app, e| {
            if let tauri::RunEvent::Exit = e {
                let s = app.state::<Arc<Session>>();
                s.stop("");
                s.brains.shutdown();
            }
        }),
        Err(e) => fatal(&format!("Blueski couldn’t start: {e}")),
    }
}

/// Switches for trying things out from a terminal.
fn extras(app: &AppHandle, s: &Arc<Session>, shell: &Arc<Shell>) {
    let has = |f: &str| std::env::args().any(|a| a == f);
    if has("--check-control") {
        console();
        println!("Blueski {} hook={} picture={} microphone={} camera={}", env!("CARGO_PKG_VERSION"), hook::running(), win::capture::screen(0).is_some(), win::allowed("microphone"), win::allowed("webcam"));
    }
    let (app, s, shell) = (app.clone(), s.clone(), shell.clone());
    if has("--demo") {
        tauri::async_runtime::spawn(async move {
            tokio::time::sleep(Duration::from_millis(1500)).await;
            s.demo();
        });
    } else if has("--smoke-ui") {
        console();
        tauri::async_runtime::spawn(async move {
            for (name, event) in [("orb", ""), ("drawer", "open-drawer"), ("settings", "open-settings"), ("closed", "toggle-drawer")] {
                if !event.is_empty() { let _ = app.emit(event, ()); }
                tokio::time::sleep(Duration::from_millis(1500)).await;
                let hits = shell.hits.lock().unwrap().iter().map(|r| format!("({},{},{},{})", r.x, r.y, r.w, r.h)).collect::<Vec<_>>().join(" ");
                println!("SMOKE {name} visible={} parts={hits}", unsafe { IsWindowVisible(handle(shell.main.load(Relaxed))) }.as_bool());
            }
            app.exit(0);
        });
    }
}

/// Prints into the terminal Blueski was started from.
fn console() {
    use windows::Win32::System::Console::{AttachConsole, ATTACH_PARENT_PROCESS};
    unsafe {
        let _ = AttachConsole(ATTACH_PARENT_PROCESS);
    }
}

/// The browser part of a copy that has just closed can hold on to its files for a moment. Tries again a few times.
fn start_again(open: isize, why: &str) -> ! {
    let tries: u32 = std::env::var("BLUESKI_TRY").ok().and_then(|t| t.parse().ok()).unwrap_or(0);
    // Let go of the single-copy marker, or the next try would think this one is still running.
    unsafe {
        let _ = windows::Win32::Foundation::CloseHandle(windows::Win32::Foundation::HANDLE(open as *mut _));
    }
    if tries < 5 {
        std::thread::sleep(Duration::from_millis(1200));
        if let Ok(exe) = std::env::current_exe() {
            if std::process::Command::new(exe).args(std::env::args_os().skip(1)).env("BLUESKI_TRY", (tries + 1).to_string()).spawn().is_ok() {
                std::process::exit(0);
            }
        }
    }
    fatal(&format!("Blueski couldn’t open its window. Restart your PC, and check that Microsoft Edge WebView2 is installed.\n\n{why}"));
    std::process::exit(1)
}

fn fatal(text: &str) {
    let (t, c) = (win::wide(text), win::wide("Blueski"));
    unsafe {
        MessageBoxW(None, windows::core::PCWSTR(t.as_ptr()), windows::core::PCWSTR(c.as_ptr()), MB_ICONERROR);
    }
}

/// `blueski --doctor`: what works on this PC.
pub fn doctor() {
    console();
    win::dpi_aware();
    let set = Settings::load();
    let ok = |b: bool| if b { "ok     " } else { "missing" };
    println!("\nBlueski {} · {}", env!("CARGO_PKG_VERSION"), data_dir().display());
    println!("{} Codex", ok(crate::brain::process::locate("codex").is_some()));
    println!("{} Claude Code", ok(crate::brain::process::locate("claude").is_some()));
    for k in Kind::ALL.iter().filter(|k| k.needs_key()) {
        println!("{} {} API key", ok(secrets::load(k.name()).is_some()), k.name());
    }
    println!("{} Antigravity", ok(crate::brain::process::locate("agy").is_some()));
    println!("{} Speech model", ok(Model::for_language(&set.language).installed()));
    println!("{} Microphone access", ok(win::allowed("microphone")));
    println!("{} Camera access", ok(win::allowed("webcam")));
    println!("{} Text recognition", ok(win::ocr::read(&image::RgbImage::from_pixel(64, 64, image::Rgb([255; 3]))).is_ok()));
    win::apps::refresh();
    println!("{} App list", ok(win::apps::find("notepad").is_some()));
    println!("{} MCP server beside the app", ok(!mcp_path().is_empty()));
    println!("Brain: {} · {}", set.brain.name(), crate::brain::problem(&set.config()).unwrap_or_else(|| "ready".into()));
}
