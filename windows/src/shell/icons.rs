//! Windows decodes site images. Re-encode only pixels, never a site's
//! original file or arbitrary data from the page, into Explorer's icon.
#[cfg(windows)]
use super::*;
#[cfg(windows)]
use windows::{
    Graphics::Imaging::*,
    Storage::Streams::{DataWriter, InMemoryRandomAccessStream},
    Win32::{
        Foundation::{COLORREF, RECT},
        Graphics::Gdi::*,
    },
    core::{Owned, w},
};

#[cfg(windows)]
fn decode(bytes: &[u8], fills: bool) -> Option<(u32, Vec<u8>)> {
    if bytes.is_empty() || bytes.len() > 10_000_000 {
        return None;
    }
    let writer = DataWriter::new().ok()?;
    writer.WriteBytes(bytes).ok()?;
    let stream = InMemoryRandomAccessStream::new().ok()?;
    stream
        .WriteAsync(&writer.DetachBuffer().ok()?)
        .ok()?
        .join()
        .ok()?;
    stream.Seek(0).ok()?;
    let decoder = BitmapDecoder::CreateAsync(&stream).ok()?.join().ok()?;
    let (width, height) = (decoder.PixelWidth().ok()?, decoder.PixelHeight().ok()?);
    let size = width.min(height);
    if size == 0 || width.max(height) > 4096 {
        return None;
    }
    let transform = BitmapTransform::new().ok()?;
    let side = if fills {
        240
    } else if size >= 128 {
        168
    } else {
        128
    };
    let scale = side as f64 / width.max(height) as f64;
    let w = ((width as f64 * scale).round() as usize).max(1);
    let h = ((height as f64 * scale).round() as usize).max(1);
    transform.SetScaledWidth(w as u32).ok()?;
    transform.SetScaledHeight(h as u32).ok()?;
    transform
        .SetInterpolationMode(BitmapInterpolationMode::Fant)
        .ok()?;
    let pixels = decoder
        .GetPixelDataTransformedAsync(
            BitmapPixelFormat::Rgba8,
            BitmapAlphaMode::Straight,
            &transform,
            ExifOrientationMode::IgnoreExifOrientation,
            ColorManagementMode::DoNotColorManage,
        )
        .ok()?
        .join()
        .ok()?
        .DetachPixelData()
        .ok()?;
    if pixels.len() != w * h * 4 {
        return None;
    }
    let mut tile = vec![255; 256 * 256 * 4];
    let light =
        pixels
            .as_chunks::<4>()
            .0
            .iter()
            .filter(|p| p[3] > 32)
            .fold((0u64, 0u64), |(sum, n), p| {
                (
                    sum + u64::from(p[0]) + u64::from(p[1]) + u64::from(p[2]),
                    n + 1,
                )
            });
    if light.0 > light.1 * 3 * 220 {
        for p in tile.as_chunks_mut::<4>().0 {
            p.copy_from_slice(&[28, 28, 31, 255]);
        }
    }
    for (i, p) in pixels.as_chunks::<4>().0.iter().enumerate() {
        let at = 4 * ((i / w + (256 - h) / 2) * 256 + i % w + (256 - w) / 2);
        let a = u32::from(p[3]);
        for c in 0..3 {
            tile[at + c] =
                ((u32::from(p[c]) * a + u32::from(tile[at + c]) * (255 - a)) / 255) as u8;
        }
    }
    Some((size, tile))
}

