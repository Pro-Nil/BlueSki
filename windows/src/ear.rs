//! Listening: decides when someone is speaking, writes it down as they go, and works out when they have finished.
use crate::brain::Kind;
use crate::core::command::{self, Command};
use crate::core::keys::Shortcut;
use crate::core::speech::{self, Amount, Chunks, Pace, Rhythm};
use crate::session::{Mic, Session, Why};
use crate::voice::stt::{self, Model, RATE};
use crate::voice::winspeech::{Heard, Listener};
use crate::win::{input, uia, window};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::Relaxed};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant};
use tokio_util::sync::CancellationToken;

static START: LazyLock<Instant> = LazyLock::new(Instant::now);
fn now_ms() -> u64 {
    START.elapsed().as_millis() as u64
}

/// Speech found by loudness against the room's own noise.
pub struct Voice {
    floor: f64,
    peak: f64,
    steady: Option<(f64, f64)>,
}
impl Default for Voice {
    fn default() -> Self {
        Self { floor: -55.0, peak: -120.0, steady: None }
    }
}
pub fn loudness(s: &[f32]) -> f64 {
    let m = s.iter().map(|v| (*v as f64).powi(2)).sum::<f64>() / s.len().max(1) as f64;
    if m > 1e-12 { 10.0 * m.log10() } else { -120.0 }
}
impl Voice {
    /// Whether this piece of sound is speech. `t` is in seconds.
    pub fn feed(&mut self, db: f64, t: f64) -> bool {
        self.floor = if db < self.floor { self.floor * 0.7 + db * 0.3 } else { self.floor + 0.02 };
        let loud = db > (self.floor + 9.0).max(-50.0);
        if !loud {
            self.steady = None;
            return false;
        }
        self.peak = self.peak.max(db);
        // A fan that starts after someone spoke is loud and even. Speech never stays even for long.
        if self.peak - db >= 10.0 {
            match self.steady {
                Some((level, since)) if (db - level).abs() <= 6.0 => if t - since >= 0.75 {
                    (self.floor, self.peak, self.steady) = (db + 3.0 - 9.0 + 6.0, db, None);
                    return false;
                },
                _ => self.steady = Some((db, t)),
            }
        } else {
            self.steady = None;
        }
        true
    }
}

#[derive(Default)]
struct Sound {
    /// What is being said now, with half a second from before it began.
    samples: Vec<f32>,
    vad: Voice,
    clock: f64,
    speaking: bool,
    began: Option<Instant>,
    voiced: Option<Instant>,
    /// Counts how much was heard, so the same sound is not written down twice.
    voiced_len: usize,
    last_piece: Option<Instant>,
}

/// One opening of the microphone.
struct Line {
    sound: Mutex<Sound>,
    /// The talk key is held: listen until it is let go.
    hold: bool,
    released: AtomicBool,
    cancel: CancellationToken,
}

/// Everything done with a sentence before it is finished.
#[derive(Default)]
struct Sentence {
    scrolled: usize,
    chunks: Chunks,
    acted: bool,
    typing: Option<(window::Target, String)>,
    drafted: String,
}

#[derive(Default)]
pub struct Ear {
    line: Mutex<Option<Arc<Line>>>,
    hold_until: AtomicU64,
    /// Blueski is talking, so what the microphone hears is Blueski.
    muted: AtomicBool,
    pointer: Mutex<Option<((i32, i32), Instant)>>,
    scroll: Mutex<Option<(bool, Instant)>>,
}

impl Ear {
    pub fn stop(&self) {
        if let Some(l) = self.line.lock().unwrap().take() {
            l.cancel.cancel();
        }
        self.muted.store(false, Relaxed);
    }
    pub fn is_open(&self) -> bool {
        self.line.lock().unwrap().is_some()
    }
    /// Someone has just started to speak while Blueski is working.
    pub fn hesitating(&self) -> bool {
        now_ms() < self.hold_until.load(Relaxed)
    }
    pub fn mute(&self, on: bool) {
        self.muted.store(on, Relaxed);
    }
    pub fn take_pointer(&self) -> Option<(i32, i32)> {
        self.pointer.lock().unwrap().take().filter(|(_, at)| at.elapsed() < Duration::from_secs(6)).map(|p| p.0)
    }
    fn note_pointer(&self) {
        *self.pointer.lock().unwrap() = Some((input::cursor(), Instant::now()));
    }
    fn flow(&self) -> Option<bool> {
        self.scroll.lock().unwrap().filter(|(_, at)| at.elapsed() < Duration::from_secs(10)).map(|s| s.0)
    }

