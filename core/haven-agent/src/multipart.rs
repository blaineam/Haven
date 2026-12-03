//! A strict `multipart/form-data` reader for exactly one shape: a `text` field and ONE `media` file.
//! Anything else (a second file, an unknown field, a repeated field, a malformed part) is refused.

pub struct Upload<'a> {
    pub text: String,
    pub media: Option<MediaPart<'a>>,
}

pub struct MediaPart<'a> {
    pub content_type: String,
    pub bytes: &'a [u8],
}

fn find(hay: &[u8], needle: &[u8], from: usize) -> Option<usize> {
    if needle.is_empty() || hay.len() < needle.len() || from > hay.len() - needle.len() {
        return None;
    }
    let first = needle[0];
    let mut i = from;
    let last = hay.len() - needle.len();
    while i <= last {
        match hay[i..=last].iter().position(|b| *b == first) {
            None => return None,
            Some(p) => {
                i += p;
                if &hay[i..i + needle.len()] == needle {
                    return Some(i);
                }
                i += 1;
            }
        }
    }
    None
}

/// The `boundary=` parameter of a `Content-Type: multipart/form-data` value.
pub fn boundary(content_type: &str) -> Option<String> {
    let (kind, params) = content_type.split_once(';')?;
    if !kind.trim().eq_ignore_ascii_case("multipart/form-data") {
        return None;
    }
    for p in params.split(';') {
        let (k, v) = p.split_once('=')?;
        if k.trim().eq_ignore_ascii_case("boundary") {
            let v = v.trim().trim_matches('"');
            return (!v.is_empty() && v.len() <= 200).then(|| v.to_string());
        }
    }
    None
}

fn disposition_name(header_block: &str) -> Option<(String, bool)> {
    for line in header_block.split("\r\n") {
        let Some((k, v)) = line.split_once(':') else { continue };
        if k.trim().eq_ignore_ascii_case("content-disposition") {
            let mut name = None;
            let mut file = false;
            for p in v.split(';').skip(1) {
                let Some((pk, pv)) = p.split_once('=') else { continue };
                match pk.trim().to_ascii_lowercase().as_str() {
                    "name" => name = Some(pv.trim().trim_matches('"').to_string()),
                    "filename" => file = true,
                    _ => {}
                }
            }
            return name.map(|n| (n, file));
        }
    }
    None
}

fn part_content_type(header_block: &str) -> String {
    for line in header_block.split("\r\n") {
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("content-type") {
                return v.split(';').next().unwrap_or("").trim().to_ascii_lowercase();
            }
        }
    }
    String::new()
}

pub fn parse<'a>(body: &'a [u8], boundary: &str) -> Result<Upload<'a>, &'static str> {
    let delim = format!("--{boundary}").into_bytes();
    let sep = format!("\r\n--{boundary}").into_bytes();
    let mut pos = find(body, &delim, 0).ok_or("no multipart boundary")? + delim.len();
    let mut text: Option<String> = None;
    let mut media: Option<MediaPart<'a>> = None;
    loop {
        // After a delimiter: "--" ends the body, CRLF starts a part.
        if body[pos..].starts_with(b"--") {
            break;
        }
        if !body[pos..].starts_with(b"\r\n") {
            return Err("malformed multipart body");
        }
        pos += 2;
        let head_end = find(body, b"\r\n\r\n", pos).ok_or("malformed multipart part")?;
        let head = std::str::from_utf8(&body[pos..head_end]).map_err(|_| "malformed multipart headers")?;
        let start = head_end + 4;
        let end = find(body, &sep, start).ok_or("unterminated multipart part")?;
        let data = &body[start..end];
        let (name, _is_file) = disposition_name(head).ok_or("a part has no name")?;
        match name.as_str() {
            "text" => {
                if text.is_some() {
                    return Err("text given twice");
                }
                text = Some(String::from_utf8(data.to_vec()).map_err(|_| "text is not UTF-8")?);
            }
            "media" => {
                if media.is_some() {
                    return Err("only one media file per post");
                }
                media = Some(MediaPart { content_type: part_content_type(head), bytes: data });
            }
            _ => return Err("unknown field"),
        }
        pos = end + sep.len();
    }
    Ok(Upload { text: text.unwrap_or_default(), media })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn body(parts: &[(&str, Option<&str>, &[u8])]) -> Vec<u8> {
        let mut out = Vec::new();
        for (name, ct, data) in parts {
            out.extend(b"--XX\r\n");
            out.extend(format!("Content-Disposition: form-data; name=\"{name}\"{}\r\n", if ct.is_some() { "; filename=\"f\"" } else { "" }).as_bytes());
            if let Some(ct) = ct {
                out.extend(format!("Content-Type: {ct}\r\n").as_bytes());
            }
            out.extend(b"\r\n");
            out.extend(*data);
            out.extend(b"\r\n");
        }
        out.extend(b"--XX--\r\n");
        out
    }

    #[test]
    fn text_and_one_media_file_parse_even_when_the_bytes_contain_crlf() {
        let media = b"\x89PNG\r\n--not-the-boundary\r\n\x00";
        let b = body(&[("text", None, "Fresh bread 🍞".as_bytes()), ("media", Some("image/png"), media)]);
        let u = parse(&b, "XX").unwrap();
        assert_eq!(u.text, "Fresh bread 🍞");
        let m = u.media.unwrap();
        assert_eq!(m.content_type, "image/png");
        assert_eq!(m.bytes, media);
    }

    #[test]
    fn anything_but_one_text_and_one_media_is_refused() {
        assert!(parse(&body(&[("media", Some("image/png"), b"a"), ("media", Some("image/png"), b"b")]), "XX").is_err());
        assert!(parse(&body(&[("text", None, b"a"), ("text", None, b"b")]), "XX").is_err());
        assert!(parse(&body(&[("other", None, b"a")]), "XX").is_err());
        assert!(parse(b"garbage", "XX").is_err());
        assert!(parse(b"--XX\r\nContent-Disposition: form-data; name=\"text\"\r\n\r\nno end", "XX").is_err());
    }

    #[test]
    fn the_boundary_comes_from_the_content_type() {
        assert_eq!(boundary("multipart/form-data; boundary=abc"), Some("abc".into()));
        assert_eq!(boundary("multipart/form-data; boundary=\"a b\""), Some("a b".into()));
        assert_eq!(boundary("application/json"), None);
        assert_eq!(boundary("multipart/form-data"), None);
    }
}