/// The fallback letter and taskbar count use the system font.
#[cfg(windows)]
fn label(text: &str, background: [u8; 3], side: i32, height: i32) -> Option<Vec<u8>> {
    let info = BITMAPINFO {
        bmiHeader: BITMAPINFOHEADER {
            biSize: size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: side,
            biHeight: -side,
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB.0,
            ..Default::default()
        },
        ..Default::default()
    };
    let mut chars: Vec<_> = text.encode_utf16().collect();
    let mut bounds = RECT {
        right: side,
        bottom: side,
        ..Default::default()
    };
    unsafe {
        let mut bits = std::ptr::null_mut();
        let bitmap =
            Owned::new(CreateDIBSection(None, &info, DIB_RGB_COLORS, &mut bits, None, 0).ok()?);
        let font = Owned::new(CreateFontW(
            -height,
            0,
            0,
            0,
            FW_SEMIBOLD.0 as i32,
            0,
            0,
            0,
            DEFAULT_CHARSET,
            OUT_DEFAULT_PRECIS,
            CLIP_DEFAULT_PRECIS,
            ANTIALIASED_QUALITY,
            DEFAULT_PITCH.0.into(),
            w!("Segoe UI"),
        ));
        if bits.is_null() || font.is_invalid() {
            return None;
        }
        let dc = CreateCompatibleDC(None);
        if dc.is_invalid() {
            return None;
        }
        let _ = SelectObject(dc, (*bitmap).into());
        let _ = SelectObject(dc, (*font).into());
        let mut pixels = vec![0u8; (side * side * 4) as usize];
        let [r, g, b] = background;
        for pixel in pixels.as_chunks_mut::<4>().0 {
            pixel.copy_from_slice(&[b, g, r, 255]);
        }
        std::ptr::copy_nonoverlapping(pixels.as_ptr(), bits.cast(), pixels.len());
        SetBkColor(dc, COLORREF(u32::from_le_bytes([r, g, b, 0])));
        let light = u32::from(r) * 3 + u32::from(g) * 6 + u32::from(b) > 1550;
        SetTextColor(dc, COLORREF(if light { 0x171717 } else { 0xffffff }));
        DrawTextW(
            dc,
            &mut chars,
            &mut bounds,
            DT_NOPREFIX | DT_CENTER | DT_SINGLELINE | DT_VCENTER,
        );
        let _ = GdiFlush();
        let _ = DeleteDC(dc);
        // The DIB remains owned by bitmap until after the copy.
        std::ptr::copy_nonoverlapping(bits.cast(), pixels.as_mut_ptr(), pixels.len());
        for pixel in pixels.as_chunks_mut::<4>().0 {
            pixel.swap(0, 2);
            pixel[3] = 255;
        }
        Some(pixels)
    }
}

fn round(rgba: &mut [u8], side: usize, margin: f32, radius: f32) {
    let center = side as f32 / 2.0;
    let edge = center - margin - radius;
    for (i, pixel) in rgba.as_chunks_mut::<4>().0.iter_mut().enumerate() {
        let distance = |n: usize| ((n as f32 + 0.5 - center).abs() - edge).max(0.0);
        let d = distance(i % side).hypot(distance(i / side));
        pixel[3] = ((radius + 0.5 - d).clamp(0.0, 1.0) * 255.0) as u8;
    }
}

fn encode(rgba: &[u8], side: u32) -> Option<Vec<u8>> {
    let mut bytes = Vec::new();
    let mut encoder = png::Encoder::new(&mut bytes, side, side);
    encoder.set_depth(png::BitDepth::Eight);
    encoder.set_color(png::ColorType::Rgba);
    encoder.write_header().ok()?.write_image_data(rgba).ok()?;
    Some(bytes)
}

