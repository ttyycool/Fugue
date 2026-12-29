//! Activity keeps two baselines and the same right edge even during hover.
//! Progress belongs with the age, leaving the title free for the working dots.
use super::*;

const TITLE_HEIGHT: f32 = 15.;
const LINE_HEIGHT: f32 = 14.;
const LINE_GAP: f32 = 2.;
const DOT_WIDTH: f32 = 14.;
const CLOSE: f32 = 22.;
const TRAILING: f32 = 12.5;
const TITLE_OFFSET: f32 = (LINE_HEIGHT + LINE_GAP) * 0.5;

#[derive(Clone, Copy)]
pub(super) struct Slot {
    pub right: f32,
    pub top: f32,
    pub working: bool,
}
impl Slot {
    pub(super) fn for_row(section: Section, background: bool, phase: Option<Phase>) -> Self {
        let activity = matches!(section, Section::Activity(_));
        let working = if activity {
            section == Section::Activity(Group::Working)
        } else {
            phase == Some(Phase::Working) || background
        };
        let top = if activity {
            (DETAIL - CLOSE) / 2.
        } else {
            (NORMAL - CLOSE) / 2.
        };
        if activity && working {
            Self {
                right: TRAILING + (DOT_WIDTH - CLOSE) * 0.5,
                top: top - TITLE_OFFSET,
                working,
            }
        } else {
            Self {
                right: 5.75,
                top,
                working,
            }
        }
    }
}

pub(super) fn progress(list: &todos::List, selected: bool, p: Palette) -> gpui::Div {
    let ink = p.ink.opacity(if selected { 0.60 } else { 0.45 });
    div()
        .flex_shrink_0()
        .flex()
        .items_center()
        .gap(px(2.5))
        .text_size(px(10.5))
        .line_height(px(LINE_HEIGHT))
        .font_weight(FontWeight::MEDIUM)
        .text_color(ink)
        .child(todos::small_checklist(ink))
        .child(list.progress())
}

fn session_name<'a>(name: &'a str, host: Option<&str>) -> &'a str {
    host.and_then(|h| name.strip_suffix(h)?.strip_suffix(" · "))
        .unwrap_or(name)
}

impl Agents {
    pub(super) fn activity_label(
        &self,
        r: &Row,
        section: Section,
        caption: String,
        selected: bool,
        p: Palette,
    ) -> gpui::Div {
        let title = div()
            .w_full()
            .h(px(TITLE_HEIGHT))
            .flex()
            .gap(px(6.))
            .items_center()
            .child(tab_attention::activity_label(caption, 12., selected, p.ink))
            // The actual indicator shares the absolute close button slot.
            .when(section == Section::Activity(Group::Working), |s| {
                s.child(div().flex_shrink_0().w(px(DOT_WIDTH)))
            });
        let line = if section.blocked() {
            if self.language.is_chinese() {
                "等待你操作"
            } else {
                "Waiting for you"
            }
        } else {
            let host = r
                .key
                .host
                .and_then(|id| self.side.hosts.iter().find(|h| h.id == Some(id)));
            session_name(&r.group, host.map(|h| h.name.as_str()))
        };
        let subtitle = div()
            .w_full()
            .h(px(LINE_HEIGHT))
            .flex()
            .gap(px(6.))
            .items_center()
            .child(tab_attention::activity_label(
                line.into(),
                11.,
                true,
                p.ink.opacity(0.5),
            ))
            .when_some(
                r.details.todos.as_ref().filter(|list| list.show_count()),
                |s, list| s.child(progress(list, selected, p)),
            )
            .child(
                div()
                    .flex_shrink_0()
                    .text_size(px(11.))
                    .line_height(px(LINE_HEIGHT))
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(p.ink.opacity(0.42))
                    .child(r.details.age.clone()),
            );
        div()
            .min_w_0()
            .flex_1()
            .flex()
            .flex_col()
            .gap(px(LINE_GAP))
            .child(title)
            .child(subtitle)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn working_close_and_dots_have_the_same_center_on_the_upper_line() {
        let working = Slot::for_row(
            Section::Activity(Group::Working),
            true,
            Some(Phase::Working),
        );
        assert!(working.working);
        assert_eq!(working.right + CLOSE / 2., TRAILING + DOT_WIDTH / 2.);
        assert_eq!(working.top + CLOSE / 2., 15.);
        assert_eq!(
            working.top + CLOSE / 2.,
            (DETAIL - LINE_HEIGHT - LINE_GAP) / 2.
        );
        let blocked = Slot::for_row(
            Section::Activity(Group::Blocked),
            true,
            Some(Phase::Blocked),
        );
        assert!(!blocked.working);
        assert_eq!((blocked.right, blocked.top), (5.75, 12.));
        let normal = Slot::for_row(
            Section::Session(None, Uuid::new_v4()),
            true,
            Some(Phase::Blocked),
        );
        assert!(normal.working);
        assert_eq!((normal.right, normal.top), (5.75, 5.));
    }
    #[test]
    fn remote_subtitles_omit_only_the_host_annotation() {
        assert_eq!(
            session_name("Build · Web · Studio", Some("Studio")),
            "Build · Web"
        );
        assert_eq!(session_name("Build · Web", None), "Build · Web");
        assert_eq!(session_name("Build · Web", Some("Studio")), "Build · Web");
        assert_eq!(session_name("Studio", Some("Studio")), "Studio");
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn activity_probe(
        &self,
    ) -> Vec<(Uuid, String, i64, Option<String>)> {
        self.visible_groups(false)
            .into_iter()
            .flat_map(|(_, items, _)| items)
            .map(|i| {
                let row = &self.rows[i];
                (
                    row.key.pane,
                    row.details.age.clone(),
                    row.details.since_ms,
                    row.details
                        .todos
                        .as_ref()
                        .filter(|l| l.show_count())
                        .map(|l| l.progress()),
                )
            })
            .collect()
    }
}
