//! Help for the Agents window. The element ID keeps the hover owner stable
//! across label changes, including live account usage and translated commands.
use super::*;
#[cfg(feature = "agents-ui")]
use std::hash::{DefaultHasher, Hash, Hasher};

fn split_label(label: &str) -> (&str, &str) {
    let label = label.trim();
    for (start, end) in [(" (", ')'), ("（", '）')] {
        let Some((title, key)) = label.strip_suffix(end).and_then(|s| s.rsplit_once(start)) else {
            continue;
        };
        if matches!(key, "Enter" | "Esc" | "Tab" | "Space" | "Shift+Enter")
            || (key.starts_with("Ctrl+") || key.starts_with("Alt+"))
                && !key.ends_with('+')
                && key.len() <= 22
                && !key.contains(char::is_whitespace)
        {
            return (title, key);
        }
    }
    (label, "")
}

#[cfg(feature = "agents-ui")]
pub(in crate::workspace_view) trait DeckHelp: Sized {
    fn deck_help(self, message: impl Into<SharedString>) -> Self;
    fn quota_help(self, message: String) -> Self;
}

type Control = gpui::Stateful<gpui::Div>;
#[cfg(feature = "agents-ui")]
impl DeckHelp for Control {
    fn deck_help(self, message: impl Into<SharedString>) -> Self {
        attach(self, message.into(), false)
    }

    fn quota_help(self, message: String) -> Self {
        attach(self, message.into(), true)
    }
}

#[cfg(feature = "agents-ui")]
fn attach(control: Control, message: SharedString, quota: bool) -> Control {
    if message.trim().is_empty() {
        return control;
    }
    let id = gpui::Element::id(&control);
    control.child(
        gpui::canvas(
            |bounds, w, _| w.insert_hitbox(bounds, Default::default()),
            move |bounds, hit, w, cx| {
                let over = hit.is_hovered(w);
                if over
                    && w.is_window_active()
                    && (!cfg!(windows) || w.is_window_hovered())
                    && !cx.has_active_drag()
                {
                    if let Some(root) = w.root::<deck::Agents>().flatten() {
                        let mut hasher = DefaultHasher::new();
                        id.hash(&mut hasher);
                        let id = hasher.finish();
                        let (title, shortcut) = if quota {
                            (message.as_ref(), "")
                        } else {
                            split_label(&message)
                        };
                        root.read(cx).tips.0.borrow_mut().candidate = Some(Tip {
                            id: if quota {
                                ChromeControl::AgentQuota(id)
                            } else {
                                ChromeControl::Agent(id)
                            },
                            bounds,
                            title: if quota {
                                title.to_owned()
                            } else {
                                title.replace(['\r', '\n'], " ")
                            }
                            .into(),
                            shortcut: shortcut.to_owned().into(),
                        });
                    }
                }
                w.on_mouse_event(move |_: &MouseMoveEvent, phase, w, _| {
                    if phase.capture() && hit.is_hovered(w) != over {
                        w.refresh();
                    }
                });
            },
        )
        .absolute()
        .inset_0(),
    )
}

impl Tip {
    pub(super) fn is_quota(&self) -> bool {
        matches!(self.id, ChromeControl::AgentQuota(_))
    }
}

impl Tips {
    // The Agents sync loop rebuilds the card from the current provider's
    // quota. Never start a timer for an unhovered row or leave one running.
    pub(in crate::workspace_view) fn refresh_quota(&self) -> bool {
        let mut state = self.0.borrow_mut();
        if state.hidden.is_some() || !state.shown.as_ref().is_some_and(|(tip, _)| tip.is_quota()) {
            return false;
        }
        let now = Instant::now();
        if state
            .quota_updated
            .is_some_and(|at| now.duration_since(at) < Duration::from_secs(1))
        {
            return false;
        }
        state.quota_updated = Some(now);
        true
    }
}

fn rows(text: &str) -> impl Iterator<Item = &str> {
    text.lines().map(str::trim).filter(|s| !s.is_empty())
}

pub(super) fn card_height(text: &str) -> f32 {
    11. + 17. * rows(text).count() as f32
}

pub(super) fn lines(text: &str) -> impl Iterator<Item = (&str, f32, FontWeight, bool)> {
    let count = rows(text).count();
    rows(text).enumerate().map(move |(n, line)| {
        let footer = n + 1 == count && count >= 3;
        let weight = if n == 0 && count > 1 {
            FontWeight::SEMIBOLD
        } else {
            FontWeight::NORMAL
        };
        (line, if footer { 10.2 } else { 11. }, weight, footer)
    })
}

pub(super) fn card(panel: gpui::Div, text: &str, theme: ThemeColors) -> gpui::Div {
    let dark = theme.dark;
    let header = gpui::rgb(if dark { 0xeaeaee } else { 0x1d1d1f });
    let body = gpui::rgb(if dark { 0xc8c8ce } else { 0x424245 });
    panel
        .flex_col()
        .rounded(px(7.))
        .px(px(9.))
        .gap(px(3.))
        .border(px(0.75))
        .border_color(hsla(0., 0., if dark { 1. } else { 0. }, 0.12))
        .children(lines(text).map(|(line, size, weight, footer)| {
            let color = if footer {
                theme.secondary
            } else if weight == FontWeight::SEMIBOLD {
                header.into()
            } else {
                body.into()
            };
            div()
                .h(px(14.))
                .truncate()
                .text_size(px(size))
                .font_weight(weight)
                .text_color(color)
                .child(line.to_owned())
        }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keycap_only_takes_a_final_combination() {
        assert_eq!(
            split_label("Send (Enter) · New line (Shift+Enter)"),
            ("Send (Enter) · New line", "Shift+Enter")
        );
        assert_eq!(split_label("显示活动（Ctrl+.）"), ("显示活动", "Ctrl+."));
        assert_eq!(
            split_label("New Session (Ctrl+Shift+N)"),
            ("New Session", "Ctrl+Shift+N")
        );
        assert_eq!(
            split_label("提交回答 (Ctrl+Enter)"),
            ("提交回答", "Ctrl+Enter")
        );
        for plain in [
            "Account (team)",
            "Enter",
            "Link (Ctrl+click to open)",
            "A (Esc) B",
        ] {
            assert_eq!(split_label(plain), (plain, ""));
        }
    }

    #[test]
    fn quota_uses_only_nonempty_lines_and_reserves_a_footer_after_two_rows() {
        assert_eq!(card_height("CLI\n \n5h 62%\nupdated"), 62.);
        let lines = lines(" CLI \n 5h 62% \nupdated ").collect::<Vec<_>>();
        assert_eq!(lines[0], ("CLI", 11., FontWeight::SEMIBOLD, false));
        assert_eq!(lines[2], ("updated", 10.2, FontWeight::NORMAL, true));
    }
}
