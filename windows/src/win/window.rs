//! Finding, checking, focusing and arranging windows.
use super::wide;
use crate::core::command::WindowOp;
use crate::core::keys::Rect;
use std::time::Duration;
use windows::core::{BOOL, PCWSTR, PWSTR};
use windows::Win32::Foundation::{CloseHandle, HWND, LPARAM, POINT, RECT, WPARAM};
use windows::Win32::Graphics::Dwm::{DwmGetWindowAttribute, DWMWA_CLOAKED, DWMWA_EXTENDED_FRAME_BOUNDS};
use windows::Win32::Graphics::Gdi::{GetMonitorInfoW, MonitorFromWindow, MONITORINFO, MONITOR_DEFAULTTONEAREST};
use windows::Win32::System::Threading::*;
use windows::Win32::UI::HiDpi::GetDpiForWindow;
use windows::Win32::UI::Input::KeyboardAndMouse::{keybd_event, KEYBD_EVENT_FLAGS, KEYEVENTF_KEYUP};
use windows::Win32::UI::WindowsAndMessaging::*;

/// The window a task belongs to. Every action checks it is still the same one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Target {
    pub hwnd: isize,
    pub pid: u32,
    pub title: String,
    pub exe: String,
    /// Friendly app name.
    pub app: String,
}

pub fn h(hwnd: isize) -> HWND {
    HWND(hwnd as *mut _)
}

pub fn title(hwnd: isize) -> String {
    let mut buf = [0u16; 512];
    let n = unsafe { GetWindowTextW(h(hwnd), &mut buf) };
    String::from_utf16_lossy(&buf[..n.max(0) as usize])
}

pub fn class(hwnd: isize) -> String {
    let mut buf = [0u16; 128];
    let n = unsafe { GetClassNameW(h(hwnd), &mut buf) };
    String::from_utf16_lossy(&buf[..n.max(0) as usize])
}

pub fn pid(hwnd: isize) -> u32 {
    let mut p = 0;
    unsafe { GetWindowThreadProcessId(h(hwnd), Some(&mut p)) };
    p
}

pub fn exe_path(pid: u32) -> Option<String> {
    unsafe {
        let p = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid).ok()?;
        let mut buf = [0u16; 1024];
        let mut n = buf.len() as u32;
        let r = QueryFullProcessImageNameW(p, PROCESS_NAME_WIN32, PWSTR(buf.as_mut_ptr()), &mut n);
        let _ = CloseHandle(p);
        r.ok()?;
        Some(String::from_utf16_lossy(&buf[..n as usize]))
    }
}

fn friendly(exe: &str, title: &str) -> String {
    let stem = exe.trim_end_matches(".exe");
    match stem.to_lowercase().as_str() {
        "chrome" => "Google Chrome".into(),
        "msedge" => "Microsoft Edge".into(),
        "firefox" => "Firefox".into(),
        "brave" => "Brave".into(),
        "vivaldi" => "Vivaldi".into(),
        "opera" => "Opera".into(),
        "arc" => "Arc".into(),
        "explorer" => if title.is_empty() || title == "Program Manager" { "Desktop".into() } else { "File Explorer".into() },
        "code" => "Visual Studio Code".into(),
        "windowsterminal" => "Terminal".into(),
        // Store apps share one host process, so the title is the only useful name.
        "applicationframehost" => title.rsplit(" - ").next().unwrap_or(title).trim().to_owned(),
        _ => {
            let mut c = stem.chars();
            c.next().map(|f| f.to_uppercase().collect::<String>() + c.as_str()).unwrap_or_default()
        }
    }
}

pub fn is_browser(exe: &str) -> bool {
    ["chrome.exe", "msedge.exe", "firefox.exe", "brave.exe", "vivaldi.exe", "opera.exe", "arc.exe"].contains(&exe.to_lowercase().as_str())
}

