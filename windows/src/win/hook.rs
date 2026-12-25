//! System-wide key and mouse watching: the talk shortcut, double-Esc stop, and noticing the user take over.
//!
//! The callbacks run for every key press on the PC, so they only compare numbers and send a message.
//! Keys are never stored or passed on.
use super::input::MARK;
use crate::core::keys::Shortcut;
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU32, Ordering::Relaxed};
use std::sync::{Mutex, OnceLock};
use tokio::sync::mpsc::UnboundedSender;
use windows::Win32::Foundation::{LPARAM, LRESULT, WPARAM};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::SystemInformation::GetTickCount64;
use windows::Win32::System::Threading::GetCurrentThreadId;
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::WindowsAndMessaging::*;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Event {
    HotkeyDown,
    HotkeyUp,
    /// Esc twice within 0.85 s.
    Emergency,
    /// The user moved the mouse or typed while Blueski was acting.
    Takeover,
}

static TX: OnceLock<UnboundedSender<Event>> = OnceLock::new();
static THREAD: AtomicU32 = AtomicU32::new(0);
static HOTKEY_VK: AtomicU32 = AtomicU32::new(0x20);
static HOTKEY_MODS: AtomicU32 = AtomicU32::new(2);
static HELD: AtomicBool = AtomicBool::new(false);
static LAST_ESC: AtomicI64 = AtomicI64::new(-10_000);
static ACTING: AtomicBool = AtomicBool::new(false);
static TAKEN: AtomicBool = AtomicBool::new(false);
static ORIGIN: Mutex<Option<(i32, i32)>> = Mutex::new(None);

pub const ESC_WINDOW_MS: i64 = 850;
pub const TAKEOVER_PX: i32 = 14;
const WATCH_MOUSE: u32 = WM_APP + 1;
const IGNORE_MOUSE: u32 = WM_APP + 2;

fn emit(e: Event) {
    if let Some(tx) = TX.get() {
        let _ = tx.send(e);
    }
}

fn down(vk: u16) -> bool {
    unsafe { GetAsyncKeyState(vk as i32) < 0 }
}

fn modifiers() -> u32 {
    down(0x11) as u32 | (down(0x12) as u32) << 1 | (down(0x10) as u32) << 2 | ((down(0x5B) || down(0x5C)) as u32) << 3
}

fn takeover() {
    if ACTING.load(Relaxed) && !TAKEN.swap(true, Relaxed) {
        emit(Event::Takeover);
    }
}

unsafe extern "system" fn keyboard(code: i32, w: WPARAM, l: LPARAM) -> LRESULT {
    if code == HC_ACTION as i32 {
        let k = &*(l.0 as *const KBDLLHOOKSTRUCT);
        if k.dwExtraInfo != MARK {
            let is_down = matches!(w.0 as u32, WM_KEYDOWN | WM_SYSKEYDOWN);
            if k.vkCode == HOTKEY_VK.load(Relaxed) {
                if is_down && (HELD.load(Relaxed) || modifiers() == HOTKEY_MODS.load(Relaxed)) {
                    if !HELD.swap(true, Relaxed) {
                        // Without this, letting go of Alt alone would open the target app's menu.
                        keybd_event(0xE8, 0, KEYBD_EVENT_FLAGS(0), MARK);
                        keybd_event(0xE8, 0, KEYEVENTF_KEYUP, MARK);
                        emit(Event::HotkeyDown);
                    }
                    return LRESULT(1);
                }
                if !is_down && HELD.swap(false, Relaxed) {
                    emit(Event::HotkeyUp);
                    return LRESULT(1);
                }
            } else if is_down {
                if k.vkCode == 0x1B {
                    let now = GetTickCount64() as i64;
                    if now - LAST_ESC.swap(now, Relaxed) <= ESC_WINDOW_MS {
                        LAST_ESC.store(-10_000, Relaxed);
                        emit(Event::Emergency);
                    }
                }
                // Modifiers alone are not a takeover: they are half of the talk shortcut.
                if !matches!(k.vkCode, 0x10..=0x12 | 0x5B | 0x5C | 0xA0..=0xA5 | 0xE8) {
                    takeover();
                }
            }
        }
    }
    CallNextHookEx(None, code, w, l)
}