fn tile_files(mut tile: Vec<u8>) -> Option<(Vec<u8>, Vec<u8>)> {
    round(&mut tile, 256, 8., 54.);
    let mut images = Vec::new();
    // Halving avoids losing thin strokes at taskbar sizes. Filter premultiplied
    // colours so the transparent corners don't leave a dark or pale fringe.
    let mut side = 256usize;
    loop {
        images.push((side, encode(&tile, side as u32)?));
        if side == 16 {
            break;
        }
        let mut small = vec![0; side * side];
        for (i, dest) in small.as_chunks_mut::<4>().0.iter_mut().enumerate() {
            let at = (i / (side / 2) * 2 * side + i % (side / 2) * 2) * 4;
            let offsets = [at, at + 4, at + side * 4, at + side * 4 + 4];
            let sum = offsets.iter().map(|&j| u32::from(tile[j + 3])).sum::<u32>();
            if let Some(alpha) = std::num::NonZeroU32::new(sum) {
                for c in 0..3 {
                    dest[c] = (offsets
                        .iter()
                        .map(|&j| u32::from(tile[j + c]) * u32::from(tile[j + 3]))
                        .sum::<u32>()
                        / alpha) as u8;
                }
                dest[3] = ((sum + 2) / 4) as u8;
            }
        }
        tile = small;
        side /= 2;
    }
    let mut ico = vec![0, 0, 1, 0, images.len() as u8, 0];
    let mut offset = (6 + 16 * images.len()) as u32;
    for (side, bytes) in &images {
        ico.extend_from_slice(&[*side as u8, *side as u8, 0, 0, 1, 0, 32, 0]);
        ico.extend_from_slice(&(bytes.len() as u32).to_le_bytes());
        ico.extend_from_slice(&offset.to_le_bytes());
        offset += bytes.len() as u32;
    }
    for (_, bytes) in &images {
        ico.extend_from_slice(bytes);
    }
    Some((images.swap_remove(0).1, ico))
}

#[cfg(windows)]
pub(super) fn make(params: &Value, plan: &Value) -> Option<(Vec<u8>, Vec<u8>)> {
    use base64::{Engine, engine::general_purpose::STANDARD};
    use std::time::{Duration, Instant};
    use ureq::tls::{RootCerts, TlsConfig, TlsProvider};
    let _com = native::apartment().ok()?;
    let host = website(text(&params["url"])?)?;
    let end = Instant::now() + Duration::from_secs(12);
    let agent: ureq::Agent = ureq::Agent::config_builder()
        .max_redirects(0)
        .tls_config(
            TlsConfig::builder()
                .provider(TlsProvider::NativeTls)
                .root_certs(RootCerts::PlatformVerifier)
                .build(),
        )
        .build()
        .into();
    let fetch = |src: &str| -> Option<Vec<u8>> {
        if let Some(url) = website(src) {
            // Fetch no credentials. A page must not direct native requests at
            // an arbitrary host via metadata or a chain of redirects.
            if url.origin() != host.origin()
                || !url.username().is_empty()
                || url.password().is_some()
            {
                return None;
            }
            let timeout = end.checked_duration_since(Instant::now())?;
            let mut answer = agent
                .get(url.as_str())
                .config()
                .timeout_global(Some(timeout))
                .build()
                .call()
                .ok()?;
            if !answer.status().is_success() {
                return None;
            }
            answer
                .body_mut()
                .with_config()
                .limit(10_000_000)
                .read_to_vec()
                .ok()
        } else {
            let bytes = src.split_once(";base64,").map_or(src, |(_, data)| data);
            if bytes.len() > 14_000_000 {
                return None;
            }
            STANDARD.decode(bytes).ok()
        }
    };
    let favicon = host.join("/favicon.ico").ok()?;
    let candidates = items(&plan["icons"])
        .iter()
        .filter_map(|i| Some((text(&i["url"])?, i["fillsTile"] == true)))
        .take(8)
        .chain(text(&params["icon"]).map(|i| (i, false)))
        .chain([(favicon.as_str(), false)]);
    let mut best = None;
    for (src, fills) in candidates {
        let Some((size, image)) = fetch(src).and_then(|bytes| decode(&bytes, fills)) else {
            continue;
        };
        if best.as_ref().is_none_or(|(old, _)| size > *old) {
            best = Some((size, image));
        }
        if size >= 120 {
            break;
        }
    }
    let image = if let Some((_, image)) = best {
        image
    } else {
        let letter = text(&plan["name"])?
            .chars()
            .next()?
            .to_uppercase()
            .to_string();
        let hex = text(&plan["themeColor"]).unwrap_or("#546175");
        let rgb = u32::from_str_radix(&hex[1..], 16).ok()?.to_be_bytes();
        label(&letter, [rgb[1], rgb[2], rgb[3]], 256, 144)?
    };
    tile_files(image)
}

