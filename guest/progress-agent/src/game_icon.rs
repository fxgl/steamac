//! Local Steam library-cache art for the launcher's game shortcut.

use std::fs::{self, OpenOptions};
use std::io::Read;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

use crate::codec;

const MAX_BYTES: u64 = 256 * 1024;
const ICONS: &[&str] = &["icon.jpg", "icon.png"];
const COVERS: &[&str] = &[
    "library_600x900.jpg", "library_600x900.png", "library_600x900_2x.jpg",
    "header.jpg", "header.png", "library_header.jpg",
];

pub(crate) fn reply(steam_root: &Path, appid: &str) -> Option<String> {
    if !appid.bytes().all(|b| b.is_ascii_digit()) || appid.parse::<u32>().ok()? == 0 {
        return None;
    }
    let art = lookup(steam_root, appid)?;
    let mut line = String::with_capacity("game-icon  ".len() + appid.len() + art.len().div_ceil(3) * 4);
    line.push_str("game-icon ");
    line.push_str(appid);
    line.push(' ');
    codec::append_base64(&mut line, &art);
    Some(line)
}

fn lookup(steam_root: &Path, appid: &str) -> Option<Vec<u8>> {
    let cache = steam_root.join("appcache/librarycache");
    let app = cache.join(appid);
    let mut fallback = None;
    for name in ICONS {
        if let Some(icon) = square_icon(&app.join(name), &mut fallback) {
            return Some(icon);
        }
    }
    for suffix in ["_icon.jpg", "_icon.png", ".jpg", ".png"] {
        if let Some(icon) = square_icon(&cache.join(format!("{appid}{suffix}")), &mut fallback) {
            return Some(icon);
        }
    }

    // New Steam caches store hash-named icons and may nest other assets in a hash directory.
    let mut asset_dirs = Vec::new();
    if let Ok(entries) = fs::read_dir(&app) {
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(name) = name.to_str() else { continue };
            if name.split_once('.').is_some_and(|(stem, ext)| {
                steam_hash(stem) && matches!(ext, "jpg" | "jpeg" | "png")
            }) {
                if let Some(icon) = square_icon(&entry.path(), &mut fallback) {
                    return Some(icon);
                }
            } else if steam_hash(name) && entry.file_type().is_ok_and(|t| t.is_dir()) {
                let dir = entry.path();
                for name in ICONS {
                    if let Some(icon) = square_icon(&dir.join(name), &mut fallback) {
                        return Some(icon);
                    }
                }
                asset_dirs.push(dir);
            }
        }
    }
    for dir in std::iter::once(&app).chain(&asset_dirs) {
        if let Some(cover) = COVERS.iter().find_map(|name| read_image(&dir.join(name)).map(|(bytes, _)| bytes)) {
            return Some(cover);
        }
    }
    COVERS.iter().find_map(|name| read_image(&cache.join(format!("{appid}_{name}"))).map(|(bytes, _)| bytes))
        .or(fallback)
}

fn steam_hash(stem: &str) -> bool {
    stem.len() == 40 && stem.bytes().all(|b| b.is_ascii_hexdigit())
}

fn square_icon(path: &Path, fallback: &mut Option<Vec<u8>>) -> Option<Vec<u8>> {
    let (bytes, square) = read_image(path)?;
    if square {
        return Some(bytes);
    }
    if fallback.is_none() {
        *fallback = Some(bytes);
    }
    None
}

fn read_image(path: &Path) -> Option<(Vec<u8>, bool)> {
    // Open nonblocking before checking metadata so a replaced file cannot block on a FIFO.
    let file = OpenOptions::new().read(true).custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW).open(path).ok()?;
    let meta = file.metadata().ok()?;
    if !meta.is_file() || meta.len() == 0 || meta.len() > MAX_BYTES {
        return None;
    }
    let mut bytes = Vec::with_capacity(meta.len() as usize);
    file.take(MAX_BYTES + 1).read_to_end(&mut bytes).ok()?;
    if bytes.len() as u64 > MAX_BYTES {
        return None;
    }
    let (width, height) = dimensions(&bytes)?;
    (width != 0 && height != 0).then_some((bytes, width == height))
}

