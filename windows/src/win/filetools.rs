//! The `files` tool: screenshots, crops, recordings, folders, text files and the clipboard.
//! New files never replace existing ones, and paths stay inside ordinary folders of the user's profile.
use super::files::{home, resolve_with, unique};
use super::{apps, capture, record};
use crate::core::keys::Rect;
use crate::core::redact::redact;
use image::RgbImage;
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

pub const OPS: &[&str] = &["screenshot", "copy_region", "record", "list", "latest", "find", "copy", "move", "mkdir", "read_text", "write_text", "reveal", "open_file", "clipboard_read", "clipboard_write"];
/// Opening one of these would run a program.
const RUNS: &[&str] = &["exe", "com", "scr", "bat", "cmd", "ps1", "psm1", "vbs", "vbe", "js", "jse", "wsf", "wsh", "hta", "msi", "msp", "msix", "appx", "appinstaller", "lnk", "url",
    "pif", "reg", "cpl", "jar", "py", "pyw", "rb", "sh", "inf", "application", "gadget", "chm", "scf", "settingcontent-ms", "iso", "img", "vhd", "vhdx"];
const IMAGES: &[&str] = &["png", "jpg", "jpeg", "webp", "heic", "tiff", "gif", "bmp"];
const VIDEOS: &[&str] = &["mov", "mp4", "mkv", "webm", "avi"];
const TEXTS: &[&str] = &["txt", "md", "json", "csv", "py", "swift", "rs", "js", "ts", "html", "css", "log"];

pub struct Done {
    pub text: String,
    pub path: Option<PathBuf>,
    pub image: Option<RgbImage>,
}
impl Done {
    fn new(text: impl Into<String>, path: Option<PathBuf>) -> Self {
        Self { text: text.into(), path, image: None }
    }
}

/// What the tool may do right now.
pub struct May<'a> {
    pub hwnd: isize,
    /// The user turned limits off.
    pub free: bool,
    /// The newest screenshot, so "move it" works.
    pub last: &'a Mutex<Option<PathBuf>>,
    pub ok: &'a (dyn Fn() -> bool + Sync),
}

pub fn changes_things(op: &str) -> bool {
    !["list", "latest", "find", "read_text", "clipboard_read"].contains(&op)
}

fn short(p: &Path) -> String {
    p.strip_prefix(home()).map(|r| format!("~\\{}", r.display())).unwrap_or_else(|_| p.display().to_string())
}
fn ext(p: &Path) -> String {
    p.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default()
}
fn name(p: &Path) -> String {
    p.file_name().unwrap_or_default().to_string_lossy().into_owned()
}
fn err(e: std::io::Error) -> String {
    match e.kind() {
        std::io::ErrorKind::NotFound => "That file or folder isn’t there.".into(),
        std::io::ErrorKind::PermissionDenied => "Windows didn’t allow access to that.".into(),
        _ => e.to_string(),
    }
}
fn hidden(p: &Path) -> bool {
    use std::os::windows::fs::MetadataExt;
    name(p).starts_with('.') || std::fs::symlink_metadata(p).is_ok_and(|m| m.file_attributes() & 0x6 != 0)
}
fn time(p: &Path) -> SystemTime {
    p.metadata().and_then(|m| m.modified()).unwrap_or(SystemTime::UNIX_EPOCH)
}

fn entries(dir: &Path, free: bool) -> Result<Vec<PathBuf>, String> {
    let mut v: Vec<PathBuf> = std::fs::read_dir(dir).map_err(err)?.flatten().map(|e| e.path()).filter(|p| free || (!hidden(p) && resolve_with(&p.to_string_lossy(), false).is_ok())).collect();
    v.sort_by_key(|p| std::cmp::Reverse(time(p)));
    Ok(v)
}

