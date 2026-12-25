//! File actions, limited to ordinary folders inside the user's own profile.
use std::path::{Component, Path, PathBuf};

pub fn home() -> PathBuf {
    std::env::var_os("USERPROFILE").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("C:\\"))
}

/// Desktop, Documents and Pictures may be redirected to OneDrive, so Windows is asked where they are.
fn known(name: &str) -> Option<PathBuf> {
    use windows::Win32::System::Com::CoTaskMemFree;
    use windows::Win32::UI::Shell::*;
    let id = match name.to_lowercase().as_str() {
        "desktop" => FOLDERID_Desktop,
        "documents" | "my documents" => FOLDERID_Documents,
        "downloads" => FOLDERID_Downloads,
        "pictures" | "photos" => FOLDERID_Pictures,
        "videos" | "movies" => FOLDERID_Videos,
        "music" => FOLDERID_Music,
        _ => return None,
    };
    unsafe {
        let p = SHGetKnownFolderPath(&id, KF_FLAG_DEFAULT, None).ok()?;
        let s = p.to_string().ok();
        CoTaskMemFree(Some(p.0 as *const _));
        s.map(PathBuf::from)
    }
}

fn is_link(p: &Path) -> bool {
    use std::os::windows::fs::MetadataExt;
    const REPARSE: u32 = 0x400;
    const CLOUD_FILES: u32 = 0x0040_0000 | 0x0004_0000;
    // OneDrive marks its own folders this way too. Those are fine; links that lead elsewhere are not.
    std::fs::symlink_metadata(p).is_ok_and(|m| m.file_type().is_symlink() || (m.file_attributes() & REPARSE != 0 && m.file_attributes() & CLOUD_FILES == 0 && std::fs::read_link(p).is_ok()))
}

/// Turns "Documents/School" into a real path, or refuses.
pub fn resolve(raw: &str) -> Result<PathBuf, String> {
    resolve_with(raw, false)
}

/// `free` allows any ordinary path on the PC. Only Unleash turns that on.
pub fn resolve_with(raw: &str, free: bool) -> Result<PathBuf, String> {
    let raw = raw.trim().trim_matches(['"', '“', '”']).replace('/', "\\");
    let raw = raw.strip_prefix("my ").unwrap_or(&raw);
    let raw = raw.strip_suffix(" folder").unwrap_or(raw);
    if raw.is_empty() || raw == "~" {
        return Ok(home());
    }
    let first = raw.split('\\').next().unwrap_or("");
    let path = if let Some(base) = known(first) {
        base.join(raw[first.len()..].trim_start_matches('\\'))
    } else if let Some(rest) = raw.strip_prefix("~\\") {
        home().join(rest)
    } else if Path::new(raw).is_absolute() {
        PathBuf::from(raw)
    } else {
        home().join(raw)
    };
    if free {
        // Hidden streams and network or device paths stay closed.
        let t = path.to_string_lossy();
        return if t.starts_with("\\\\") || t.char_indices().any(|(i, c)| c == ':' && i != 1) { Err("Blueski can’t use that path.".into()) } else { Ok(path) };
    }
    check(&path)?;
    Ok(path)
}

fn check(path: &Path) -> Result<(), String> {
    let refuse = |why: &str| Err(format!("Blueski only works with ordinary folders in your profile ({why})."));
    let base = home();
    // Compared without regard to case, since Windows paths ignore it.
    let (p, b) = (path.to_string_lossy().to_lowercase(), base.to_string_lossy().to_lowercase());
    let inside_home = p == b || p.starts_with(&format!("{b}\\"));
    let known_base = ["desktop", "documents", "downloads", "pictures", "videos", "music"].iter().filter_map(|k| known(k))
        .find(|k| p.starts_with(&k.to_string_lossy().to_lowercase()));
    let Some(root) = (if inside_home { Some(base) } else { known_base }) else { return refuse("outside it") };
    let mut at = root.clone();
    for c in path.components().skip(root.components().count()) {
        let Component::Normal(name) = c else { return refuse("the path goes back up") };
        let n = name.to_string_lossy();
        // Colons name hidden streams; device names and trailing dots are reinterpreted by Windows.
        let stem = n.split('.').next().unwrap_or("").to_uppercase();
        let device = ["CON", "PRN", "AUX", "NUL"].contains(&stem.as_str()) || (stem.len() == 4 && (stem.starts_with("COM") || stem.starts_with("LPT")));
        if n.starts_with('.') || n.eq_ignore_ascii_case("AppData") || n.contains([':', '*', '?', '<', '>', '|', '"']) || device || n.ends_with([' ', '.']) {
            return refuse("hidden or special item");
        }
        at.push(name);
        if is_link(&at) {
            return refuse("a link");
        }
    }
    Ok(())
}

