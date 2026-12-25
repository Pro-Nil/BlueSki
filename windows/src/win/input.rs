//! Real mouse and keyboard input. Every event carries `MARK` so our own hook can tell it from the user's.
use crate::core::command::{Click, Media};
use crate::core::keys::Shortcut;
use std::time::Duration;
use windows::Win32::Foundation::POINT;
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::WindowsAndMessaging::{GetCursorPos, SetCursorPos, WHEEL_DELTA};

pub const MARK: usize = 0x00B1_5E51;

fn key_input(vk: u16, scan: u16, flags: KEYBD_EVENT_FLAGS) -> INPUT {
    INPUT { r#type: INPUT_KEYBOARD, Anonymous: INPUT_0 { ki: KEYBDINPUT { wVk: VIRTUAL_KEY(vk), wScan: scan, dwFlags: flags, time: 0, dwExtraInfo: MARK } } }
}
fn mouse_input(flags: MOUSE_EVENT_FLAGS, data: i32) -> INPUT {
    INPUT { r#type: INPUT_MOUSE, Anonymous: INPUT_0 { mi: MOUSEINPUT { dx: 0, dy: 0, mouseData: data as u32, dwFlags: flags, time: 0, dwExtraInfo: MARK } } }
}
/// False when Windows refuses the input, e.g. because the target runs as administrator.
fn send(events: &[INPUT]) -> bool {
    unsafe { SendInput(events, size_of::<INPUT>() as i32) as usize == events.len() }
}
fn pause(ms: u64) {
    std::thread::sleep(Duration::from_millis(ms));
}

pub fn cursor() -> (i32, i32) {
    let mut p = POINT::default();
    unsafe {
        let _ = GetCursorPos(&mut p);
    }
    (p.x, p.y)
}

fn place(x: i32, y: i32) {
    unsafe {
        let _ = SetCursorPos(x, y);
    }
    // SetCursorPos alone does not always raise hover, so follow with an empty move.
    send(&[mouse_input(MOUSEEVENTF_MOVE, 0)]);
}

/// Glides to the point. `ok` is asked between steps so a takeover stops the move at once.
pub fn glide(x: i32, y: i32, ok: &dyn Fn() -> bool) -> bool {
    let (sx, sy) = cursor();
    let dist = (((x - sx).pow(2) + (y - sy).pow(2)) as f64).sqrt();
    let steps = (dist / 60.0).clamp(1.0, 16.0) as i32;
    for i in 1..=steps {
        if !ok() {
            return false;
        }
        let t = i as f64 / steps as f64;
        let e = 1.0 - (1.0 - t).powi(3);
        place(sx + ((x - sx) as f64 * e).round() as i32, sy + ((y - sy) as f64 * e).round() as i32);
        pause(7);
    }
    ok()
}

pub fn click(kind: Click) -> bool {
    let (down, up) = if kind == Click::Right { (MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP) } else { (MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP) };
    let one = [mouse_input(down, 0), mouse_input(up, 0)];
    let mut ok = send(&one);
    if kind == Click::Double {
        pause(40);
        ok &= send(&one);
    }
    ok
}

const MODS: [(&str, u16); 4] = [("ctrl", 0x11), ("alt", 0x12), ("shift", 0x10), ("win", 0x5B)];

fn mod_vk(m: &str) -> u16 {
    MODS.iter().find(|(n, _)| *n == m).map_or(0, |(_, v)| *v)
}

fn extended(vk: u16) -> KEYBD_EVENT_FLAGS {
    if matches!(vk, 0x21..=0x28 | 0x2D | 0x2E | 0x5B | 0x5C | 0xAD..=0xB3) { KEYEVENTF_EXTENDEDKEY } else { KEYBD_EVENT_FLAGS(0) }
}
fn tap(vk: u16, up: bool) -> INPUT {
    let scan = unsafe { MapVirtualKeyW(vk as u32, MAPVK_VK_TO_VSC) } as u16;
    key_input(vk, scan, extended(vk) | if up { KEYEVENTF_KEYUP } else { KEYBD_EVENT_FLAGS(0) })
}

/// Releases every modifier, so a stopped task never leaves a key held down.
pub fn release_modifiers() {
    let held: Vec<INPUT> = [0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0x5B, 0x5C]
        .into_iter()
        .filter(|vk| unsafe { GetAsyncKeyState(*vk as i32) } < 0)
        .map(|vk| tap(vk, true))
        .collect();
    if !held.is_empty() {
        send(&held);
    }
    send(&[mouse_input(MOUSEEVENTF_LEFTUP, 0)][..usize::from(unsafe { GetAsyncKeyState(1) } < 0)]);
}

pub fn chord(k: &Shortcut) -> bool {
    let mut ev: Vec<INPUT> = k.modifiers.iter().map(|m| tap(mod_vk(m), false)).collect();
    ev.extend([tap(k.vk, false), tap(k.vk, true)]);
    ev.extend(k.modifiers.iter().rev().map(|m| tap(mod_vk(m), true)));
    send(&ev)
}

/// Types any text regardless of keyboard layout. Returns how many characters were sent.
pub fn type_text(text: &str, ok: &dyn Fn() -> bool) -> usize {
    let mut sent = 0;
    let chars: Vec<char> = text.chars().collect();
    for chunk in chars.chunks(8) {
        if !ok() {
            break;
        }
        let mut ev = Vec::new();
        for c in chunk {
            let mut buf = [0u16; 2];
            for unit in c.encode_utf16(&mut buf) {
                ev.push(key_input(0, *unit, KEYEVENTF_UNICODE));
                ev.push(key_input(0, *unit, KEYEVENTF_UNICODE | KEYEVENTF_KEYUP));
            }
        }
        if !send(&ev) {
            break;
        }
        sent += chunk.len();
        pause(8);
    }
    sent
}

/// Deletes letters, then types. Line breaks are Enter, or Shift+Enter where Enter alone would send the message.
pub fn type_live(back: usize, text: &str, soft_breaks: bool, ok: &dyn Fn() -> bool) -> bool {
    for _ in 0..back {
        if !ok() || !send(&[tap(0x08, false), tap(0x08, true)]) { return false; }
        pause(2);
    }
    let text = text.replace("\r\n", "\n");
    for (i, line) in text.split('\n').enumerate() {
        if i > 0 {
            if !ok() { return false; }
            let mut ev = vec![tap(0x0D, false), tap(0x0D, true)];
            if soft_breaks { ev.insert(0, tap(0x10, false)); ev.push(tap(0x10, true)); }
            if !send(&ev) { return false; }
            pause(8);
        }
        let clean: String = line.chars().map(|c| if c == '\t' { ' ' } else { c }).filter(|c| !c.is_control()).collect();
        if type_text(&clean, ok) < clean.chars().count() { return false; }
    }
    true
}

pub fn drag(from: (i32, i32), to: (i32, i32), modifiers: &[&str], ok: &dyn Fn() -> bool) -> bool {
    if !glide(from.0, from.1, ok) {
        return false;
    }
    let down: Vec<INPUT> = modifiers.iter().map(|m| tap(mod_vk(m), false)).collect();
    if !down.is_empty() {
        send(&down);
    }
    let mut good = send(&[mouse_input(MOUSEEVENTF_LEFTDOWN, 0)]);
    pause(60);
    for i in 1..=24 {
        if !ok() {
            good = false;
            break;
        }
        let t = i as f64 / 24.0;
        place(from.0 + ((to.0 - from.0) as f64 * t).round() as i32, from.1 + ((to.1 - from.1) as f64 * t).round() as i32);
        pause(9);
    }
    pause(50);
    // The button and keys are always let go, whatever happened above.
    send(&[mouse_input(MOUSEEVENTF_LEFTUP, 0)]);
    let up: Vec<INPUT> = modifiers.iter().rev().map(|m| tap(mod_vk(m), true)).collect();
    if !up.is_empty() {
        send(&up);
    }
    good
}

/// Smooth wheel scroll under the pointer. About 100 px per wheel notch in most apps. Positive is down.
pub fn scroll(px: i32, ok: &dyn Fn() -> bool) -> bool {
    let mut left = -(px as f64 / 100.0 * WHEEL_DELTA as f64).round() as i32;
    let steps = (left.abs() / 120).clamp(1, 24);
    for i in 0..steps {
        if !ok() {
            return false;
        }
        let part = left / (steps - i);
        left -= part;
        if part != 0 && !send(&[mouse_input(MOUSEEVENTF_WHEEL, part)]) {
            return false;
        }
        pause(12);
    }
    true
}

pub fn media(m: Media) -> bool {
    let (vk, times) = match m {
        Media::VolumeUp => (0xAF, 2),
        Media::VolumeDown => (0xAE, 2),
        Media::Mute => (0xAD, 1),
        Media::PlayPause => (0xB3, 1),
        Media::Next => (0xB0, 1),
        Media::Previous => (0xB1, 1),
        Media::BrightnessUp | Media::BrightnessDown => return false,
    };
    (0..times).all(|_| send(&[tap(vk, false), tap(vk, true)]))
}
