//! The desktop compositor gives us BGRA with an unused fourth byte.
//! WebView2 gives us PNG. Keep an opaque RGBA image for both paths.
use png::{ColorType, Compression, Decoder, Encoder, Transformations};
use std::{
    fs::{self, File},
    io::{BufWriter, Cursor},
    path::Path,
};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

pub(super) struct Picture {
    width: usize,
    height: usize,
    rgba: Vec<u8>,
}

impl Picture {
    pub fn from_window(width: usize, height: usize, mut pixels: Vec<u8>) -> Self {
        for pixel in pixels.as_chunks_mut::<4>().0 {
            pixel.swap(0, 2);
            pixel[3] = 255;
        }
        Self {
            width,
            height,
            rgba: pixels,
        }
    }

    pub fn is_black(&self) -> bool {
        self.rgba
            .as_chunks::<4>()
            .0
            .iter()
            .all(|pixel| pixel[..3] == [0, 0, 0])
    }

    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let mut decoder = Decoder::new(Cursor::new(bytes));
        decoder.set_transformations(Transformations::normalize_to_color8());
        let mut reader = decoder.read_info()?;
        let mut pixels = vec![0; reader.output_buffer_size().ok_or("oversized PNG")?];
        let frame = reader.next_frame(&mut pixels)?;
        let width = frame.width as usize;
        let height = frame.height as usize;
        let rgba = match frame.color_type {
            ColorType::Rgba => pixels,
            ColorType::Rgb => {
                let mut rgba = Vec::with_capacity(width * height * 4);
                for pixel in pixels.as_chunks::<3>().0 {
                    rgba.extend_from_slice(pixel);
                    rgba.push(255);
                }
                rgba
            }
            _ => return Err("unexpected WebView image format".into()),
        };
        Ok(Self {
            width,
            height,
            rgba,
        })
    }

    // The host supplies visible child views in paint order, in client pixels.
    // A view can be clipped at an edge or drawn at a different screen scale.
    pub fn overlay(&mut self, page: &Self, [left, top, right, bottom]: [i32; 4]) {
        let Some(w) = right.checked_sub(left) else {
            return;
        };
        let Some(h) = bottom.checked_sub(top) else {
            return;
        };
        if w <= 0 || h <= 0 {
            return;
        }
        for y in top.max(0)..bottom.min(self.height as i32) {
            let row = (y - top) as usize * page.height / h as usize;
            for x in left.max(0)..right.min(self.width as i32) {
                let col = (x - left) as usize * page.width / w as usize;
                let from = (row * page.width + col) * 4;
                if page.rgba[from + 3] != 0 {
                    let to = (y as usize * self.width + x as usize) * 4;
                    self.rgba[to..to + 4].copy_from_slice(&page.rgba[from..from + 4]);
                }
            }
        }
    }

    pub fn save(&self, path: &Path) -> Result<String> {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let file = BufWriter::new(File::create(path)?);
        let mut encoder = Encoder::new(file, self.width as u32, self.height as u32);
        encoder.set_color(ColorType::Rgba);
        encoder.set_compression(Compression::Fastest);
        let mut writer = encoder.write_header()?;
        writer.write_image_data(&self.rgba)?;
        writer.finish()?;
        Ok(format!(
            "saved {} ({}×{})",
            path.display(),
            self.width,
            self.height
        ))
    }
}