fn dimensions(bytes: &[u8]) -> Option<(u32, u32)> {
    if let Some(ihdr) = bytes.strip_prefix(b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR") {
        return Some((u32::from_be_bytes(ihdr.get(..4)?.try_into().ok()?),
                     u32::from_be_bytes(ihdr.get(4..8)?.try_into().ok()?)));
    }
    let mut jpeg = bytes.strip_prefix(b"\xff\xd8")?;
    // JPEG dimensions are in the start-of-frame segment, after any metadata.
    loop {
        jpeg = jpeg.strip_prefix(b"\xff")?;
        while let Some(rest) = jpeg.strip_prefix(b"\xff") {
            jpeg = rest;
        }
        let (&marker, rest) = jpeg.split_first()?;
        match marker {
            0xda | 0xd9 => return None, // image scan or end, no frame found
            0x01 => { jpeg = rest; continue; } // standalone TEM marker
            _ => {}
        }
        let len = u16::from_be_bytes(rest.get(..2)?.try_into().ok()?) as usize;
        if len < 2 {
            return None;
        }
        let segment = rest.get(..len)?;
        if matches!(marker, 0xc0..=0xc3 | 0xc5..=0xc7 | 0xc9..=0xcb | 0xcd..=0xcf) {
            return Some((u16::from_be_bytes(segment.get(5..7)?.try_into().ok()?) as u32,
                         u16::from_be_bytes(segment.get(3..5)?.try_into().ok()?) as u32));
        }
        jpeg = &rest[len..];
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cached_game_icon_prefers_square_and_bounds_files() {
        let root = std::env::temp_dir().join(format!("fx-game-icon-{}", std::process::id()));
        let cache = root.join("appcache/librarycache");
        let app = cache.join("570");
        let assets = app.join("0123456789abcdef0123456789abcdef01234567");
        let hashed = app.join("0123456789abcdef0123456789abcdef01234568.jpg");
        fs::create_dir_all(&assets).unwrap();

        let cover = codec::unbase64("iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAAAAADRSSBWAAAAC0lEQVR4nGNgYAAAAAMAAbitOmMAAAAASUVORK5CYII=").unwrap();
        let square = codec::unbase64(concat!(
            "/9j/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/",
            "wAALCAABAAEBAREA/8QAJgABAAAAAAAAAAAAAAAAAAAAABABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQAAPwA//9k=",
        )).unwrap();
        let cover_path = assets.join("library_600x900.png");
        fs::write(&cover_path, &cover).unwrap();
        fs::write(app.join("icon.jpg"), b"not an image").unwrap();
        fs::write(&hashed, &square).unwrap();
        let file = OpenOptions::new().write(true).open(&hashed).unwrap();
        let payload = || codec::unbase64(reply(&root, "570").unwrap().strip_prefix("game-icon 570 ").unwrap()).unwrap();

        assert_eq!(payload(), square);
        file.set_len(MAX_BYTES + 1).unwrap();
        assert_eq!(payload(), cover);
        file.set_len(MAX_BYTES).unwrap();
        let at_limit = payload();
        assert_eq!(at_limit.len() as u64, MAX_BYTES);
        assert!(at_limit.starts_with(&square));

        drop(file);
        fs::remove_file(hashed).unwrap();
        fs::remove_file(cover_path).unwrap();
        assert!(reply(&root, "570").is_none());
        fs::write(cache.join("570_library_600x900.png"), &cover).unwrap();
        assert_eq!(payload(), cover);
        assert!(reply(&root, "570/../570").is_none());
        fs::remove_dir_all(root).unwrap();
    }
}
