//! Uses real signed-in services and the real speech model, so these only run when asked:
//! `cargo test --test services -- --ignored`
//!
//! If Codex can't start, run the built `services-*.exe` directly. Cargo adds so many folders to PATH that cmd.exe gives up.
use blueski::brain::{Ask, Brains, Config, Kind};
use blueski::core::keys::Point;
use blueski::core::plan::{self, Goal, Observation};
use tokio_util::sync::CancellationToken;

async fn plans_a_click(kind: Kind) {
    let view = Observation { app: "Notepad".into(), title: "list.txt".into(), controls: vec![("File".into(), Point { x: 20, y: 40 }), ("Settings".into(), Point { x: 960, y: 40 })], texts: vec![("milk".into(), Point { x: 50, y: 200 })], ..Default::default() };
    let goal = Goal { request: "open this app's settings".into(), ..Default::default() };
    let actions = plan::available_actions(&goal, &view);
    let system = plan::system_prompt("");
    let context = plan::context(&goal, &view, &actions);
    let brains = Brains::default();
    let cfg = Config { kind, fast: true, ..Default::default() };
    for round in 0..2 {
        let t = std::time::Instant::now();
        let ask = Ask { system: &system, context: &context, schema: Some(plan::schema(&actions)), image: None, history: &[], chain: "test" };
        let reply = brains.ask(&cfg, &ask, &CancellationToken::new()).await.unwrap();
        println!("{kind:?} round {round}: {:.1}s {reply}", t.elapsed().as_secs_f32());
        assert_eq!(plan::parse_batch(&reply, &actions).unwrap().steps[0], plan::Decision::new("click", "2"));
    }
    brains.shutdown();
}

#[tokio::test(flavor = "multi_thread")]
#[ignore]
async fn codex() {
    println!("models {:?}", Brains::default().models(&Config { kind: Kind::Codex, ..Default::default() }).await);
    plans_a_click(Kind::Codex).await;
}

#[tokio::test(flavor = "multi_thread")]
#[ignore]
async fn claude() {
    plans_a_click(Kind::Claude).await;
}

/// Set BLUESKI_WAV_DIR to a folder of 16 kHz mono WAV files named after what they say.
#[test]
#[ignore]
fn speech() {
    use blueski::voice::stt;
    let stt = stt::Stt::default();
    stt.warm("en").unwrap();
    for f in std::fs::read_dir(std::env::var("BLUESKI_WAV_DIR").unwrap()).unwrap().flatten() {
        let raw = std::fs::read(f.path()).unwrap();
        let data = raw.windows(4).position(|w| w == b"data").unwrap() + 8;
        let t = std::time::Instant::now();
        let said = stt.transcribe(&stt::from_pcm16(&raw[data..]), "en").unwrap();
        println!("{:?} -> {said:?} in {:.2}s", f.file_name(), t.elapsed().as_secs_f32());
        let norm = |s: &str| s.to_lowercase().chars().filter(|c| c.is_alphanumeric()).collect::<String>();
        assert_eq!(norm(&said), norm(f.path().file_stem().unwrap().to_str().unwrap()));
    }
}
