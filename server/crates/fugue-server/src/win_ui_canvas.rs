//! Pure-Rust analytical-SDF anti-aliased 2D BGRA canvas for the Windows control panel.
//!
//! Renders crisp rounded cards, 1px borders, pill toggle switches, buttons, and status badges
//! into a top-down 32-bit BGRA buffer (compatible with Win32 `CreateDIBSection` + `BitBlt`).

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Color {
    pub r: u8,
    pub g: u8,
    pub b: u8,
    pub a: u8,
}

impl Color {
    pub const fn rgb(r: u8, g: u8, b: u8) -> Self {
        Self { r, g, b, a: 255 }
    }

    pub const fn rgba(r: u8, g: u8, b: u8, a: u8) -> Self {
        Self { r, g, b, a }
    }

    pub const fn hex(hex: u32) -> Self {
        Self {
            r: ((hex >> 16) & 0xFF) as u8,
            g: ((hex >> 8) & 0xFF) as u8,
            b: (hex & 0xFF) as u8,
            a: 255,
        }
    }

    pub const fn with_alpha(self, a: u8) -> Self {
        Self { a, ..self }
    }

    pub fn lerp(self, other: Self, t: f32) -> Self {
        let t = t.clamp(0.0, 1.0);
        let inv = 1.0 - t;
        Self {
            r: (self.r as f32 * inv + other.r as f32 * t).round() as u8,
            g: (self.g as f32 * inv + other.g as f32 * t).round() as u8,
            b: (self.b as f32 * inv + other.b as f32 * t).round() as u8,
            a: (self.a as f32 * inv + other.a as f32 * t).round() as u8,
        }
    }

    /// Win32 `COLORREF` (`0x00BBGGRR`).
    pub const fn colorref(self) -> u32 {
        (self.r as u32) | ((self.g as u32) << 8) | ((self.b as u32) << 16)
    }
}

/// Top-down 32-bit BGRA pixel surface.
pub struct Canvas<'a> {
    pub width: i32,
    pub height: i32,
    pub pixels: &'a mut [u8],
}

impl<'a> Canvas<'a> {
    pub fn new(width: i32, height: i32, pixels: &'a mut [u8]) -> Self {
        Self {
            width,
            height,
            pixels,
        }
    }

    pub fn clear(&mut self, color: Color) {
        let px = [color.b, color.g, color.r, 255u8];
        for chunk in self.pixels.chunks_exact_mut(4) {
            chunk.copy_from_slice(&px);
        }
    }

    #[inline]
    fn blend_pixel(&mut self, x: i32, y: i32, color: Color, coverage: f32) {
        if x < 0 || y < 0 || x >= self.width || y >= self.height {
            return;
        }
        let alpha = (color.a as f32 / 255.0) * coverage.clamp(0.0, 1.0);
        if alpha <= 0.001 {
            return;
        }
        let idx = ((y as usize) * (self.width as usize) + (x as usize)) * 4;
        if idx + 3 >= self.pixels.len() {
            return;
        }
        if alpha >= 0.999 {
            self.pixels[idx] = color.b;
            self.pixels[idx + 1] = color.g;
            self.pixels[idx + 2] = color.r;
            self.pixels[idx + 3] = 255;
            return;
        }
        let inv = 1.0 - alpha;
        self.pixels[idx] = (color.b as f32 * alpha + self.pixels[idx] as f32 * inv).round() as u8;
        self.pixels[idx + 1] =
            (color.g as f32 * alpha + self.pixels[idx + 1] as f32 * inv).round() as u8;
        self.pixels[idx + 2] =
            (color.r as f32 * alpha + self.pixels[idx + 2] as f32 * inv).round() as u8;
        self.pixels[idx + 3] = 255;
    }

    /// Signed distance to a rounded rectangle centered at `(cx, cy)` with half-extents `(hx, hy)`.
    #[inline]
    fn sd_rounded_box(px: f32, py: f32, cx: f32, cy: f32, hx: f32, hy: f32, radius: f32) -> f32 {
        let r = radius.min(hx).min(hy).max(0.0);
        let qx = (px - cx).abs() - (hx - r);
        let qy = (py - cy).abs() - (hy - r);
        let ox = qx.max(0.0);
        let oy = qy.max(0.0);
        (ox * ox + oy * oy).sqrt() + qx.max(qy).min(0.0) - r
    }

    /// Fill an anti-aliased rounded rectangle with optional 1px+ border.
    pub fn draw_rounded_rect(
        &mut self,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        radius: f32,
        fill: Color,
        border: Option<(Color, f32)>,
    ) {
        if w <= 0.0 || h <= 0.0 {
            return;
        }
        let cx = x + w * 0.5;
        let cy = y + h * 0.5;
        let hx = w * 0.5;
        let hy = h * 0.5;

        let x0 = (x.floor() as i32 - 1).max(0);
        let y0 = (y.floor() as i32 - 1).max(0);
        let x1 = ((x + w).ceil() as i32 + 1).min(self.width - 1);
        let y1 = ((y + h).ceil() as i32 + 1).min(self.height - 1);

        let (border_color, border_w) = border.unwrap_or((Color::rgba(0, 0, 0, 0), 0.0));
        let has_border = border_w > 0.0 && border_color.a > 0;

        for py in y0..=y1 {
            let fy = py as f32 + 0.5;
            for px in x0..=x1 {
                let fx = px as f32 + 0.5;
                let d = Self::sd_rounded_box(fx, fy, cx, cy, hx, hy, radius);
                let outer_cov = (0.5 - d).clamp(0.0, 1.0);
                if outer_cov <= 0.0 {
                    continue;
                }
                if !has_border {
                    self.blend_pixel(px, py, fill, outer_cov);
                } else {
                    let inner_cov = (0.5 - (d + border_w)).clamp(0.0, 1.0);
                    if inner_cov > 0.0 {
                        self.blend_pixel(px, py, fill, inner_cov);
                    }
                    let ring_cov = (outer_cov - inner_cov).clamp(0.0, 1.0);
                    if ring_cov > 0.0 {
                        self.blend_pixel(px, py, border_color, ring_cov);
                    }
                }
            }
        }
    }

