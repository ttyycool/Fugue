use super::*;
use std::time::Instant;

pub(super) struct Sheet {
    pub(super) impact: Impact,
    pub(super) cancel_selected: bool,
    action: Action,
    start: Instant,
    from: f32,
    progress: f32,
    closing: bool,
}

impl Sheet {
    pub(super) fn open(action: Action, impact: Impact) -> Self {
        Self {
            impact,
            cancel_selected: false,
            action,
            start: Instant::now(),
            from: 0.,
            progress: 0.,
            closing: false,
        }
    }
    pub(super) fn key(&mut self, key: &gpui::Keystroke, held: bool) -> Option<bool> {
        if self.closing || held {
            return None;
        }
        let mods = key.modifiers;
        if key.key == "escape" || (mods.control && key.key == "w") {
            return Some(false);
        }
        if mods.control || mods.alt || mods.platform {
            return None;
        }
        match key.key.as_str() {
            "tab" | "left" | "right" => self.cancel_selected = !self.cancel_selected,
            "enter" | "return" | "space" if !mods.shift => return Some(!self.cancel_selected),
            _ => {}
        }
        None
    }

    pub(super) fn dismiss(&mut self) {
        self.start = Instant::now();
        self.from = self.progress;
        self.closing = true;
    }
    fn advance(&mut self, motion: Motion, elapsed: f32) -> bool {
        let target = if self.closing { 0. } else { 1. };
        let t = if self.closing { elapsed * 1.6 } else { elapsed };
        let done = motion == Motion::Off || t >= 0.36 || self.from == target;
        self.progress = if done {
            target
        } else {
            self.from + (target - self.from) * motion.progress(t, true)
        };
        !done
    }
    pub(super) fn frame(&mut self, motion: Motion, w: &Window) -> Option<(Action, f32)> {
        if self.advance(motion, self.start.elapsed().as_secs_f32()) {
            w.request_animation_frame();
        } else if self.closing {
            return None;
        }
        Some((self.action, self.progress))
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(super) enum Indicator {
    Ready,
    Stopped,
    Unavailable,
    Working,
}
impl Indicator {
    pub(super) fn server(action: Option<Action>, running: bool, error: bool) -> Self {
        match action {
            Some(Action::Start | Action::Stop | Action::Restart | Action::Update) => Self::Working,
            _ if running => Self::Ready,
            _ if error => Self::Unavailable,
            _ => Self::Stopped,
        }
    }

    pub(super) fn icon(self, secondary: Hsla, phase: f32) -> impl IntoElement {
        gpui::canvas(
            |_, _, _| (),
            move |bounds, _, window, _| {
                let p = |x, y| bounds.origin + point(px(x), px(y));
                let ink: Hsla = match self {
                    Self::Ready => rgb(0x32b85c).into(),
                    Self::Stopped => secondary,
                    Self::Unavailable => rgb(0xe14942).into(),
                    Self::Working => rgb(0xeb991f).into(),
                };
                let mut base = gpui::PathBuilder::fill();
                if self == Self::Working {
                    let mut path = gpui::PathBuilder::stroke(px(1.65));
                    for offset in [0., std::f32::consts::PI] {
                        let pos = |angle: f32, r: f32| {
                            let (s, c) = (phase + angle + offset).sin_cos();
                            p(8.5 + r * c, 8.5 + r * s)
                        };
                        path.move_to(pos(0., 6.5));
                        for i in 1..=20 {
                            path.line_to(pos(i as f32 * 0.112, 6.5));
                        }
                        path.move_to(pos(1.97, 4.2));
                        path.line_to(pos(2.28, 6.5));
                        path.line_to(pos(1.97, 8.3));
                    }
                    if let Ok(glyph) = path.build() {
                        window.paint_path(glyph, ink);
                    }
                    return;
                }
                if self == Self::Unavailable {
                    base.move_to(p(7.5, 1.));
                    base.curve_to(p(9.5, 1.), p(8.5, -0.4));
                    base.line_to(p(16.8, 14.5));
                    base.curve_to(p(16., 16.), p(17.4, 16.));
                    base.line_to(p(1., 16.));
                    base.curve_to(p(0.2, 14.5), p(-0.4, 16.));
                } else {
                    base.move_to(p(17., 8.5));
                    for i in 1..32 {
                        let (s, c) = (std::f32::consts::TAU * i as f32 / 32.).sin_cos();
                        base.line_to(p(8.5 + 8.5 * c, 8.5 + 8.5 * s));
                    }
                }
                base.close();
                if let Ok(shape) = base.build() {
                    window.paint_path(shape, ink);
                }
                let mut glyph = gpui::PathBuilder::stroke(px(1.8));
                match self {
                    Self::Ready => {
                        glyph.move_to(p(4., 8.));
                        glyph.line_to(p(7.3, 11.3));
                        glyph.line_to(p(13., 5.4));
                    }
                    Self::Unavailable => {
                        glyph.move_to(p(8.5, 5.4));
                        glyph.line_to(p(8.5, 10.4));
                        glyph.move_to(p(8.5, 12.));
                        glyph.line_to(p(8.5, 13.7));
                    }
                    Self::Stopped => {
                        glyph = gpui::PathBuilder::fill();
                        glyph.move_to(p(5., 5.));
                        glyph.line_to(p(12., 5.));
                        glyph.line_to(p(12., 12.));
                        glyph.line_to(p(5., 12.));
                        glyph.close();
                    }
                    Self::Working => unreachable!(),
                }
                if let Ok(path) = glyph.build() {
                    window.paint_path(path, gpui::white());
                }
            },
        )
        .size(px(17.))
        .flex_shrink_0()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn warning(action: Action) -> Sheet {
        Sheet::open(action, Impact::read(&serde_json::json!({"block_count":1}), None))
    }

    #[test]
    fn cancelled_sheet_reverses_in_place_and_motion_off_finishes_immediately() {
        let mut sheet = warning(Action::Stop);
        assert!(sheet.advance(Motion::Snappy, 0.055));
        let before = sheet.progress;
        assert!(before > 0. && before < 1.);
        sheet.dismiss();
        assert!(sheet.advance(Motion::Snappy, 0.));
        assert_eq!(sheet.progress, before);
        assert!(sheet.advance(Motion::Snappy, 0.045));
        assert!(sheet.progress < before);
        assert!(!sheet.advance(Motion::Off, 0.05));
        assert_eq!(sheet.progress, 0.);
        let mut second = warning(Action::Restart);
        assert!(!second.advance(Motion::Off, 0.));
        assert_eq!(second.progress, 1.);
    }
    #[test]
    fn confirmation_keyboard_selection_resets_and_repeats_never_confirm() {
        let key = |name: &str| gpui::Keystroke::parse(name).unwrap();
        let mut sheet = warning(Action::Stop);
        assert_eq!(sheet.key(&key("enter"), true), None);
        assert_eq!(sheet.key(&key("ctrl-enter"), false), None);
        assert_eq!(sheet.key(&key("tab"), false), None);
        assert!(sheet.cancel_selected);
        assert_eq!(sheet.key(&key("enter"), false), Some(false));
        sheet.dismiss();
        assert_eq!(sheet.key(&key("enter"), false), None);
        let mut next = warning(Action::Restart);
        assert!(!next.cancel_selected);
        assert_eq!(next.key(&key("enter"), false), Some(true));
        assert_eq!(next.key(&key("left"), false), None);
        assert_eq!(next.key(&key("space"), false), Some(false));
        assert_eq!(next.key(&key("right"), false), None);
        assert_eq!(next.key(&key("escape"), false), Some(false));
        assert_eq!(next.key(&key("ctrl-w"), false), Some(false));
    }

    #[test]
    fn server_transition_replaces_stale_running_indicator() {
        for action in [Action::Update, Action::Restart, Action::Stop, Action::Start] {
            assert_eq!(
                Indicator::server(Some(action), true, false),
                Indicator::Working
            );
        }
        assert_eq!(Indicator::server(None, false, false), Indicator::Stopped);
        assert_eq!(Indicator::server(None, false, true), Indicator::Unavailable);
        assert_eq!(
            Indicator::server(Some(Action::Clear), true, false),
            Indicator::Ready
        );
    }
}
