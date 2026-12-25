//! Finding and opening installed apps and websites.
use super::window::{self, Target};
use super::{com, wide};
use crate::core::visit::Visit;
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, RwLock};
use std::time::{Duration, Instant};
use windows::core::{Interface, PCWSTR};
use windows::Win32::System::Com::{CoTaskMemFree, IBindCtx};
use windows::Win32::UI::Shell::*;
use windows::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;

#[derive(Debug, Clone)]
pub struct App {
    pub name: String,
    /// Shell name inside the Apps folder. Covers both desktop and Store apps.
    pub id: String,
}

static APPS: LazyLock<RwLock<(Option<Instant>, Vec<App>)>> = LazyLock::new(Default::default);

fn enumerate() -> windows::core::Result<Vec<App>> {
    com();
    unsafe {
        let path = wide("shell:AppsFolder");
        let folder: IShellItem = SHCreateItemFromParsingName(PCWSTR(path.as_ptr()), None::<&IBindCtx>)?;
        let items: IEnumShellItems = folder.BindToHandler(None::<&IBindCtx>, &BHID_EnumItems)?;
        let text = |i: &IShellItem, form| {
            i.GetDisplayName(form).ok().map(|p| {
                let s = p.to_string().unwrap_or_default();
                CoTaskMemFree(Some(p.0 as *const _));
                s
            })
        };
        let mut out = Vec::new();
        loop {
            let mut got = [None];
            let mut n = 0;
            if items.Next(&mut got, Some(&mut n)).is_err() || n == 0 {
                break;
            }
            if let Some(i) = &got[0] {
                if let (Some(name), Some(id)) = (text(i, SIGDN_NORMALDISPLAY), text(i, SIGDN_PARENTRELATIVEPARSING)) {
                    // Links to help pages and uninstallers are not apps.
                    let low = name.to_lowercase();
                    if !id.starts_with("http") && !low.contains("uninstall") {
                        out.push(App { name, id });
                    }
                }
            }
        }
        Ok(out)
    }
}

pub fn refresh() {
    if let Ok(list) = enumerate() {
        *APPS.write().unwrap() = (Some(Instant::now()), list);
    }
}

fn apps() -> Vec<App> {
    let stale = APPS.read().unwrap().0.is_none_or(|t| t.elapsed() > Duration::from_secs(600));
    if stale {
        refresh();
    }
    APPS.read().unwrap().1.clone()
}

fn norm(s: &str) -> String {
    s.to_lowercase().chars().filter(|c| c.is_alphanumeric() || *c == ' ').collect::<String>().split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Best match, or `None` when the name is not clearly one app.
pub fn pick<'a>(query: &str, list: &'a [App]) -> Option<&'a App> {
    let mut q = norm(query);
    q = match q.as_str() {
        "chrome" => "google chrome".into(),
        "edge" => "microsoft edge".into(),
        "vs code" | "vscode" | "code" => "visual studio code".into(),
        "explorer" | "files" | "finder" | "file manager" => "file explorer".into(),
        "calc" => "calculator".into(),
        "command prompt" | "cmd" => "command prompt".into(),
        _ => q,
    };
    if q.is_empty() {
        return None;
    }
    let by = |f: &dyn Fn(&str) -> bool| list.iter().filter(|a| f(&norm(&a.name))).min_by_key(|a| a.name.len());
    by(&|n| n == q)
        .or_else(|| by(&|n| n.starts_with(&format!("{q} "))))
        .or_else(|| by(&|n| n.split(' ').any(|w| w == q) || n.contains(&format!(" {q} ")) || n.ends_with(&format!(" {q}"))))
        .or_else(|| if q.len() >= 4 { by(&|n| n.replace(' ', "") == q.replace(' ', "")) } else { None })
}

pub fn find(query: &str) -> Option<App> {
    pick(query, &apps()).cloned()
}

fn shell_open(file: &str, args: Option<&str>) -> bool {
    com();
    let (op, f, a) = (wide("open"), wide(file), args.map(wide));
    let r = unsafe {
        ShellExecuteW(None, PCWSTR(op.as_ptr()), PCWSTR(f.as_ptr()), a.as_ref().map_or(PCWSTR::null(), |a| PCWSTR(a.as_ptr())), PCWSTR::null(), SW_SHOWNORMAL)
    };
    r.0 as isize > 32
}

