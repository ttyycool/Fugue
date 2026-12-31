//! The Mac app's program icons for the Web Shell page: which glyph a program shows, and its tile.
//!
//! The app picks a pane's icon with `ProgramIconCatalog` (apps/macos/Sources/Terminal/ProgramIcon.swift): the
//! program's normalised name looked up among the glyphs' aliases, else the terminal tile. The
//! catalog (`assets/program-icons.json`: aliases, each glyph's tile colours and glyph rect) and the
//! glyphs as the app paints them (`assets/program-icons.pack`) are written from the app by
//! WebShellServerAssetsTests; the artwork is the app's own (shared/resources/ProgramGlyphs, NOTICE.md
//! there). `/_assets/icon-<id>-<l|d>.png` is the tile drawn around the glyph as `drawTile` draws it,
//! as an SVG. The catalog's `names` are the names the app shows for the programs it renames
//! (`ProgramIconCatalog.displayName`: "Claude Code" for `claude`).

use base64::Engine;
use serde::Deserialize;
use std::collections::HashMap;
use std::sync::OnceLock;

static CATALOG_JSON: &str = include_str!("../assets/program-icons.json");
static PACK: &[u8] = include_bytes!("../assets/program-icons.pack");

#[derive(Deserialize)]
struct Tile {
    /// The face's colours, bottom, middle (at 55 %) and top.
    c: [String; 3],
    /// The glyph's rect on the 20-point tile: x, y (from the top), width, height.
    r: [f64; 4],
    /// The pane header's glyph size (14 × 14 pt at most, scaled proportionally down).
    #[serde(default)]
    h: Option<[f64; 2]>,
    /// Set when the header tints the glyph's luminance (`headerRendering` `luminance`).
    #[serde(default)]
    l: Option<u8>,
}

#[derive(Deserialize)]
struct CatalogFile {
    aliases: HashMap<String, String>,
    #[serde(default)]
    names: HashMap<String, String>,
    tiles: HashMap<String, Tile>,
}

struct Catalog {
    aliases: HashMap<String, String>,
    names: HashMap<String, String>,
    tiles: HashMap<String, Tile>,
    glyphs: HashMap<String, &'static [u8]>,
}

fn catalog() -> &'static Catalog {
    static CATALOG: OnceLock<Catalog> = OnceLock::new();
    CATALOG.get_or_init(|| {
        let file: CatalogFile = serde_json::from_str(CATALOG_JSON).unwrap_or(CatalogFile {
            aliases: HashMap::new(),
            names: HashMap::new(),
            tiles: HashMap::new(),
        });
        Catalog { aliases: file.aliases, names: file.names, tiles: file.tiles, glyphs: unpack(PACK) }
    })
}

/// `FGPI`, a little-endian u16 count, then per glyph its id (u16 length, UTF-8), offset and length
/// (u32 each, from the start), then the images.
fn unpack(data: &'static [u8]) -> HashMap<String, &'static [u8]> {
    let mut out = HashMap::new();
    if data.len() < 6 || &data[..4] != b"FGPI" {
        return out;
    }
    let u16_at = |i: usize| data.get(i..i + 2).map(|b| u16::from_le_bytes([b[0], b[1]]) as usize);
    let u32_at = |i: usize| data.get(i..i + 4).map(|b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]) as usize);
    let Some(count) = u16_at(4) else { return out };
    let mut at = 6;
    for _ in 0..count {
        let Some(len) = u16_at(at) else { break };
        at += 2;
        let Some(name) = data.get(at..at + len).and_then(|b| std::str::from_utf8(b).ok()) else { break };
        at += len;
        let (Some(offset), Some(size)) = (u32_at(at), u32_at(at + 4)) else { break };
        at += 8;
        if let Some(blob) = data.get(offset..offset + size) {
            out.insert(name.to_string(), blob);
        }
    }
    out
}

