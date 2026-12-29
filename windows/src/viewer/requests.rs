use super::files::Result;
use serde_json::{Value, json};

/// Size in CSS pixels, scale chosen to bound the rendered bitmap.
pub(super) fn clip(width: f64, height: f64, ratio: f64) -> Result<Value> {
    if ![width, height, ratio]
        .iter()
        .all(|n| n.is_finite() && *n > 0.0)
    {
        return Err("This page has no visible area".into());
    }
    let height = height.min(12000.);
    let scale = (16000. / width.max(height) / ratio)
        .min((60_000_000. / (width * height)).sqrt() / ratio)
        .min(1.);
    Ok(json!({"x":0,"y":0,"width":width,"height":height,"scale":scale}))
}

pub(super) fn language(tag: &str) -> Option<String> {
    let tag = tag.trim().to_ascii_lowercase().replace('_', "-");
    let mut parts = tag.split('-');
    let code = match parts.next()? {
        "zh" if parts.any(|part| matches!(part, "hant" | "tw" | "hk" | "mo")) => "zh-TW",
        "zh" => "zh-CN",
        "he" => "iw",
        "nb" => "no",
        "in" => "id",
        "fil" => "tl",
        "und" => return None,
        code if (2..=3).contains(&code.len()) && code.bytes().all(|b| b.is_ascii_lowercase()) => {
            code
        }
        _ => return None,
    };
    Some(code.to_owned())
}

/// Mozilla and Google use different identifiers for the same languages.
pub(super) fn model_language(tag: &str) -> Option<String> {
    Some(
        match language(tag)?.as_str() {
            "zh-CN" => "zh-Hans",
            "zh-TW" => "zh-Hant",
            "iw" => "he",
            "no" => "nb",
            code => code,
        }
        .to_owned(),
    )
}

/// The endpoint limits the sum of UTF-8 text bytes. Long nodes span
/// multiple batches, so reassemble by node ID before touching the DOM.
pub(super) fn batches(pairs: &Value) -> Result<Vec<Vec<(i64, &str)>>> {
    const LIMIT: usize = 4500;
    let mut chunks = Vec::new();
    let mut chunk = Vec::new();
    let mut size = 0;
    let mut total = 0;
    for pair in pairs.as_array().ok_or("No text to translate")? {
        let (Some(id), Some(mut text)) = (pair[0].as_i64(), pair[1].as_str()) else {
            continue;
        };
        total += text.len();
        if total > 2_000_000 {
            return Err("This page has too much text to translate".into());
        }
        while !text.is_empty() {
            let mut end = text.floor_char_boundary(LIMIT.min(text.len()));
            if end < text.len()
                && let Some(space) = text[..end].rfind(' ')
                && space > end / 2
            {
                end = space + 1;
            }
            let (part, rest) = text.split_at(end);
            if size + part.len() > LIMIT || chunk.len() >= 400 {
                chunks.push(std::mem::take(&mut chunk));
                size = 0;
            }
            size += part.len();
            chunk.push((id, part));
            text = rest;
        }
    }
    if !chunk.is_empty() {
        chunks.push(chunk);
    }
    Ok(chunks)
}

/// Zapped selectors are inserted into the site's style sheet. Refuse
/// additional rules, imports, comment delimiters and selector lists.
pub(super) fn valid_selector(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 500
        && !s.contains("/*")
        && !s
            .chars()
            .any(|c| c.is_control() || matches!(c, '{' | '}' | '@' | ',' | ';'))
}
