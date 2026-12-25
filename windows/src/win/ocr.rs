//! On-device text recognition, using the reader built into Windows.
use super::com;
use crate::core::keys::Rect;
use image::RgbImage;
use windows::Graphics::Imaging::{BitmapPixelFormat, SoftwareBitmap};
use windows::Media::Ocr::OcrEngine;
use windows::Storage::Streams::DataWriter;

#[derive(Debug, Clone)]
pub struct Line {
    pub text: String,
    /// Pixels in the picture that was read.
    pub rect: Rect,
}

pub fn read(img: &RgbImage) -> windows::core::Result<Vec<Line>> {
    com();
    let engine = OcrEngine::TryCreateFromUserProfileLanguages()?;
    let max = OcrEngine::MaxImageDimension()?;
    let small = super::capture::shrink(img, max);
    let scale = img.width() as f64 / small.width().max(1) as f64;
    let bgra: Vec<u8> = small.pixels().flat_map(|p| [p[2], p[1], p[0], 255]).collect();
    let writer = DataWriter::new()?;
    writer.WriteBytes(&bgra)?;
    let bitmap = SoftwareBitmap::CreateCopyFromBuffer(&writer.DetachBuffer()?, BitmapPixelFormat::Bgra8, small.width() as i32, small.height() as i32)?;
    let result = engine.RecognizeAsync(&bitmap)?.join()?;
    let mut lines = Vec::new();
    for line in result.Lines()? {
        let (mut l, mut t, mut r, mut b) = (f64::MAX, f64::MAX, 0f64, 0f64);
        for word in line.Words()? {
            let w = word.BoundingRect()?;
            l = l.min(w.X as f64);
            t = t.min(w.Y as f64);
            r = r.max((w.X + w.Width) as f64);
            b = b.max((w.Y + w.Height) as f64);
        }
        if r > l {
            let s = |v: f64| (v * scale).round() as i32;
            lines.push(Line { text: line.Text()?.to_string(), rect: Rect { x: s(l), y: s(t), w: s(r - l), h: s(b - t) } });
        }
    }
    Ok(lines)
}
