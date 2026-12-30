//! The Mac client reads the same two catalogs. The atlas contains light,
//! tilted light, dark, tilted dark and monochrome header images in catalog
//! order. Regenerate it with build_program_glyphs.py when ProgramGlyphs changes.
use gpui::{Hsla, RenderImage, StyledImage};
use serde::Deserialize;
use std::collections::HashMap;
use std::sync::{Arc, LazyLock, Mutex};

mod mark;
pub(crate) use mark::{command_letter, Mark};

const SIDE: u32 = 60;
#[derive(Deserialize)]
struct Glyph {
    id: String,
    aliases: Vec<String>,
    #[serde(rename = "displayName")]
    name: Option<String>,
}
#[derive(Deserialize)]
struct Catalog {
    glyphs: Vec<Glyph>,
    #[serde(default)]
    aliases: HashMap<String, String>,
    #[serde(default, rename = "displayNames")]
    names: HashMap<String, String>,
}
struct Index {
    glyphs: Vec<Glyph>,
    aliases: HashMap<String, usize>,
    names: HashMap<String, String>,
    shell: usize,
}
static INDEX: LazyLock<Index> = LazyLock::new(|| {
    let mut glyphs = Vec::new();
    let mut names = HashMap::new();
    let mut links = HashMap::new();
    for bytes in [
        include_bytes!("../../../Sources/Fugue/ProgramGlyphs/catalog.json.lzfse").as_slice(),
        include_bytes!("../../../Sources/Fugue/ProgramGlyphs/fugue-catalog.json.lzfse").as_slice(),
    ] {
        let mut data = Vec::new();
        lzfse_rust::decode_bytes(bytes, &mut data).expect("bundled program catalog");
        let c: Catalog = serde_json::from_slice(&data).expect("program glyph definitions");
        glyphs.extend(c.glyphs);
        links.extend(c.aliases);
        names.extend(c.names);
    }
    let mut aliases = HashMap::new();
    for (i, g) in glyphs.iter().enumerate() {
        for alias in &g.aliases {
            aliases.entry(alias.to_ascii_lowercase()).or_insert(i);
        }
    }
    for (alias, id) in links {
        if let Some(i) = glyphs.iter().position(|g| g.id == id) {
            aliases.entry(alias).or_insert(i);
        }
    }
    let shell = aliases["terminal"];
    Index {
        glyphs,
        aliases,
        names,
        shell,
    }
});
static ATLAS: LazyLock<image::RgbaImage> = LazyLock::new(|| {
    let atlas = image::load_from_memory(include_bytes!("../assets/programs.png"))
        .unwrap()
        .into_rgba8();
    assert_eq!(
        atlas.dimensions(),
        (5 * SIDE, INDEX.glyphs.len() as u32 * SIDE)
    );
    atlas
});
pub(crate) fn normalize(name: &str) -> String {
    let base = name
        .trim()
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    base.strip_suffix(".exe")
        .unwrap_or(&base)
        .trim_start_matches('-')
        .to_owned()
}
pub(crate) fn program(name: &str) -> usize {
    INDEX
        .aliases
        .get(&normalize(name))
        .copied()
        .unwrap_or(INDEX.shell)
}
// SettingsAgentLogos uses catalog IDs in display order. Executable aliases
// can differ (notably traex), and a missing logo should not become a shell.
pub(crate) fn agent_logos() -> &'static [usize] {
    static LOGOS: LazyLock<Vec<usize>> = LazyLock::new(|| {
        ["claude", "codex", "trae", "antigravity", "cursor"]
            .iter()
            .filter_map(|id| INDEX.glyphs.iter().position(|glyph| glyph.id == *id))
            .collect()
    });
    &LOGOS
}

pub(crate) fn catalog_id(id: usize) -> &'static str {
    &INDEX.glyphs[id].id
}

