//! Everything that touches Windows itself.
pub mod apps;
pub mod capture;
pub mod files;
pub mod filetools;
pub mod hook;
pub mod input;
pub mod ocr;
pub mod record;
pub mod secrets;
pub mod uia;
pub mod window;

/// UTF-16 with a terminating zero, for Windows calls.
pub fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain([0]).collect()
}

/// Joins this thread to COM. Safe to call repeatedly.
pub fn com() {
    use windows::Win32::System::Com::{CoInitializeEx, COINIT_MULTITHREADED};
    unsafe {
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
    }
}

/// Windows slows down apps without a focused window. Blueski usually is one, and its speech recognition must stay quick.
pub fn full_speed() {
    use windows::Win32::System::Threading::*;
    let state = PROCESS_POWER_THROTTLING_STATE { Version: PROCESS_POWER_THROTTLING_CURRENT_VERSION, ControlMask: PROCESS_POWER_THROTTLING_EXECUTION_SPEED, StateMask: 0 };
    unsafe {
        let _ = SetProcessInformation(GetCurrentProcess(), ProcessPowerThrottling, &state as *const _ as *const _, size_of_val(&state) as u32);
    }
}

/// True per-monitor pixels everywhere. The app sets this in its manifest; tests call it directly.
pub fn dpi_aware() {
    use windows::Win32::UI::HiDpi::{SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2};
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }
}

fn setting(path: &str, name: &str) -> Option<String> {
    use windows::core::PCWSTR;
    use windows::Win32::System::Registry::{RegGetValueW, HKEY_CURRENT_USER, RRF_RT_REG_SZ};
    let (p, n, mut buf, mut len) = (wide(path), wide(name), [0u16; 32], 64u32);
    let ok = unsafe { RegGetValueW(HKEY_CURRENT_USER, PCWSTR(p.as_ptr()), PCWSTR(n.as_ptr()), RRF_RT_REG_SZ, None, Some(buf.as_mut_ptr() as *mut _), Some(&mut len)) };
    ok.is_ok().then(|| String::from_utf16_lossy(&buf[..(len as usize / 2).saturating_sub(1)]))
}

/// Whether Windows lets desktop apps use a device: "microphone" or "webcam". Only reads the setting.
pub fn allowed(device: &str) -> bool {
    let base = format!(r"Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\{device}");
    [base.clone(), format!(r"{base}\NonPackaged")].iter().all(|p| setting(p, "Value").as_deref() != Some("Deny"))
}

/// Windows' own speech recognition needs this privacy setting.
pub fn online_speech() -> bool {
    use windows::Win32::System::Registry::{RegGetValueW, HKEY_CURRENT_USER, RRF_RT_REG_DWORD};
    use windows::core::w;
    let (mut v, mut len) = (0u32, 4u32);
    let ok = unsafe { RegGetValueW(HKEY_CURRENT_USER, w!(r"Software\Microsoft\Speech_OneCore\Settings\OnlineSpeechPrivacy"), w!("HasAccepted"), RRF_RT_REG_DWORD, None, Some(&mut v as *mut _ as *mut _), Some(&mut len)) };
    ok.is_ok() && v == 1
}

/// The real build number, such as 26300.
pub fn windows_build() -> u32 {
    use windows::Win32::System::Registry::{RegGetValueW, HKEY_LOCAL_MACHINE, RRF_RT_REG_SZ};
    use windows::core::w;
    let (mut buf, mut len) = ([0u16; 16], 32u32);
    let ok = unsafe { RegGetValueW(HKEY_LOCAL_MACHINE, w!(r"SOFTWARE\Microsoft\Windows NT\CurrentVersion"), w!("CurrentBuildNumber"), RRF_RT_REG_SZ, None, Some(buf.as_mut_ptr() as *mut _), Some(&mut len)) };
    if ok.is_err() { return 0; }
    String::from_utf16_lossy(&buf[..(len as usize / 2).saturating_sub(1)]).parse().unwrap_or(0)
}