/// Waits for a window that was not in front before, so the next step has the right target.
fn wait_for(check: impl Fn(&Target) -> bool, timeout: Duration) -> Option<Target> {
    let end = Instant::now() + timeout;
    while Instant::now() < end {
        if let Some(t) = window::describe(window::foreground()).filter(|t| !window::is_shell_surface(t.hwnd) && check(t)) {
            return Some(t);
        }
        std::thread::sleep(Duration::from_millis(60));
    }
    None
}

/// Switches to the app if it is open, otherwise starts it.
pub fn launch(name: &str) -> Result<Option<Target>, String> {
    let app = find(name).ok_or_else(|| format!("I couldn’t find an app called “{name}”."))?;
    let want = norm(&app.name);
    let is_it = |t: &Target| {
        let (a, title) = (norm(&t.app), norm(&t.title));
        a == want || title == want || title.ends_with(&format!(" {want}")) || (a.len() > 3 && want.contains(&a))
    };
    for hwnd in window::list() {
        if let Some(t) = window::describe(hwnd).filter(|t| t.pid != std::process::id() && is_it(t)) {
            if window::focus(hwnd) {
                return Ok(Some(t));
            }
        }
    }
    let before = window::foreground();
    if !shell_open(&format!("shell:AppsFolder\\{}", app.id), None) {
        return Err(format!("Windows couldn’t open {}.", app.name));
    }
    let me = std::process::id();
    Ok(wait_for(|t| t.hwnd != before && t.pid != me, Duration::from_secs(8)))
}

fn browser_exe(name: &str) -> Option<PathBuf> {
    let exe = match name {
        "Google Chrome" => "chrome.exe",
        "Microsoft Edge" => "msedge.exe",
        "Firefox" => "firefox.exe",
        "Brave" => "brave.exe",
        "Vivaldi" => "vivaldi.exe",
        "Opera" => "opera.exe",
        "Arc" => "arc.exe",
        _ => return None,
    };
    registry_app_path(exe)
}

/// Where Windows records installed programs by file name.
fn registry_app_path(exe: &str) -> Option<PathBuf> {
    use windows::Win32::UI::Shell::{AssocQueryStringW, ASSOCF_INIT_BYEXENAME, ASSOCSTR_EXECUTABLE};
    let w = wide(exe);
    let mut buf = [0u16; 1024];
    let mut n = buf.len() as u32;
    unsafe {
        AssocQueryStringW(ASSOCF_INIT_BYEXENAME, ASSOCSTR_EXECUTABLE, PCWSTR(w.as_ptr()), PCWSTR::null(), Some(windows::core::PWSTR(buf.as_mut_ptr())), &mut n).ok().ok()?;
    }
    let p = PathBuf::from(String::from_utf16_lossy(&buf[..n.saturating_sub(1) as usize]));
    (p.exists() && p.file_name()?.to_str()?.eq_ignore_ascii_case(exe)).then_some(p)
}

/// Opens an address, preferring the named browser, then the one already in use, then the default.
pub fn visit(v: &Visit, current: Option<&Target>) -> Result<Option<Target>, String> {
    let named = v.browser.filter(|b| *b != "browser");
    let exe = match named {
        Some(b) => Some(browser_exe(b).ok_or_else(|| format!("{b} isn’t installed."))?),
        None => current.filter(|t| window::is_browser(&t.exe)).and_then(|t| window::exe_path(t.pid)).map(PathBuf::from),
    };
    let opened = match &exe {
        // The address is passed as one argument to the program itself, never through a command line shell.
        Some(p) => std::process::Command::new(p).arg(v.url.as_str()).spawn().is_ok(),
        None => shell_open(v.url.as_str(), None),
    };
    if !opened {
        return Err("Windows couldn’t open that address.".into());
    }
    std::thread::sleep(Duration::from_millis(350));
    Ok(wait_for(|t| window::is_browser(&t.exe), Duration::from_secs(8)))
}

/// Opens a folder or a known settings link.
pub fn open_path(p: &Path) -> bool {
    shell_open(&p.to_string_lossy(), None)
}
/// A web page that Blueski itself chose.
pub fn open_web(address: &str) -> bool {
    address.starts_with("https://") && shell_open(address, None)
}
pub fn open_uri(uri: &'static str) -> bool {
    shell_open(uri, None)
}

