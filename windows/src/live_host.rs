//! Connects a live voice conversation to the session and the page.
use crate::core::frame;
use crate::core::speech;
use crate::hands::Hands;
use crate::session::Session;
use crate::tools::Fut;
use crate::voice::live::{self, Host, In, Out};
use crate::win::{capture, secrets};
use serde_json::{json, Value};
use std::sync::{Arc, Mutex};
use tokio::sync::{mpsc, oneshot};
use tokio_util::sync::CancellationToken;

/// The running conversation, if any.
#[derive(Default)]
pub struct Slot {
    now: Mutex<Option<(CancellationToken, mpsc::Sender<In>)>>,
    offer: Mutex<Option<oneshot::Sender<Option<String>>>>,
}

impl Slot {
    pub fn stop(&self) {
        if let Some((c, _)) = self.now.lock().unwrap().take() {
            c.cancel();
        }
    }
    fn send(&self, i: In) -> bool {
        self.now.lock().unwrap().as_ref().is_some_and(|(_, tx)| tx.try_send(i).is_ok())
    }
    /// Sound is dropped rather than queued if the connection falls behind.
    pub fn audio(&self, b64: String) {
        self.send(In::Audio(b64));
    }
    pub fn text(&self, t: String) -> bool {
        self.send(In::Text(t))
    }
    /// News from the page's WebRTC connection.
    pub fn rtc(&self, kind: &str, data: String) {
        match kind {
            "offer" => if let Some(tx) = self.offer.lock().unwrap().take() { let _ = tx.send(Some(data).filter(|d| !d.is_empty())); },
            "open" => drop(self.send(In::RtcOpen)),
            "closed" => drop(self.send(In::RtcClosed)),
            "message" => if let Ok(v) = serde_json::from_str(&data) { self.send(In::Rtc(v)); },
            _ => {}
        }
    }
}

struct Bridge {
    session: Arc<Session>,
    cancel: CancellationToken,
    heard: Arc<Mutex<String>>,
    last: Arc<Mutex<Option<Vec<u8>>>>,
    turn_open: Mutex<bool>,
}

impl Session {
    /// Returns the rate the page should record at, or 0 when the page makes the connection itself.
    pub async fn live_start(self: &Arc<Self>) -> Result<u32, String> {
        let set = self.settings.read().unwrap().clone();
        let provider = set.live_provider;
        if !set.live_consent {
            return Err("consent".into());
        }
        if self.snapshot().private {
            return Err("Turn off Private Session to use live voice.".into());
        }
        let key = secrets::load(provider.key_name()).ok_or_else(|| format!("Add your {} API key in Settings → Voice to use live voice.", provider.key_name()))?;
        self.stop("Starting live voice…");
        let cancel = CancellationToken::new();
        let (tx, rx) = mpsc::channel(200);
        *self.live.now.lock().unwrap() = Some((cancel.clone(), tx));
        self.update(|s| {
            (s.live, s.live_ready) = (true, false);
            s.heard.clear();
            s.said.clear();
        });
        self.cue("start");
        let webrtc = set.webrtc && provider == crate::settings::LiveProvider::OpenAi;
        let cfg = live::Config { provider, key, model: set.live_model().to_owned(), preferences: set.preferences.clone(), endpoint: std::env::var("BLUESKI_LIVE_URL").ok(), webrtc, typed: false };
        let heard: Arc<Mutex<String>> = Default::default();
        let host = Arc::new(Bridge { session: self.clone(), cancel: cancel.clone(), heard: heard.clone(), last: Default::default(), turn_open: Default::default() });
        let hands = Arc::new(Hands { session: self.clone(), request: heard, shared: true, halt: Default::default(), quit: CancellationToken::new() });
        let me = self.clone();
        tokio::spawn(async move {
            let result = live::run(cfg, rx, host, hands, cancel.clone()).await;
            let ours = !cancel.is_cancelled();
            cancel.cancel();
            if ours {
                me.live.stop();
            }
            // Whatever ended it, the microphone is released.
            me.ui.live_end();
            me.update(|s| (s.live, s.live_ready) = (false, false));
            match result {
                Err(e) => {
                    me.voice_failed(&e);
                    // Listening on this PC takes over, so the user can go on talking.
                    let set = me.settings.read().unwrap().clone();
                    if set.windows_speech || crate::voice::stt::Model::for_language(&set.language).installed() {
                        me.listen(false);
                        me.update(|s| s.status = format!("{} Listening on this PC instead.", crate::core::redact::redact(&e)));
                    }
                }
                Ok(()) => { me.cue("end"); me.tell("Live voice ended."); }
            }
        });
        Ok(if webrtc { 0 } else { live::input_rate(provider) })
    }
}