pub(crate) fn shell(id: usize) -> bool {
    id == INDEX.shell
}
pub(crate) fn for_pane(pane: &crate::terminal::TerminalPane) -> usize {
    let name = pane.program_name.lock().unwrap().clone();
    let id = program(&name);
    if let Some(agent) = pane.command_program(&name) {
        return program(agent);
    }
    if !shell(id) {
        return id;
    }
    pane.activity
        .lock()
        .unwrap()
        .as_ref()
        .and_then(|a| a.agent.as_ref())
        .map_or(id, |agent| program(agent.as_str()))
}
pub(crate) fn display_name(name: &str) -> Option<&'static str> {
    let name = normalize(name);
    if let Some(title) = INDEX.names.get(&name) {
        return Some(title);
    }
    let id = *INDEX.aliases.get(&name)?;
    if shell(id) {
        return None;
    }
    INDEX.glyphs[id].name.as_deref()
}

#[derive(Hash, Eq, PartialEq, Clone, Copy)]
struct Key {
    id: usize,
    side: u32,
    // Horizontal origin in sixteenths of a device pixel.
    shift: i16,
    column: u32,
    angle: i32,
    tint: Option<u32>,
    cut: Option<Mark>,
}
static CACHE: LazyLock<Mutex<HashMap<Key, Arc<RenderImage>>>> = LazyLock::new(Default::default);
fn sprite(key: Key) -> Arc<RenderImage> {
    let mut cache = CACHE.lock().unwrap();
    if let Some(img) = cache.get(&key) {
        return img.clone();
    }
    let mut pixels =
        image::imageops::crop_imm(&*ATLAS, key.column * SIDE, key.id as u32 * SIDE, SIDE, SIDE)
            .to_image();
    // Reuse the two resting poses. A session's swing can take the
    // front tile past zero and a rear tile beyond its usual -5 degrees.
    if key.angle != 0 {
        let (sin, cos) = (-(key.angle as f32)).to_radians().sin_cos();
        let mid = (SIDE - 1) as f32 * 0.5;
        pixels = image::RgbaImage::from_fn(SIDE, SIDE, |x, y| {
            let (x, y) = (x as f32 - mid, y as f32 - mid);
            image::imageops::interpolate_bilinear(
                &pixels,
                mid + x * cos - y * sin,
                mid + x * sin + y * cos,
            )
            .unwrap_or(image::Rgba([0; 4]))
        });
    }
    if (key.side < SIDE || key.shift != 0) && key.tint.is_none() {
        pixels = crate::icon_pixels::scaled_tile(&pixels, key.side, key.shift as f32 / 16.);
    } else {
        for p in pixels.pixels_mut() {
            // GPUI RenderImage stores BGRA.
            if let Some(ink) = key.tint {
                p.0[0] = ink as u8;
                p.0[1] = (ink >> 8) as u8;
                p.0[2] = (ink >> 16) as u8;
            } else {
                p.0.swap(0, 2);
            }
        }
    }
    if let Some(mark) = key.cut {
        mark.cut(&mut pixels);
    }
    let image = Arc::new(RenderImage::new([image::Frame::new(pixels)]));
    if cache.len() >= 1024 {
        cache.clear();
    }
    cache.insert(key, image.clone());
    image
}
pub(crate) fn header(id: usize, ink: Hsla) -> gpui::Img {
    gpui::img(sprite(Key {
        id,
        side: SIDE,
        shift: 0,
        column: 4,
        angle: 0,
        tint: Some(crate::theme::hex(ink)),
        cut: None,
    }))
}
pub(crate) fn tile(id: usize, dark: bool, tilt: bool, colored: bool) -> gpui::Img {
    gpui::img(sprite(tile_key(id, dark, if tilt { -5 } else { 0 }, SIDE))).grayscale(!colored)
}

fn tile_key(id: usize, dark: bool, angle: i32, side: u32) -> Key {
    Key {
        side,
        shift: 0,
        id,
        column: 2 * dark as u32 + u32::from(angle == -5),
        angle: if angle == -5 { 0 } else { angle },
        tint: None,
        cut: None,
    }
}