unsafe extern "system" fn mouse(code: i32, w: WPARAM, l: LPARAM) -> LRESULT {
    if code == HC_ACTION as i32 && ACTING.load(Relaxed) {
        let m = &*(l.0 as *const MSLLHOOKSTRUCT);
        if m.dwExtraInfo != MARK && m.flags & LLMHF_INJECTED == 0 {
            if w.0 as u32 == WM_MOUSEMOVE {
                if let Ok(mut o) = ORIGIN.try_lock() {
                    // Compared with where the pointer really is, so our own moves do not add up.
                    let at = super::input::cursor();
                    let start = *o.get_or_insert((0, 0));
                    let total = (start.0 + (m.pt.x - at.0).abs(), start.1 + (m.pt.y - at.1).abs());
                    *o = Some(total);
                    if total.0.max(total.1) > TAKEOVER_PX {
                        takeover();
                    }
                }
            } else {
                takeover();
            }
        }
    }
    CallNextHookEx(None, code, w, l)
}

/// Starts watching on its own thread. Returns false if another copy already did.
pub fn start(tx: UnboundedSender<Event>) -> bool {
    if TX.set(tx).is_err() {
        return false;
    }
    std::thread::Builder::new()
        .name("input-watch".into())
        .spawn(|| unsafe {
            THREAD.store(GetCurrentThreadId(), Relaxed);
            let _ = windows::Win32::System::Threading::SetThreadPriority(windows::Win32::System::Threading::GetCurrentThread(), windows::Win32::System::Threading::THREAD_PRIORITY_TIME_CRITICAL);
            let module = GetModuleHandleW(None).unwrap_or_default();
            let _keys = SetWindowsHookExW(WH_KEYBOARD_LL, Some(keyboard), Some(module.into()), 0);
            let mut mouse_hook: Option<HHOOK> = None;
            let mut msg = MSG::default();
            while GetMessageW(&mut msg, None, 0, 0).as_bool() {
                match msg.message {
                    WATCH_MOUSE if mouse_hook.is_none() => mouse_hook = SetWindowsHookExW(WH_MOUSE_LL, Some(mouse), Some(module.into()), 0).ok(),
                    IGNORE_MOUSE => {
                        if let Some(h) = mouse_hook.take() {
                            let _ = UnhookWindowsHookEx(h);
                        }
                    }
                    _ => {}
                }
            }
        })
        .is_ok()
}

fn post(message: u32) {
    let t = THREAD.load(Relaxed);
    if t != 0 {
        unsafe {
            let _ = PostThreadMessageW(t, message, WPARAM(0), LPARAM(0));
        }
    }
}

/// The mouse is only watched while Blueski is acting.
pub fn set_acting(on: bool) {
    TAKEN.store(false, Relaxed);
    *ORIGIN.lock().unwrap() = None;
    ACTING.store(on, Relaxed);
    post(if on { WATCH_MOUSE } else { IGNORE_MOUSE });
}

/// Set the moment the user takes over, before any message is handled.
pub fn taken_over() -> bool {
    TAKEN.load(Relaxed)
}

pub fn set_hotkey(k: &Shortcut) {
    let mods = k.has("ctrl") as u32 | (k.has("alt") as u32) << 1 | (k.has("shift") as u32) << 2 | (k.has("win") as u32) << 3;
    HOTKEY_VK.store(k.vk as u32, Relaxed);
    HOTKEY_MODS.store(mods, Relaxed);
    HELD.store(false, Relaxed);
}

/// Pauses the current task on request, exactly as if the user had taken over.
pub fn take_over() {
    TAKEN.store(true, Relaxed);
}

pub fn is_acting() -> bool {
    ACTING.load(Relaxed)
}
/// Whether the keyboard is being watched, so the talk key and double Esc work.
pub fn running() -> bool {
    THREAD.load(Relaxed) != 0
}
