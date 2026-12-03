//! Checking and cleaning an attachment before it is sealed.
//!
//! * The declared type must be `image/jpeg`, `image/png` or `video/mp4`, and the bytes must be that type.
//! * Pictures are decoded and written out again, which drops EXIF (GPS position, camera serial) and any
//!   trailing data, and applies the camera's rotation first so the picture still points the right way.
//!   A decoder limit refuses decompression bombs.
//! * Videos are passed through as they are (their metadata cannot be cleaned without re-encoding); the
//!   docs say so.

use std::io::Cursor;

use image::{ImageDecoder, ImageFormat, ImageReader};

pub const MAX_IMAGE: usize = 25 * 1024 * 1024;
pub const MAX_VIDEO: usize = 128 * 1024 * 1024;
/// Largest picture side, in pixels.
const MAX_SIDE: u32 = 12_000;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Jpeg,
    Png,
    Mp4,
}

impl Kind {
    pub fn from_mime(mime: &str) -> Option<Kind> {
        match mime {
            "image/jpeg" => Some(Kind::Jpeg),
            "image/png" => Some(Kind::Png),
            "video/mp4" => Some(Kind::Mp4),
            _ => None,
        }
    }

    pub fn is_video(self) -> bool {
        self == Kind::Mp4
    }

    pub fn max_bytes(self) -> usize {
        if self.is_video() { MAX_VIDEO } else { MAX_IMAGE }
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum MediaError {
    /// Not one of the three types, or the bytes are not what the type says.
    BadType,
    TooLarge,
    /// Would not decode, or is far too big once decoded.
    Unreadable,
}

fn looks_like(kind: Kind, b: &[u8]) -> bool {
    match kind {
        Kind::Jpeg => b.starts_with(&[0xFF, 0xD8, 0xFF]),
        Kind::Png => b.starts_with(&[0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A]),
        Kind::Mp4 => b.len() > 12 && &b[4..8] == b"ftyp",
    }
}

/// The bytes to seal for this attachment.
pub fn clean(kind: Kind, bytes: &[u8]) -> Result<Vec<u8>, MediaError> {
    if bytes.len() > kind.max_bytes() {
        return Err(MediaError::TooLarge);
    }
    if !looks_like(kind, bytes) {
        return Err(MediaError::BadType);
    }
    if kind == Kind::Mp4 {
        return Ok(bytes.to_vec());
    }
    let format = if kind == Kind::Jpeg { ImageFormat::Jpeg } else { ImageFormat::Png };
    let reader = ImageReader::with_format(Cursor::new(bytes), format);
    let mut decoder = reader.into_decoder().map_err(|_| MediaError::Unreadable)?;
    let (w, h) = decoder.dimensions();
    if w == 0 || h == 0 || w > MAX_SIDE || h > MAX_SIDE {
        return Err(MediaError::Unreadable);
    }
    let orientation = decoder.orientation().map_err(|_| MediaError::Unreadable)?;
    let mut img = image::DynamicImage::from_decoder(decoder).map_err(|_| MediaError::Unreadable)?;
    img.apply_orientation(orientation);
    let mut out = Vec::new();
    if kind == Kind::Jpeg {
        // JPEG has no alpha; drop it rather than fail.
        let rgb = image::DynamicImage::ImageRgb8(img.to_rgb8());
        let enc = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, 90);
        rgb.write_with_encoder(enc).map_err(|_| MediaError::Unreadable)?;
    } else {
        img.write_to(&mut Cursor::new(&mut out), ImageFormat::Png).map_err(|_| MediaError::Unreadable)?;
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn png(w: u32, h: u32) -> Vec<u8> {
        let img = image::RgbImage::from_fn(w, h, |x, y| image::Rgb([(x * 7) as u8, (y * 5) as u8, 90]));
        let mut out = Vec::new();
        image::DynamicImage::ImageRgb8(img).write_to(&mut Cursor::new(&mut out), ImageFormat::Png).unwrap();
        out
    }

    #[test]
    fn only_three_types_and_the_bytes_must_match_the_type() {
        assert_eq!(Kind::from_mime("image/jpeg"), Some(Kind::Jpeg));
        assert_eq!(Kind::from_mime("image/gif"), None);
        assert_eq!(Kind::from_mime("application/pdf"), None);
        assert_eq!(clean(Kind::Png, b"<html>not a picture</html>"), Err(MediaError::BadType));
        assert_eq!(clean(Kind::Mp4, b"MZ......this is an exe"), Err(MediaError::BadType));
    }

    #[test]
    fn a_picture_is_reencoded_and_still_the_same_size() {
        let src = png(40, 30);
        let out = clean(Kind::Png, &src).unwrap();
        let back = image::load_from_memory(&out).unwrap();
        assert_eq!((back.width(), back.height()), (40, 30));
    }

    #[test]
    fn exif_and_trailing_bytes_do_not_survive_a_jpeg() {
        let img = image::DynamicImage::ImageRgb8(image::RgbImage::from_pixel(16, 16, image::Rgb([200, 10, 10])));
        let mut jpg = Vec::new();
        img.write_to(&mut Cursor::new(&mut jpg), ImageFormat::Jpeg).unwrap();
        // An APP1/EXIF segment right after SOI, plus junk after EOI.
        let exif = b"Exif\0\0SECRET-GPS-48.8584N-2.2945E";
        let mut dirty = vec![0xFF, 0xD8, 0xFF, 0xE1];
        dirty.extend(((exif.len() + 2) as u16).to_be_bytes());
        dirty.extend(exif);
        dirty.extend(&jpg[2..]);
        dirty.extend(b"TRAILING-SECRET");
        let out = clean(Kind::Jpeg, &dirty).unwrap();
        let hay = String::from_utf8_lossy(&out);
        assert!(!hay.contains("SECRET") && !hay.contains("Exif"), "metadata is gone");
        assert!(image::load_from_memory(&out).is_ok());
    }

    #[test]
    fn a_picture_that_will_not_decode_or_is_huge_is_refused() {
        let mut broken = png(10, 10);
        broken.truncate(60);
        assert_eq!(clean(Kind::Png, &broken), Err(MediaError::Unreadable));
        let huge = vec![0u8; MAX_IMAGE + 1];
        assert_eq!(clean(Kind::Jpeg, &huge), Err(MediaError::TooLarge));
    }

    #[test]
    fn a_video_passes_through_untouched() {
        let mut mp4 = vec![0, 0, 0, 0x18];
        mp4.extend(b"ftypmp42");
        mp4.extend([0u8; 16]);
        assert_eq!(clean(Kind::Mp4, &mp4).unwrap(), mp4);
    }
}
