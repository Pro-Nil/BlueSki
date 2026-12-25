//! Speech to text on this PC, with whisper.cpp. Audio is never written to disk or sent anywhere.
use sha2::{Digest, Sha256};
use std::path::PathBuf;
use std::sync::Mutex;

pub const RATE: usize = 16_000;

#[derive(Debug, PartialEq)]
pub struct Model {
    pub file: &'static str,
    pub bytes: u64,
    pub sha256: &'static str,
}
const ENGLISH: Model = Model { file: "ggml-base.en.bin", bytes: 147_964_211, sha256: "a03779c86df3323075f5e796cb2ce5029f00ec8869eee3fdfb897afe36c6d002" };
/// The same size, for every other language.
const MANY: Model = Model { file: "ggml-base.bin", bytes: 147_951_465, sha256: "60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe" };

impl Model {
    pub fn for_language(l: &str) -> &'static Self {
        if l.is_empty() || l.starts_with("en") { &ENGLISH } else { &MANY }
    }
    pub fn url(&self) -> String {
        format!("https://huggingface.co/ggerganov/whisper.cpp/resolve/main/{}", self.file)
    }
    pub fn path(&self) -> PathBuf {
        crate::settings::data_dir().join("models").join(self.file)
    }
    /// Complete files only: a finished download is renamed into place after its checksum passes.
    pub fn installed(&self) -> bool {
        std::fs::metadata(self.path()).is_ok_and(|m| m.len() == self.bytes)
    }
}

/// Downloads the speech model. `progress` gets a percentage.
pub async fn download(url: &str, expect_sha: &str, to: PathBuf, progress: impl Fn(u32)) -> Result<(), String> {
    use futures_util::StreamExt;
    use tokio::io::AsyncWriteExt;
    let dir = to.parent().ok_or("No folder for the speech model.")?;
    tokio::fs::create_dir_all(dir).await.map_err(|e| e.to_string())?;
    let part = to.with_extension("part");
    let result = async {
        let r = reqwest::get(url).await.and_then(|r| r.error_for_status()).map_err(|_| "Couldn’t download the speech model. Check your connection.")?;
        let total = r.content_length().unwrap_or(ENGLISH.bytes).max(1);
        let mut file = tokio::fs::File::create(&part).await.map_err(|e| e.to_string())?;
        let (mut stream, mut hash, mut got, mut shown) = (r.bytes_stream(), Sha256::new(), 0u64, 101);
        while let Some(chunk) = stream.next().await {
            let chunk = chunk.map_err(|_| "The download was interrupted. Try again.")?;
            hash.update(&chunk);
            file.write_all(&chunk).await.map_err(|e| e.to_string())?;
            got += chunk.len() as u64;
            let pct = (got * 100 / total).min(100) as u32;
            if pct != shown {
                shown = pct;
                progress(pct);
            }
        }
        file.flush().await.map_err(|e| e.to_string())?;
        drop(file);
        let sum: String = hash.finalize().iter().map(|b| format!("{b:02x}")).collect();
        if sum != expect_sha {
            return Err("The downloaded speech model didn’t match its checksum, so it was discarded.".to_owned());
        }
        tokio::fs::rename(&part, &to).await.map_err(|e| e.to_string())
    };
    let result = result.await;
    if result.is_err() {
        let _ = tokio::fs::remove_file(&part).await;
    }
    result
}

#[derive(Default)]
pub struct Stt {
    #[cfg(feature = "whisper")]
    model: Mutex<Option<(&'static str, whisper_rs::WhisperContext)>>,
    #[cfg(not(feature = "whisper"))]
    model: Mutex<()>,
}

pub fn from_pcm16(bytes: &[u8]) -> Vec<f32> {
    bytes.chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]]) as f32 / 32768.0).collect()
}

/// Whisper invents words for silence, so near-silent audio never reaches it.
pub fn has_speech(samples: &[f32]) -> bool {
    let loud = samples.chunks(RATE / 50).filter(|c| (c.iter().map(|s| s * s).sum::<f32>() / c.len() as f32).sqrt() > 0.006).count();
    loud >= 6
}

/// Drops sound notes such as `[BLANK_AUDIO]` and `(music)`.
pub fn clean(raw: &str) -> String {
    let mut out = String::new();
    let mut depth = 0;
    for c in raw.chars() {
        match c {
            '[' | '(' => depth += 1,
            ']' | ')' if depth > 0 => depth -= 1,
            '♪' | '*' => {}
            _ if depth == 0 => out.push(c),
            _ => {}
        }
    }
    let t = out.split_whitespace().collect::<Vec<_>>().join(" ");
    if t.chars().any(char::is_alphanumeric) { t } else { String::new() }
}

