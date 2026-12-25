//! A short show of what Blueski does. It never clicks, types or contacts anything.
use crate::core::safety::Mode;
use crate::session::{Approval, Mark, Marks, Session};
use crate::win::window;
use std::sync::Arc;
use std::time::Duration;
use tokio_util::sync::CancellationToken;

impl Session {
    pub fn demo(self: &Arc<Self>) {
        self.stop("");
        let before = self.snapshot().mode;
        let cancel = CancellationToken::new();
        self.begin(cancel.clone());
        let me = self.clone();
        tokio::spawn(async move {
            // A request made meanwhile waits until the demo has tidied up.
            let _one = me.running.lock().await;
            me.update(|s| (s.mode, s.busy, s.status, s.note) = (Mode::DryRun, true, "Demo".into(), "Demo · nothing real is clicked".into()));
            let m = window::monitor(0).full;
            let (x, y) = (m.x + m.w / 2, m.y + m.h / 3);
            let wait = |ms| { let c = cancel.clone(); async move { tokio::select! { _ = tokio::time::sleep(Duration::from_millis(ms)) => true, _ = c.cancelled() => false } } };
            let show = async {
                me.fly(x - m.w / 8, y - 60, "thinking", "Looking at the window");
                let mark = |kind, x: i32, y: i32, w, h, text: &str| Mark { kind, x: x - m.x, y: y - m.y, w, h, text: text.into() };
                me.ui.marks(Some(Marks { monitor: m, items: vec![mark("label", x - m.w / 6, y - 150, 0, 0, "Blueski points things out like this")], ttl: 9000 }));
                if !wait(1600).await { return false; }
                me.fly(x + 60, y + 60, "hovering", "Sample button");
                me.ui.marks(Some(Marks { monitor: m, items: vec![mark("circle", x, y, 120, 120, "Sample target. Nothing is clicked")], ttl: 20000 }));
                if !wait(1300).await { return false; }
                let a = Approval { title: "Click the sample button".into(), detail: "This is how Blueski asks before a risky step. In this demo, nothing happens either way.".into(), seconds: 20, ..Default::default() };
                me.approve(a, &cancel).await
            };
            let yes = show.await;
            me.ui.marks(None);
            me.ui.companion(None);
            if cancel.is_cancelled() {
                return me.update(|s| (s.mode, s.busy, s.note) = (before, false, String::new()));
            }
            me.update(|s| (s.mode, s.busy) = (before, false));
            me.update(|s| s.note.clear());
            me.tell(if yes { "That’s it. Demo finished, and nothing was clicked." } else { "Demo finished. You said no, so nothing would have happened." });
        });
    }
}
