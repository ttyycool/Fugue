//! Template icons for the workspace chrome, independent of the UI font.
use gpui::{canvas, px, Hsla, IntoElement, RenderImage, Rgba, Styled};
use std::collections::HashMap;
use std::sync::{Arc, LazyLock, Mutex};

// Appearance.swift converts sRGB foreground to Display P3 and then uses the
// resulting components as sRGB. Keep the alpha separate from the transfer curve.
pub(crate) fn ink(color: Hsla) -> Hsla {
    fn decode(x: f32) -> f32 {
        if x <= 0.04045 {
            x / 12.92
        } else {
            ((x + 0.055) / 1.055).powf(2.4)
        }
    }
    fn encode(x: f32) -> f32 {
        if x <= 0.0031308 {
            12.92 * x
        } else {
            1.055 * x.powf(1. / 2.4) - 0.055
        }
    }
    let c: Rgba = color.into();
    let (r, g, b) = (decode(c.r), decode(c.g), decode(c.b));
    Rgba {
        r: encode(0.822462 * r + 0.177538 * g),
        g: encode(0.033194 * r + 0.966806 * g),
        b: encode(0.017083 * r + 0.072397 * g + 0.91052 * b),
        a: c.a,
    }
    .into()
}

// Draw in an 18pt optical box, independent of the 26/30/32pt hit area.
// At 100% DPI the counters of the command and eye symbols are only two
// pixels across. Sample coverage before tinting so intersections never
// receive the foreground opacity twice.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
struct Template {
    kind: &'static str,
    top: bool,
    side: u32,
}

