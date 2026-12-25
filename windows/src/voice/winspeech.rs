//! Windows' own speech recognition. It opens the microphone itself, and in most languages uses Microsoft's servers.
use tokio::sync::mpsc::UnboundedSender;
use windows::core::HSTRING;
use windows::Foundation::TypedEventHandler;
use windows::Globalization::Language;
use windows::Media::SpeechRecognition::*;

pub enum Heard {
    Partial(String),
    /// A finished phrase.
    Phrase(String),
    Ended(Option<String>),
}

pub struct Listener(SpeechRecognizer);
unsafe impl Send for Listener {}

const OFF: &str = "Windows speech recognition is off. Turn on “Online speech recognition” in Settings → Privacy & security → Speech, or use the speech model inside Blueski.";

fn full(language: &str) -> String {
    // Blueski stores short codes. Windows wants a region too.
    match language { "" | "en" => "en-US", "hi" => "hi-IN", "es" => "es-ES", "fr" => "fr-FR", "de" => "de-DE", "ja" => "ja-JP", "ko" => "ko-KR", "zh" => "zh-CN", l => l }.to_owned()
}

impl Listener {
    /// Blocking.
    pub fn start(language: &str, tx: UnboundedSender<Heard>) -> Result<Self, String> {
        crate::win::com();
        let make = || -> windows::core::Result<(SpeechRecognizer, bool)> {
            let r = SpeechRecognizer::Create(&Language::CreateLanguage(&HSTRING::from(full(language)))?)?;
            let topic = SpeechRecognitionTopicConstraint::Create(SpeechRecognitionScenario::Dictation, &HSTRING::from("dictation"))?;
            r.Constraints()?.Append(&topic)?;
            let ok = r.CompileConstraintsAsync()?.join()?.Status()? == SpeechRecognitionResultStatus::Success;
            Ok((r, ok))
        };
        let (r, ok) = make().map_err(|_| "Windows can’t recognise that language. Add it in Windows’ language settings.")?;
        if !ok { return Err(OFF.into()); }
        let run = || -> windows::core::Result<()> {
            let t = tx.clone();
            r.HypothesisGenerated(&TypedEventHandler::new(move |_, a: windows::core::Ref<SpeechRecognitionHypothesisGeneratedEventArgs>| {
                if let Some(a) = a.as_ref() { let _ = t.send(Heard::Partial(a.Hypothesis()?.Text()?.to_string())); }
                Ok(())
            }))?;
            let s = r.ContinuousRecognitionSession()?;
            let t = tx.clone();
            s.ResultGenerated(&TypedEventHandler::new(move |_, a: windows::core::Ref<SpeechContinuousRecognitionResultGeneratedEventArgs>| {
                if let Some(a) = a.as_ref() {
                    let r = a.Result()?;
                    if r.Confidence()? != SpeechRecognitionConfidence::Rejected { let _ = t.send(Heard::Phrase(r.Text()?.to_string())); }
                }
                Ok(())
            }))?;
            s.Completed(&TypedEventHandler::new(move |_, a: windows::core::Ref<SpeechContinuousRecognitionCompletedEventArgs>| {
                let bad = a.as_ref().and_then(|a| a.Status().ok()).filter(|s| !matches!(*s, SpeechRecognitionResultStatus::Success | SpeechRecognitionResultStatus::UserCanceled | SpeechRecognitionResultStatus::TimeoutExceeded));
                let _ = tx.send(Heard::Ended(bad.map(|_| "Windows speech recognition stopped. Check the microphone and your connection.".into())));
                Ok(())
            }))?;
            s.StartAsync()?.join()
        };
        // Refusing the privacy setting shows up as an error here.
        run().map_err(|_| OFF.to_owned())?;
        Ok(Self(r))
    }
}

impl Drop for Listener {
    fn drop(&mut self) {
        let r = self.0.clone();
        std::thread::spawn(move || {
            crate::win::com();
            let _ = r.ContinuousRecognitionSession().and_then(|s| s.CancelAsync()).and_then(|a| a.join());
            let _ = r.Close();
        });
    }
}
