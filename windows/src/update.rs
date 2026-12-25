//! Checks for a newer version. The list of releases is signed, so a changed download page can't offer something else.
use crate::voice::{decode, encode};
use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::time::Duration;

/// Its own file, so the Mac and Windows apps never read each other's.
const MANIFEST: &str = "https://github.com/gvbytes/BlueSki/releases/latest/download/update-manifest-windows.signed.json";
/// Built into official releases only.
const PUBLIC_KEY: Option<&str> = option_env!("BLUESKI_UPDATE_PUBLIC_KEY");
const HOSTS: &[&str] = &["github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com"];

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Manifest {
    pub version: String,
    /// The oldest Windows build it runs on, such as 19041.
    pub min_windows: u32,
    pub url: String,
    pub sha256: String,
    pub notes: String,
}
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Envelope {
    manifest_base64: String,
    signature_base64: String,
}

fn key32(b64: &str) -> Option<[u8; 32]> {
    decode(b64.trim()).try_into().ok()
}

pub fn verify(raw: &[u8], public: &str) -> Result<Manifest, String> {
    let bad = || "The update information isn’t signed by Blueski, so it was ignored.".to_owned();
    let key = key32(public).and_then(|k| VerifyingKey::from_bytes(&k).ok()).ok_or_else(bad)?;
    let e: Envelope = serde_json::from_slice(raw).map_err(|_| bad())?;
    let body = decode(&e.manifest_base64);
    let sig: [u8; 64] = decode(&e.signature_base64).try_into().map_err(|_| bad())?;
    key.verify_strict(&body, &Signature::from_bytes(&sig)).map_err(|_| bad())?;
    let m: Manifest = serde_json::from_slice(&body).map_err(|_| bad())?;
    let link = url::Url::parse(&m.url).map_err(|_| bad())?;
    (link.scheme() == "https" && m.sha256.len() == 64 && m.sha256.chars().all(|c| c.is_ascii_hexdigit())).then_some(m).ok_or_else(bad)
}

/// Used by the release script. The private key never leaves that machine.
pub fn sign(private: &str, file: &[u8], version: &str, url: &str, notes: &str) -> Result<String, String> {
    let key = SigningKey::from_bytes(&key32(private).ok_or("BLUESKI_UPDATE_PRIVKEY must be a Base64 key of 32 bytes.")?);
    let sha256 = Sha256::digest(file).iter().map(|b| format!("{b:02x}")).collect();
    let body = serde_json::to_vec(&Manifest { version: version.into(), min_windows: 19041, url: url.into(), sha256, notes: notes.into() }).map_err(|e| e.to_string())?;
    let out = serde_json::to_string_pretty(&Envelope { signature_base64: encode(&key.sign(&body).to_bytes()), manifest_base64: encode(&body) }).map_err(|e| e.to_string())?;
    verify(out.as_bytes(), &encode(key.verifying_key().as_bytes()))?;
    Ok(out)
}
pub fn public_of(private: &str) -> Option<String> {
    Some(encode(SigningKey::from_bytes(&key32(private)?).verifying_key().as_bytes()))
}

pub fn is_newer(remote: &str, here: &str) -> bool {
    let read = |s: &str| {
        let s = s.trim().trim_start_matches('v').split('+').next().unwrap_or("").to_owned();
        let (n, pre) = s.split_once('-').map_or((s.clone(), false), |(a, _)| (a.to_owned(), true));
        let mut v: Vec<u32> = n.split('.').map(|p| p.parse().unwrap_or(0)).collect();
        v.resize(4, 0);
        // A finished version is newer than its own preview.
        (v, !pre)
    };
    read(remote) > read(here)
}

/// Sends nothing about the user: only a plain request for the signed file.
pub async fn check() -> Result<Option<Manifest>, String> {
    let Some(key) = PUBLIC_KEY.filter(|k| !k.trim().is_empty()) else {
        return Err("This copy was built from source, so it can’t check for updates.".into());
    };
    let here = reqwest::redirect::Policy::custom(|a| {
        let ok = a.url().scheme() == "https" && a.url().host_str().is_some_and(|h| HOSTS.contains(&h)) && a.previous().len() < 6;
        if ok { a.follow() } else { a.stop() }
    });
    let c = reqwest::Client::builder().redirect(here).timeout(Duration::from_secs(20)).user_agent("Blueski").build().map_err(|e| e.to_string())?;
    let r = c.get(MANIFEST).send().await.map_err(|_| "Couldn’t reach the update page. Check your connection.")?;
    if r.status().as_u16() == 404 { return Ok(None); }
    if !r.status().is_success() { return Err(format!("The update check failed ({}).", r.status().as_u16())); }
    let raw = r.bytes().await.map_err(|_| "The update check was interrupted.")?;
    let m = verify(&raw, key)?;
    if !is_newer(&m.version, env!("CARGO_PKG_VERSION")) { return Ok(None); }
    let build = crate::win::windows_build();
    if build < m.min_windows { return Err(format!("Blueski {} needs a newer version of Windows.", m.version)); }
    Ok(Some(m))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_correctly_signed_manifest_counts() {
        let (mine, other) = (encode(&[7; 32]), encode(&[8; 32]));
        let good = sign(&mine, b"zip", "9.0.0", "https://github.com/x.zip", "n").unwrap();
        let m = verify(good.as_bytes(), &public_of(&mine).unwrap()).unwrap();
        assert_eq!((m.version.as_str(), m.sha256.len()), ("9.0.0", 64));
        assert!(verify(good.as_bytes(), &public_of(&other).unwrap()).is_err());
        let mut e: serde_json::Value = serde_json::from_str(&good).unwrap();
        e["manifestBase64"] = serde_json::json!(encode(&[decode(e["manifestBase64"].as_str().unwrap()), b" ".to_vec()].concat()));
        assert!(verify(e.to_string().as_bytes(), &public_of(&mine).unwrap()).is_err());
        assert!(sign(&mine, b"zip", "9.0.0", "http://github.com/x.zip", "n").is_err());
        assert!(verify(b"{}", "").is_err());
    }
    #[test]
    fn versions() {
        for (a, b, want) in [("1.2.0", "1.1.9", true), ("1.1.0", "1.1.0", false), ("v1.10.0", "1.9.0", true), ("1.1.0", "1.1.0-beta", true), ("1.1.0-beta", "1.1.0", false), ("1.1", "1.1.0", false), ("junk", "1.0", false)] {
            assert_eq!(is_newer(a, b), want, "{a} {b}");
        }
    }
}