impl Template {
    fn geometry(self) -> (&'static str, f32, f32) {
        // The side strip positions activity and command on half points.
        let shift = if self.top { 0. } else { -0.5 };
        match self.kind {
            "◉" => (
                r#"<path fill-rule="evenodd" d="
                M -8.65 0 C -8.65 -1.05 -5.08 -5.45 0 -5.45
                S 8.65 -1.05 8.65 0 5.08 5.45 0 5.45 -8.65 1.05 -8.65 0 Z
                M -7.05 0 C -5.94 -1.78 -3.16 -4.12 0 -4.12
                S 5.94 -1.78 7.05 0 C 5.94 1.78 3.16 4.12 0 4.12
                S -5.94 1.78 -7.05 0 Z"/>
                <circle r="2.22" fill="none" stroke="black" stroke-width="2.28"/>"#,
                0.24 + shift,
                0.,
            ),
            "⌘" => (
                r#"<path fill="none" stroke="black" stroke-width="1.21" d="
                M -3.68 -1.87 H 3.68 A 1.81 1.81 0 1 0 1.87 -3.68
                V 3.68 A 1.81 1.81 0 1 0 3.68 1.87
                H -3.68 A 1.81 1.81 0 1 0 -1.87 3.68
                V -3.68 A 1.81 1.81 0 1 0 -3.68 -1.87 Z"/>"#,
                0.05 + shift,
                0.46,
            ),
            "+" => (
                r#"<path d="M -4.77 0 H 4.77 M 0 -4.77 V 4.77"
                      stroke="black" stroke-linecap="round" stroke-width="1.36"/>"#,
                -0.16,
                0.16,
            ),
            "◧" | "◨" => (
                r#"<g fill="none" stroke="black">
                <rect x="-6.86" y="-5.22" width="13.72" height="10.44" rx="2.07" stroke-width="1.28"/>
                <path stroke-width="1.18" d="M -2.18 -5.22 V 5.22"/>
                <path stroke-linecap="round" stroke-width=".91" d="M -5.16 -2.68 h 1.22 M -5.16 -.96 h 1.22 M -5.16 .76 h 1.22"/>
                </g>"#,
                -0.48,
                0.,
            ),
            "tabs-above" => (
                r#"<rect x="-7" y="-5.5" width="14" height="11" rx="1.35" fill="none" stroke="black" stroke-width="1.08"/>
                   <rect x="-5.5" y="-4" width="11" height="2.5" rx=".45"/>"#,
                0.5,
                -0.5,
            ),
            "tabs-left" | "tabs-right" => (
                r#"<g fill="none" stroke="black">
                  <rect x="-7" y="-5.5" width="14" height="11" rx="1.9" stroke-width="1.04"/>
                  <path d="M -2.25 -5.5 V 5.5" stroke-width="1.02"/>
                  <path d="M -5.8 -2.55 h 1.32 M -5.8 -1 h 1.32 M -5.8 .55 h 1.32" stroke-linecap="round" stroke-width=".87"/>
                </g>"#,
                0.,
                -0.5,
            ),
            "pane-grid" => (
                r#"<g fill="none" stroke="black" stroke-width="1.15">
                <rect x="-6.5" y="-6.5" width="5.1" height="5.1" rx="1.2"/>
                <rect x="1.4" y="-6.5" width="5.1" height="5.1" rx="1.2"/>
                <rect x="-6.5" y="1.4" width="5.1" height="5.1" rx="1.2"/>
                <rect x="1.4" y="1.4" width="5.1" height="5.1" rx="1.2"/>
                </g>"#,
                0.5,
                -0.5,
            ),
            "pane-compact" => (
                r#"<g stroke="black" fill="none" stroke-width="1.1">
                <rect x="-6.5" y="-6.5" width="13" height="13" rx="1.8"/>
                <path d="M 0 -6.5 V 6.5 M -6.5 0 H 6.5"/>
                </g>"#,
                0.,
                -0.5,
            ),
            "▤" => (
                r#"<g fill="none" stroke="black">
                <rect x="-6.08" y="-2.97" width="12.16" height="9.44" rx="1.52" stroke-width="1.06"/>
                <path d="M -4.80 -4.95 H 4.80 M -3.58 -6.68 H 3.58" stroke-width=".90" stroke-linecap="round"/>
                </g>"#,
                0.17,
                0.,
            ),
            // The filled filter and both badges have transparent counters.
            // They also sit on tinted popovers and selected menu rows.
            "filter" => (
                r#"<g fill="none" stroke="black" stroke-width="1.08" stroke-linecap="round">
                <circle r="6.94"/>
                <path d="M-3.9 -1.98H3.9 M-2.72 .5H2.72 M-1.62 2.98H1.62"/>
                </g>"#,
                0.,
                0.,
            ),
            "clear-filter" => (
                r#"<path fill-rule="evenodd" d="M-6 0a6 6 0 1 0 12 0a6 6 0 1 0 -12 0
                M-.85 0l-1.7 -1.7a.6 .6 0 0 1 .85 -.85L0 -.85l1.7 -1.7a.6 .6 0 0 1 .85 .85L.85 0l1.7 1.7a.6 .6 0 0 1 -.85 .85L0 .85l-1.7 1.7a.6 .6 0 0 1 -.85 -.85Z"/>"#,
                0.,
                0.,
            ),
            "filter-filled" => (
                r#"<path fill-rule="evenodd" d="M-7.5 0a7.5 7.5 0 1 0 15 0a7.5 7.5 0 1 0 -15 0
                M-3.9 -2.55h7.8a.56 .56 0 0 1 0 1.12h-7.8a.56 .56 0 0 1 0 -1.12
                M-2.72 -.06h5.44a.56 .56 0 0 1 0 1.12h-5.44a.56 .56 0 0 1 0 -1.12
                M-1.62 2.43h3.24a.56 .56 0 0 1 0 1.12h-3.24a.56 .56 0 0 1 0 -1.12"/>"#,
                0.,
                0.,
            ),
            "session-plus" => (
                r#"<g fill="none" stroke="black" stroke-linecap="round">
                <path stroke-width=".96" d="M-3.1 -7.04H3.48 M-4.58 -5.18H4.96"/>
                <path stroke-width="1.22" d="M-5.85 -.1V-1.56Q-5.85 -3.27 -4.14 -3.27H4.47Q6.18 -3.27 6.18 -1.56V4.46Q6.18 6.17 4.47 6.17H-1.68"/>
                </g>
                <path fill-rule="evenodd" d="M-9 4.4a3.34 3.34 0 1 0 6.68 0a3.34 3.34 0 1 0 -6.68 0
                M-6.16 2.9a.5 .5 0 0 1 1 0v1h1a.5 .5 0 0 1 0 1h-1v1a.5 .5 0 0 1 -1 0v-1h-1a.5 .5 0 0 1 0 -1h1Z"/>"#,
                0.,
                0.,
            ),
            // FugueCustomSymbols.makeGlobeBadgePlusImage, in thousandths of
            // the 14 × 1.18pt SwiftUI frame. AppKit's Y axis points up, SVG's points down.
            "globe-plus" => (
                r#"<g transform="translate(-8.26 -8.26) scale(.01652)">
                <defs>
                <clipPath id="grid"><circle cx="535" cy="455" r="365"/></clipPath>
                <mask id="badge"><rect width="1000" height="1000" fill="white"/>
                <circle cx="285" cy="725" r="258"/></mask>
                <mask id="plus"><rect width="1000" height="1000" fill="white"/>
                <path d="M183 725H387 M285 623V827" stroke="black" stroke-linecap="round" stroke-width="56"/></mask>
                </defs>
                <g fill="none" stroke="black" stroke-width="56" mask="url(#badge)">
                <circle cx="535" cy="455" r="365"/>
                <g clip-path="url(#grid)">
                <ellipse cx="535" cy="455" rx="182.5" ry="365"/>
                <path d="M170 455H900 M535 90V820 M192 236Q535 347 878 236 M192 674Q535 563 878 674"/>
                </g></g>
                <circle cx="285" cy="725" r="204" mask="url(#plus)"/>
                </g>"#,
                0.,
                0.,
            ),
            // PaneHeader's 18 pt templates share the same 22 pt button. Keep the
            // optical offsets in the mask so the hit area never follows the ink.
            "split-columns" => (
                r#"<g fill="none" stroke="black" stroke-width="1.02" stroke-linecap="round" stroke-linejoin="round">
                <rect x="-5.74" y="-4.42" width="11.48" height="8.84" rx="1.23"/>
                <path d="M0 -4.42V4.42"/></g>"#,
                -0.14,
                -0.52,
            ),
            "split-rows" => (
                r#"<g fill="none" stroke="black" stroke-width="1.02" stroke-linecap="round" stroke-linejoin="round">
                <rect x="-5.74" y="-4.42" width="11.48" height="8.84" rx="1.23"/>
                <path d="M-5.74 0H5.74"/></g>"#,
                -0.14,
                -0.52,
            ),
            "minimize-pane" => (
                r#"<g fill="none" stroke="black" stroke-width="1.02" stroke-linecap="round" stroke-linejoin="round">
                <rect x="-5.74" y="-4.42" width="11.48" height="8.84" rx="1.23"/>
                <path d="M-5.74 -2.62H5.74" stroke-width=".86"/>
                <rect x="-3.74" y="1.46" width="7.48" height="1.56" rx=".48" fill="black" stroke="none"/></g>"#,
                -0.14,
                -0.52,
            ),
            "float-pane" => (
                r#"<g fill="none" stroke="black" stroke-width="1.02" stroke-linecap="round" stroke-linejoin="round">
                <path d="M-3.24 2.22H-4.78Q-6.3 2.22 -6.3 .7V-3.76Q-6.3 -5.22 -4.78 -5.22H1.90Q3.4 -5.22 3.4 -3.76V-2.60"/>
                <rect x="-3.24" y="-2.60" width="9.48" height="7.6" rx="1.36"/></g>"#,
                -0.28,
                -0.5,
            ),
            "zoom-pane" => (
                r#"<g fill="none" stroke="black" stroke-width="1.1" stroke-linecap="round" stroke-linejoin="round">
                <path d="M-.87 -.87L-4.52 -4.52M-4.52 -1.04V-4.52H-1.04 M.87 .87L4.52 4.52M4.52 1.04V4.52H1.04"/></g>"#,
                -0.33,
                -0.68,
            ),
            "restore-pane" => (
                r#"<g fill="none" stroke="black" stroke-width="1.1" stroke-linecap="round" stroke-linejoin="round">
                <path d="M-4.50 -4.50L-.92 -.92M-4.38 -.92H-.92V-4.38 M4.50 4.50L.92 .92M4.38 .92H.92V4.38"/></g>"#,
                -0.18,
                -0.83,
            ),
            "close-pane" => (
                r#"<g fill="none" stroke="black" stroke-width="1.16" stroke-linecap="round" stroke-linejoin="round">
                <path d="M-3.91 -3.91L3.91 3.91M-3.91 3.91L3.91 -3.91"/></g>"#,
                -0.12,
                -0.88,
            ),
            // SettingsWindowChrome uses a pair of 34 pt segments. The ink
            // is inset toward the divider and has round joins and end caps.
            "settings-back" | "settings-forward" => (
                r#"<path d="M3.15 -6.23L-3.15 0L3.15 6.23" fill="none" stroke="black"
                stroke-width="1.67" stroke-linejoin="round" stroke-linecap="round"/>"#,
                if self.kind == "settings-back" {
                    0.55
                } else {
                    -0.45
                },
                -0.08,
            ),
            "settings-picker" => (
                r#"<path d="M-2.88 -1.65L0 -4.57L2.88 -1.65M-2.88 1.65L0 4.57L2.88 1.65"
                fill="none" stroke="black" stroke-width="1.40" stroke-linejoin="round" stroke-linecap="round"/>"#,
                0.16,
                0.,
            ),
            // Draw into a 10 pt square inside each half of the stepper.
            "step-up" => (
                r#"<path d="M-5.4 2.7L0 -2.7L5.4 2.7" fill="none" stroke="black"
                stroke-width="2.61" stroke-linejoin="round" stroke-linecap="round"/>"#,
                -1.25,
                0.35,
            ),
            "step-down" => (
                r#"<path d="M-5.4 -2.7L0 2.7L5.4 -2.7" fill="none" stroke="black"
                stroke-width="2.61" stroke-linejoin="round" stroke-linecap="round"/>"#,
                -1.25,
                0.50,
            ),
            "settings-disclosure" => (
                r#"<path d="M-3.4 -6.8L3.4 0L-3.4 6.8" fill="none" stroke="black"
                stroke-width="2.31" stroke-linejoin="round" stroke-linecap="round"/>"#,
                3.10,
                -0.36,
            ),
            // AppKit's unbordered search controls have a 22 pt hit area and
            // fine strokes. Their optical center falls between device pixels.
            "find-previous" => (
                r#"<path d="M-5 2.5L0 -2.5L5 2.5" fill="none" stroke="black"
                stroke-width="1.13" stroke-linecap="round" stroke-linejoin="round"/>"#,
                -0.5,
                0.4,
            ),
            "find-next" => (
                r#"<path d="M-5 -2.5L0 2.5L5 -2.5" fill="none" stroke="black"
                stroke-width="1.13" stroke-linecap="round" stroke-linejoin="round"/>"#,
                -0.5,
                0.35,
            ),
            "find-done" => (
                r#"<path d="M-4.61 -4.61L4.61 4.61 M-4.61 4.61L4.61 -4.61"
                fill="none" stroke="black" stroke-width="1.14" stroke-linecap="round"/>"#,
                -0.48,
                0.4,
            ),
            "switcher-search" => (
                r#"<g fill="none" stroke="black"><circle cx="-1.38" cy="-1" r="4.36" stroke-width="1.38"/>
                <path d="M1.7 2.08L5.13 5.51" stroke-width="1.78" stroke-linecap="round"/></g>"#,
                1.,
                0.,
            ),
            // The session popover uses a 12 pt stack in a 14 pt slot.
            // Keep the small badge optically aligned with the text baseline.
            "switcher-new" => (
                r#"<g fill="none" stroke="black" stroke-linecap="round">
                <path stroke-width=".88" d="M-3.27 -6.69H3.18 M-4.55 -5.1H4.43"/>
                <path stroke-width=".96" d="M-5.72 -.39V-1.73Q-5.72 -3.36 -4.09 -3.36H3.94Q5.57 -3.36 5.57 -1.73V3.76Q5.57 5.39 3.94 5.39H-1.94"/>
                </g>
                <path fill-rule="evenodd" d="M-8.77 3.65a2.97 2.97 0 1 0 5.94 0a2.97 2.97 0 1 0 -5.94 0
                M-6.21 2.31a.41 .41 0 0 1 .82 0v.93h.93a.41 .41 0 0 1 0 .82h-.93v.93a.41 .41 0 0 1 -.82 0v-.93h-.93a.41 .41 0 0 1 0 -.82h.93Z"/>"#,
                0.,
                0.,
            ),
            "switcher-check" => (
                r#"<path d="M-5.91 0.79L-1.96 6.05L5.12 -5.28" fill="none" stroke="black"
                stroke-width="2.11" stroke-linejoin="round" stroke-linecap="round"/>"#,
                0.,
                0.,
            ),
            "deck-tab" => (
                r#"<g fill="none" stroke="black" stroke-width="1.35" stroke-linecap="round">
                <rect x="-6.6" y="-6.6" width="13.2" height="13.2" rx="2.6"/>
                <path d="M0 -3.35V3.35 M-3.35 0H3.35"/></g>"#,
                0., 0.,
            ),
            "deck-compose" => (
                r#"<g fill="none" stroke="black" stroke-width="1.3" stroke-linejoin="round" stroke-linecap="round">
                <path d="M.3 -5.4H-4.6Q-6.7 -5.4 -6.7 -3.3V4.6Q-6.7 6.7 -4.6 6.7H3.3Q5.4 6.7 5.4 4.6V-.4"/>
                <path d="M-2 2L-1.4 -.7L5.2 -7.3Q5.7 -7.8 6.3 -7.2L7.2 -6.3Q7.8 -5.7 7.3 -5.2L.7 1.4Z M4.1 -6.2L6.2 -4.1"/></g>"#,
                0., 0.,
            ),
            "deck-network" => (
                r#"<g fill="none" stroke="black" stroke-width="1.15">
                <circle r="7.1"/><ellipse rx="3.15" ry="7.1"/>
                <path d="M-7 0H7 M-5.75 -4Q0 -2.65 5.75 -4 M-5.75 4Q0 2.65 5.75 4"/></g>"#,
                0., 0.,
            ),
            "deck-sun" => (
                r#"<g fill="none" stroke="black" stroke-width="1.35" stroke-linecap="round">
                <circle r="3.8"/>
                <path d="M0 -7.7V-6 M0 6V7.7 M-7.7 0H-6 M6 0H7.7 M-5.45 -5.45L-4.25 -4.25 M4.25 4.25L5.45 5.45 M-5.45 5.45L-4.25 4.25 M4.25 -4.25L5.45 -5.45"/></g>"#,
                0., 0.,
            ),
            "deck-moon" => (
                r#"<path d="M-.8 -7A7.05 7.05 0 1 0 7 .8A6.4 6.4 0 0 1 -.8 -7Z" fill="none" stroke="black" stroke-width="1.35" stroke-linejoin="round"/>"#,
                0., 0.,
            ),
            "deck-no-results" => (
                r#"<g fill="none" stroke="black" stroke-linecap="round">
                <path d="M-1 -6.6A5.4 5.4 0 1 0 3.8 -1.8" stroke-width="1.25"/>
                <path d="M2.2 2.6L6.6 7" stroke-width="1.75"/></g>
                <path d="M3.9 -8Q4.4 -5 7.3 -4.6Q4.45 -4.1 3.9 -1.2Q3.4 -4.1 .5 -4.6Q3.4 -5.1 3.9 -8Z"/>"#,
                0., 0.,
            ),
            "palette-search" => (
                r#"<g fill="none" stroke="black"><circle cx="-2.44" cy="-0.96" r="4.46" stroke-width="1.15"/>
                <path d="M0.71 2.19L4.35 5.83" stroke-width="1.45" stroke-linecap="round"/></g>"#,
                0.,
                0.,
            ),
            // The 11 pt semibold chevron occupies a 9 pt layout slot.
            "palette-more" => (
                r#"<path d="M-3.12 -6.21L3.12 0L-3.12 6.21" fill="none" stroke="black"
                stroke-width="2.21" stroke-linejoin="round" stroke-linecap="round"/>"#,
                1.95,
                0.25,
            ),
            _ => unreachable!("unexpected toolbar icon"),
        }
    }