    /// Sound from the page: 16 kHz, 16 bits, one channel.
    pub fn audio(&self, pcm: &[u8]) {
        let Some(line) = self.line.lock().unwrap().clone() else { return };
        let new = stt::from_pcm16(pcm);
        let mut s = line.sound.lock().unwrap();
        s.last_piece = Some(Instant::now());
        if self.muted.load(Relaxed) {
            (s.samples, s.speaking, s.began, s.voiced, s.voiced_len) = (Vec::new(), false, None, None, 0);
            return;
        }
        for piece in new.chunks(RATE / 50) {
            s.clock += piece.len() as f64 / RATE as f64;
            let (db, t) = (loudness(piece), s.clock);
            let voice = s.vad.feed(db, t);
            s.samples.extend_from_slice(piece);
            if voice {
                if !s.speaking {
                    s.speaking = true;
                    if s.began.is_none() {
                        self.hold_until.fetch_max(now_ms() + 140, Relaxed);
                    }
                }
                s.began.get_or_insert_with(Instant::now);
                s.voiced = Some(Instant::now());
                s.voiced_len = s.samples.len();
            } else {
                s.speaking = false;
            }
        }
        if s.began.is_none() && !line.hold {
            let extra = s.samples.len().saturating_sub(RATE / 2);
            s.samples.drain(..extra);
        }
    }
}

impl Session {
    /// Opens the microphone: until the talk key is let go, or until it is turned off again.
    pub fn listen(self: &Arc<Self>, hold: bool) {
        if self.snapshot().live || self.ear.is_open() || self.snapshot().task.is_some() {
            return;
        }
        let set = self.settings.read().unwrap().clone();
        if !set.windows_speech && !Model::for_language(&set.language).installed() {
            return self.warn("Download the speech model in Settings → Voice first.");
        }
        let line = Arc::new(Line { sound: Default::default(), hold, released: Default::default(), cancel: CancellationToken::new() });
        *self.ear.line.lock().unwrap() = Some(line.clone());
        self.update(|s| {
            (s.listening, s.hands_free, s.attention) = (true, !hold, false);
            s.heard.clear();
        });
        self.cue("start");
        // Ready before the words are: the window's contents, the brain and the speech model.
        let me = self.clone();
        let c = line.cancel.clone();
        tokio::spawn(async move {
            me.note_foreground();
            if !me.snapshot().busy { let _ = me.observe(&c).await; }
        });
        if set.windows_speech {
            tokio::spawn(self.clone().windows_loop(line, set.language, set.pace));
        } else {
            self.ui.mic(Mic::Open);
            let (stt, l) = (self.stt.clone(), set.language.clone());
            std::thread::spawn(move || drop(stt.warm(&l)));
            tokio::spawn(self.clone().whisper_loop(line));
        }
    }

    /// The talk key was let go.
    pub fn release(&self) {
        if let Some(l) = &*self.ear.line.lock().unwrap() {
            if l.hold {
                self.ear.note_pointer();
                l.released.store(true, Relaxed);
            }
        }
    }
    pub fn microphone(self: &Arc<Self>) {
        if self.ear.is_open() { self.close_ear("Microphone off.") } else { self.listen(false) }
    }
    fn close_ear(&self, why: &str) {
        self.ear.stop();
        self.ui.mic(Mic::Close);
        self.update(|s| (s.listening, s.transcribing, s.hands_free) = (false, false, false));
        self.cue("end");
        if !why.is_empty() { self.tell(why); }
    }

    async fn write_down(&self, samples: Vec<f32>) -> Result<String, String> {
        let (stt, l) = (self.stt.clone(), self.settings.read().unwrap().language.clone());
        tokio::task::spawn_blocking(move || stt.transcribe(&samples, &l)).await.unwrap_or_else(|_| Err("Speech recognition stopped unexpectedly. Try again.".into()))
    }

