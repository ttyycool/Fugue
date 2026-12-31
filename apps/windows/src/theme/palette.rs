//! Match Ghostty generate256Color, used by tc_vt_theme_palette on macOS.
//! Interpolate in D65 CIELAB once per theme, never in the terminal paint loop.
use super::*;
type Lab = [f32; 3];

fn lab(hex: u32) -> Lab {
    let [r, g, b] = [16, 8, 0].map(|shift| {
        let v = ((hex >> shift) & 255u32) as f32 / 255.;
        if v > 0.04045 {
            ((v + 0.055) / 1.055).powf(2.4)
        } else {
            v / 12.92
        }
    });
    let [x, y, z] = [
        (0.4124564 * r + 0.3575761 * g + 0.1804375 * b) / 0.95047,
        0.2126729 * r + 0.7151522 * g + 0.072175 * b,
        (0.0193339 * r + 0.119192 * g + 0.9503041 * b) / 1.08883,
    ]
    .map(|v| {
        if v > 0.008856 {
            v.cbrt()
        } else {
            7.787 * v + 16. / 116.
        }
    });
    [116. * y - 16., 500. * (x - y), 200. * (y - z)]
}
fn color([l, a, b]: Lab) -> Hsla {
    let y = (l + 16.) / 116.;
    let [x, y, z] = [y + a / 500., y, y - b / 200.].map(|v| {
        if v * v * v > 0.008856 {
            v * v * v
        } else {
            (v - 16. / 116.) / 7.787
        }
    });
    let (x, z) = (x * 0.95047, z * 1.08883);
    let [r, g, b] = [
        3.2404542 * x - 1.5371385 * y - 0.4985314 * z,
        -0.969266 * x + 1.8760108 * y + 0.041556 * z,
        0.0556434 * x - 0.2040259 * y + 1.0572252 * z,
    ]
    .map(|v| {
        let n = if v > 0.0031308 {
            1.055 * v.powf(1. / 2.4) - 0.055
        } else {
            12.92 * v
        };
        (n.clamp(0., 1.) * 255.).round() as u32
    });
    rgb(r << 16 | g << 8 | b).into()
}
fn blend(a: Lab, b: Lab, t: f32) -> Lab {
    std::array::from_fn(|i| a[i] + (b[i] - a[i]) * t)
}
pub(super) fn build(t: &RawTheme) -> Option<[Hsla; 240]> {
    if t.palette_enabled == Some(false)
        || t.ansi.len() != 16
        || (!t.palette_generate && t.palette_base.is_none() && t.palette_overrides.is_empty())
    {
        return None;
    }
    let mut p: [Lab; 8] = std::array::from_fn(|i| lab(t.ansi[i]));
    p[0] = lab(*t.colors.get("background")?);
    p[7] = lab(*t.colors.get("foreground")?);
    if !t.palette_harmonious && p[7][0] < p[0][0] {
        p.swap(0, 7)
    }
    Some(std::array::from_fn(|i| {
        let idx = (i + 16) as u8;
        if let Some(v) = t
            .palette_overrides
            .get(&idx)
            .or_else(|| t.palette_base.as_ref()?.get(&idx))
        {
            return rgb(*v).into();
        }
        if !t.palette_generate {
            return FugueTheme::standard_color(idx);
        }
        if i >= 216 {
            return color(blend(p[0], p[7], (i - 215) as f32 / 25.));
        }
        let (r, g, b) = (
            (i / 36) as f32 / 5.,
            (i / 6 % 6) as f32 / 5.,
            (i % 6) as f32 / 5.,
        );
        let edge = |j: usize| blend(p[j], p[j + 1], r);
        color(blend(
            blend(edge(0), edge(2), g),
            blend(edge(4), edge(6), g),
            b,
        ))
    }))
}

#[test]
fn ghostty_reference_palette() {
    // All 240 entries, captured from ghostty_color_palette_generate at Fugue's pinned revision.
    let mut raw = FugueTheme::default_light().raw.clone();
    raw.colors.insert("background".into(), 0xf1eff5);
    raw.colors.insert("foreground".into(), 0x3e384e);
    raw.ansi[..8].copy_from_slice(&[
        0x252525, 0xef4323, 0x43af74, 0xd7b23a, 0x3160df, 0xb731cf, 0x12cede, 0xf6f6f6,
    ]);
    raw.palette_generate = true;
    raw.palette_overrides.clear();
    raw.palette_base = None;
    for (flag, expected) in [
        (true, 15568979433571517356u64),
        (false, 4083908465306160495),
    ] {
        raw.palette_harmonious = flag;
        let mut theme = FugueTheme::from(raw.clone());
        let mut hash = 0u64;
        for i in 16..=255 {
            let c = theme.ansi_256(i).to_rgb();
            for v in [c.r, c.g, c.b] {
                hash = hash
                    .wrapping_mul(31)
                    .wrapping_add((v * 255.).round() as u64)
            }
        }
        assert_eq!(hash, expected);
        theme.extended = false;
        assert_eq!(theme.ansi_256(16), rgb(0).into());
        assert_eq!(theme.ansi_256(231), rgb(0xffffff).into());
    }
}
