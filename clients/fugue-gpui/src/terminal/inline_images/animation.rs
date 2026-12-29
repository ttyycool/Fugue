//! The playhead belongs to the PTY, while each visible view only arms its
//! earliest redraw. A mirror never advances a frame twice for the same tick.
use super::*;
use image::{imageops, RgbaImage};
use std::time::{Duration, Instant};

pub(super) const MAX_FRAMES: usize = 512;
const MIN_INTERVAL: Duration = Duration::from_nanos(8_333_334);

#[derive(Default, Clone, Copy, PartialEq)]
enum Mode {
    #[default]
    Stopped,
    Loading,
    Running,
}

struct Frame {
    texture: Arc<RenderImage>,
    gap: Duration,
}

impl Frame {
    fn new(pixels: RgbaImage, gap: Duration) -> Self {
        Self {
            texture: Arc::new(RenderImage::new([image::Frame::new(pixels)])),
            gap,
        }
    }
}

pub(super) struct Frames {
    items: Vec<Frame>,
    mode: Mode,
    current: usize,
    shown: Option<Instant>,
    completed: u32,
    limit: u32,
}

impl Frames {
    pub(super) fn new(root: RgbaImage) -> Self {
        Self {
            items: vec![Frame::new(root, Duration::ZERO)],
            mode: Mode::Stopped,
            current: 0,
            shown: None,
            completed: 0,
            limit: 0,
        }
    }

    pub(super) fn restored(
        frames: Vec<(RgbaImage, u32)>,
        mode: u8,
        current: usize,
        completed: u32,
        limit: u32,
    ) -> Option<Self> {
        if current >= frames.len() || frames.len() > MAX_FRAMES {
            return None;
        }
        let mode = match mode {
            0 => Mode::Stopped,
            1 => Mode::Loading,
            2 => Mode::Running,
            _ => return None,
        };
        Some(Self {
            items: frames
                .into_iter()
                .map(|(pixels, gap)| Frame::new(pixels, Duration::from_millis(gap.into())))
                .collect(),
            mode,
            current,
            completed,
            limit,
            shown: None,
        })
    }

    fn index(&self, number: u32) -> Option<usize> {
        let i = number.checked_sub(1)? as usize;
        (i < self.items.len()).then_some(i)
    }

    pub(super) fn control(&mut self, cmd: &Command) {
        // Animation control reuses size keys. Rows select a gap to edit,
        // columns select the frame to display. Both are one-based.
        if let Some(index) = self.index(cmd.rows).filter(|_| cmd.z != 0) {
            self.items[index].gap = Duration::from_millis(cmd.z.max(0) as u64);
        }
        if let Some(index) = self.index(cmd.cols).filter(|&i| i != self.current) {
            self.current = index;
            self.shown = None;
        }
        if (1..=3).contains(&cmd.width) {
            if self.mode == Mode::Stopped {
                self.shown = None;
            }
            self.mode = match cmd.width {
                1 => Mode::Stopped,
                2 => Mode::Loading,
                _ => Mode::Running,
            };
            self.completed = 0;
        }
        if cmd.height != 0 {
            self.limit = cmd.height - 1;
        }
    }

    fn tick(&mut self, now: Instant) -> Option<Instant> {
        if self.mode == Mode::Stopped
            || self.items.len() < 2
            || (self.limit != 0 && self.completed >= self.limit)
            || self.items.iter().all(|f| f.gap.is_zero())
        {
            return None;
        }
        let start = *self.shown.get_or_insert(now);
        let next = start + self.items[self.current].gap;
        if now < next && now >= start {
            return Some(next);
        }
        // At most one displayed frame per tick. Slow redraws and restoring
        // a hidden pane must not produce a burst of expired callbacks.
        let mut index = self.current;
        for _ in 0..self.items.len() {
            index = (index + 1) % self.items.len();
            if index == 0 {
                if self.mode == Mode::Loading {
                    return None;
                }
                self.completed = self.completed.saturating_add(1);
                if self.limit != 0 && self.completed >= self.limit {
                    return None;
                }
            }
            let gap = self.items[index].gap;
            if !gap.is_zero() {
                self.current = index;
                self.shown = Some(now);
                return Some(now + gap);
            }
        }
        None
    }

    pub(super) fn display(&mut self, now: Instant) -> (Arc<RenderImage>, Option<Instant>) {
        let next = self.tick(now);
        (self.items[self.current].texture.clone(), next)
    }
}

impl Bitmap {
    fn canvas(&self, i: usize) -> Option<RgbaImage> {
        let data = self.frames.items.get(i)?.texture.as_bytes(0)?;
        RgbaImage::from_raw(self.width, self.height, data.to_vec())
    }