fn target(dest: &str, default_dir: &str, file: &str, kinds: &[&str], free: bool) -> Result<PathBuf, String> {
    let p = resolve_with(if dest.trim().is_empty() { default_dir } else { dest }, free)?;
    if kinds.contains(&ext(&p).as_str()) {
        std::fs::create_dir_all(p.parent().unwrap_or(&p)).map_err(err)?;
        return Ok(unique(&p));
    }
    std::fs::create_dir_all(&p).map_err(err)?;
    Ok(unique(&p.join(file)))
}

/// A crop given in thousandths of the picture.
pub fn crop(img: &RgbImage, r: Rect) -> RgbImage {
    let (w, h) = (img.width() as i64, img.height() as i64);
    let px = |v: i32, of: i64| v.clamp(0, 1000) as i64 * of / 1000;
    let (cw, ch) = (px(r.w, w).clamp(16.min(w), w), px(r.h, h).clamp(16.min(h), h));
    let (x, y) = (px(r.x, w).min(w - cw), px(r.y, h).min(h - ch));
    image::imageops::crop_imm(img, x as u32, y as u32, cw as u32, ch as u32).to_image()
}

fn latest(folder: &str, kind: &str, may: &May) -> Result<PathBuf, String> {
    let kind = kind.trim().trim_start_matches('.').to_lowercase();
    if kind.starts_with("screenshot") {
        if let Some(p) = may.last.lock().unwrap().clone().filter(|p| p.is_file()) {
            return Ok(p);
        }
    }
    let shot = kind.starts_with("screenshot");
    let mut dirs = vec![resolve_with(if folder.is_empty() { "Desktop" } else { folder }, may.free)?];
    if shot && folder.is_empty() { dirs.push(super::files::screenshots_dir()); }
    let fits = |p: &PathBuf| {
        let (e, n) = (ext(p), name(p).to_lowercase());
        p.is_file() && match kind.as_str() {
            "" => true,
            "screenshot" | "screenshots" => IMAGES.contains(&e.as_str()) && (["screenshot", "screen shot", "capture", "blueski"].iter().any(|w| n.contains(w)) || p.parent().is_some_and(|d| d.ends_with("Screenshots"))),
            "image" | "images" | "photo" | "photos" | "pic" | "picture" => IMAGES.contains(&e.as_str()),
            "video" | "videos" => VIDEOS.contains(&e.as_str()),
            "text" | "doc" | "note" | "code" => TEXTS.contains(&e.as_str()),
            k => e == k || n.contains(k),
        }
    };
    dirs.iter().flat_map(|d| entries(d, may.free).unwrap_or_default()).filter(fits).max_by_key(|p| time(p))
        .ok_or_else(|| format!("There’s no matching {} there.", if kind.is_empty() { "file" } else { &kind }))
}

fn transfer(mv: bool, from: &str, to: &str, may: &May) -> Result<Done, String> {
    if to.trim().is_empty() { return Err("Say where it should go.".into()); }
    let low = from.trim().to_lowercase();
    let src = if ["latest_screenshot", "latest screenshot", "last screenshot", "screenshot", "it", "that"].contains(&low.as_str()) { latest("", "screenshot", may)? } else { resolve_with(from, may.free)? };
    if !src.exists() { return Err(format!("“{from}” isn’t there.")); }
    if src == home() { return Err("Blueski won’t move or copy your whole home folder.".into()); }
    let to = resolve_with(to, may.free)?;
    if to.starts_with(&src) && src.is_dir() { return Err("A folder can’t go inside itself.".into()); }
    // A place without a file ending means a folder.
    let dest = if to.is_dir() || (to.extension().is_none() && src.is_file() && src.extension().is_some()) {
        std::fs::create_dir_all(&to).map_err(err)?;
        to.join(src.file_name().unwrap_or_default())
    } else {
        std::fs::create_dir_all(to.parent().unwrap_or(&to)).map_err(err)?;
        to
    };
    let dest = unique(&dest);
    fn copy(a: &Path, b: &Path, ok: &(dyn Fn() -> bool + Sync)) -> Result<(), String> {
        if !ok() { return Err("Stopped.".into()); }
        if a.is_dir() {
            std::fs::create_dir(b).map_err(err)?;
            for e in std::fs::read_dir(a).map_err(err)?.flatten() {
                copy(&e.path(), &b.join(e.file_name()), ok)?;
            }
            Ok(())
        } else {
            std::fs::copy(a, b).map(drop).map_err(err)
        }
    }
    if mv {
        // Across drives a rename is refused. The original goes only after the copy is complete.
        if std::fs::rename(&src, &dest).is_err() {
            copy(&src, &dest, may.ok)?;
            if src.is_dir() { std::fs::remove_dir_all(&src) } else { std::fs::remove_file(&src) }.map_err(err)?;
        }
        let mut last = may.last.lock().unwrap();
        if last.as_ref() == Some(&src) { *last = Some(dest.clone()); }
    } else {
        copy(&src, &dest, may.ok)?;
    }
    Ok(Done::new(format!("{} {} to {}.", if mv { "Moved" } else { "Copied" }, name(&src), short(&dest)), Some(dest)))
}