    async fn whisper_loop(self: Arc<Self>, line: Arc<Line>) {
        let opened = Instant::now();
        let mut rhythm = Rhythm::default();
        let (mut text, mut changed, mut done_len, mut wrote) = (String::new(), Instant::now(), 0usize, Instant::now());
        let mut now = Sentence::default();
        loop {
            tokio::select! { _ = tokio::time::sleep(Duration::from_millis(50)) => {}, _ = line.cancel.cancelled() => return }
            let (pace, smart) = { let s = self.settings.read().unwrap(); (s.pace, s.smart_pauses) };
            let (began, voiced, len, voiced_len, piece) = { let s = line.sound.lock().unwrap(); (s.began, s.voiced, s.samples.len(), s.voiced_len, s.last_piece) };
            if piece.map_or(opened, |p| p).elapsed() > Duration::from_secs(6) {
                return self.voice_failed("The microphone stopped responding. Check which one Windows is using.");
            }
            let released = line.released.load(Relaxed);
            if began.is_none() && !released { continue; }
            let quiet = voiced.map_or(9.0, |v| v.elapsed().as_secs_f64());
            // Write down what is new, about three times a second.
            if !released && voiced_len > done_len + RATE / 5 && wrote.elapsed() > Duration::from_millis(280) {
                let cut = { let s = line.sound.lock().unwrap(); s.samples[..(s.voiced_len + RATE / 5).min(s.samples.len())].to_vec() };
                done_len = voiced_len;
                let t = self.write_down(cut).await;
                wrote = Instant::now();
                if line.cancel.is_cancelled() { return; }
                match t {
                    Err(e) => return self.voice_failed(&e),
                    Ok(t) => if speech::clean(&t) != text && !t.is_empty() {
                        rhythm.paused(changed.elapsed().as_secs_f64().min(quiet));
                        (text, changed) = (speech::clean(&t), Instant::now());
                        let shown = text.clone();
                        self.update(|s| s.heard = shown);
                        self.partial(&text, &mut now, line.hold, &line.cancel).await;
                    }
                }
                continue;
            }
            // Once everything said is written down, silence alone decides. A slow PC must not add to the wait.
            let stable = if done_len >= voiced_len { changed.elapsed().as_secs_f64().max(quiet) } else { changed.elapsed().as_secs_f64() };
            if !text.is_empty() && stable > 0.24 && now.drafted != text && !now.acted && now.typing.is_none() && now.scrolled == 0 && !line.hold {
                now.drafted = text.clone();
                self.draft(text.clone());
            }
            let full = len > RATE * 28;
            let nothing = text.is_empty() && quiet > 1.5 && done_len >= voiced_len.saturating_sub(RATE / 5);
            let done = match smart {
                true => rhythm.ready(&text, stable, quiet, pace),
                false => { let w = match pace { Pace::Quick => 0.7, Pace::Relaxed => 1.7, Pace::Long => 3.0 }; !text.is_empty() && stable >= w && quiet >= w - 0.2 }
            };
            if !(released || full || nothing || (done && !line.hold)) { continue; }
            if !line.hold { self.ear.note_pointer(); }
            let samples = {
                let mut s = line.sound.lock().unwrap();
                (s.speaking, s.began, s.voiced, s.voiced_len) = (false, None, None, 0);
                std::mem::take(&mut s.samples)
            };
            if nothing && !released {
                (text, done_len, now) = (String::new(), 0, Sentence::default());
                continue;
            }
            // The last look may have missed the final word.
            if released || voiced_len > done_len {
                if line.hold {
                    self.ui.mic(Mic::Close);
                    self.cue("end");
                }
                self.update(|s| (s.transcribing, s.listening) = (true, !line.hold));
                let t = self.write_down(samples).await;
                self.update(|s| s.transcribing = false);
                if line.cancel.is_cancelled() { return; }
                match t { Ok(t) if !t.is_empty() => text = speech::clean(&t), Ok(_) => {}, Err(e) => return self.voice_failed(&e) }
            }
            let said = std::mem::take(&mut text);
            let shown = said.clone();
            self.update(|s| s.heard = shown);
            let sentence = std::mem::take(&mut now);
            (done_len, changed) = (0, Instant::now());
            if line.hold {
                self.ear.stop();
                self.ui.mic(Mic::Close);
                self.update(|s| (s.listening, s.hands_free) = (false, false));
                if said.is_empty() { return self.tell("I didn’t hear anything."); }
                return self.sentence(said, sentence, false).await;
            }
            // Listening goes on while the request runs, so "stop" and "wait" are heard.
            let me = self.clone();
            tokio::spawn(async move { me.sentence(said, sentence, true).await });
        }
    }