/// `CodingAgent.normalizedProgramName`: the first word's file name, lowercased, without a login
/// shell's `-`; `python3.12` is `python`.
fn normalized(program: &str) -> String {
    let name = fugue_agents::detect::normalized_program(program);
    let digits = name.strip_prefix("python").filter(|rest| !rest.is_empty());
    if digits.is_some_and(|rest| {
        rest.split('.').all(|part| !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit()))
    }) {
        return "python".into();
    }
    name
}

/// The program the app shows for a block whose server names its agent
/// (`TerminalPane.programName(forServerAgent:)`), Gemini and Grok included.
fn agent_program(agent: &str) -> Option<&'static str> {
    Some(match agent.trim().to_lowercase().as_str() {
        "claude" | "claude-code" | "claudecode" => "claude",
        "codex" | "openai-codex" => "codex",
        "traex" | "trae" | "trae-cli" | "trae-agent" => "traex",
        "agy" | "antigravity" => "agy",
        "cursor" | "cursor-agent" => "cursor-agent",
        "gemini" => "gemini",
        "grok" => "grok",
        _ => return None,
    })
}

/// The glyph the app shows for a pane running `program` (its server's agent first).
pub fn icon_for(program: &str, agent: Option<&str>) -> String {
    let name = agent.and_then(agent_program).map(str::to_string).unwrap_or_else(|| normalized(program));
    catalog().aliases.get(&name).cloned().unwrap_or_else(|| "terminal".into())
}

/// The name the app shows for a pane running `program` (`ProgramIconCatalog.displayName`): the
/// product name of a program it renames ("Claude Code" for `claude`, "Python" for `python3.12`),
/// otherwise `program` as given.
pub fn display_name(program: &str) -> String {
    catalog().names.get(&normalized(program)).cloned().unwrap_or_else(|| program.to_string())
}

/// Whether the app knows `program` (`ProgramIconCatalog.recognizes`): it has a glyph other than
/// the terminal tile, or a name of its own.
fn recognizes(program: &str) -> bool {
    let name = normalized(program);
    !name.is_empty() && (catalog().aliases.contains_key(&name) || catalog().names.contains_key(&name))
}

/// The program a pane shows (`ProgramIconCatalog.programName(process:command:executablePath:)`)
/// from the kernel's process name and `command`, argv[0]'s file name: a program started through
/// a link keeps the link's name only there. The process name wins when the app knows it;
/// otherwise a known command name does. Cursor's CLI (`node` launched as `agent` or
/// `cursor-agent`) is `cursor-agent`. A name neither knows, run from Claude Code's versioned
/// install (`…/claude/versions/2.1.325`), is `claude`; `executable_path` is read only then.
pub fn program_name(process: &str, command: &str, executable_path: impl FnOnce() -> Option<String>) -> String {
    if normalized(process) == "node" && matches!(normalized(command).as_str(), "cursor-agent" | "agent") {
        return "cursor-agent".into();
    }
    let name = if !command.is_empty() && command != process && !recognizes(process) && recognizes(command) {
        command
    } else {
        process
    };
    let key = normalized(name);
    if key.is_empty() || catalog().aliases.contains_key(&key) || catalog().names.contains_key(&key) {
        return name.to_string();
    }
    match executable_path() {
        Some(path) if installed_program_name(&path).is_some() => "claude".into(),
        _ => name.to_string(),
    }
}

/// `ProgramIconCatalog.installedProgramName`: `…/claude/versions/<version>` is `claude`.
fn installed_program_name(path: &str) -> Option<&'static str> {
    let lower = path.to_lowercase();
    let parts: Vec<&str> = lower.split('/').filter(|p| !p.is_empty()).collect();
    (parts.len() >= 3 && parts[parts.len() - 2] == "versions" && parts[parts.len() - 3] == "claude").then_some("claude")
}

/// The program the app takes an agent pane to run, from the agent its server names
/// (`TerminalPane.programName(forServerAgent:)`): `claude`, `codex`, `agy`, …
pub fn agent_program_name(agent: &str) -> Option<&'static str> {
    agent_program(agent)
}