fn find(query: &str, folder: &str, may: &May) -> Result<Done, String> {
    let q = query.trim().to_lowercase();
    if q.is_empty() { return Err("Say what to look for.".into()); }
    let roots = if folder.trim().is_empty() || folder.trim() == "~" { vec!["Desktop", "Downloads", "Documents", "Pictures"] } else { vec![folder] };
    let mut hits = Vec::new();
    fn walk(dir: &Path, q: &str, depth: u32, may: &May, hits: &mut Vec<String>) {
        for p in entries(dir, may.free).unwrap_or_default() {
            if hits.len() >= 30 || !(may.ok)() { return; }
            if name(&p).to_lowercase().contains(q) { hits.push(short(&p)); }
            if depth < 3 && p.is_dir() { walk(&p, q, depth + 1, may, hits); }
        }
    }
    for r in roots {
        if let Ok(p) = resolve_with(r, may.free) { walk(&p, &q, 0, may, &mut hits); }
    }
    Ok(Done::new(if hits.is_empty() { format!("No files matching “{query}”.") } else { format!("Matches:\n{}", hits.join("\n")) }, None))
}

pub fn run(args: &Value, may: &May) -> Result<Done, String> {
    let s = |k: &str| args[k].as_str().unwrap_or("").trim().to_owned();
    let n = |k: &str, d: i64| args[k].as_f64().map_or(d, |v| v as i64) as i32;
    let (op, path, dest, query) = (s("op").to_lowercase(), s("path"), s("destination"), s("query"));
    let content = args["content"].as_str().unwrap_or("");
    match op.as_str() {
        "screenshot" | "copy_region" => {
            let window = s("target").eq_ignore_ascii_case("window");
            let full = if window { capture::window(may.hwnd) } else { capture::screen(may.hwnd) }.ok_or("I couldn’t capture that.")?;
            let part = op == "copy_region";
            let img = if part { crop(&full, Rect { x: n("x", 0), y: n("y", 0), w: n("w", 1000), h: n("h", 1000) }) } else { full };
            let file = format!("Blueski {}{}.png", if part { "crop " } else { "" }, crate::session::timestamp());
            let to = if dest.is_empty() && !part { &path } else { &dest };
            let dir = super::files::screenshots_dir();
            let p = target(to, &dir.to_string_lossy(), &file, &["png", "jpg", "jpeg"], may.free)?;
            img.save(&p).map_err(|e| e.to_string())?;
            let copied = args["copy_to_clipboard"].as_bool().unwrap_or(true) && apps::write_clipboard_image(&img);
            *may.last.lock().unwrap() = Some(p.clone());
            Ok(Done { text: format!("{} saved to {}{}.", if part { "Crop" } else { "Screenshot" }, short(&p), if copied { " and copied" } else { "" }), path: Some(p), image: Some(img) })
        }
        "record" => {
            let secs = n("seconds", 5).clamp(1, 15) as u64;
            let p = target(if dest.is_empty() { &path } else { &dest }, "Videos", &format!("Blueski recording {}.mp4", crate::session::timestamp()), &["mp4"], may.free)?;
            record::screen(may.hwnd, &p, secs, may.ok)?;
            Ok(Done::new(format!("Saved a {secs} s screen recording to {}.", short(&p)), Some(p)))
        }
        "list" => {
            let dir = resolve_with(if path.is_empty() { "Desktop" } else { &path }, may.free)?;
            let all = entries(&dir, may.free)?;
            let lines: Vec<String> = all.iter().take(40).map(|p| if p.is_dir() { format!("[folder] {}", name(p)) } else { format!("{} ({} KB)", name(p), p.metadata().map_or(0, |m| m.len().div_ceil(1024))) }).collect();
            Ok(Done::new(if lines.is_empty() { format!("{} is empty.", short(&dir)) } else { format!("{} ({} items, newest first):\n{}", short(&dir), all.len(), lines.join("\n")) }, Some(dir)))
        }
        "latest" => {
            let p = latest(&path, &query, may)?;
            Ok(Done::new(format!("Latest file: {}", short(&p)), Some(p)))
        }
        "find" => if query.is_empty() { find(&path, "", may) } else { find(&query, &path, may) },
        "copy" | "move" => transfer(op == "move", &path, &dest, may),
        "mkdir" => {
            let p = resolve_with(if path.is_empty() { &dest } else { &path }, may.free)?;
            std::fs::create_dir_all(&p).map_err(err)?;
            Ok(Done::new(format!("Created folder {}.", short(&p)), Some(p)))
        }
        "read_text" => {
            use std::io::Read;
            let p = resolve_with(&path, may.free)?;
            let mut raw = Vec::new();
            std::fs::File::open(&p).map_err(err)?.take(16_385).read_to_end(&mut raw).map_err(err)?;
            let more = raw.len() > 16_384;
            raw.truncate(16_384);
            let text = match std::str::from_utf8(&raw) {
                Ok(t) => t,
                // The cut may fall inside a letter.
                Err(e) if more && raw.len() - e.valid_up_to() < 4 => std::str::from_utf8(&raw[..e.valid_up_to()]).unwrap(),
                Err(_) => return Err(format!("{} isn’t a plain text file.", name(&p))),
            };
            Ok(Done::new(redact(text) + if more { "\n…(cut short)" } else { "" }, Some(p)))
        }
        "write_text" => {
            let p = resolve_with(&path, may.free)?;
            if p.is_dir() || path.is_empty() { return Err("Give the text file a name.".into()); }
            if !may.free && RUNS.contains(&ext(&p).as_str()) { return Err("Blueski won’t write files that can run as programs.".into()); }
            std::fs::create_dir_all(p.parent().unwrap_or(&p)).map_err(err)?;
            if args["append"] == true && p.is_file() {
                let old = std::fs::read_to_string(&p).map_err(|_| format!("{} isn’t a plain text file.", name(&p)))?;
                let gap = if old.is_empty() || old.ends_with('\n') { "" } else { "\n" };
                std::fs::write(&p, format!("{old}{gap}{content}")).map_err(err)?;
                return Ok(Done::new(format!("Added to {}.", short(&p)), Some(p)));
            }
            let p = unique(&p);
            std::fs::write(&p, content).map_err(err)?;
            Ok(Done::new(format!("Wrote {}.", short(&p)), Some(p)))
        }
        "reveal" => {
            let p = resolve_with(&path, may.free)?;
            if !p.exists() { return Err("That file or folder isn’t there.".into()); }
            use std::os::windows::process::CommandExt;
            std::process::Command::new("explorer.exe").raw_arg(format!("/select,\"{}\"", p.display())).spawn().map_err(err)?;
            Ok(Done::new(format!("Showed {} in File Explorer.", name(&p)), Some(p)))
        }
        "open_file" => {
            let p = resolve_with(&path, may.free)?;
            if !p.exists() { return Err("That file or folder isn’t there.".into()); }
            if !may.free && RUNS.contains(&ext(&p).as_str()) { return Err(format!("Blueski won’t open {} because it can run as a program.", name(&p))); }
            if apps::open_path(&p) { Ok(Done::new(format!("Opened {}.", name(&p)), Some(p))) } else { Err(format!("Windows couldn’t open {}.", name(&p))) }
        }
        "clipboard_read" => Ok(Done::new(match apps::read_clipboard().filter(|t| !t.is_empty()) {
            Some(t) => format!("Clipboard text:\n{}", redact(&t.chars().take(4000).collect::<String>())),
            None => match apps::clipboard_files() { v if v.is_empty() => "The clipboard is empty or doesn’t hold text.".into(), v => format!("Clipboard files:\n{}", v.join("\n")) },
        }, None)),
        "clipboard_write" => {
            let t = if content.is_empty() { &path } else { content };
            if apps::write_clipboard(t) { Ok(Done::new("Copied the text.", None)) } else { Err("The clipboard is busy. Try again.".into()) }
        }
        _ => Err(format!("“{op}” isn’t something the files tool can do.")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn go(v: Value, last: &Mutex<Option<PathBuf>>) -> Result<Done, String> {
        run(&v, &May { hwnd: 0, free: false, last, ok: &|| true })
    }

    #[test]
    fn works_on_real_files_without_replacing_any() {
        let last = Mutex::new(None);
        let root = format!("Documents/blueski-test-{}", crate::core::store::id());
        let at = |s: &str| format!("{root}/{s}");
        go(json!({"op":"write_text","path":at("a.txt"),"content":"one"}), &last).unwrap();
        let second = go(json!({"op":"write_text","path":at("a.txt"),"content":"two"}), &last).unwrap().path.unwrap();
        assert_eq!(name(&second), "a 2.txt", "the first file is kept");
        go(json!({"op":"write_text","path":at("a.txt"),"content":"é more","append":true}), &last).unwrap();
        assert_eq!(go(json!({"op":"read_text","path":at("a.txt")}), &last).unwrap().text, "one\né more");
        let moved = go(json!({"op":"move","path":at("a 2.txt"),"destination":at("sub")}), &last).unwrap().path.unwrap();
        assert!(moved.ends_with("sub\\a 2.txt") && moved.is_file() && !second.exists());
        go(json!({"op":"copy","path":at("sub"),"destination":at("sub copy")}), &last).unwrap();
        assert!(go(json!({"op":"find","query":"A 2","path":root}), &last).unwrap().text.matches("a 2.txt").count() == 2);
        assert!(go(json!({"op":"list","path":root}), &last).unwrap().text.contains("[folder] sub"));
        assert!(go(json!({"op":"latest","path":root,"query":"txt"}), &last).unwrap().path.unwrap().ends_with("a.txt"));
        for bad in [json!({"op":"write_text","path":at("x.ps1"),"content":"x"}), json!({"op":"open_file","path":at("nope.txt")}), json!({"op":"copy","path":at("sub"),"destination":at("sub/in")}),
            json!({"op":"move","path":"~","destination":at("z")}), json!({"op":"read_text","path":"AppData/Local"}), json!({"op":"delete","path":at("a.txt")}), json!({"op":"write_text","path":"","content":"x"})] {
            assert!(go(bad.clone(), &last).is_err(), "{bad}");
        }
        std::fs::remove_dir_all(resolve_with(&root, false).unwrap()).unwrap();
    }

    #[test]
    fn crops_stay_inside() {
        let img = RgbImage::new(200, 100);
        for (r, want) in [((0, 0, 1000, 1000), (200, 100)), ((500, 500, 1000, 1000), (200, 100)), ((900, 900, 1, 1), (16, 16)), ((-5, 2000, 500, 500), (100, 50))] {
            let c = crop(&img, Rect { x: r.0, y: r.1, w: r.2, h: r.3 });
            assert_eq!((c.width(), c.height()), want, "{r:?}");
        }
        assert_eq!(crop(&RgbImage::new(4, 4), Rect { x: 0, y: 0, w: 10, h: 10 }).width(), 4);
    }
}