    async fn windows_loop(self: Arc<Self>, line: Arc<Line>, language: String, pace: Pace) {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let l = tokio::task::spawn_blocking({ let tx = tx.clone(); move || Listener::start(&language, tx) }).await;
        let listener = match l { Ok(Ok(l)) => l, Ok(Err(e)) => return self.voice_failed(&e), Err(_) => return self.voice_failed("Windows speech recognition couldn’t start.") };
        // `before` holds finished phrases; the text after it may still change.
        let (mut before, mut tail, mut changed) = (String::new(), String::new(), Instant::now());
        let mut now = Sentence::default();
        loop {
            let e = tokio::select! {
                e = rx.recv() => e,
                _ = tokio::time::sleep(Duration::from_millis(50)) => None,
                _ = line.cancel.cancelled() => return drop(listener),
            };
            let muted = self.ear.muted.load(Relaxed);
            match e {
                Some(Heard::Ended(why)) => {
                    drop(listener);
                    return match why { Some(w) => self.voice_failed(&w), None => self.close_ear("Microphone off.") };
                }
                Some(_) if muted => { before.clear(); tail.clear(); continue; }
                Some(h) => {
                    if before.is_empty() && tail.is_empty() { self.ear.hold_until.fetch_max(now_ms() + 140, Relaxed); }
                    match h {
                        Heard::Partial(t) => tail = t,
                        Heard::Phrase(t) => { before = format!("{before} {t}").trim().to_owned(); tail.clear(); }
                        Heard::Ended(_) => {}
                    }
                    changed = Instant::now();
                    let text = speech::clean(&format!("{before} {tail}"));
                    let shown = text.clone();
                    self.update(|s| s.heard = shown);
                    self.partial(&text, &mut now, line.hold, &line.cancel).await;
                    continue;
                }
                None => {}
            }
            let text = speech::clean(&format!("{before} {tail}"));
            let still = changed.elapsed().as_secs_f64();
            // After the key is let go, trailing words get a moment to arrive.
            let done = if line.hold { line.released.load(Relaxed) && (still > 0.45 || text.is_empty() && still > 1.2) } else { speech::ready(&text, still, still, pace) };
            if !done { continue; }
            if !line.hold { self.ear.note_pointer(); }
            (before, tail) = Default::default();
            let sentence = std::mem::take(&mut now);
            if line.hold {
                drop(listener);
                self.close_ear("");
                return if text.is_empty() { self.tell("I didn’t hear anything.") } else { self.sentence(text, sentence, false).await };
            }
            let me = self.clone();
            tokio::spawn(async move { me.sentence(text, sentence, true).await });
        }
    }