    fn coverage(self) -> Vec<u8> {
        let (geometry, dx, dy) = self.geometry();
        let mirror = if matches!(self.kind, "◨" | "tabs-right" | "settings-forward") {
            -1
        } else {
            1
        };
        let svg = format!(
            r#"<svg xmlns="http://www.w3.org/2000/svg" width="18" height="18">
            <g transform="translate({} {}) scale({mirror} 1)">{geometry}</g></svg>"#,
            9. + dx,
            9. + dy
        );
        let tree =
            resvg::usvg::Tree::from_str(&svg, &Default::default()).expect("toolbar geometry");
        let side = self.side * 4;
        let mut mask = resvg::tiny_skia::Pixmap::new(side, side).unwrap();
        let s = side as f32 / 18.;
        resvg::render(
            &tree,
            resvg::tiny_skia::Transform::from_scale(s, s),
            &mut mask.as_mut(),
        );
        let mut values = Vec::with_capacity((self.side * self.side) as usize);
        for y in 0..self.side {
            for x in 0..self.side {
                let mut sum = 0u32;
                for row in 0..4 {
                    let pos = ((y * 4 + row) * side + x * 4) as usize;
                    for pixel in &mask.pixels()[pos..pos + 4] {
                        sum += pixel.alpha() as u32;
                    }
                }
                values.push(((sum + 8) / 16) as u8);
            }
        }
        values
    }

