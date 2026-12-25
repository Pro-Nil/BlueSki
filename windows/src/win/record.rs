//! Short screen recordings, encoded to MP4 by Windows itself.
use super::capture;
use super::window::monitor;
use std::path::Path;
use std::time::{Duration, Instant};
use windows::core::{Result as Win, HSTRING};
use windows::Win32::Media::MediaFoundation::*;

const FPS: u32 = 15;

fn size(w: i32, h: i32) -> (i32, i32) {
    let f = (1920.0 / w.max(h) as f64).min(1.0);
    // H.264 needs even sides.
    (((w as f64 * f) as i32).max(2) & !1, ((h as f64 * f) as i32).max(2) & !1)
}

fn write(hwnd: isize, path: &Path, secs: u64, ok: &dyn Fn() -> bool) -> Win<bool> {
    let r = monitor(hwnd).full;
    let (w, h) = size(r.w, r.h);
    unsafe {
        let pair = |a: u32, b: u32| ((a as u64) << 32) | b as u64;
        let kind = |sub| -> Win<IMFMediaType> {
            let t = MFCreateMediaType()?;
            t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
            t.SetGUID(&MF_MT_SUBTYPE, &sub)?;
            t.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
            t.SetUINT64(&MF_MT_FRAME_SIZE, pair(w as u32, h as u32))?;
            t.SetUINT64(&MF_MT_FRAME_RATE, pair(FPS, 1))?;
            t.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, pair(1, 1))?;
            Ok(t)
        };
        let out = MFCreateSinkWriterFromURL(&HSTRING::from(path), None, None)?;
        let video = kind(MFVideoFormat_H264)?;
        video.SetUINT32(&MF_MT_AVG_BITRATE, 8_000_000)?;
        let stream = out.AddStream(&video)?;
        let raw = kind(MFVideoFormat_RGB32)?;
        raw.SetUINT32(&MF_MT_DEFAULT_STRIDE, (w * 4) as u32)?;
        out.SetInputMediaType(stream, &raw, None)?;
        out.BeginWriting()?;
        let (start, step) = (Instant::now(), Duration::from_secs(1) / FPS);
        let mut n = 0u32;
        while start.elapsed() < Duration::from_secs(secs) && ok() {
            let at = start.elapsed();
            if let Some(px) = capture::scaled(r, w, h) {
                let buf = MFCreateMemoryBuffer(px.len() as u32)?;
                let mut p = std::ptr::null_mut();
                buf.Lock(&mut p, None, None)?;
                std::ptr::copy_nonoverlapping(px.as_ptr(), p, px.len());
                buf.Unlock()?;
                buf.SetCurrentLength(px.len() as u32)?;
                let s = MFCreateSample()?;
                s.AddBuffer(&buf)?;
                s.SetSampleTime(at.as_nanos() as i64 / 100)?;
                s.SetSampleDuration(step.as_nanos() as i64 / 100)?;
                out.WriteSample(stream, &s)?;
                n += 1;
            }
            std::thread::sleep(step.saturating_sub(start.elapsed() - at));
        }
        if n > 0 { out.Finalize()?; }
        Ok(n > 0)
    }
}

/// Records the monitor the window is on.
pub fn screen(hwnd: isize, path: &Path, secs: u64, ok: &dyn Fn() -> bool) -> Result<(), String> {
    super::com();
    unsafe { MFStartup(MF_VERSION, MFSTARTUP_LITE) }.map_err(|_| "Windows’ video features are missing on this PC.")?;
    let r = write(hwnd, path, secs, ok);
    unsafe { let _ = MFShutdown(); }
    match r {
        Ok(true) if ok() => Ok(()),
        Ok(_) => { let _ = std::fs::remove_file(path); Err("The recording was stopped.".into()) }
        Err(e) => { let _ = std::fs::remove_file(path); Err(format!("The screen couldn’t be recorded: {}", e.message())) }
    }
}