    /// Words so far. Scrolling, dictation and clear phrases start before the sentence is over.
    async fn partial(self: &Arc<Self>, text: &str, now: &mut Sentence, hold: bool, cancel: &CancellationToken) {
        let s = self.snapshot();
        if s.busy || s.approval.is_some() || s.paused || s.ask || !s.mode.acts() || s.camera.is_some() {
            return;
        }
        if let Some(p) = speech::scrolls(text, self.ear.flow()).filter(|_| now.typing.is_none() && !now.acted) {
            for (down, amount) in p.into_iter().skip(now.scrolled) {
                now.scrolled += 1;
                self.pulse(down, amount, text, cancel).await;
            }
            return;
        }
        if now.scrolled > 0 || now.acted && now.typing.is_none() && hold { return; }
        if let Some(d) = speech::dictation(text, false).filter(|_| !now.acted) {
            if now.typing.is_none() {
                let Some(t) = self.target().filter(|t| t.alive() && t.in_front()) else { return };
                if self.is_private(&t) || crate::core::safety::is_shell(&t.app) || !tokio::task::spawn_blocking(uia::focus_takes_text).await.unwrap_or(false) { return; }
                now.typing = Some((t, String::new()));
            }
            self.type_to(now, &d.body, cancel).await;
            return;
        }
        if now.typing.is_some() || hold { return; }
        let (chunks, cfg) = { let s = self.settings.read().unwrap(); (s.chunks && s.continuous, s.config()) };
        if chunks && cfg.kind.runs_lines() && crate::brain::problem(&cfg).is_none() && !speech::is_stop(text) {
            let before = now.chunks.clone();
            if let Some(part) = now.chunks.next(text, false) {
                if speech::is_incomplete(&part) || command::is_generative_write(&part) || !self.act_on_part(&part, cfg.kind, cancel).await {
                    now.chunks = before;
                } else {
                    now.acted = true;
                }
            }
        }
    }

    async fn type_to(&self, now: &mut Sentence, want: &str, cancel: &CancellationToken) {
        let Some((t, typed)) = now.typing.clone() else { return };
        let (back, add) = speech::patch(&typed, want);
        if back == 0 && add.is_empty() { return; }
        self.update(|s| s.status = "Typing as you talk…".into());
        match self.type_live(&t, back, &add, cancel).await {
            Ok(()) => now.typing = Some((t, want.to_owned())),
            Err(h) => { self.warn(&h.text()); now.typing = None; now.acted = true; }
        }
    }

    async fn pulse(&self, down: bool, amount: Amount, request: &str, cancel: &CancellationToken) {
        *self.ear.scroll.lock().unwrap() = Some((down, Instant::now()));
        let px = if down { amount.pixels() } else { -amount.pixels() };
        if let Err(h) = self.act(Command::Scroll(px), &Why { request, seen: None, cancel, approved: false }).await {
            self.update(|s| s.status = h.text());
        } else {
            self.update(|s| s.status = if down { "Scrolled down" } else { "Scrolled up" }.into());
        }
    }

    /// Runs one phrase of an unfinished sentence, if it already says something clear.
    async fn act_on_part(self: &Arc<Self>, part: &str, _kind: Kind, cancel: &CancellationToken) -> bool {
        let Some(_one) = self.running.try_lock().ok() else { return false };
        let Ok(seen) = self.observe(cancel).await else { return false };
        let set = self.settings.read().unwrap().clone();
        let system = crate::goal::lines_system(&set.preferences, self.snapshot().unleashed, false);
        let text = format!("User speech so far: {part}\n(The user is still talking. Act now ONLY if this part already names one clear action. Reply `noop` if it may still change.)\n{}", seen.obs.evidence());
        let ask = crate::brain::Ask { system: &system, context: &text, schema: None, image: seen.jpeg.as_deref(), history: &[], chain: "speech" };
        let (cfg, token) = (set.config(), cancel.child_token());
        let mut lines = crate::core::dsl::Lines::new(crate::core::dsl::ACTIONS);
        let mut reply = crate::goal::Arriving::new(&self.brains, &cfg, &ask, &token);
        let mut acted = false;
        loop {
            let Ok(piece) = reply.next().await else { break };
            let last = piece.is_none();
            let items = match piece { Some(d) => lines.feed(&d), None => lines.finish() };
            for i in items {
                use crate::core::dsl::Item;
                match i {
                    Item::Step(d) => {
                        let Some(cmd) = crate::hands::decide(&d, &seen.obs) else { return acted };
                        let ok = self.act(cmd, &Why { request: part, seen: Some(seen.clone()), cancel, approved: false }).await;
                        acted |= ok.is_ok();
                        if ok.is_err() || d.ends_batch() || self.moved_on(&seen) { return acted; }
                    }
                    Item::Done(_) | Item::Confirm(_) | Item::Inspect(_) => return acted,
                    _ => {}
                }
            }
            if last { break; }
        }
        acted
    }

