//! Pictures of a window or a whole screen, and the marked-up copy a brain sees.
use super::window::{h, monitor, outer_rect, rect};
use crate::core::keys::{Point, Rect};
use image::{codecs::jpeg::JpegEncoder, imageops, Rgb, RgbImage};
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::Storage::Xps::{PrintWindow, PRINT_WINDOW_FLAGS};
use windows::Win32::UI::WindowsAndMessaging::{GetWindowDisplayAffinity, PW_RENDERFULLCONTENT};

fn grab(w: i32, h: i32, draw: impl FnOnce(HDC, HDC) -> bool) -> Option<RgbImage> {
    let rgb: Vec<u8> = raw(w, h, draw)?.chunks_exact(4).flat_map(|p| [p[2], p[1], p[0]]).collect();
    RgbImage::from_raw(w as u32, h as u32, rgb)
}

/// Draws into an off-screen bitmap and returns its blue, green, red, spare bytes.
fn raw(w: i32, height: i32, draw: impl FnOnce(HDC, HDC) -> bool) -> Option<Vec<u8>> {
    if w <= 0 || height <= 0 || w > 16384 || height > 16384 {
        return None;
    }
    unsafe {
        let screen = GetDC(None);
        let mem = CreateCompatibleDC(Some(screen));
        let bmp = CreateCompatibleBitmap(screen, w, height);
        let old = SelectObject(mem, bmp.into());
        let drawn = draw(mem, screen);
        let mut info = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER { biSize: size_of::<BITMAPINFOHEADER>() as u32, biWidth: w, biHeight: -height, biPlanes: 1, biBitCount: 32, ..Default::default() },
            ..Default::default()
        };
        let mut buf = vec![0u8; (w * height * 4) as usize];
        let _ = SelectObject(mem, old);
        let lines = GetDIBits(mem, bmp, 0, height as u32, Some(buf.as_mut_ptr() as *mut _), &mut info, DIB_RGB_COLORS);
        let _ = DeleteObject(bmp.into());
        let _ = DeleteDC(mem);
        ReleaseDC(None, screen);
        if !drawn || lines != height {
            return None;
        }
        Some(buf)
    }
}

/// Part of the screen with the pointer drawn in, shrunk to a size. For video frames.
pub fn scaled(r: Rect, w: i32, height: i32) -> Option<Vec<u8>> {
    use windows::Win32::Foundation::POINT;
    use windows::Win32::UI::WindowsAndMessaging::{DrawIconEx, GetCursorInfo, GetIconInfo, CURSORINFO, CURSOR_SHOWING, DI_NORMAL, ICONINFO};
    raw(w, height, |mem, screen| unsafe {
        SetStretchBltMode(mem, HALFTONE);
        let ok = StretchBlt(mem, 0, 0, w, height, Some(screen), r.x, r.y, r.w, r.h, SRCCOPY).as_bool();
        let mut c = CURSORINFO { cbSize: size_of::<CURSORINFO>() as u32, ..Default::default() };
        if GetCursorInfo(&mut c).is_ok() && c.flags == CURSOR_SHOWING {
            let mut i = ICONINFO::default();
            if GetIconInfo(c.hCursor.into(), &mut i).is_ok() {
                let POINT { x, y } = c.ptScreenPos;
                let _ = DrawIconEx(mem, (x - r.x - i.xHotspot as i32) * w / r.w, (y - r.y - i.yHotspot as i32) * height / r.h, c.hCursor.into(), 0, 0, 0, None, DI_NORMAL);
                let _ = DeleteObject(i.hbmMask.into());
                let _ = DeleteObject(i.hbmColor.into());
            }
        }
        ok
    })
}

fn copy_screen(r: Rect) -> Option<RgbImage> {
    grab(r.w, r.h, |mem, screen| unsafe { BitBlt(mem, 0, 0, r.w, r.h, Some(screen), r.x, r.y, SRCCOPY | CAPTUREBLT).is_ok() })
}

/// An app can ask Windows to hide it from capture. That is respected.
pub fn is_protected(hwnd: isize) -> bool {
    let mut a = 0u32;
    unsafe { GetWindowDisplayAffinity(h(hwnd), &mut a).is_ok() && a != 0 }
}

fn is_blank(img: &RgbImage) -> bool {
    let first = img.get_pixel(0, 0);
    let step = (img.len() / 3 / 4000).max(1);
    img.pixels().step_by(step).all(|p| p == first)
}

