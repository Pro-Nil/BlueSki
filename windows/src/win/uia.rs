//! Reading and pressing controls through UI Automation, without moving the mouse.
use super::com;
use super::window::rect as window_rect;
use crate::core::keys::{Point, Rect};
use windows::core::{Interface, BSTR};
use windows::Win32::Foundation::{POINT, RECT};
use windows::Win32::System::Com::{CoCreateInstance, CLSCTX_INPROC_SERVER};
use windows::Win32::System::Variant::VARIANT;
use windows::Win32::UI::Accessibility::*;

pub const MAX_CONTROLS: usize = 80;

#[derive(Clone)]
pub struct Control {
    pub label: String,
    pub kind: &'static str,
    /// Screen pixels.
    pub rect: Rect,
    pub at: Point,
    element: IUIAutomationElement,
}
// UI Automation elements are free-threaded in a multithreaded apartment, which `com()` guarantees.
unsafe impl Send for Control {}
unsafe impl Sync for Control {}

#[derive(Default)]
pub struct Scan {
    pub controls: Vec<Control>,
    /// Screen areas of password fields, to black out in pictures.
    pub secure: Vec<Rect>,
    pub url: String,
    pub focus: String,
    pub focus_secure: bool,
}

fn automation() -> windows::core::Result<IUIAutomation> {
    com();
    unsafe { CoCreateInstance(&CUIAutomation8, None, CLSCTX_INPROC_SERVER).or_else(|_| CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER)) }
}

fn to_rect(r: RECT) -> Rect {
    Rect { x: r.left, y: r.top, w: r.right - r.left, h: r.bottom - r.top }
}

#[allow(non_upper_case_globals)]
fn kind(id: UIA_CONTROLTYPE_ID) -> Option<&'static str> {
    Some(match id {
        UIA_ButtonControlTypeId => "button",
        UIA_SplitButtonControlTypeId => "button",
        UIA_HyperlinkControlTypeId => "link",
        UIA_EditControlTypeId => "text field",
        UIA_DocumentControlTypeId => "document",
        UIA_CheckBoxControlTypeId => "checkbox",
        UIA_RadioButtonControlTypeId => "radio button",
        UIA_ComboBoxControlTypeId => "dropdown",
        UIA_MenuItemControlTypeId => "menu item",
        UIA_TabItemControlTypeId => "tab",
        UIA_ListItemControlTypeId => "list item",
        UIA_TreeItemControlTypeId => "tree item",
        UIA_DataItemControlTypeId => "row",
        UIA_SliderControlTypeId => "slider",
        UIA_SpinnerControlTypeId => "spinner",
        _ => return None,
    })
}

const CACHED: [UIA_PROPERTY_ID; 7] = [
    UIA_NamePropertyId, UIA_ControlTypePropertyId, UIA_BoundingRectanglePropertyId, UIA_IsPasswordPropertyId,
    UIA_IsOffscreenPropertyId, UIA_IsEnabledPropertyId, UIA_HelpTextPropertyId,
];

