//! Cheap picture comparison, used to tell whether an action changed anything.
use image::RgbImage;

pub const COLS: usize = 256;
pub const ROWS: usize = 160;

#[derive(Debug, Clone, PartialEq)]
pub struct Change {
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
    pub fraction: f64,
}

impl Change {
    pub fn summary(&self) -> String {
        format!("changed=({},{},{}x{}, {}%)", self.x, self.y, self.w, self.h, (self.fraction * 100.0).round())
    }
}

/// Average luma over a 256x160 grid.
pub fn sample(img: &RgbImage) -> Vec<u8> {
    let (w, h) = (img.width() as usize, img.height() as usize);
    let mut out = vec![0u8; COLS * ROWS];
    if w == 0 || h == 0 {
        return out;
    }
    let raw = img.as_raw();
    for r in 0..ROWS {
        let (y0, y1) = (r * h / ROWS, ((r + 1) * h / ROWS).max(r * h / ROWS + 1).min(h));
        for c in 0..COLS {
            let (x0, x1) = (c * w / COLS, ((c + 1) * w / COLS).max(c * w / COLS + 1).min(w));
            let (mut sum, mut n) = (0u32, 0u32);
            for y in y0..y1 {
                for x in x0..x1 {
                    let i = (y * w + x) * 3;
                    sum += (raw[i] as u32 * 77 + raw[i + 1] as u32 * 150 + raw[i + 2] as u32 * 29) >> 8;
                    n += 1;
                }
            }
            out[r * COLS + c] = (sum / n.max(1)) as u8;
        }
    }
    out
}

pub fn diff(before: &[u8], after: &[u8], threshold: i32) -> Option<Change> {
    if before.len() != COLS * ROWS || after.len() != before.len() {
        return None;
    }
    let (mut c0, mut r0, mut c1, mut r1, mut n) = (COLS, ROWS, 0, 0, 0usize);
    for (i, (a, b)) in before.iter().zip(after).enumerate() {
        if (*a as i32 - *b as i32).abs() > threshold {
            n += 1;
            let (r, c) = (i / COLS, i % COLS);
            (c0, c1, r0, r1) = (c0.min(c), c1.max(c), r0.min(r), r1.max(r));
        }
    }
    if n < 4 {
        return None;
    }
    let scale = |v: usize, of: usize| (v as f64 / of as f64 * 1000.0).round() as i32;
    Some(Change {
        x: scale(c0, COLS),
        y: scale(r0, ROWS),
        w: scale(c1 - c0 + 1, COLS).max(1),
        h: scale(r1 - r0 + 1, ROWS).max(1),
        fraction: n as f64 / before.len() as f64,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::Rgb;

    #[test]
    fn finds_the_changed_region() {
        let a = RgbImage::from_pixel(1280, 800, Rgb([20, 20, 20]));
        let mut b = a.clone();
        for y in 400..500 {
            for x in 640..960 {
                b.put_pixel(x, y, Rgb([220, 220, 220]));
            }
        }
        let c = diff(&sample(&a), &sample(&b), 8).unwrap();
        assert_eq!((c.x, c.y, c.w, c.h), (500, 500, 250, 125));
        assert!(diff(&sample(&a), &sample(&a), 8).is_none());
    }

    #[test]
    fn small_and_empty_images_do_not_panic() {
        assert_eq!(sample(&RgbImage::new(3, 2)).len(), COLS * ROWS);
        assert_eq!(sample(&RgbImage::new(0, 0)).len(), COLS * ROWS);
    }
}
