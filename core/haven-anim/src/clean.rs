//! What a file says besides its pictures (comments, camera and place data, the program that made it) taken out, with the
//! pictures themselves left exactly as they are.

/// In the files this crate has made smaller, so that nobody tries again: every reader skips a block it doesn't know.
pub const MARK: &[u8; 11] = b"HAVENGIF1.0";

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Block { App([u8; 11]), OtherExtension, Picture }

/// Calls `f` for every block with all its bytes. Returns where the header (with its colors) ends and whether the file was
/// read to its end mark; `None` when it isn't a GIF.
pub fn walk_gif(b: &[u8], mut f: impl FnMut(Block, &[u8])) -> Option<(usize, bool)> {
    if !b.starts_with(b"GIF8") || b.len() < 13 { return None; }
    let head = 13 + if b[10] & 0x80 != 0 { 3 << ((b[10] & 7) + 1) } else { 0 };
    let subs = |mut i: usize| loop {
        let n = *b.get(i)? as usize;
        i += 1 + n;
        if n == 0 { return Some(i); }
    };
    let mut i = head;
    while let Some(&kind) = b.get(i) {
        let end = match kind {
            0x21 => subs(i + 2),
            0x2C => b.get(i + 9).and_then(|&l| subs(i + 11 + if l & 0x80 != 0 { 3 << ((l & 7) + 1) } else { 0 })),
            0x3B => return Some((head, true)),
            _ => None,
        };
        let Some(end) = end.filter(|&e| e <= b.len()) else { break };
        let block = match (kind, b[i + 1]) {
            (0x2C, _) => Block::Picture,
            (_, 0xF9) => Block::Picture,
            (_, 0xFF) if b[i + 2] == 11 => Block::App(b[i + 3..i + 14].try_into().unwrap()),
            _ => Block::OtherExtension,
        };
        f(block, &b[i..end]);
        i = end;
    }
    Some((head, false))
}

pub fn is_marked(b: &[u8]) -> bool {
    let mut found = false;
    walk_gif(&b[..b.len().min(4096)], |k, _| found |= k == Block::App(*MARK));
    found
}

/// `None`: damaged, or nothing this knows.
pub fn clean(b: &[u8]) -> Option<Vec<u8>> {
    if b.starts_with(b"GIF8") { clean_gif(b) } else if b.starts_with(b"RIFF") { clean_webp(b) } else if b.starts_with(b"\x89PNG") { clean_png(b) } else { None }
}

fn clean_gif(b: &[u8]) -> Option<Vec<u8>> {
    let mut body = Vec::with_capacity(b.len());
    let (head, whole) = walk_gif(b, |k, bytes| match k {
        Block::Picture => body.extend_from_slice(bytes),
        Block::App(n) if [b"NETSCAPE2.0", b"ANIMEXTS1.0", b"ICCRGBG1012", MARK].contains(&&n) => body.extend_from_slice(bytes),
        _ => {}
    })?;
    if !whole { return None; }
    let mut out = b[..head].to_vec();
    out.append(&mut body);
    out.push(0x3B);
    Some(out)
}

fn clean_webp(b: &[u8]) -> Option<Vec<u8>> {
    let end = 8 + u32::from_le_bytes(b.get(4..8)?.try_into().ok()?) as usize;
    if b.get(8..12)? != b"WEBP" || end > b.len() { return None; }
    let mut out = b[..12].to_vec();
    let mut i = 12;
    while i + 8 <= end {
        let n = u32::from_le_bytes(b[i + 4..i + 8].try_into().ok()?) as usize;
        let next = i.checked_add(8)?.checked_add(n)?.checked_add(n & 1)?;
        let chunk = b.get(i..next.min(end))?;
        if chunk.len() < 8 + n { return None; }
        match &chunk[..4] {
            b"VP8X" => {
                out.extend_from_slice(chunk);
                let flags = out.len() - chunk.len() + 8;
                *out.get_mut(flags)? &= !0x0C;            // no EXIF, no XMP
            }
            b"ICCP" | b"ANIM" | b"ANMF" | b"ALPH" | b"VP8 " | b"VP8L" => out.extend_from_slice(chunk),
            _ => {}
        }
        i = next;
    }
    if out.len() & 1 == 1 { out.push(0); }
    let size = (out.len() - 8) as u32;
    out[4..8].copy_from_slice(&size.to_le_bytes());
    Some(out)
}

fn clean_png(b: &[u8]) -> Option<Vec<u8>> {
    let mut out = b[..8].to_vec();
    let mut i = 8;
    loop {
        let n = u32::from_be_bytes(b.get(i..i + 4)?.try_into().ok()?) as usize;
        let chunk = b.get(i..i.checked_add(12)?.checked_add(n)?)?;
        match &chunk[4..8] {
            b"IHDR" | b"PLTE" | b"tRNS" | b"gAMA" | b"cHRM" | b"sRGB" | b"iCCP" | b"cICP" | b"sBIT" | b"bKGD" | b"pHYs"
            | b"acTL" | b"fcTL" | b"fdAT" | b"IDAT" => out.extend_from_slice(chunk),
            b"IEND" => { out.extend_from_slice(chunk); return Some(out); }
            _ => {}
        }
        i += chunk.len();
    }
}