    /// Subtle top-to-bottom accent glow bar (used on the Hero Card top edge).
    pub fn draw_horizontal_gradient_bar(
        &mut self,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        left: Color,
        mid: Color,
        right: Color,
    ) {
        let x0 = (x.floor() as i32).max(0);
        let y0 = (y.floor() as i32).max(0);
        let x1 = ((x + w).ceil() as i32).min(self.width - 1);
        let y1 = ((y + h).ceil() as i32).min(self.height - 1);
        if w <= 1.0 {
            return;
        }
        for py in y0..=y1 {
            for px in x0..=x1 {
                let t = ((px as f32 - x) / w).clamp(0.0, 1.0);
                let c = if t < 0.5 {
                    left.lerp(mid, t * 2.0)
                } else {
                    mid.lerp(right, (t - 0.5) * 2.0)
                };
                self.blend_pixel(px, py, c, 1.0);
            }
        }
    }

    /// Draw an anti-aliased filled circle (for status dots & toggle switch knobs).
    pub fn draw_circle(&mut self, cx: f32, cy: f32, radius: f32, color: Color) {
        let x0 = ((cx - radius).floor() as i32 - 1).max(0);
        let y0 = ((cy - radius).floor() as i32 - 1).max(0);
        let x1 = ((cx + radius).ceil() as i32 + 1).min(self.width - 1);
        let y1 = ((cy + radius).ceil() as i32 + 1).min(self.height - 1);
        for py in y0..=y1 {
            let dy = py as f32 + 0.5 - cy;
            for px in x0..=x1 {
                let dx = px as f32 + 0.5 - cx;
                let dist = (dx * dx + dy * dy).sqrt();
                let cov = (radius + 0.5 - dist).clamp(0.0, 1.0);
                if cov > 0.0 {
                    self.blend_pixel(px, py, color, cov);
                }
            }
        }
    }

    /// Draw a glowing status dot (soft outer halo + crisp core).
    pub fn draw_status_dot(&mut self, cx: f32, cy: f32, radius: f32, color: Color, glow: bool) {
        if glow {
            self.draw_circle(cx, cy, radius * 1.9, color.with_alpha(52));
        }
        self.draw_circle(cx, cy, radius, color);
    }

    /// Draw an animated modern iOS/Win11 pill toggle switch (`progress` in `0.0..=1.0`).
    pub fn draw_toggle_switch(
        &mut self,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        progress: f32,
        hovered: bool,
        active_color: Color,
    ) {
        let t = progress.clamp(0.0, 1.0);
        let off_track = if hovered {
            Color::hex(0x363F59)
        } else {
            Color::hex(0x2A3147)
        };
        let on_track = if hovered {
            active_color.lerp(Color::rgb(255, 255, 255), 0.12)
        } else {
            active_color
        };
        let track = off_track.lerp(on_track, t);
        let border = if t > 0.5 {
            track.lerp(Color::rgb(255, 255, 255), 0.14)
        } else {
            Color::hex(0x3E4866)
        };
        self.draw_rounded_rect(x, y, w, h, h * 0.5, track, Some((border, 1.0)));

        let pad = (h * 0.14).max(2.5);
        let knob_r = (h * 0.5 - pad).max(2.0);
        let left_cx = x + pad + knob_r;
        let right_cx = x + w - pad - knob_r;
        let knob_cx = left_cx + (right_cx - left_cx) * t;
        let knob_cy = y + h * 0.5;
        // Subtle drop shadow under knob
        self.draw_circle(knob_cx, knob_cy + 1.0, knob_r + 0.5, Color::rgba(0, 0, 0, 70));
        let knob_color = Color::hex(0xD8DFEE).lerp(Color::rgb(255, 255, 255), t);
        self.draw_circle(knob_cx, knob_cy, knob_r, knob_color);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn renders_rounded_card_and_toggle_switch_cleanly() {
        let mut buf = vec![0u8; 120 * 80 * 4];
        let mut canvas = Canvas::new(120, 80, &mut buf);
        canvas.clear(Color::hex(0x0D0F17));
        canvas.draw_rounded_rect(
            10.0,
            10.0,
            100.0,
            60.0,
            12.0,
            Color::hex(0x161A26),
            Some((Color::hex(0x262D42), 1.0)),
        );
        canvas.draw_toggle_switch(40.0, 28.0, 42.0, 24.0, 1.0, false, Color::hex(0x22D3A6));

        // Corner outside rounded rect stays background color (#0D0F17 -> BGR = 0x17, 0x0F, 0x0D)
        assert_eq!(&buf[0..4], &[0x17, 0x0F, 0x0D, 255]);
        // Center of toggle switch ON knob (approx x=70, y=40) should be pure white
        let idx = (40 * 120 + 70) * 4;
        assert!(buf[idx] > 240 && buf[idx + 1] > 240 && buf[idx + 2] > 240);
    }
}