    pub(super) fn transmit_frame(&mut self, cmd: &Command, free: usize) {
        let edit = self.frames.index(cmd.rows);
        let len = self.width as usize * self.height as usize * 4;
        if edit.is_none() && (self.frames.items.len() >= MAX_FRAMES || free < len) {
            return;
        }
        let Some(pixels) = cmd.bitmap() else { return };
        if pixels.width() > self.width || pixels.height() > self.height {
            return;
        }
        // A partial update starts with the edited frame, a specified base,
        // or an RGBA background. Source and destination are both BGRA.
        let mut canvas = if let Some(i) = edit.or_else(|| self.frames.index(cmd.cols)) {
            let Some(canvas) = self.canvas(i) else { return };
            canvas
        } else if cmd.cols == 0 {
            let [r, g, b, a] = cmd.upper_y.to_be_bytes();
            RgbaImage::from_pixel(self.width, self.height, image::Rgba([b, g, r, a]))
        } else {
            return;
        };
        composite(&mut canvas, &pixels, cmd.x, cmd.y, cmd.upper_x == 1);
        let gap = Duration::from_millis(cmd.z.max(0) as u64);
        if let Some(i) = edit {
            let old = self.frames.items[i].gap;
            self.frames.items[i] = Frame::new(canvas, if cmd.z == 0 { old } else { gap });
        } else {
            let gap = if cmd.z == 0 {
                Duration::from_millis(40)
            } else {
                gap
            };
            self.frames.items.push(Frame::new(canvas, gap));
            self.bytes += len;
        }
    }

    pub(super) fn compose(&mut self, cmd: &Command) {
        let (Some(src), Some(dst)) = (self.frames.index(cmd.rows), self.frames.index(cmd.cols))
        else {
            return;
        };
        let w = if cmd.w == 0 { self.width } else { cmd.w };
        let h = if cmd.h == 0 { self.height } else { cmd.h };
        let (sx, sy, x, y) = (cmd.upper_x, cmd.upper_y, cmd.x, cmd.y);
        if w > self.width
            || h > self.height
            || x.max(sx) > self.width - w
            || y.max(sy) > self.height - h
            || (src == dst && sx.abs_diff(x) < w && sy.abs_diff(y) < h)
        {
            return;
        }
        let Some(source) = self.canvas(src) else {
            return;
        };
        let Some(mut canvas) = self.canvas(dst) else {
            return;
        };
        let rect = imageops::crop_imm(&source, sx, sy, w, h);
        composite(&mut canvas, &*rect, x, y, cmd.stay);
        let frame = &mut self.frames.items[dst];
        *frame = Frame::new(canvas, frame.gap);
    }

    // Return true when an uppercase deletion also removes the final still.
    pub(super) fn delete_frame(&mut self, number: u32, delete_still: bool) -> bool {
        let frames = &mut self.frames;
        if frames.items.len() == 1 {
            return delete_still;
        }
        let index = number.saturating_sub(1).min(frames.items.len() as u32 - 1) as usize;
        frames.items.remove(index);
        self.bytes -= self.width as usize * self.height as usize * 4;
        if index < frames.current {
            frames.current -= 1;
        } else if index == frames.current {
            frames.current = index.min(frames.items.len() - 1);
            frames.shown = None;
        }
        false
    }
}

fn composite(
    canvas: &mut RgbaImage,
    src: &impl image::GenericImageView<Pixel = image::Rgba<u8>>,
    x: u32,
    y: u32,
    overwrite: bool,
) {
    if x >= canvas.width() || y >= canvas.height() {
        return;
    }
    if overwrite {
        imageops::replace(canvas, src, x.into(), y.into());
    } else {
        imageops::overlay(canvas, src, x.into(), y.into());
    }
}

// A keyed GPUI entity lives only while its grid is painted. Dropping its
// task cancels the pending wake on tab switches, deletion and scroll-out.
#[derive(Default)]
struct Wake {
    deadline: Option<Instant>,
    task: Option<gpui::Task<()>>,
}

fn visible(window: &Window) -> bool {
    #[cfg(windows)]
    return crate::app_icon::native::hwnd(window)
        .is_some_and(crate::workspace_view::terminal_window_visible);
    #[cfg(not(windows))]
    {
        let _ = window;
        true
    }
}

pub(super) fn schedule(pane: Uuid, deadline: Instant, window: &mut Window, cx: &mut App) {
    if !visible(window) {
        return;
    }
    let key = SharedString::from(format!("terminal-image-clock-{pane}"));
    let wake = window.use_keyed_state(key, cx, |_, _| Wake::default());
    wake.update(cx, |wake, cx| {
        let deadline = deadline.max(Instant::now() + MIN_INTERVAL);
        if wake.deadline.is_some_and(|old| old <= deadline) {
            return;
        }
        wake.deadline = Some(deadline);
        wake.task = Some(cx.spawn_in(window, async move |state, cx| {
            cx.background_executor()
                .timer(deadline.saturating_duration_since(Instant::now()))
                .await;
            let _ = state.update_in(cx, |wake, window, cx| {
                if wake.deadline == Some(deadline) {
                    wake.deadline = None;
                    if visible(window) {
                        cx.notify();
                    }
                }
            });
        }));
    });
}