/// The window's own pixels, even when another window covers it.
pub fn window(hwnd: isize) -> Option<RgbImage> {
    if is_protected(hwnd) {
        return None;
    }
    let (outer, visible) = (outer_rect(hwnd)?, rect(hwnd)?);
    let full = grab(outer.w, outer.h, |mem, _| unsafe { PrintWindow(h(hwnd), mem, PRINT_WINDOW_FLAGS(PW_RENDERFULLCONTENT)).as_bool() });
    let (dx, dy) = ((visible.x - outer.x).max(0) as u32, (visible.y - outer.y).max(0) as u32);
    let img = full.map(|f| {
        let (w, hh) = ((visible.w as u32).min(f.width() - dx.min(f.width())), (visible.h as u32).min(f.height() - dy.min(f.height())));
        imageops::crop_imm(&f, dx, dy, w, hh).to_image()
    });
    match img {
        Some(i) if i.width() > 0 && i.height() > 0 && !is_blank(&i) => Some(i),
        // Some apps draw nothing on request. Copying the screen is only honest if the window is in front.
        other => {
            let (cx, cy) = visible.center();
            if super::window::at_point(cx, cy) == hwnd { copy_screen(visible) } else { other.filter(|i| i.width() > 0) }
        }
    }
}

/// The whole monitor the given window is on.
pub fn screen(hwnd: isize) -> Option<RgbImage> {
    copy_screen(monitor(hwnd).full)
}

pub fn shrink(img: &RgbImage, max_edge: u32) -> RgbImage {
    let edge = img.width().max(img.height());
    if edge <= max_edge {
        return img.clone();
    }
    let f = max_edge as f64 / edge as f64;
    imageops::resize(img, ((img.width() as f64 * f) as u32).max(1), ((img.height() as f64 * f) as u32).max(1), imageops::FilterType::Triangle)
}

pub fn jpeg(img: &RgbImage, quality: u8) -> Vec<u8> {
    let mut out = Vec::new();
    let _ = JpegEncoder::new_with_quality(&mut out, quality).encode_image(img);
    out
}

pub fn black_out(img: &mut RgbImage, r: Rect) {
    let bounds = Rect { x: 0, y: 0, w: img.width() as i32, h: img.height() as i32 };
    if let Some(r) = r.intersect(&bounds) {
        for y in r.y..r.y + r.h {
            for x in r.x..r.x + r.w {
                img.put_pixel(x as u32, y as u32, Rgb([0, 0, 0]));
            }
        }
    }
}

/// Marks a spot with a red cross in a circle.
pub fn cross(img: &RgbImage, p: Point) -> RgbImage {
    let mut out = img.clone();
    let (w, h) = (out.width() as i32, out.height() as i32);
    let (cx, cy, r) = (p.x * w / 1000, p.y * h / 1000, (w.min(h) / 50).max(12));
    for y in cy - r * 3 / 2..=cy + r * 3 / 2 {
        for x in cx - r * 3 / 2..=cx + r * 3 / 2 {
            let (dx, dy) = (x - cx, y - cy);
            let ring = ((dx * dx + dy * dy) as f64).sqrt() - r as f64;
            if (ring.abs() < 1.5 || dx.abs() <= 1 || dy.abs() <= 1) && x >= 0 && y >= 0 && x < w && y < h {
                out.put_pixel(x as u32, y as u32, Rgb([255, 56, 56]));
            }
        }
    }
    out
}

/// 3x5 digits, one row per item, three bits per row.
const DIGITS: [[u8; 5]; 10] = [
    [7, 5, 5, 5, 7], [2, 6, 2, 2, 7], [7, 1, 7, 4, 7], [7, 1, 7, 1, 7], [5, 5, 7, 1, 1],
    [7, 4, 7, 1, 7], [7, 4, 7, 5, 7], [7, 1, 1, 1, 1], [7, 5, 7, 5, 7], [7, 5, 7, 1, 7],
];

/// Adds the numbered cyan badges that match the control list.
pub fn annotate(img: &RgbImage, controls: &[(String, Point)]) -> RgbImage {
    let mut out = img.clone();
    let (w, hh) = (out.width() as i32, out.height() as i32);
    let mut fill = |x: i32, y: i32, c: [u8; 3]| {
        if x >= 0 && y >= 0 && x < w && y < hh {
            out.put_pixel(x as u32, y as u32, Rgb(c));
        }
    };
    let s = 2;
    for (i, (_, p)) in controls.iter().enumerate().take(80) {
        let text = (i + 1).to_string();
        let (bw, bh) = (text.len() as i32 * 4 * s + s * 2, 5 * s + s * 2);
        // The badge sits up and left of the centre so it does not hide what it names.
        let x0 = (p.x * w / 1000 - bw - 4).clamp(0, (w - bw).max(0));
        let y0 = (p.y * hh / 1000 - bh - 4).clamp(0, (hh - bh).max(0));
        for y in 0..bh {
            for x in 0..bw {
                fill(x0 + x, y0 + y, [70, 225, 255]);
            }
        }
        for (n, d) in text.bytes().enumerate() {
            for (row, bits) in DIGITS[(d - b'0') as usize].iter().enumerate() {
                for col in 0..3 {
                    if bits & (4 >> col) != 0 {
                        for a in 0..s {
                            for b in 0..s {
                                fill(x0 + s + n as i32 * 4 * s + col * s + a, y0 + s + row as i32 * s + b, [5, 15, 30]);
                            }
                        }
                    }
                }
            }
        }
    }
    out
}