pub fn describe(hwnd: isize) -> Option<Target> {
    if hwnd == 0 || !exists(hwnd) {
        return None;
    }
    let pid = pid(hwnd);
    let title = title(hwnd);
    let exe = exe_path(pid).and_then(|p| p.rsplit('\\').next().map(str::to_owned)).unwrap_or_default();
    Some(Target { hwnd, pid, app: friendly(&exe, &title), title, exe })
}

pub fn exists(hwnd: isize) -> bool {
    unsafe { IsWindow(Some(h(hwnd))).as_bool() }
}

pub fn foreground() -> isize {
    unsafe { GetForegroundWindow().0 as isize }
}

/// The desktop and taskbar are never a target for clicks or typing.
pub fn is_shell_surface(hwnd: isize) -> bool {
    matches!(class(hwnd).as_str(), "Progman" | "WorkerW" | "Shell_TrayWnd" | "Shell_SecondaryTrayWnd" | "XamlExplorerHostIslandWindow" | "ForegroundStaging" | "MultitaskingViewFrame")
}

impl Target {
    /// Still open, and the handle has not been reused by another program.
    pub fn alive(&self) -> bool {
        exists(self.hwnd) && pid(self.hwnd) == self.pid
    }
    /// In front, or showing one of its own dialogs.
    pub fn in_front(&self) -> bool {
        let f = foreground();
        self.alive() && (f == self.hwnd || (f != 0 && pid(f) == self.pid && root_owner(f) == root_owner(self.hwnd)))
    }
    pub fn rect(&self) -> Option<Rect> {
        rect(self.hwnd)
    }
}

fn root_owner(hwnd: isize) -> isize {
    unsafe { GetAncestor(h(hwnd), GA_ROOTOWNER).0 as isize }
}

/// Top-level window under a screen point.
pub fn at_point(x: i32, y: i32) -> isize {
    unsafe { GetAncestor(WindowFromPoint(POINT { x, y }), GA_ROOT).0 as isize }
}

/// Visible bounds in physical pixels, without the invisible resize border.
pub fn rect(hwnd: isize) -> Option<Rect> {
    let mut r = RECT::default();
    unsafe {
        if IsIconic(h(hwnd)).as_bool() {
            return None;
        }
        DwmGetWindowAttribute(h(hwnd), DWMWA_EXTENDED_FRAME_BOUNDS, &mut r as *mut _ as *mut _, size_of::<RECT>() as u32)
            .or_else(|_| GetWindowRect(h(hwnd), &mut r))
            .ok()?;
    }
    (r.right > r.left && r.bottom > r.top).then(|| Rect { x: r.left, y: r.top, w: r.right - r.left, h: r.bottom - r.top })
}

/// Full bounds including the resize border, which is what `PrintWindow` draws.
pub fn outer_rect(hwnd: isize) -> Option<Rect> {
    let mut r = RECT::default();
    unsafe { GetWindowRect(h(hwnd), &mut r).ok()? };
    (r.right > r.left && r.bottom > r.top).then(|| Rect { x: r.left, y: r.top, w: r.right - r.left, h: r.bottom - r.top })
}

pub struct Monitor {
    pub full: Rect,
    pub work: Rect,
    pub scale: f64,
}

pub fn monitor(hwnd: isize) -> Monitor {
    unsafe {
        let mut info = MONITORINFO { cbSize: size_of::<MONITORINFO>() as u32, ..Default::default() };
        let _ = GetMonitorInfoW(MonitorFromWindow(h(hwnd), MONITOR_DEFAULTTONEAREST), &mut info);
        let c = |r: RECT| Rect { x: r.left, y: r.top, w: r.right - r.left, h: r.bottom - r.top };
        let dpi = GetDpiForWindow(h(hwnd));
        Monitor { full: c(info.rcMonitor), work: c(info.rcWork), scale: if dpi == 0 { 1.0 } else { dpi as f64 / 96.0 } }
    }
}