impl Stt {
    /// Loads the model ahead of time. Blocking.
    #[cfg(feature = "whisper")]
    pub fn warm(&self, language: &str) -> Result<(), String> {
        let m = Model::for_language(language);
        let mut slot = self.model.lock().unwrap_or_else(|e| e.into_inner());
        if slot.as_ref().is_none_or(|s| s.0 != m.file) {
            if !m.installed() {
                return Err("Download the speech model in Settings → Voice first.".into());
            }
            if !std::arch::is_x86_feature_detected!("avx2") {
                return Err("This processor is too old for on-device speech. Choose Windows speech in Settings → Voice.".into());
            }
            whisper_rs::install_logging_hooks();
            let ctx = whisper_rs::WhisperContext::new_with_params(m.path(), whisper_rs::WhisperContextParameters::default())
                .map_err(|_| "The speech model couldn’t be loaded. Download it again in Settings → Voice.")?;
            *slot = Some((m.file, ctx));
        }
        Ok(())
    }

    /// Blocking. Returns an empty string when nothing was said.
    #[cfg(feature = "whisper")]
    pub fn transcribe(&self, samples: &[f32], language: &str) -> Result<String, String> {
        if !has_speech(samples) {
            return Ok(String::new());
        }
        self.warm(language)?;
        let slot = self.model.lock().unwrap_or_else(|e| e.into_inner());
        let ctx = &slot.as_ref().ok_or("The speech model isn’t loaded.")?.1;
        let failed = |_| "I couldn’t make out that recording.".to_owned();
        let mut state = ctx.create_state().map_err(failed)?;
        let mut p = whisper_rs::FullParams::new(whisper_rs::SamplingStrategy::Greedy { best_of: 1 });
        p.set_n_threads(std::thread::available_parallelism().map_or(4, |n| (n.get() / 2).clamp(2, 8)) as i32);
        let two = language.get(..2).unwrap_or("en").to_owned();
        p.set_language(Some(&two));
        p.set_print_progress(false);
        p.set_print_realtime(false);
        p.set_print_special(false);
        p.set_print_timestamps(false);
        p.set_no_timestamps(true);
        p.set_no_context(true);
        p.set_suppress_blank(true);
        if two == "en" { p.set_initial_prompt("Open Chrome. Go to YouTube. Scroll down. Press Ctrl+T. Snap left. Type hello."); }
        // Whisper needs a little over a second to work with.
        let mut audio = samples.to_vec();
        audio.resize(audio.len().max(RATE * 5 / 4), 0.0);
        // Commands are short, so only the part of the 30 s window that holds sound is processed.
        let frames = (audio.len() as f32 / RATE as f32 * 50.0) as i32 + 64;
        p.set_audio_ctx(frames.clamp(384, 1500));
        state.full(p, &audio).map_err(failed)?;
        let text: String = state.as_iter().filter_map(|s| s.to_str_lossy().ok().map(|t| t.into_owned())).collect();
        Ok(clean(&text))
    }

    #[cfg(not(feature = "whisper"))]
    pub fn warm(&self, _: &str) -> Result<(), String> {
        let _ = &self.model;
        Err("This build has no speech recognition.".into())
    }
    #[cfg(not(feature = "whisper"))]
    pub fn transcribe(&self, _: &[f32], _: &str) -> Result<String, String> {
        self.warm("").map(|_| String::new())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn silence_and_sound_notes_are_dropped() {
        assert!(!has_speech(&vec![0.0; RATE * 2]));
        assert!(!has_speech(&[]));
        let tone: Vec<f32> = (0..RATE).map(|i| (i as f32 * 0.1).sin() * 0.2).collect();
        assert!(has_speech(&tone));
        assert_eq!(clean(" [BLANK_AUDIO] "), "");
        assert_eq!(clean("(music) Open Chrome."), "Open Chrome.");
        assert_eq!(clean("..."), "");
        assert_eq!(from_pcm16(&[0, 0, 0xFF, 0x7F, 1]).len(), 2);
    }

    #[tokio::test]
    async fn a_damaged_download_is_discarded() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let server = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}/m", server.local_addr().unwrap());
        tokio::spawn(async move {
            for _ in 0..2 {
                let (mut s, _) = server.accept().await.unwrap();
                let _ = s.read(&mut [0; 1024]).await;
                s.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello").await.unwrap();
            }
        });
        let to = std::env::temp_dir().join(format!("bsk-model-{}", std::process::id())).join("m.bin");
        assert!(download(&url, "00", to.clone(), |_| {}).await.unwrap_err().contains("checksum"));
        assert!(!to.exists() && !to.with_extension("part").exists());
        let good = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824";
        download(&url, good, to.clone(), |_| {}).await.unwrap();
        assert_eq!(std::fs::read(&to).unwrap(), b"hello");
        std::fs::remove_dir_all(to.parent().unwrap()).unwrap();
    }
}