/// Everything pressable in the window. One cross-process call, so large pages stay fast.
pub fn scan(hwnd: isize) -> windows::core::Result<Scan> {
    let ui = automation()?;
    let mut out = Scan::default();
    let Some(bounds) = window_rect(hwnd) else { return Ok(out) };
    unsafe {
        let root = ui.ElementFromHandle(super::window::h(hwnd))?;
        let cache = ui.CreateCacheRequest()?;
        for p in CACHED {
            cache.AddProperty(p)?;
        }
        let visible = ui.CreatePropertyCondition(UIA_IsOffscreenPropertyId, &VARIANT::from(false))?;
        let control = ui.ControlViewCondition()?;
        let all = root.FindAllBuildCache(TreeScope_Descendants, &ui.CreateAndCondition(&control, &visible)?, &cache)?;
        let n = all.Length()?;
        let mut seen: Vec<(String, Rect)> = Vec::new();
        for i in 0..n.min(6000) {
            let Ok(e) = all.GetElement(i) else { continue };
            let Ok(ty) = e.CachedControlType() else { continue };
            let r = e.CachedBoundingRectangle().map(to_rect).unwrap_or_default();
            let Some(shown) = r.intersect(&bounds).filter(|r| r.w >= 4 && r.h >= 4) else { continue };
            if e.CachedIsPassword().is_ok_and(|b| b.as_bool()) {
                out.secure.push(r);
                continue;
            }
            let Some(kind) = kind(ty) else { continue };
            // The address bar is the first text field above the page in every major browser.
            if kind == "text field" && out.url.is_empty() && r.y < bounds.y + bounds.h / 5 {
                out.url = address(&e);
            }
            if out.controls.len() >= MAX_CONTROLS || !e.CachedIsEnabled().is_ok_and(|b| b.as_bool()) {
                continue;
            }
            let mut label = e.CachedName().map(|b| b.to_string()).unwrap_or_default();
            if label.trim().is_empty() {
                label = e.CachedHelpText().map(|b| b.to_string()).unwrap_or_default();
            }
            let mut label: String = label.split_whitespace().collect::<Vec<_>>().join(" ").chars().take(100).collect();
            if label.is_empty() {
                if !matches!(kind, "text field" | "dropdown" | "checkbox") {
                    continue;
                }
                label = format!("Unnamed {kind}");
            }
            // Whole-page documents are not something to press.
            if kind == "document" && shown.w * shown.h > bounds.w * bounds.h * 9 / 10 {
                continue;
            }
            if seen.iter().any(|(l, s)| *l == label && (s.x - shown.x).abs() < 6 && (s.y - shown.y).abs() < 6) {
                continue;
            }
            seen.push((label.clone(), shown));
            let (cx, cy) = shown.center();
            out.controls.push(Control { label, kind, rect: shown, at: Point::from_screen(cx, cy, &bounds), element: e });
        }
        if let Ok(f) = ui.GetFocusedElement() {
            out.focus_secure = f.CurrentIsPassword().is_ok_and(|b| b.as_bool());
            out.focus = f.CurrentLocalizedControlType().map(|b| b.to_string()).unwrap_or_default();
        }
    }
    Ok(out)
}

/// The page address, if this text field holds one.
fn address(e: &IUIAutomationElement) -> String {
    let value = unsafe {
        e.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId).and_then(|p| p.CurrentValue()).map(|b| b.to_string()).unwrap_or_default()
    };
    let v = value.trim();
    let bare = v.trim_start_matches("https://").trim_start_matches("http://");
    let host = bare.split(['/', '?', '#']).next().unwrap_or("");
    if v.contains(char::is_whitespace) || !host.contains('.') || host.starts_with('.') || host.ends_with('.') {
        return String::new();
    }
    if v.contains("://") { v.to_owned() } else { format!("https://{v}") }
}

/// `None` when Windows cannot say, which callers treat as unsafe for typing.
pub fn focus_is_secure() -> Option<bool> {
    let ui = automation().ok()?;
    unsafe { Some(ui.GetFocusedElement().ok()?.CurrentIsPassword().ok()?.as_bool()) }
}

/// The process that owns keyboard focus.
pub fn focus_pid() -> Option<u32> {
    let ui = automation().ok()?;
    unsafe { Some(ui.GetFocusedElement().ok()?.CurrentProcessId().ok()? as u32) }
}

/// The middle of the field the cursor is in.
pub fn focused_spot() -> Option<(i32, i32)> {
    let r = unsafe { automation().ok()?.GetFocusedElement().ok()?.CurrentBoundingRectangle().ok()? };
    (r.right > r.left && r.bottom > r.top).then_some(((r.left + r.right) / 2, (r.top + r.bottom) / 2))
}

/// Puts the cursor back into the text field at a spot, without clicking.
pub fn focus_field_at(x: i32, y: i32) -> bool {
    let Ok(ui) = automation() else { return false };
    let set = unsafe { ui.ElementFromPoint(windows::Win32::Foundation::POINT { x, y }).and_then(|e| e.SetFocus()) };
    set.is_ok() && focus_takes_text()
}

/// Whether typing would go into an editable, ordinary text field.
pub fn focus_takes_text() -> bool {
    let Ok(ui) = automation() else { return false };
    unsafe {
        let Ok(f) = ui.GetFocusedElement() else { return false };
        if f.CurrentIsPassword().map_or(true, |b| b.as_bool()) {
            return false;
        }
        let locked = f.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId).ok().and_then(|p| p.CurrentIsReadOnly().ok()).map(|b| b.as_bool());
        let ty = f.CurrentControlType().unwrap_or_default();
        // Web pages are read-only documents. Editors are documents that can be written in.
        (ty == UIA_EditControlTypeId && locked != Some(true)) || (ty == UIA_DocumentControlTypeId && locked == Some(false)) || (ty == UIA_ComboBoxControlTypeId && locked == Some(false))
            || (ty == UIA_DocumentControlTypeId && locked.is_none() && f.CurrentClassName().is_ok_and(|c| { let c = c.to_string(); c.contains("Edit") || c.contains("_Wwg") }))
    }
}