/// The glyph of a launch option (`shell`, or an agent id such as `agy` or `cursor`), as the app's
/// launch list shows it (its command's glyph).
pub fn icon_for_launch(id: &str) -> String {
    if id == "shell" {
        return "terminal".into();
    }
    icon_for(id, Some(id))
}

/// A glyph id, or a program name, as the glyph to draw.
fn resolve(name: &str) -> &'static str {
    let c = catalog();
    if let Some((id, _)) = c.tiles.get_key_value(name) {
        return id;
    }
    c.aliases
        .get(&normalized(name))
        .and_then(|id| c.tiles.get_key_value(id.as_str()))
        .map(|(id, _)| id.as_str())
        .unwrap_or("terminal")
}

fn n(v: f64) -> String {
    let s = format!("{:.3}", v);
    let s = s.trim_end_matches('0').trim_end_matches('.');
    if s.is_empty() || s == "-" { "0".into() } else { s.to_string() }
}

fn hex_color(text: &str) -> String {
    let ok = text.len() == 7 && text.starts_with('#') && text[1..].bytes().all(|b| b.is_ascii_hexdigit());
    if ok { text.to_string() } else { "#808080".into() }
}

/// The pane header's glyph for `name` (`ProgramIconCatalog.headerImage`), as an SVG of 14 × 14 pt
/// for the page to use as a mask in the header's foreground colour, as the app tints its template
/// image: the glyph centred at its header size, its alpha, or (`luminance` glyphs) its alpha times
/// its perceptual luma, which keeps the glyph's inner shading.
pub fn header_svg(name: &str) -> String {
    let c = catalog();
    let id = resolve(name);
    let image = c.tiles.get(id).zip(c.glyphs.get(id)).map(|(t, blob)| {
        let [w, h] = t.h.unwrap_or([14.0, 14.0]);
        let kind = if blob.starts_with(b"RIFF") { "webp" } else { "png" };
        let filter = if t.l.is_some() { " filter='url(#l)'" } else { "" };
        format!(
            "<image x='{}' y='{}' width='{}' height='{}' preserveAspectRatio='xMidYMid meet'{filter} href='data:image/{kind};base64,{}'/>",
            n((14.0 - w) / 2.0),
            n((14.0 - h) / 2.0),
            n(w),
            n(h),
            base64::engine::general_purpose::STANDARD.encode(blob)
        )
    });
    format!(
        "<svg xmlns='http://www.w3.org/2000/svg' width='14' height='14' viewBox='0 0 14 14'><defs>\
<filter id='l' x='0' y='0' width='100%' height='100%' color-interpolation-filters='sRGB'>\
<feColorMatrix type='matrix' values='0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0.2126 0.7152 0.0722 0 0' result='y'/>\
<feComposite in='y' in2='SourceAlpha' operator='in'/></filter></defs>{}</svg>",
        image.unwrap_or_default()
    )
}