/// Adds a number rather than replacing something.
pub fn unique(path: &Path) -> PathBuf {
    if !path.exists() {
        return path.to_owned();
    }
    let stem = path.file_stem().unwrap_or_default().to_string_lossy().into_owned();
    let ext = path.extension().map(|e| format!(".{}", e.to_string_lossy())).unwrap_or_default();
    (2..).map(|n| path.with_file_name(format!("{stem} {n}{ext}"))).find(|p| !p.exists()).unwrap()
}

pub fn create_folder(name: &str, parent: Option<&str>) -> Result<PathBuf, String> {
    if name.contains(['\\', '/']) {
        return Err("Use a plain folder name.".into());
    }
    let dir = resolve(parent.unwrap_or("Desktop"))?;
    if !dir.is_dir() {
        return Err(format!("There is no folder called {}.", dir.display()));
    }
    let p = dir.join(name);
    check(&p)?;
    if p.exists() {
        return Err(format!("{name} already exists there."));
    }
    std::fs::create_dir(&p).map_err(|e| e.to_string())?;
    Ok(p)
}

pub fn screenshots_dir() -> PathBuf {
    known("pictures").unwrap_or_else(|| home().join("Pictures")).join("Screenshots")
}

pub fn save_screenshot(img: &image::RgbImage, folder: Option<&str>, name: &str) -> Result<PathBuf, String> {
    let dir = match folder {
        Some(f) => resolve(f)?,
        None => screenshots_dir(),
    };
    std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let p = unique(&dir.join(format!("{name}.png")));
    img.save(&p).map_err(|e| e.to_string())?;
    Ok(p)
}

pub fn transfer_latest_screenshot(folder: &str, mv: bool) -> Result<PathBuf, String> {
    let latest = std::fs::read_dir(screenshots_dir())
        .map_err(|_| "No screenshots yet.".to_owned())?
        .flatten()
        .filter(|e| e.path().extension().is_some_and(|x| x.eq_ignore_ascii_case("png") || x.eq_ignore_ascii_case("jpg")))
        .max_by_key(|e| e.metadata().and_then(|m| m.modified()).ok())
        .ok_or("No screenshots yet.")?
        .path();
    let dir = resolve(folder)?;
    if !dir.is_dir() {
        return Err(format!("There is no folder called {folder}."));
    }
    let to = unique(&dir.join(latest.file_name().unwrap()));
    std::fs::copy(&latest, &to).map_err(|e| e.to_string())?;
    if mv {
        std::fs::remove_file(&latest).map_err(|e| e.to_string())?;
    }
    Ok(to)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_ordinary_folders_in_the_profile() {
        for ok in ["Documents", "my Downloads", "Desktop/School", "~", "Pictures folder"] {
            assert!(resolve(ok).is_ok(), "{ok}: {:?}", resolve(ok));
        }
        for bad in ["C:\\Windows", "..\\..\\Windows", "Documents\\..\\..\\Public", ".ssh", "~/.aws", "AppData\\Roaming", "Documents\\a:b",
                    "\\\\server\\share", "Documents\\con", "Desktop\\x. "] {
            assert!(resolve(bad).is_err(), "{bad}: {:?}", resolve(bad));
        }
    }

    #[test]
    fn never_overwrites() {
        let d = std::env::temp_dir().join(format!("bsk-unique-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join("a.png"), "x").unwrap();
        assert_eq!(unique(&d.join("a.png")), d.join("a 2.png"));
        std::fs::remove_dir_all(&d).unwrap();
    }
}