// A tab tile is often just 20 pixels wide. A single bilinear sample from
// the 60px atlas can miss the bezel entirely at this scale.
pub(crate) fn rotated_tile(
    id: usize,
    dark: bool,
    angle: i32,
    colored: bool,
    offset: f32,
) -> impl gpui::IntoElement {
    masked_tile(id, dark, angle, colored, offset, None)
}

pub(crate) fn masked_tile(
    id: usize,
    dark: bool,
    angle: i32,
    colored: bool,
    offset: f32,
    cut: Option<Mark>,
) -> impl gpui::IntoElement {
    use gpui::Styled;
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, window, _| {
            let side = (f32::from(bounds.size.width) * window.scale_factor()).round() as u32;
            if side > 0 {
                let mut key = tile_key(id, dark, angle, side.min(SIDE));
                key.cut = cut;
                key.shift = (offset * window.scale_factor() * 16.).round() as i16;
                let tile = sprite(key);
                let _ = window.paint_image(bounds, Default::default(), tile, 0, !colored);
            }
        },
    )
    .size_full()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn tab_tile_cache_separates_dpi_and_tilt() {
        let id = program("pwsh");
        let tile = |side, angle| sprite(tile_key(id, false, angle, side));
        let normal = tile(20, 0);
        assert!(Arc::ptr_eq(&normal, &tile(20, 0)));
        assert!(!Arc::ptr_eq(&normal, &tile(24, 0)));
        assert!(!Arc::ptr_eq(&normal, &tile(20, -5)));
        assert!(!Arc::ptr_eq(&normal, &tile(20, -2)));
        assert!(!Arc::ptr_eq(&normal, &tile(20, 3)));
        assert!(!Arc::ptr_eq(&tile(20, -5), &tile(20, -8)));
        for dark in [false, true] {
            for angle in -8..=3 {
                let key = tile_key(id, dark, angle, 20);
                assert_eq!(key.angle - 5 * (key.column % 2) as i32, angle);
                assert_eq!(key.column / 2, dark as u32);
            }
        }
    }
    #[test]
    fn settings_logos_follow_the_shared_agent_catalog() {
        let ids = agent_logos().iter().map(|&id| INDEX.glyphs[id].id.as_str()).collect::<Vec<_>>();
        assert_eq!(ids, ["claude", "codex", "trae", "antigravity", "cursor"]);
        let shared = include_str!("../../../Sources/FugueSettingsUI/SettingsAgentLogos.swift");
        assert!(shared.contains(&format!("let ids = {ids:?}")));
    }

    #[test]
    fn catalog_aliases_and_header_art() {
        for (name, id) in [
            (r"C:\bin\CODEX.EXE", "codex"),
            ("Claude-Code", "claude"),
            ("agy", "antigravity"),
            ("traex", "trae"),
            ("python3.12", "python"),
            ("pwsh", "terminal"),
            ("not-a-known-program", "terminal"),
        ] {
            assert_eq!(INDEX.glyphs[program(name)].id, id);
        }
        for i in 0..INDEX.glyphs.len() as u32 {
            let mask = image::imageops::crop_imm(&*ATLAS, 4 * SIDE, i * SIDE, SIDE, SIDE);
            assert!(
                mask.to_image().pixels().filter(|p| p.0[3] > 10).count() > 4,
                "blank glyph {}",
                INDEX.glyphs[i as usize].id
            );
        }
    }
}

/// Shared by the command list and the Agents rail (SettingsCommandMark.swift).
pub(crate) fn command_tile(
    id: usize, dark: bool, name: &str, side: f32, ink: Hsla, paper: Hsla,
) -> gpui::Div {
    use gpui::{div, px, prelude::*};
    let mark = Mark::plain(side);
    div().relative().size(px(side)).flex_shrink_0()
        .child(masked_tile(id, dark, 0, true, 0., Some(mark)))
        .child(mark.draw(command_letter(name), side, ink, paper))
}