/// `ProgramIconCatalog.drawTile` on a 20-point tile, light or dark, around `name`'s glyph.
pub fn tile_svg(name: &str, dark: bool) -> String {
    let c = catalog();
    let id = resolve(name);
    let side = 20.0_f64;
    let s = side / 22.0;
    let (ox, oy, ow, oh) = (0.5 * s, 2.5 * s, side - 1.0 * s, side - 5.0 * s);
    let inset = if dark { 0.6 } else { 0.9 } * s;
    let (ix, iy, iw, ih) = (ox + inset, oy + inset, ow - 2.0 * inset, oh - 2.0 * inset);
    let (base, rim, shadow, face_line, shine) = if dark {
        ("#1a1e21", "rgba(0,0,0,.55)", ".35", ".2", ".1")
    } else {
        ("#fff", "#c7c8cb", ".14", ".75", ".2")
    };
    let colors = c
        .tiles
        .get(id)
        .map(|t| [hex_color(&t.c[0]), hex_color(&t.c[1]), hex_color(&t.c[2])])
        .unwrap_or_else(|| ["#282a2e".into(), "#3d4044".into(), "#83868a".into()]);
    let glyph = c.tiles.get(id).zip(c.glyphs.get(id)).map(|(t, blob)| {
        let kind = if blob.starts_with(b"RIFF") { "webp" } else { "png" };
        format!(
            "<image x='{}' y='{}' width='{}' height='{}' preserveAspectRatio='none' href='data:image/{kind};base64,{}'/>",
            n(t.r[0]),
            n(t.r[1]),
            n(t.r[2]),
            n(t.r[3]),
            base64::engine::general_purpose::STANDARD.encode(blob)
        )
    });
    let face = format!("x='{}' y='{}' width='{}' height='{}' rx='{}'", n(ix), n(iy), n(iw), n(ih), n(4.0 * s));
    format!(
        "<svg xmlns='http://www.w3.org/2000/svg' width='20' height='20' viewBox='0 0 20 20'><defs>\
<filter id='s' x='-20%' y='-20%' width='140%' height='140%'><feDropShadow dx='0' dy='{dy}' stdDeviation='{sd}' flood-color='#000' flood-opacity='{shadow}'/></filter>\
<linearGradient id='g' x1='0' y1='1' x2='0' y2='0'><stop offset='0' stop-color='{c0}'/><stop offset='.55' stop-color='{c1}'/><stop offset='1' stop-color='{c2}'/></linearGradient>\
<linearGradient id='h' x1='0' y1='0' x2='0' y2='1'><stop offset='0' stop-color='#fff' stop-opacity='{shine}'/><stop offset='1' stop-color='#fff' stop-opacity='0'/></linearGradient>\
<clipPath id='f'><rect {face}/></clipPath></defs>\
<rect x='{ox}' y='{oy}' width='{ow}' height='{oh}' rx='{orx}' fill='{base}' filter='url(#s)'/>\
<rect x='{ox}' y='{oy}' width='{ow}' height='{oh}' rx='{orx}' fill='none' stroke='{rim}' stroke-width='{rw}'/>\
<rect {face} fill='url(#g)'/><rect x='{ix}' y='{iy}' width='{iw}' height='{hh}' fill='url(#h)' clip-path='url(#f)'/>\
<rect {face} fill='none' stroke='#fff' stroke-opacity='{face_line}' stroke-width='{fw}'/>{glyph}</svg>",
        dy = n(0.4 * s),
        sd = n(0.4 * s),
        c0 = colors[0],
        c1 = colors[1],
        c2 = colors[2],
        ox = n(ox),
        oy = n(oy),
        ow = n(ow),
        oh = n(oh),
        orx = n(5.0 * s),
        rw = n(0.65 * s),
        ix = n(ix),
        iy = n(iy),
        iw = n(iw),
        hh = n(ih / 2.0),
        fw = n(0.6 * s),
        glyph = glyph.unwrap_or_default(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn programs_show_the_apps_glyphs() {
        assert_eq!(icon_for("codex", None), "codex");
        assert_eq!(icon_for("/usr/local/bin/claude", None), "claude");
        assert_eq!(icon_for("2.1.339", Some("claude")), "claude");
        assert_eq!(icon_for("node", Some("cursor")), "cursor");
        assert_eq!(icon_for("node", Some("gemini")), "gemini");
        assert_eq!(icon_for("agy", None), "antigravity");
        assert_eq!(icon_for("python3.12", None), "python");
        assert_eq!(icon_for("-zsh", None), "terminal");
        assert_eq!(icon_for("bash", None), "terminal");
        assert_eq!(icon_for("", None), "terminal");
        assert_eq!(icon_for_launch("shell"), "terminal");
        assert_eq!(icon_for_launch("agy"), "antigravity");
        assert_eq!(icon_for_launch("cursor"), "cursor");
        assert_eq!(icon_for_launch("traex"), "trae");
    }

    /// `ProgramIconCatalog.programName`: argv[0] names a program the kernel names by a file the
    /// app does not know.
    #[test]
    fn programs_started_through_a_link_are_named_as_the_app_names_them() {
        let none = || -> Option<String> { panic!("read only for an unknown name") };
        assert_eq!(program_name("2.1.339", "claude", none), "claude");
        assert_eq!(program_name("fgsleeper", "python3", none), "python3");
        // A program the app knows keeps its own name, whatever the link was called.
        assert_eq!(program_name("sleep", "python3", none), "sleep");
        assert_eq!(program_name("python3.12", "python3", none), "python3.12");
        assert_eq!(program_name("node", "agent", none), "cursor-agent");
        assert_eq!(program_name("node", "cursor-agent", none), "cursor-agent");
        assert_eq!(program_name("node", "npm", none), "node");
        // Neither known: the process name, or `claude` for Claude Code's versioned install.
        assert_eq!(program_name("2.1.325", "2.1.325", || Some("/Users/me/.local/share/claude/versions/2.1.325".into())), "claude");
        assert_eq!(program_name("fgsleeper", "fgsleeper", || Some("/tmp/fgsleeper".into())), "fgsleeper");
        assert_eq!(program_name("fgsleeper", "", || None), "fgsleeper");
    }

    /// The pane header's glyph: the program's own, centred at its header size; Python and Node
    /// (the app's luminance glyphs) through the luma filter.
    #[test]
    fn pane_headers_show_the_programs_glyph() {
        let codex = header_svg("codex");
        assert!(codex.starts_with("<svg") && codex.contains("viewBox='0 0 14 14'") && codex.contains("data:image/"), "{codex}");
        assert!(!codex.contains("filter='url(#l)'"));
        assert!(header_svg("python3.12").contains("filter='url(#l)'"));
        assert!(header_svg("node").contains("filter='url(#l)'"));
        // A shell, or a program the app does not know: the terminal glyph.
        assert_eq!(header_svg("zsh"), header_svg("terminal"));
        assert_eq!(header_svg("nope"), header_svg("terminal"));
        assert!(header_svg("terminal").contains("<image x='0' y='0' width='14' height='14'"));
    }

    #[test]
    fn programs_show_the_apps_names() {
        assert_eq!(display_name("claude"), "Claude Code");
        assert_eq!(display_name("/usr/local/bin/codex"), "Codex");
        assert_eq!(display_name("traex"), "TRAE");
        assert_eq!(display_name("agy"), "Antigravity");
        assert_eq!(display_name("cursor-agent"), "Cursor");
        assert_eq!(display_name("python3.12"), "Python");
        assert_eq!(display_name("java"), "Java");
        assert_eq!(display_name("brew"), "Homebrew");
        // What the app does not rename shows as it is.
        assert_eq!(display_name("sleep"), "sleep");
        assert_eq!(display_name("zsh"), "zsh");
        assert_eq!(agent_program_name("claude-code"), Some("claude"));
        assert_eq!(agent_program_name("nobody"), None);
    }

    #[test]
    fn every_glyph_has_its_tile_and_artwork() {
        let c = catalog();
        assert!(c.tiles.len() > 100, "{} tiles", c.tiles.len());
        for id in c.tiles.keys() {
            assert!(c.glyphs.contains_key(id), "{id} has no glyph");
        }
        for id in c.aliases.values() {
            assert!(c.tiles.contains_key(id), "alias to {id}, which has no tile");
        }
        let codex = tile_svg("codex", false);
        assert!(codex.starts_with("<svg") && codex.contains("data:image/webp;base64,") && codex.contains("#c7c8cb"));
        assert!(tile_svg("codex", true).contains("#1a1e21"));
        // Unknown names get the terminal tile, as in the app.
        assert_eq!(tile_svg("no-such-program", false), tile_svg("terminal", false));
        assert_eq!(tile_svg("agy", false), tile_svg("antigravity", false));
    }
}