pub fn read_clipboard() -> Option<String> {
    use windows::Win32::Foundation::HGLOBAL;
    use windows::Win32::System::DataExchange::*;
    use windows::Win32::System::Memory::{GlobalLock, GlobalUnlock};
    unsafe {
        OpenClipboard(None).ok()?;
        let out = GetClipboardData(13).ok().and_then(|h| {
            let g = HGLOBAL(h.0);
            let p = GlobalLock(g) as *const u16;
            if p.is_null() {
                return None;
            }
            let s = PCWSTR(p).to_string().ok();
            let _ = GlobalUnlock(g);
            s
        });
        let _ = CloseClipboard();
        out
    }
}

/// Files copied in File Explorer.
pub fn clipboard_files() -> Vec<String> {
    use windows::Win32::System::DataExchange::*;
    use windows::Win32::UI::Shell::{DragQueryFileW, HDROP};
    let mut out = Vec::new();
    unsafe {
        if OpenClipboard(None).is_err() {
            return out;
        }
        if let Ok(h) = GetClipboardData(15) {
            let d = HDROP(h.0);
            for i in 0..DragQueryFileW(d, u32::MAX, None).min(50) {
                let mut buf = vec![0u16; DragQueryFileW(d, i, None) as usize + 1];
                let n = DragQueryFileW(d, i, Some(&mut buf)) as usize;
                out.push(String::from_utf16_lossy(&buf[..n]));
            }
        }
        let _ = CloseClipboard();
    }
    out
}

pub fn write_clipboard_image(img: &image::RgbImage) -> bool {
    let (w, h) = (img.width() as usize, img.height() as usize);
    let row = (w * 3).div_ceil(4) * 4;
    let mut dib = Vec::with_capacity(40 + row * h);
    for v in [40u32, w as u32, h as u32] { dib.extend(v.to_le_bytes()); }
    dib.extend([1, 0, 24, 0]);
    dib.extend([0u8; 24]);
    // Bitmaps are stored from the bottom row up, blue first.
    for y in (0..h).rev() {
        let start = dib.len();
        for x in 0..w {
            let p = img.get_pixel(x as u32, y as u32).0;
            dib.extend([p[2], p[1], p[0]]);
        }
        dib.resize(start + row, 0);
    }
    put_clipboard(8, &dib)
}

pub fn write_clipboard(text: &str) -> bool {
    let bytes: Vec<u8> = wide(text).into_iter().flat_map(u16::to_le_bytes).collect();
    put_clipboard(13, &bytes)
}

fn put_clipboard(format: u32, bytes: &[u8]) -> bool {
    use windows::Win32::Foundation::HANDLE;
    use windows::Win32::System::DataExchange::*;
    use windows::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
    unsafe {
        if OpenClipboard(None).is_err() {
            return false;
        }
        let _ = EmptyClipboard();
        let ok = GlobalAlloc(GMEM_MOVEABLE, bytes.len()).is_ok_and(|g| {
            let p = GlobalLock(g) as *mut u8;
            if p.is_null() {
                return false;
            }
            std::ptr::copy_nonoverlapping(bytes.as_ptr(), p, bytes.len());
            let _ = GlobalUnlock(g);
            SetClipboardData(format, Some(HANDLE(g.0))).is_ok()
        });
        let _ = CloseClipboard();
        ok
    }
}

#[allow(unused_imports)]
use Interface as _;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn picks_the_app_people_mean() {
        let list: Vec<App> = ["Google Chrome", "Chrome Remote Desktop", "Notepad", "Notepad++", "Visual Studio Code", "Visual Studio Installer", "File Explorer", "OBS Studio", "Paint", "Paint 3D"]
            .iter().map(|n| App { name: (*n).into(), id: (*n).into() }).collect();
        let p = |q: &str| pick(q, &list).map(|a| a.name.as_str());
        assert_eq!(p("chrome"), Some("Google Chrome"));
        assert_eq!(p("Notepad"), Some("Notepad"));
        assert_eq!(p("vs code"), Some("Visual Studio Code"));
        assert_eq!(p("obs"), Some("OBS Studio"));
        assert_eq!(p("paint"), Some("Paint"));
        assert_eq!(p("explorer"), Some("File Explorer"));
        assert_eq!(p("photoshop"), None);
        assert_eq!(p("pad"), None, "part of a word is not a match");
        assert_eq!(p(""), None);
    }
}