/// Web Badging API count for a web app window. Zero clears the overlay,
/// and a negative value denotes activity without a numeric count.
#[cfg(windows)]
pub fn badge(hwnd: windows::Win32::Foundation::HWND, count: i32) {
    use windows::{
        Win32::{
            System::Com::{CLSCTX_INPROC_SERVER, CoCreateInstance},
            UI::{
                Shell::{ITaskbarList3, TaskbarList},
                WindowsAndMessaging::{CreateIconIndirect, HICON, ICONINFO},
            },
        },
        core::{BOOL, HSTRING},
    };
    if cfg!(test) {
        return;
    }
    let Ok(_com) = native::apartment() else {
        return;
    };
    let taskbar: windows::core::Result<ITaskbarList3> =
        unsafe { CoCreateInstance(&TaskbarList, None, CLSCTX_INPROC_SERVER) };
    let Ok(taskbar) = taskbar else { return };
    unsafe {
        if taskbar.HrInit().is_err() {
            return;
        }
        if count == 0 {
            let _ = taskbar.SetOverlayIcon(hwnd, HICON::default(), w!(""));
            return;
        }
        let title = if count < 0 {
            String::new()
        } else if count > 99 {
            "99+".into()
        } else {
            count.to_string()
        };
        let description = if count < 0 {
            "Something new".into()
        } else {
            format!("{count} new")
        };
        let Some(mut image) = label(
            &title,
            [220, 36, 53],
            32,
            match title.len() {
                3 => 14,
                2 => 18,
                _ => 21,
            },
        ) else {
            return;
        };
        round(&mut image, 32, 0., 16.);
        for p in image.as_chunks_mut::<4>().0 {
            p.swap(0, 2);
            let alpha = u16::from(p[3]);
            for c in &mut p[..3] {
                *c = ((u16::from(*c) * alpha) / 255) as u8;
            }
        }
        let mask = Owned::new(CreateBitmap(32, 32, 1, 1, Some([0u8; 128].as_ptr().cast())));
        let color = Owned::new(CreateBitmap(32, 32, 1, 32, Some(image.as_ptr().cast())));
        if mask.is_invalid() || color.is_invalid() {
            return;
        }
        let info = ICONINFO {
            fIcon: BOOL(1),
            hbmMask: *mask,
            hbmColor: *color,
            ..Default::default()
        };
        if let Ok(icon) = CreateIconIndirect(&info) {
            let icon = Owned::new(icon);
            let _ = taskbar.SetOverlayIcon(hwnd, *icon, &HSTRING::from(description));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn directory_references_the_embedded_pngs() {
        let (png, ico) = tile_files(vec![255; 256 * 256 * 4]).unwrap();
        assert_eq!(&ico[..6], &[0, 0, 1, 0, 5, 0]);
        let mut offset = 6 + 16 * 5;
        for (i, side) in [256u32, 128, 64, 32, 16].iter().enumerate() {
            let index = 6 + 16 * i;
            assert_eq!(ico[index], *side as u8);
            let word = |at| u32::from_le_bytes(ico[at..at + 4].try_into().unwrap());
            assert_eq!(word(index + 12) as usize, offset);
            assert_eq!(&ico[offset..offset + 8], b"\x89PNG\r\n\x1a\n");
            assert_eq!(
                u32::from_be_bytes(ico[offset + 16..offset + 20].try_into().unwrap()),
                *side
            );
            if i == 0 {
                assert_eq!(&ico[offset..offset + png.len()], png);
            }
            offset += word(index + 8) as usize;
        }
        assert_eq!(offset, ico.len());
    }
}