    fn image(self, color: Hsla) -> Arc<RenderImage> {
        type Images = HashMap<(Template, [u8; 4]), Arc<RenderImage>>;
        static CACHE: LazyLock<Mutex<Images>> = LazyLock::new(Default::default);
        let c: Rgba = color.into();
        let bgra = [c.b, c.g, c.r, c.a].map(|v| (v * 255.).round() as u8);
        let mut cache = CACHE.lock().unwrap();
        if let Some(img) = cache.get(&(self, bgra)) {
            return img.clone();
        }
        let mask = self.coverage();
        let pixels = image::RgbaImage::from_fn(self.side, self.side, |x, y| {
            let mut pixel = bgra;
            let a = mask[(y * self.side + x) as usize];
            pixel[3] = ((a as u32 * bgra[3] as u32 + 127) / 255) as u8;
            image::Rgba(pixel)
        });
        let image = Arc::new(RenderImage::new([image::Frame::new(pixels)]));
        if cache.len() >= 256 {
            cache.clear();
        }
        cache.insert((self, bgra), image.clone());
        image
    }
}

fn paint(
    kind: &'static str,
    color: Hsla,
    top: bool,
    bounds: gpui::Bounds<gpui::Pixels>,
    window: &mut gpui::Window,
) {
    let side = (f32::from(bounds.size.width) * window.scale_factor())
        .round()
        .clamp(1., 144.) as u32;
    let image = Template { kind, top, side }.image(color);
    let _ = window.paint_image(bounds, Default::default(), image, 0, false);
}