impl Bridge {
    /// "Stop" is done here at once, without waiting for the service.
    fn at_once(&self, said: &str) {
        let s = &self.session;
        if speech::is_stop(said) && !speech::is_cancel(said) {
            let me = s.clone();
            let end = said.to_lowercase().contains("listening") || said.to_lowercase().contains("microphone");
            tokio::spawn(async move { if end { me.stop("Live voice ended."); } else { me.pause(); me.ui.live_flush(); } });
            return;
        }
    }
}

impl Host for Bridge {
    fn out(&self, event: Out) {
        if self.cancel.is_cancelled() {
            return;
        }
        let s = &self.session;
        match event {
            Out::Ready => {
                s.update(|s| s.live_ready = true);
                s.tell("Live voice is on. Just talk.");
            }
            Out::Audio(b) => s.ui.live_audio(&b),
            Out::Heard(t) => {
                let mut h = self.heard.lock().unwrap();
                h.push_str(&t);
                let extra = h.chars().count().saturating_sub(500);
                *h = h.chars().skip(extra).collect();
                let shown: String = h.chars().rev().take(160).collect::<Vec<_>>().into_iter().rev().collect();
                let turn = h.rsplit('\n').next().unwrap_or("").trim().to_owned();
                drop(h);
                s.update(|s| s.heard = shown.trim().to_owned());
                // These services write speech down in pieces, so only the whole turn so far is meaningful.
                if speech::is_stop(&turn) { self.at_once(&turn); }
            }
            Out::Said(t) => {
                let fresh = !std::mem::replace(&mut *self.turn_open.lock().unwrap(), true);
                s.update(|s| {
                    if fresh { s.said.clear(); }
                    s.said.push_str(&t);
                });
            }
            Out::Interrupted => {
                *self.turn_open.lock().unwrap() = false;
                s.ui.live_flush();
            }
            Out::TurnDone => {
                *self.turn_open.lock().unwrap() = false;
                let mut h = self.heard.lock().unwrap();
                if !h.is_empty() && !h.ends_with('\n') { h.push('\n'); }
            }
            Out::SendSound(rate) => s.ui.send("live-plain", json!(rate)),
        }
    }

    fn just_acted(&self) -> bool {
        self.session.acted_recently()
    }

    fn frame(&self, force: bool) -> Fut<Option<Vec<u8>>> {
        let (s, cancel, last) = (self.session.clone(), self.cancel.clone(), self.last.clone());
        Box::pin(async move {
            if !s.snapshot().vision {
                return None;
            }
            s.note_foreground();
            let t = s.target().filter(|t| !s.is_private(t))?;
            let hwnd = t.hwnd;
            // A cheap comparison first, so an unchanged window costs almost nothing.
            let now = tokio::task::spawn_blocking(move || capture::window(hwnd).map(|i| frame::sample(&i))).await.ok()??;
            let same = last.lock().unwrap().as_ref().is_some_and(|o| frame::diff(o, &now, 14).is_none_or(|c| c.fraction < 0.025));
            if same {
                // A model that needs steady video gets the last picture again.
                return if force { s.seen().and_then(|v| v.jpeg.clone()) } else { None };
            }
            let seen = s.observe(&cancel).await.ok()?;
            *last.lock().unwrap() = Some(now);
            seen.jpeg.clone()
        })
    }

    fn rtc_offer(&self) -> Fut<Option<String>> {
        let (tx, rx) = oneshot::channel();
        *self.session.live.offer.lock().unwrap() = Some(tx);
        self.session.ui.send("rtc-offer", Value::Null);
        Box::pin(async move { rx.await.ok().flatten() })
    }
    fn rtc_answer(&self, sdp: &str) {
        self.session.ui.send("rtc-answer", json!(sdp));
    }
    fn rtc_send(&self, message: &Value) {
        self.session.ui.send("rtc-send", json!(message.to_string()));
    }
    fn rtc_frame(&self, jpeg: &[u8]) {
        self.session.ui.send("rtc-frame", json!(crate::voice::encode(jpeg)));
    }
}
