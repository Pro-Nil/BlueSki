//! Signs the update information for a release.
//!   cargo run --example sign_manifest -- --public                      print the public key for BLUESKI_UPDATE_PRIVKEY
//!   cargo run --example sign_manifest -- <zip> <version> <https url> <out file> [notes]
use blueski::update;

fn main() {
    let a: Vec<String> = std::env::args().skip(1).collect();
    let key = std::env::var("BLUESKI_UPDATE_PRIVKEY").unwrap_or_default();
    let r = match &a[..] {
        [f] if f == "--public" => update::public_of(&key).map(|p| println!("BLUESKI_UPDATE_PUBLIC_KEY={p}")).ok_or("Set BLUESKI_UPDATE_PRIVKEY to a Base64 key of 32 random bytes.".to_owned()),
        [zip, version, url, out, rest @ ..] => std::fs::read(zip).map_err(|e| e.to_string())
            .and_then(|z| update::sign(&key, &z, version, url, rest.first().map_or("", |n| n)))
            .and_then(|s| std::fs::write(out, s).map_err(|e| e.to_string())),
        _ => Err("Usage: sign_manifest --public | <zip> <version> <https url> <out file> [notes]".into()),
    };
    if let Err(e) = r { eprintln!("{e}"); std::process::exit(1); }
}