    /// A finished sentence, minus whatever was already done while it was being said.
    async fn sentence(self: Arc<Self>, text: String, mut now: Sentence, open: bool) {
        let cancel = CancellationToken::new();
        if now.scrolled > 0 {
            if let Some(p) = speech::scrolls(&text, self.ear.flow()) {
                for (down, amount) in p.into_iter().skip(now.scrolled) { self.pulse(down, amount, &text, &cancel).await; }
                return;
            }
        }
        if now.typing.is_some() {
            if speech::is_stop(&text) { return self.tell("Cancelled."); }
            if let Some(d) = speech::dictation(&text, true) {
                self.type_to(&mut now, &d.body, &cancel).await;
                if now.typing.is_some() {
                    if d.enter {
                        let key = Command::Key(Shortcut::parse("enter").unwrap());
                        if let Err(h) = self.act(key, &Why { request: &text, seen: None, cancel: &cancel, approved: false }).await { return self.warn(&h.text()); }
                    }
                    self.tell(if d.enter { "Typed and sent" } else { "Typed" });
                }
            }
            // The words are already on the page, so they are never sent anywhere else as well.
            return;
        }
        if now.acted {
            return match now.chunks.next(&text, true).map(|t| speech::clean(&t)).filter(|t| !t.is_empty()) {
                Some(rest) => self.spoken(rest, open).await,
                None => self.tell("Done"),
            };
        }
        self.spoken(text, open).await;
    }

    async fn spoken(self: &Arc<Self>, text: String, open: bool) {
        if text.is_empty() { return; }
        let s = self.snapshot();
        if let Some(a) = &s.approval {
            return match speech::yes_no(&text) {
                // Another app's request is never approved by something overheard.
                Some(true) if a.agent => self.update(|s| s.status = "Use the button to allow another app’s request.".into()),
                Some(yes) => self.answer_approval(a.id, yes),
                None => self.update(|s| s.status = "Say “confirm” or “cancel”.".into()),
            };
        }
        if s.busy {
            if speech::is_stop(&text) {
                self.stop("Stopped.");
                // Hands-free carries on after a task is stopped, as long as it wasn't told to stop listening.
                if open && !text.to_lowercase().contains("listening") && !text.to_lowercase().contains("microphone") { self.listen(false); }
            } else if speech::is_pause(&text) || speech::is_status(&text) || speech::revision(&text).is_some() {
                self.submit(text).await;
            }
            return;
        }
        if open && speech::is_filler(&text) { return; }
        if speech::is_cancel(&text) && !s.paused { return self.tell("Cancelled. Ready for another command."); }
        if speech::is_stop(&text) && !speech::is_cancel(&text) {
            return if open { self.close_ear("Microphone off.") } else { self.stop("Stopped.") };
        }
        let known = speech::is_resume(&text) || speech::is_cancel(&text) || speech::is_status(&text) || speech::is_side_question(&text) || speech::revision(&text).is_some();
        // Said while a task waits, anything else is about that task.
        let text = if s.paused && !known && speech::scrolls(&text, None).is_none() { format!("actually {text}") } else { text };
        self.submit(text).await;
    }

    pub fn voice_failed(&self, why: &str) {
        self.ear.stop();
        self.ui.mic(Mic::Close);
        self.update(|s| (s.listening, s.transcribing, s.hands_free) = (false, false, false));
        self.live.stop();
        self.warn(why);
    }
}


#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hears_speech_over_noise_and_ignores_a_fan() {
        let mut v = Voice::default();
        let mut t = 0.0;
        let mut run = |v: &mut Voice, db: f64, secs: f64| { let mut n = 0; for _ in 0..(secs * 50.0) as i32 { t += 0.02; n += v.feed(db, t) as i32; } n };
        assert_eq!(run(&mut v, -62.0, 1.0), 0, "a quiet room");
        assert!(run(&mut v, -25.0, 0.5) >= 24, "speech");
        assert_eq!(run(&mut v, -62.0, 0.5), 0);
        run(&mut v, -40.0, 1.0);
        assert_eq!(run(&mut v, -40.0, 1.0), 0, "a steady fan stops counting as speech");
        assert!(run(&mut v, -22.0, 0.3) >= 14, "speech over the fan");
        assert_eq!(loudness(&[]), -120.0);
    }
}