pub fn monitor_at(x: i32, y: i32) -> Monitor {
    unsafe {
        let mut info = MONITORINFO { cbSize: size_of::<MONITORINFO>() as u32, ..Default::default() };
        let _ = GetMonitorInfoW(windows::Win32::Graphics::Gdi::MonitorFromPoint(windows::Win32::Foundation::POINT { x, y }, MONITOR_DEFAULTTONEAREST), &mut info);
        let c = |r: RECT| Rect { x: r.left, y: r.top, w: r.right - r.left, h: r.bottom - r.top };
        Monitor { full: c(info.rcMonitor), work: c(info.rcWork), scale: 1.0 }
    }
}

fn cloaked(hwnd: isize) -> bool {
    let mut v = 0u32;
    unsafe {
        let _ = DwmGetWindowAttribute(h(hwnd), DWMWA_CLOAKED, &mut v as *mut _ as *mut _, 4);
    }
    v != 0
}

/// Ordinary windows in front-to-back order.
pub fn list() -> Vec<isize> {
    unsafe extern "system" fn each(w: HWND, out: LPARAM) -> BOOL {
        let out = &mut *(out.0 as *mut Vec<isize>);
        let hwnd = w.0 as isize;
        let tool = GetWindowLongPtrW(w, GWL_EXSTYLE) as u32 & WS_EX_TOOLWINDOW.0 != 0;
        if IsWindowVisible(w).as_bool() && !tool && !cloaked(hwnd) && !is_shell_surface(hwnd) && !title(hwnd).is_empty() {
            out.push(hwnd);
        }
        true.into()
    }
    let mut out: Vec<isize> = Vec::new();
    unsafe {
        let _ = EnumWindows(Some(each), LPARAM(&mut out as *mut _ as isize));
    }
    out
}

/// Brings a window forward and waits until Windows agrees.
pub fn focus(hwnd: isize) -> bool {
    if foreground() == hwnd {
        return true;
    }
    unsafe {
        if IsIconic(h(hwnd)).as_bool() {
            let _ = ShowWindow(h(hwnd), SW_RESTORE);
        }
        for attempt in 0..4 {
            if attempt > 0 {
                // Windows only lets the program with the latest input change focus. An unassigned key counts.
                keybd_event(0xE8, 0, KEYBD_EVENT_FLAGS(0), super::input::MARK);
                keybd_event(0xE8, 0, KEYEVENTF_KEYUP, super::input::MARK);
            }
            let _ = SetForegroundWindow(h(hwnd));
            for _ in 0..12 {
                if foreground() == hwnd {
                    return true;
                }
                std::thread::sleep(Duration::from_millis(15));
            }
        }
    }
    false
}

pub fn arrange(hwnd: isize, op: WindowOp) -> bool {
    unsafe {
        match op {
            WindowOp::Maximize => { let _ = ShowWindow(h(hwnd), SW_MAXIMIZE); }
            WindowOp::Minimize => { let _ = ShowWindow(h(hwnd), SW_MINIMIZE); }
            WindowOp::Left | WindowOp::Right => {
                let _ = ShowWindow(h(hwnd), SW_RESTORE);
                let work = monitor(hwnd).work;
                let half = work.w / 2;
                // The invisible border is added back so the visible edge meets the screen edge.
                let (Some(o), Some(v)) = (outer_rect(hwnd), rect(hwnd)) else { return false };
                let (l, t) = (v.x - o.x, v.y - o.y);
                let (r, b) = (o.w - v.w - l, o.h - v.h - t);
                let x = if op == WindowOp::Left { work.x } else { work.x + half };
                return SetWindowPos(h(hwnd), None, x - l, work.y - t, half + l + r, work.h + t + b, SWP_NOZORDER | SWP_NOACTIVATE).is_ok();
            }
        }
    }
    true
}

pub fn close(hwnd: isize) {
    unsafe {
        let _ = PostMessageW(Some(h(hwnd)), WM_CLOSE, WPARAM(0), LPARAM(0));
    }
}

pub fn find_by_title(t: &str) -> isize {
    let w = wide(t);
    unsafe { FindWindowW(None, PCWSTR(w.as_ptr())).map(|x| x.0 as isize).unwrap_or(0) }
}