pub struct Under {
    pub label: String,
    pub secure: bool,
}

/// What sits at a screen point, checked right before a click there.
pub fn under(x: i32, y: i32) -> Option<Under> {
    let ui = automation().ok()?;
    unsafe {
        let e = ui.ElementFromPoint(POINT { x, y }).ok()?;
        Some(Under { label: e.CurrentName().map(|b| b.to_string()).unwrap_or_default(), secure: e.CurrentIsPassword().is_ok_and(|b| b.as_bool()) })
    }
}

impl Control {
    /// Where it is now. It may have moved since the scan.
    pub fn current_rect(&self) -> Option<Rect> {
        com();
        let r = unsafe { self.element.CurrentBoundingRectangle().ok().map(to_rect)? };
        (r.w > 0 && r.h > 0).then_some(r)
    }

    pub fn is_secure(&self) -> bool {
        com();
        unsafe { self.element.CurrentIsPassword().is_ok_and(|b| b.as_bool()) }
    }

    #[allow(non_upper_case_globals)]
    /// Presses through the app's own accessibility action. False when it offers none.
    pub fn press(&self) -> bool {
        com();
        let e = &self.element;
        unsafe {
            if let Ok(p) = e.GetCurrentPatternAs::<IUIAutomationInvokePattern>(UIA_InvokePatternId) {
                return p.Invoke().is_ok();
            }
            if let Ok(p) = e.GetCurrentPatternAs::<IUIAutomationTogglePattern>(UIA_TogglePatternId) {
                return p.Toggle().is_ok();
            }
            if let Ok(p) = e.GetCurrentPatternAs::<IUIAutomationSelectionItemPattern>(UIA_SelectionItemPatternId) {
                return p.Select().is_ok();
            }
            if let Ok(p) = e.GetCurrentPatternAs::<IUIAutomationExpandCollapsePattern>(UIA_ExpandCollapsePatternId) {
                return match p.CurrentExpandCollapseState() {
                    Ok(ExpandCollapseState_Expanded) => p.Collapse().is_ok(),
                    _ => p.Expand().is_ok(),
                };
            }
            if matches!(self.kind, "text field" | "document") {
                return e.SetFocus().is_ok();
            }
        }
        false
    }

    pub fn is_text(&self) -> bool {
        matches!(self.kind, "text field" | "document" | "dropdown")
    }

    /// Sets a field's text directly, for Background mode.
    pub fn set_text(&self, text: &str) -> bool {
        com();
        unsafe {
            self.element
                .GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId)
                .is_ok_and(|p| !p.CurrentIsReadOnly().is_ok_and(|b| b.as_bool()) && p.SetValue(&BSTR::from(text)).is_ok())
        }
    }
    pub fn text(&self) -> Option<String> {
        com();
        unsafe { self.element.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId).ok()?.CurrentValue().ok().map(|b| b.to_string()) }
    }
}

/// Scrolls the largest scrollable area without the pointer. Positive is down.
pub fn scroll(hwnd: isize, pages: f64) -> bool {
    let Ok(ui) = automation() else { return false };
    unsafe {
        let Ok(root) = ui.ElementFromHandle(super::window::h(hwnd)) else { return false };
        let Ok(cond) = ui.CreatePropertyCondition(UIA_ScrollVerticallyScrollablePropertyId, &VARIANT::from(true)) else { return false };
        let Ok(all) = root.FindAll(TreeScope_Subtree, &cond) else { return false };
        let best = (0..all.Length().unwrap_or(0)).filter_map(|i| all.GetElement(i).ok()).max_by_key(|e| {
            e.CurrentBoundingRectangle().map(|r| (r.right - r.left) as i64 * (r.bottom - r.top) as i64).unwrap_or(0)
        });
        let Some(p) = best.and_then(|e| e.GetCurrentPattern(UIA_ScrollPatternId).ok()?.cast::<IUIAutomationScrollPattern>().ok()) else { return false };
        let amount = match (pages > 0.0, pages.abs() >= 0.75) {
            (true, true) => ScrollAmount_LargeIncrement,
            (true, false) => ScrollAmount_SmallIncrement,
            (false, true) => ScrollAmount_LargeDecrement,
            (false, false) => ScrollAmount_SmallDecrement,
        };
        let times = if pages.abs() >= 0.75 { pages.abs().round() as i32 } else { (pages.abs() * 10.0).ceil() as i32 };
        (0..times.clamp(1, 12)).all(|_| p.Scroll(ScrollAmount_NoAmount, amount).is_ok())
    }
}