pub(crate) fn glyph(kind: &'static str, color: Hsla, top: bool) -> impl IntoElement {
    sized_glyph(kind, color, top, 18.)
}

pub(crate) fn sized_glyph(
    kind: &'static str,
    color: Hsla,
    top: bool,
    side: f32,
) -> impl IntoElement {
    canvas(
        |_, _, _| (),
        move |bounds, _, window, _| paint(kind, color, top, bounds, window),
    )
    .size(px(side))
    .flex_shrink_0()
}

// Plain ChromeButton has no hover background. Tint the glyph using the
// button's full hit area, including when the capsule changes under the mouse.
pub(crate) fn plain_button(
    kind: &'static str,
    hit_size: f32,
    idle: Hsla,
    hover: Hsla,
    pressed: bool,
) -> impl IntoElement {
    canvas(
        move |bounds, w, _| {
            w.insert_hitbox(bounds.dilate(px((hit_size - 18.) / 2.)), Default::default())
        },
        move |bounds, hit, w, cx| {
            let over = hit.is_hovered(w);
            let active = over
                && w.is_window_active()
                && (!cfg!(windows) || w.is_window_hovered())
                && !cx.has_active_drag();
            let color = if active && pressed {
                hover.opacity(0.5)
            } else if active {
                hover
            } else {
                idle
            };
            paint(kind, color, true, bounds, w);
            w.on_mouse_event(move |_: &gpui::MouseMoveEvent, phase, w, _| {
                if phase.capture() && hit.is_hovered(w) != over {
                    w.refresh();
                }
            });
        },
    )
    .size(px(18.))
    .flex_shrink_0()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn find_arrows_point_in_opposite_directions_with_a_separate_close_cross() {
        for side in [18, 23, 27, 36, 54] {
            let sample = |kind, y: f32| {
                let at = |v: f32| (v * side as f32 / 18.).floor() as usize;
                Template {
                    kind,
                    top: true,
                    side,
                }
                .coverage()[at(y) * side as usize + at(8.5)]
            };
            assert!(sample("find-previous", 7.) > 60);
            assert_eq!(sample("find-previous", 11.8), 0);
            assert!(sample("find-next", 11.8) > 60);
            assert_eq!(sample("find-next", 7.), 0);
            assert!(sample("find-done", 9.4) > 130);
            assert_eq!(sample("find-done", 5.), 0);
        }
    }

    #[test]
    fn deck_action_symbols_are_distinct_across_scale_factors() {
        for side in [16, 20, 24, 32] {
            let mut masks = std::collections::HashSet::new();
            for kind in ["deck-tab", "deck-compose", "deck-network", "deck-sun", "deck-moon", "deck-no-results"] {
                let mask = Template { kind, top: false, side }.coverage();
                assert!(mask.iter().any(|&a| a > 120), "{kind}");
                assert!(mask.iter().any(|&a| a == 0), "{kind}");
                assert!(masks.insert(mask), "duplicate {kind}");
            }
        }
    }

    #[test]
    fn palette_and_switcher_icons_retain_their_open_spaces() {
        for side in [18, 23, 27, 36, 54] {
            let alpha = |kind| {
                Template {
                    kind,
                    top: true,
                    side,
                }
                .coverage()
            };
            let at = |x: f32, y: f32| {
                let p = |v: f32| (v * side as f32 / 18.).floor() as usize;
                p(y) * side as usize + p(x)
            };
            let stack = alpha("switcher-new");
            assert_eq!(stack[at(9., 9.)], 0);
            assert!(stack[at(1.8, 11.)] > 100);
            let glass = alpha("switcher-search");
            assert_eq!(glass[at(7.6, 8.)], 0);
            assert!(glass[at(14., 13.4)] > 90);
            let check = alpha("switcher-check");
            assert_eq!(check[at(7., 8.)], 0);
            assert!(check[at(7., 15.)] > 90);
            assert!(check[at(14., 4.)] > 90);
            let search = alpha("palette-search");
            assert_eq!(search[at(6.5, 8.)], 0);
            assert!(search[at(11.9, 13.3)] > 100);
            let arrow = alpha("palette-more");
            assert_eq!(arrow[at(6., 9.)], 0);
            assert!(arrow[at(14.07, 9.25)] > 140);
        }
    }

    #[test]
    fn settings_controls_keep_open_counters_and_reflect_each_direction() {
        for side in [18, 23, 27, 36, 54] {
            let coverage = |kind| {
                Template {
                    kind,
                    top: true,
                    side,
                }
                .coverage()
            };
            let back = coverage("settings-back");
            let forward = coverage("settings-forward");
            let picker = coverage("settings-picker");
            let at = |x: f32, y: f32| {
                let p = |v: f32| (v * side as f32 / 18.).floor() as usize;
                p(y) * side as usize + p(x)
            };
            for (mask, tip, end) in [(&back, 6.45, 12.7), (&forward, 11.7, 5.4)] {
                let area = mask.iter().map(|&v| v as f32).sum::<f32>() / 255.
                    * (18. / side as f32).powi(2);
                assert!((29. ..34.).contains(&area), "{side} {area}");
                assert!(mask[at(tip, 9.)] > 100 && mask[at(end, 9.)] == 0);
            }
            assert_eq!(picker[at(9., 9.)], 0);
            assert!(picker[at(9.4, 4.5)] > 90 && picker[at(9.4, 13.5)] > 90);
            let up = coverage("step-up");
            let down = coverage("step-down");
            assert!(up[at(7.75, 6.65)] > 160 && up[at(7.75, 12.2)] == 0);
            assert!(down[at(7.75, 12.2)] > 160 && down[at(7.75, 6.65)] == 0);
        }
    }

    #[test]
    fn pane_templates_preserve_ink_and_open_arrows_across_display_scales() {
        for side in [18, 23, 27, 36, 54] {
            for (kind, area) in [
                ("split-columns", 50.1),
                ("split-rows", 52.8),
                ("minimize-pane", 63.8),
                ("float-pane", 58.),
                ("zoom-pane", 28.),
                ("restore-pane", 28.),
                ("close-pane", 26.2),
            ] {
                let mask = Template {
                    kind,
                    top: true,
                    side,
                }
                .coverage();
                let ink = mask.iter().map(|&a| a as f32).sum::<f32>() / 255.
                    * (18. / side as f32).powi(2);
                assert!((ink - area).abs() < area * 0.11, "{kind} {side} {ink}");
                let at = |v: f32| (v * side as f32 / 18.).floor() as u32;
                let sample = |x, y| mask[(at(y) * side + at(x)) as usize];
                if matches!(kind, "zoom-pane" | "restore-pane") {
                    assert!(sample(8.72, 8.25) < 130, "{kind} {side}");
                }
                if kind == "minimize-pane" {
                    assert!(sample(9., 5.85) > 84 && sample(9., 10.70) > 155);
                    assert!(sample(9., 8.) < 40);
                }
            }
        }
    }

    #[test]
    fn footer_templates_keep_badges_and_transparent_counters_at_multiple_scales() {
        for side in [18, 23, 27, 32, 36, 54] {
            for kind in [
                "globe-plus",
                "session-plus",
                "filter",
                "filter-filled",
                "clear-filter",
            ] {
                let mask = Template {
                    kind,
                    top: true,
                    side,
                }
                .coverage();
                let sample = |x: f32, y: f32| {
                    let at = |v: f32| (v * side as f32 / 18.).floor() as u32;
                    mask[(at(y) * side + at(x)) as usize]
                };
                assert_eq!(sample(0.5, 0.5), 0);
                match kind {
                    "clear-filter" => assert!(sample(9., 9.) < 80 && sample(9., 13.) > 220),
                    "filter" => assert_eq!(sample(9.5, 13.9), 0),
                    "filter-filled" => assert!(sample(9.5, 13.9) > 235),
                    _ => {
                        let (x, y) = if kind == "globe-plus" {
                            (5.45, 12.72)
                        } else {
                            (3.34, 13.4)
                        };
                        let rim = sample(x + 1.55, y - 1.55);
                        assert!(
                            rim > 180 && sample(x, y) < 110,
                            "{kind} at {side}px: {rim}, {}",
                            sample(x, y)
                        );
                    }
                }
            }
        }
    }

    #[test]
    fn settings_icons_retain_frame_and_mirror_the_sidebar() {
        for side in [18u32, 23, 27, 36, 45, 54] {
            let mask = |kind| {
                Template {
                    kind,
                    top: true,
                    side,
                }
                .coverage()
            };
            let left = mask("tabs-left");
            let right = mask("tabs-right");
            let error: u32 = left
                .chunks(side as usize)
                .zip(right.chunks(side as usize))
                .map(|(l, r)| {
                    l.iter()
                        .zip(r.iter().rev())
                        .map(|(a, b)| a.abs_diff(*b) as u32)
                        .sum::<u32>()
                })
                .sum();
            assert!(error < side * side * 3, "mirror at {side} px: {error}");
            let area = |kind| {
                mask(kind).into_iter().map(|v| v as f32 / 255.).sum::<f32>()
                    * (18. / side as f32).powi(2)
            };
            for kind in [
                "tabs-above",
                "tabs-left",
                "tabs-right",
                "pane-grid",
                "pane-compact",
            ] {
                assert!(
                    (55.0..105.).contains(&area(kind)),
                    "{kind} at {side} px {}",
                    area(kind)
                );
            }
            let center = ((side / 2) * side + side / 2) as usize;
            assert_eq!(mask("pane-grid")[center], 0);
            assert!(mask("pane-compact")[center] > 120);
        }
    }

    #[test]
    fn symbols_retain_counter_space_and_coverage_at_fractional_dpi() {
        for kind in ["◉", "⌘", "+", "▤", "◧", "◨"] {
            for top in [true, false] {
                for side in [18, 23, 27, 36, 54] {
                    let mask = Template { kind, top, side }.coverage();
                    let center = mask[((side / 2) * side + side / 2) as usize];
                    assert_eq!(center > 100, kind == "+", "{kind}, size {side}");
                    let area = mask.iter().map(|&v| v as f32 / 255.).sum::<f32>()
                        * (18. / side as f32).powi(2);
                    let expected: f32 = match kind {
                        "◉" => 83.,
                        "⌘" => 67.,
                        "+" => 27.,
                        "▤" => 59.,
                        _ => 72.,
                    };
                    assert!(
                        (area / expected - 1.).abs() < 0.13,
                        "{kind} at {side}px covers {area}"
                    );
                }
            }
        }
    }

    #[test]
    fn template_cache_respects_alignment_and_tint() {
        let top = Template {
            kind: "◉",
            top: true,
            side: 18,
        };
        let sidebar = Template { top: false, ..top };
        let tint = gpui::rgb(0x8899aa).into();
        let a = top.image(tint);
        assert!(Arc::ptr_eq(&a, &top.image(tint)));
        assert!(!Arc::ptr_eq(&a, &sidebar.image(tint)));
        assert!(!Arc::ptr_eq(&a, &top.image(gpui::rgb(0x112233).into())));
    }

    #[test]
    fn chrome_ink_keeps_neutrals_and_converts_saturated_foregrounds() {
        for v in [0., 0.02, 0.5, 1.] {
            let color: Rgba = ink(Rgba {
                r: v,
                g: v,
                b: v,
                a: 0.72,
            }
            .into())
            .into();
            for c in [color.r, color.g, color.b] {
                assert!((c - v).abs() < 0.0001);
            }
            assert_eq!(color.a, 0.72);
        }
        let red: Rgba = ink(gpui::rgb(0xff0000).into()).into();
        assert!(
            (red.r - 0.9175).abs() < 0.001
                && (red.g - 0.2003).abs() < 0.001
                && (red.b - 0.1386).abs() < 0.001
        );
    }
}
