//! The palette searches the same session directory that backs the tab bar and mirrors.
//! Row indices are for navigation only. A click retains the IDs from the painted frame.
use super::*;

// CommandPaletteView uses the same symbols for the root and every
// subpage. Keep their layout slots and stroke sizes in the same transition.
pub(super) fn more(ink: Hsla, scale: f32) -> gpui::Div {
    div()
        .flex()
        .items_center()
        .justify_center()
        .flex_shrink_0()
        .w(px(9. * scale))
        .child(crate::chrome::toolbar::sized_glyph("palette-more", ink, true, 12. * scale))
}

pub(super) fn checked(ink: Hsla, selected: bool, scale: f32) -> gpui::Div {
    div()
        .flex()
        .items_center()
        .flex_shrink_0()
        .child(crate::chrome::toolbar::sized_glyph(
            "switcher-check", if selected { ink } else { ink.opacity(0.85) }, true, 14. * scale,
        ))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Target {
    Command(AppCommand),
    Relay(Uuid, relay_ui::Action),
    Lua(Uuid, usize),
    Session(Uuid, Option<Uuid>),
}

#[derive(Clone)]
pub(super) struct Row {
    pub target: Target,
    pub section: Option<&'static str>,
    pub title: SharedString,
    pub subtitle: String,
    pub detail: String,
    pub checked: bool,
    pub more: bool,
}

// SwiftUI strokes the material's path with half a point on each side.
// Keep the outer half over the shadow, outside the scrolling content mask.
const RADIUS: f32 = 14.;
const STROKE: f32 = 1.;

pub(super) fn palette_rim(dark: bool) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, w, _| {
            // Include the bottom/right sample at 1x in D3D's half-open raster.
            let half = STROKE * 0.5;
            w.paint_quad(gpui::quad(
                bounds.dilate(px(half + 1. / 128.)),
                px(RADIUS + half),
                hsla(0., 0., 1., 0.),
                px(STROKE),
                hsla(0., 0., 1., if dark { 0.14 } else { 0.5 }),
                Default::default(),
            ));
        },
    )
    .absolute()
    .inset_0()
}

impl FugueWorkspace {
    // The native palette and session sheet use the same Display P3 accent
    // as Settings. Keep system and independent imported accents unchanged.
    pub(super) fn palette_colors(&self) -> crate::theme::ThemeColors {
        let mut theme = self.theme();
        theme.accent_solid = self.settings_tint(&theme);
        theme
    }

    pub(super) fn palette_panel(&self, scale: f32) -> gpui::Div {
        let t = self.theme();
        div()
            .relative()
            .w(px(330. * scale))
            .max_w_full()
            .max_h_full()
            .rounded(px(RADIUS))
            .bg(t.palette_surface())
            .shadow(t.command_palette_shadow())
            .child(self.palette_material.layer(t, RADIUS))
            .child(palette_rim(t.dark))
            .flex()
            .flex_col()
            .when(!self.prefs.language.is_chinese(), |d| {
                d.font_family(LATIN_FACE)
            })
    }
}

// The handoff list starts four points higher than the root list. Keep
// the section label on the same baseline without moving the first result.
pub(super) fn section_layout(first: bool, relay: bool, ascii: bool) -> (f32, f32) {
    let spacing = if first { 2. } else { 8. };
    let leading = if relay { 4. } else { 0. };
    let height = if ascii { 14. } else { 18. };
    (
        height + spacing + leading,
        spacing - 2. + leading,
    )
}

// Segoe UI and the CJK fallback have different ascents. Adjust ink
// inside the reserved section slot without changing scroll coordinates.
pub(super) fn heading_offset(ascii: bool) -> f32 {
    if ascii { -1. } else { 4. }
}

const LATIN_FACE: &str = "Segoe UI Variable Small";

// Match the advance of the 13 pt macOS label with the small optical size.
// The CJK system face keeps its full-width grid.
pub(super) fn label_size(chinese: bool) -> f32 {
    if chinese {
        13.
    } else {
        13.25
    }
}

// Measure the actual two runs. The intrinsic width of a stacked subtitle
// can otherwise leave the title clipped halfway through a glyph.
fn result_title(
    window: &Window,
    row: &Row,
    scale: f32,
    query: &str,
    chinese: bool,
) -> SharedString {
    let mut face = window.text_style().font();
    if !chinese {
        face.family = LATIN_FACE.into();
    }
    let shape = |text: SharedString, size: f32| {
        let run = gpui::TextRun {
            len: text.len(),
            font: face.clone(),
            color: gpui::black(),
            background_color: None,
            underline: None,
            strikethrough: None,
        };
        window
            .text_system()
            .shape_line(text, px(size * scale), &[run], None)
    };
    let mut width = px(330. * scale).min(window.viewport_size().width) - px((12. + 20.) * scale);
    if !row.detail.is_empty() {
        // SwiftUI uses an 8 pt gap either side of a spacer of at least 6 pt.
        width -= px(22. * scale) + shape(row.detail.clone().into(), 12.).width.min(px(132. * scale));
    }
    let size = label_size(chinese);
    let line = shape(row.title.clone(), size);
    // The selected search spans use semibold. Reserve their extra advance
    // before choosing a grapheme boundary for the ellipsis.
    if !query.is_empty() {
        for r in crate::palette_search::highlights(&row.title, query) {
            let mut font = face.clone();
            font.weight = FontWeight::SEMIBOLD;
            let run = gpui::TextRun {
                len: r.len(),
                font,
                color: gpui::black(),
                background_color: None,
                underline: None,
                strikethrough: None,
            };
            let bold = window.text_system().shape_line(
                row.title[r.clone()].to_owned().into(),
                px(size * scale),
                &[run],
                None,
            );
            width -=
                (bold.width - (line.x_for_index(r.end) - line.x_for_index(r.start))).max(px(0.));
        }
    }
    if line.width <= width {
        return row.title.clone();
    }
    let available = width - shape("…".into(), size).width - px(1.);
    settings_line::abbreviated_hint(&row.title, |i| line.x_for_index(i) <= available).into()
}

fn pane_command(command: AppCommand) -> bool {
    use AppCommand::*;
    matches!(
        command,
        SplitColumns
            | SplitRows
            | SplitLeft
            | SplitUp
            | SplitBestFit
            | FocusPane(_)
            | MovePane(_)
            | MovePaneToTab
            | MovePaneToNewTab
            | FocusNextPane
            | FocusPreviousPane
            | BalanceSplits
            | ClosePane
            | CloseOtherPanes
            | AgentRelay
            | RenamePane
            | ZoomPane
            | ToggleFloating
            | NewFloatingPane
            | MinimizeFloating
            | MinimizeAllFloating
            | InsertPath
            | CopyPaneID
            | ScrollPage(_)
            | JumpPrompt(_)
            | ClearTerminal
            | ResetTerminal
            | Find
            | CopySelection
            | SelectAll
            | PasteClipboard
    )
}

fn tab_number(index: usize, count: usize) -> Option<usize> {
    if index >= count {
        None
    } else if index < 8 {
        Some(index + 1)
    } else if index + 1 == count {
        Some(9)
    } else {
        None
    }
}

pub(super) fn available_number(
    prefs: &FuguePreferences,
    index: usize,
    count: usize,
) -> Option<usize> {
    tab_number(index, count).filter(|n| {
        let key = format!("ctrl-{n}");
        let tag = if *n == 9 { -1 } else { *n as i32 - 1 };
        prefs
            .shortcuts
            .lookup(&key)
            .is_some_and(|a| a.command == AppCommand::ChooseTab(tag))
            && prefs.shortcuts.configured_for_key(&key).is_none()
            && prefs.shortcuts.continuations(&key).is_empty()
    })
}

fn group_commands(items: Vec<PaletteEntry>, query: &str, prefs: &FuguePreferences) -> Vec<Row> {
    use AppCommand::*;
    let searching = !query.trim().is_empty();
    let built_in_count = items.len();
    let mut ranked = items
        .into_iter()
        .map(|item| {
            let cmd = item.command;
            let checked = match cmd {
                SetColorScheme(mode) => mode == (!prefs.follow_system).then_some(prefs.dark_mode),
                TabStyleAbove => prefs.tab_style == TabStyle::Above,
                TabStyleLeft => prefs.tab_style == TabStyle::Left,
                TabStyleRight => prefs.tab_style == TabStyle::Right,
                CompactPanes => prefs.pane_style == PaneStyle::Compact,
                ComfortablePanes => prefs.pane_style == PaneStyle::Comfortable,
                _ => false,
            };
            let more = matches!(
                cmd,
                OpenSessionSwitcher
                    | AgentRelay
                    | RenamePane
                    | RenameTab
                    | RenameSession
                    | ChangeTheme
                    | ChangeThemeFor(_)
                    | ChangeShortcut
                    | ChangeStatus(_)
                    | GoToDirectory
                    | CursorBlink
                    | Preference(_)
                    | SetFontSize
                    | NewSessionOnHost
                    | EditRemoteHost
                    | MovePaneToTab
                    | MoveTabTo
                    | AddRemoteHost
            );
            (
                item.rank,
                Row {
                    target: Target::Command(cmd),
                    title: prefs.language.text(item.title).into(),
                    subtitle: String::new(),
                    detail: match cmd {
                        Preference(page) => page.detail(prefs),
                        ChangeStatus(status) => prefs
                            .language
                            .text(if prefs.notifications.policy(status).enabled {
                                "On"
                            } else {
                                "Off"
                            })
                            .to_owned(),
                        _ => prefs.shortcuts.display(cmd, item.shortcut),
                    },
                    section: None,
                    checked,
                    more,
                },
            )
        })
        .collect::<Vec<_>>();
    if let Some(p) = &prefs.shortcuts.file.0 {
        let search = crate::shortcuts::file::Search::new(query);
        for item in &p.configured {
            let def = &p.doc.actions[item.definition];
            // A schema has no palette form. Explicit argument-bearing invocations
            // remain editable under Shortcuts without adding duplicate rows here.
            if def.args.is_some() || !item.rule.args.is_null() {
                continue;
            }
            let keys = prefs.shortcuts.configured_keys(&item.id);
            if !item.searchable(&p.doc, &search, keys) {
                continue;
            }
            let rank = crate::palette_search::score(&def.title, "", query).unwrap_or(usize::MAX);
            ranked.push((
                rank,
                Row {
                    target: Target::Lua(p.id, item.definition),
                    section: None,
                    title: def.title.clone().into(),
                    subtitle: def.description.clone().unwrap_or_default(),
                    detail: keys
                        .first()
                        .map_or_else(String::new, |key| crate::shortcuts::label(key)),
                    checked: false,
                    more: false,
                },
            ));
        }
    }
    if query.is_empty() && !prefs.pinned_palette_commands.is_empty() {
        // Order by the saved identifiers, skipping missing or currently
        // unavailable commands. A Lua reload can change the definition index.
        let mut positions = HashMap::new();
        for (i, key) in prefs.pinned_palette_commands.iter().enumerate() {
            if !key.is_empty() {
                positions.entry(key.as_str()).or_insert(i);
            }
        }
        let position = |row: &Row| {
            let key = match row.target {
                Target::Command(cmd) => crate::palette_search::pin_key(cmd),
                Target::Lua(_, index) => prefs
                    .shortcuts
                    .file
                    .0
                    .as_ref()?
                    .configured
                    .iter()
                    .find(|c| c.definition == index && c.rule.args.is_null())?
                    .id
                    .as_str(),
                Target::Session(..) | Target::Relay(..) => return None,
            };
            positions.get(key).copied()
        };
        let count = ranked
            .iter()
            .filter(|(_, row)| position(row).is_some())
            .count();
        if count > 0 {
            ranked.sort_by_key(|(_, row)| position(row).unwrap_or(usize::MAX));
            ranked[0].1.section = Some("Pinned");
            if let Some((_, first)) = ranked.get_mut(count) {
                first.section = Some("Commands");
            }
            return ranked.into_iter().map(|(_, row)| row).collect();
        }
    }
    let pane = |row: &Row| matches!(row.target,Target::Command(cmd) if pane_command(cmd));
    if searching {
        if ranked.len() > built_in_count {
            ranked.sort_by_key(|(score, r)| (*score, crate::palette_search::title_len(&r.title)));
        }
        if let Some((_, best)) = ranked.first() {
            let pane_first = pane(best);
            ranked.sort_by_key(|(_, r)| pane(r) != pane_first);
        }
    }
    let mut seen = [false; 2];
    ranked
        .into_iter()
        .map(|(_, mut row)| {
            let is_pane = pane(&row);
            let first = !std::mem::replace(&mut seen[usize::from(is_pane)], true);
            if first && (searching || (query.is_empty() && is_pane)) {
                row.section = Some(if is_pane { "Pane" } else { "Commands" });
            }
            row
        })
        .collect()
}

fn append_sessions(
    rows: &mut Vec<Row>,
    sessions: &[&SessionModel],
    current: Uuid,
    query: &str,
    prefs: &FuguePreferences,
) {
    let query = crate::language::search_key(query.trim());
    if query.is_empty() {
        return;
    }
    let matches = |s: &str| crate::language::search_key(s).contains(&query);
    let lang = prefs.language;
    let mut heading = Some("Sessions");
    for s in sessions.iter().filter(|s| matches(&s.name)) {
        let n = s.tabs.len();
        rows.push(Row {
            target: Target::Session(s.id, None),
            section: heading.take(),
            title: s.name.clone().into(),
            subtitle: if lang.is_chinese() {
                format!("{n} 个标签页")
            } else {
                format!("{n} tab{}", if n == 1 { "" } else { "s" })
            },
            detail: lang
                .text(if s.id == current {
                    "Current Session"
                } else {
                    "Switch Session"
                })
                .into(),
            checked: false,
            more: false,
        });
    }
    let mut heading = Some("Tabs");
    for s in sessions {
        for (i, tab) in s.tabs.iter().enumerate() {
            let title = tab.display_title(&s.panes);
            let pane = s.panes.get(&tab.focused_pane);
            let path = pane.map_or_else(|| s.cwd.clone(), |p| p.short_cwd());
            if !(matches(&title)
                || matches(&path)
                || pane.is_some_and(|p| matches(&p.cwd.lock().unwrap())))
            {
                continue;
            }
            let subtitle = [
                (sessions.len() > 1).then_some(s.name.as_str()),
                (!path.is_empty()).then_some(path.as_str()),
            ]
            .into_iter()
            .flatten()
            .collect::<Vec<_>>()
            .join(" · ");
            let detail = if s.id == current {
                available_number(prefs, i, s.tabs.len()).map_or_else(
                    || lang.text("Switch Tab").to_owned(),
                    |n| format!("Ctrl+{n}"),
                )
            } else {
                s.name.clone()
            };
            rows.push(Row {
                target: Target::Session(s.id, Some(tab.id)),
                section: heading.take(),
                title: title.into(),
                subtitle,
                detail,
                checked: false,
                more: false,
            });
        }
    }
}

pub(super) fn navigate(current: usize, count: usize, down: bool) -> usize {
    if count == 0 {
        return 0;
    }
    let i = if current < count { current } else { 0 };
    if down {
        (i + 1) % count
    } else {
        (i + count - 1) % count
    }
}

impl FugueWorkspace {
    pub(super) fn refresh_palette_entries(
        &mut self,
        w: &Window,
        cx: &gpui::App,
        update: impl FnOnce(&mut Self),
    ) {
        // Preserve a manually navigated row if discovery inserts or removes
        // a command in a palette that is already on screen.
        let anchor = if let ActiveOverlay::CommandPalette { query, selected } = &self.overlay {
            if *selected > 0 {
                self.palette_rows(query, w, cx)
                    .get(*selected)
                    .map(|r| (query.clone(), r.target, *selected))
            } else {
                None
            }
        } else {
            None
        };
        update(self);
        if let Some((query, target, old)) = anchor {
            let rows = self.palette_rows(&query, w, cx);
            let index = rows
                .iter()
                .position(|r| r.target == target)
                .unwrap_or_else(|| old.min(rows.len().saturating_sub(1)));
            if let ActiveOverlay::CommandPalette { selected, .. } = &mut self.overlay {
                *selected = index;
                if index != old && !rows.is_empty() {
                    self.menu_scroll.scroll_to_item(index);
                }
            }
        }
    }

    pub(super) fn palette_rows(&self, query: &str, window: &Window, cx: &gpui::App) -> Vec<Row> {
        let mut items =
            Self::filtered_palette_items(query, &self.prefs, &self.pane_actions(window));
        items.retain(|item| match item.command {
            AppCommand::UpdateServer => self.server_update_offer().is_some(),
            AppCommand::WebShell(action) => self.web_command_available(action),
            AppCommand::MigrateGhosttyTheme => self.imports.source.is_some(),
            AppCommand::JumpPrompt(_) => self.focused_pane().is_some(),
            AppCommand::InsertPath => self.can_insert_path(),
            AppCommand::GoToDirectory => self.can_open_directory(),
            AppCommand::PreviousSession | AppCommand::NextSession => self.sessions.len() > 1,
            AppCommand::CollapseOtherSessions => {
                self.prefs.tab_style.is_sidebar()
                    && self.prefs.sidebar_visible
                    && self.filter_query.is_empty()
                    && self
                        .sessions
                        .iter()
                        .any(|s| s.id != self.active_session && !s.collapsed)
            }
            _ => true,
        });
        let mut rows = group_commands(items, query, &self.prefs);
        if !query.trim().is_empty() {
            append_sessions(
                &mut rows,
                &self.open_sessions(cx),
                self.active_session,
                query,
                &self.prefs,
            );
        }
        rows
    }

    pub(super) fn palette_select(
        &mut self,
        target: Target,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        match target {
            Target::Relay(source, action) => self.select_relay(source, action, window, cx),
            _ if !matches!(self.overlay, ActiveOverlay::CommandPalette { .. }) => return,
            Target::Command(cmd) => self.execute_command(cmd, window, cx),
            Target::Lua(id, index) => self.select_lua_action(id, index, window, cx),
            Target::Session(id, tab) => self.visit_destination(id, tab, window, cx),
        }
    }

    pub(super) fn palette_nav(&mut self, key: &str, window: &mut Window, cx: &mut Context<Self>) {
        let ActiveOverlay::CommandPalette { query, selected } = &self.overlay else {
            return;
        };
        let rows = self.palette_rows(query, window, cx);
        let i = if *selected < rows.len() { *selected } else { 0 };
        if key == "enter" {
            if let Some(row) = rows.get(i) {
                self.palette_select(row.target, window, cx);
            }
        } else if let ActiveOverlay::CommandPalette { selected, .. } = &mut self.overlay {
            *selected = navigate(i, rows.len(), key == "down");
            self.palette_mouse = Some(window.mouse_position());
            if key == "up" && i == 0 && rows.len() > 1 {
                // Wrapping to the final command also reveals the list inset.
                self.menu_scroll.scroll_to_bottom();
            } else {
                self.menu_scroll.scroll_to_item(*selected);
            }
            cx.notify();
        }
    }
}

// SwiftUI uses a LazyVStack above this limit. GPUI resolves keyboard
// scrolling during prepaint. Determine visibility there so a scroll jump
// paints its new rows in the first frame.
const EAGER_LIMIT: usize = 40;

fn defer_row(count: usize, holding: bool) -> bool {
    count > EAGER_LIMIT && !holding
}

#[cfg(all(windows, feature = "visual-tests"))]
thread_local! {
    pub(super) static ROW_COUNTS: std::cell::Cell<(usize, usize)> = const {
        std::cell::Cell::new((0, 0))
    };
}

impl FugueWorkspace {
    // The scroll handle still sees every row, with its exact height and
    // section heading. Only single-line rows can skip intrinsic measurement.
    // A held row must still receive mouse-up-out if scrolled off screen.
    pub(super) fn palette_item(
        &self,
        count: usize,
        index: usize,
        height: f32,
        cx: &mut Context<Self>,
        make: impl FnOnce(&Self, &mut Context<Self>) -> gpui::AnyElement + 'static,
    ) -> gpui::AnyElement {
        if !defer_row(count, self.palette_transition.holding(index)) {
            return make(self, cx);
        }
        let view = cx.weak_entity();
        gpui::canvas(
            move |bounds, window, cx| {
                let visible = bounds.intersects(&window.content_mask().bounds);
                #[cfg(all(windows, feature = "visual-tests"))]
                {
                    let (total, shown) = ROW_COUNTS.get();
                    ROW_COUNTS.set((total + 1, shown + usize::from(visible)));
                }
                if !visible {
                    return None;
                }
                let mut row = view.update(cx, |v, cx| make(v, cx)).ok()?;
                row.layout_as_root(
                    gpui::size(
                        gpui::AvailableSpace::Definite(bounds.size.width),
                        gpui::AvailableSpace::Definite(bounds.size.height),
                    ),
                    window,
                    cx,
                );
                row.prepaint_at(bounds.origin, window, cx);
                Some(row)
            },
            |_, row, window, cx| {
                if let Some(mut row) = row {
                    row.paint(window, cx);
                }
            },
        )
        .w_full()
        .h(px(height))
        .flex_shrink_0()
        .into_any_element()
    }
}

impl FugueWorkspace {
    pub(super) fn palette_result_row(
        &self,
        row: &Row,
        count: usize,
        index: usize,
        selected: bool,
        query: &SharedString,
        window: &Window,
        scale: f32,
        live: bool,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let mut row = row.clone();
        if matches!(row.target, Target::Relay(..) | Target::Session(..)) {
            row.title = result_title(window, &row, scale, query, self.prefs.language.is_chinese());
        }
        let query = query.clone();
        // A two-line subtitle needs real layout even outside the viewport.
        let fixed_count = if row.subtitle.is_empty() { count } else { 0 };
        self.palette_item(fixed_count, index, 28. * scale, cx, move |v, cx| {
            v.result_button(&row, index, selected, &query, scale, live, cx).into_any_element()
        })
    }

    fn result_button(
        &self, row: &Row, index: usize, selected: bool, query: &str, scale: f32,
        live: bool, cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let theme = self.palette_colors();
        let target = row.target;
        let foreground = if selected {
            theme.accent_on_solid
        } else {
            theme.foreground
        };
        let stacked = matches!(target, Target::Relay(..) | Target::Session(..));
        let size = label_size(self.prefs.language.is_chinese());
        let secondary = if selected {
            Hsla {
                a: 0.8,
                ..foreground
            }
        } else {
            theme.secondary
        };
        let detail = if selected {
            Hsla {
                a: 0.85,
                ..foreground
            }
        } else {
            theme.tertiary
        };
        div()
            .id(("pal-item", index))
            .flex()
            .flex_row()
            .items_center()
            .w_full()
            .min_h(px(28. * scale))
            .flex_shrink_0()
            .px(px(10. * scale))
            .rounded(px(8. * scale))
            .when(selected, |d| d.bg(theme.accent_solid))
            .when(live, |d| {
                self.palette_button(d, index, cx, move |this, window, cx| {
                    this.palette_select(target, window, cx);
                })
            })
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .gap(px(2. * scale))
                    .child(
                        div()
                            .truncate()
                            .text_size(px(size * scale))
                            .line_height(px(16. * scale))
                            .when(self.prefs.language.is_chinese(), |d| d.relative().top(px(scale)))
                            .text_color(foreground)
                            .child(highlighted_command(
                                row.title.clone(),
                                query,
                                selected,
                                theme.accent_solid,
                            )),
                    )
                    .when(!row.subtitle.is_empty(), |d| {
                        d.child(
                            div()
                                .text_size(px(10.5 * scale))
                                .line_height(px(13. * scale))
                                .line_clamp(2)
                                .text_ellipsis()
                                .text_color(secondary)
                                .child(row.subtitle.clone()),
                        )
                    }),
            )
            .when(!row.detail.is_empty(), |d| {
                d.child(
                    div()
                        .ml(px((if stacked { 22. } else { 6. }) * scale))
                        .flex_shrink_0()
                        .max_w(px(132. * scale))
                        .truncate()
                        .text_size(px(12. * scale))
                        .text_color(detail)
                        .child(row.detail.clone()),
                )
            })
            .when(row.checked, |d| {
                d.child(checked(foreground, selected, scale).ml(px(8. * scale)))
            })
            .when(row.more, |d| {
                d.child(more(if selected { foreground } else { theme.secondary }, scale).ml(px(8. * scale)))
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::TabModel;

    #[test]
    fn root_command_ids_order_and_pane_sections_follow_appkit() {
        let specs = include_str!("../../../../Sources/Fugue/CommandPaletteView.swift")
            .split_once("let specs: [BuiltInSpec] = [").unwrap().1
            .split_once("].filter { spec in").unwrap().0;
        let mut native = Vec::new();
        for line in specs.lines().map(str::trim) {
            let mut literals = line.split('"').skip(1).step_by(2);
            let pin = if line.starts_with("BuiltInSpec(") {
                line.split_once("pinKey: \"").unwrap().1.split('"').next().unwrap().to_owned()
            } else if line.starts_with("choice(") {
                format!("choice.{}", literals.nth(1).unwrap())
            } else if line.starts_with("toggle(") {
                literals.nth(2).unwrap().to_owned()
            } else {
                continue;
            };
            // The dev package has no in-place macOS installer to catch up with.
            if pin != "relaunchUpdatedFugue" {
                native.push((pin, line.contains("section: \"Pane\"")));
            }
        }
        assert!(native.len() >= 170);
        let actions = PaneActions::sample();
        let mut windows: Vec<_> = FugueWorkspace::palette_catalog(&FuguePreferences::default(), &actions)
            .into_iter().map(|row| (
                crate::palette_search::pin_key(row.command).to_owned(),
                pane_command(row.command),
            )).collect();
        // Enable and Disable Web Shell are mutually exclusive at runtime.
        assert_eq!(windows.iter().filter(|(k, _)| k == "toggleWebShell").count(), 2);
        windows.dedup_by(|a, b| a.0 == "toggleWebShell" && b.0 == a.0);
        for (i, (mac, win)) in native.iter().zip(&windows).enumerate() {
            assert_eq!(mac, win, "command at index {i}");
        }
        assert_eq!(native.len(), windows.len());
    }

    #[test]
    fn fullscreen_and_find_use_the_visible_label_for_search_and_pins() {
        use AppCommand::*;
        let mut actions = PaneActions::sample();
        let mut prefs = FuguePreferences {
            language: Language::English,
            tab_style: TabStyle::Above,
            ..Default::default()
        };
        for (fullscreen, title) in [(false, "Enter Full Screen"), (true, "Exit Full Screen")] {
            actions.fullscreen = fullscreen;
            let rows = FugueWorkspace::filtered_palette_items(title, &prefs, &actions);
            assert_eq!(rows[0].title, title);
            assert_eq!(rows[0].command, ToggleFullScreen);
        }
        let rows = FugueWorkspace::filtered_palette_items("scrollback", &prefs, &actions);
        assert!(rows.iter().any(|r| r.command == Find && r.title == "Find…"));
        let entries = FugueWorkspace::filtered_palette_items("", &prefs, &actions);
        assert!(entries.iter().any(|r| r.command == TogglePreserveWidth));
        assert!(entries.iter().any(|r| r.command == Preference(crate::palette_options::Setting::Swipe)));
        assert!(!entries.iter().any(|r| matches!(r.command, ToggleSidebar | AboutFugue)));
        prefs.pinned_palette_commands = vec!["aboutFugue".into(), "toggleFullScreen".into()];
        let rows = group_commands(FugueWorkspace::filtered_palette_items("", &prefs, &actions), "", &prefs);
        assert_eq!(rows[0].target, Target::Command(AboutFugue));
        assert_eq!(rows[1].title.as_ref(), "Exit Full Screen");
    }

    #[test]
    fn long_lists_defer_except_the_held_button() {
        assert!(!defer_row(0, false));
        assert!(!defer_row(40, false));
        assert!(defer_row(41, false));
        assert!(!defer_row(500, true));
    }

    #[test]
    fn headers_share_a_baseline_and_keep_their_first_result_in_place() {
        for ascii in [false, true] {
            let (height, top) = section_layout(true, false, ascii);
            let (relay_height, relay_top) = section_layout(true, true, ascii);
            assert_eq!(height + 4., relay_height);
            assert_eq!(top + 4., relay_top);
            assert!(height - top >= 16.);
            assert_eq!(section_layout(false, false, ascii).0, height + 6.);
            assert_eq!(section_layout(false, true, ascii), (height + 10., 10.));
        }
    }

    #[test]
    fn wraps_both_directions_and_recovers_a_filtered_selection() {
        assert_eq!(navigate(0, 4, false), 3);
        assert_eq!(navigate(3, 4, true), 0);
        assert_eq!(navigate(6, 2, true), 1);
        assert_eq!(navigate(6, 0, false), 0);
        assert_eq!(navigate(0, 1, false), 0);
        assert_eq!(tab_number(0, 1), Some(1));
        assert_eq!(tab_number(7, 10), Some(8));
        assert_eq!(tab_number(8, 10), None);
        assert_eq!(tab_number(9, 10), Some(9));
        assert_eq!(tab_number(10, 10), None);
    }

    #[test]
    fn best_group_leads_and_titles_are_localized_only_for_commands() {
        use AppCommand::*;
        let prefs = FuguePreferences {
            language: Language::SimplifiedChinese,
            ..Default::default()
        };
        let rows = group_commands(
            vec![
                PaletteEntry::new("Split Pane Right", "", SplitColumns),
                PaletteEntry::new("New Tab", "", NewTab),
                PaletteEntry::new("Split Pane Left", "", SplitLeft),
            ],
            "pane",
            &prefs,
        );
        assert_eq!(
            rows.iter().map(|r| r.section).collect::<Vec<_>>(),
            [Some("Pane"), None, Some("Commands")]
        );
        assert_eq!(rows[1].target, Target::Command(SplitLeft));
        assert_ne!(rows[0].title.as_ref(), "Split Pane Right");
        let rows = group_commands(
            vec![
                PaletteEntry::new("Tabs Above", "", TabStyleAbove),
                PaletteEntry::new("Tabs on Left Side", "", TabStyleLeft),
                PaletteEntry::new("Tabs on Right Side", "", TabStyleRight),
            ],
            "tab",
            &prefs,
        );
        assert_eq!(rows.iter().filter(|r| r.checked).count(), 1);
    }

    #[test]
    fn titles_paths_and_duplicate_names_keep_session_and_tab_ids() {
        let prefs = FuguePreferences {
            language: Language::SimplifiedChinese,
            ..Default::default()
        };
        let mut tab = TabModel::single(Uuid::new_v4());
        tab.label = Some("New Tab".into());
        let s = SessionModel {
            id: Uuid::new_v4(),
            server_session_id: None,
            name: "New Tab".into(),
            cwd: r"D:\Studio\仓库".into(),
            selected_tab: tab.id,
            tabs: vec![tab],
            collapsed: false,
            remote_host_id: None,
            remote_host_name: None,
            client: None,
            panes: HashMap::new(),
        };
        let mut other = s.clone();
        other.id = Uuid::new_v4();
        other.tabs[0].id = Uuid::new_v4();
        other.selected_tab = other.tabs[0].id;
        let sessions = [&s, &other];
        let mut rows = vec![];
        append_sessions(&mut rows, &sessions, sessions[0].id, "  ", &prefs);
        assert!(rows.is_empty());
        append_sessions(&mut rows, &sessions, sessions[0].id, " NeW tAb ", &prefs);
        assert_eq!(rows.len(), 4);
        assert!(rows.iter().all(|r| r.title.as_ref() == "New Tab"));
        assert_eq!(rows[0].detail, "当前会话");
        assert_eq!(rows[1].detail, "切换会话");
        assert_eq!(rows[2].detail, "Ctrl+1");
        assert_eq!(rows[3].detail, "New Tab");
        assert_eq!(rows[2].section, Some("Tabs"));
        assert_eq!(rows[3].section, None);
        assert_ne!(rows[2].target, rows[3].target);
        rows.clear();
        append_sessions(&mut rows, &sessions, sessions[0].id, r"STUDIO\仓库", &prefs);
        assert_eq!(rows.len(), 2);
        assert_eq!(
            rows[1].target,
            Target::Session(sessions[1].id, Some(sessions[1].selected_tab))
        );
        assert_eq!(rows[1].subtitle, r"New Tab · D:\Studio\仓库");
    }

    #[test]
    fn equivalent_action_titles_tie_in_catalog_order_and_match_their_keys() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("init.lua");
        let data = "fugue.action{name='first',title='Cafe\u{301} 🧑‍💻',run=function()end}\n\
            fugue.action{name='second',title='Café B',run=function()end}\n\
            fugue.bind('ctrl+f8','first')\nfugue.bind('ctrl+f9','second')";
        std::fs::write(&path, data).unwrap();
        let mut prefs = FuguePreferences::default();
        prefs.shortcuts = prefs
            .shortcuts
            .with_file(crate::shortcuts::file::Layer::load(&path).unwrap());
        for query in ["café", "CAFE\u{301}"] {
            let rows = group_commands(vec![], query, &prefs);
            assert_eq!(rows.len(), 2);
            assert_eq!(rows[0].title.as_ref(), "Cafe\u{301} 🧑‍💻");
            assert_eq!(rows[0].detail, "Ctrl+F8");
            assert_eq!(rows[1].detail, "Ctrl+F9");
        }
        let rows = group_commands(vec![], "ctrl+f9", &prefs);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].title.as_ref(), "Café B");
    }

    #[test]
    fn configured_actions_rank_with_commands_and_match_effective_shortcuts() {
        let mut prefs = FuguePreferences {
            language: Language::SimplifiedChinese,
            ..Default::default()
        };
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("init.lua");
        std::fs::write(
            &path,
            r#"
            fugue.action{name="my_tab",title="Tab",keywords="project",run=function()end}
            fugue.action{name="needs_args",title="Tab number",args={i="integer"},run=function()end}
            fugue.bind("ctrl+b>t","my_tab")
            fugue.bind("ctrl+alt+j","needs_args",{i=4})
        "#,
        )
        .unwrap();
        let layer = crate::shortcuts::file::Layer::load(&path).unwrap();
        prefs.shortcuts = prefs.shortcuts.with_file(layer);
        let mut entry = PaletteEntry::new("Split Pane Right", "", AppCommand::SplitColumns);
        entry.rank = 3;
        let rows = group_commands(vec![entry], "tab", &prefs);
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].title.as_ref(), "Tab");
        assert_eq!(rows[0].section, Some("Commands"));
        assert_eq!(rows[1].section, Some("Pane"));
        assert_eq!(rows[0].detail, "Ctrl+B T");
        assert!(matches!(rows[0].target, Target::Lua(_, 0)));
        assert!(group_commands(vec![], "navigation/tab", &prefs).is_empty());
        for q in ["root/ctrl+b>t", "project", "my_tab"] {
            assert_eq!(group_commands(vec![], q, &prefs).len(), 1);
        }
        let target = prefs.shortcuts.configured_for_key("ctrl-b t").unwrap();
        prefs.shortcuts = prefs.shortcuts.edit_recording(
            target,
            crate::shortcuts::Edit::Bind(Some(0), "alt-y".into()),
        );
        assert!(group_commands(vec![], "ctrl+b>t", &prefs).is_empty());
        assert_eq!(group_commands(vec![], "alt+y", &prefs)[0].detail, "Alt+Y");
    }
}

#[test]
fn saved_pins_preserve_order_and_skip_missing_actions_without_changing_search() {
    use AppCommand::*;
    let mut prefs = FuguePreferences::default();
    prefs.pinned_palette_commands = ["missing", "tabStyle.right", "newTab", "newTab"]
        .map(String::from)
        .to_vec();
    let entries = || {
        vec![
            PaletteEntry::new("New Session", "", NewSession),
            PaletteEntry::new("New Tab", "", NewTab),
            PaletteEntry::new("Tabs on Right Side", "", TabStyleRight),
            PaletteEntry::new("Split Pane Right", "", SplitColumns),
        ]
    };
    let rows = group_commands(entries(), "", &prefs);
    assert_eq!(rows.len(), 4);
    assert_eq!(rows[0].target, Target::Command(TabStyleRight));
    assert_eq!(rows[1].target, Target::Command(NewTab));
    assert_eq!(
        rows.iter().map(|r| r.section).collect::<Vec<_>>(),
        vec![Some("Pinned"), None, Some("Commands"), None]
    );
    let rows = group_commands(entries(), "t", &prefs);
    assert_eq!(rows[0].target, Target::Command(NewSession));
    assert!(rows.iter().all(|r| r.section != Some("Pinned")));
    let whitespace = group_commands(entries(), "  \t", &prefs);
    assert_eq!(whitespace[0].target, Target::Command(NewSession));
    assert!(whitespace.iter().all(|r| r.section.is_none()));
    prefs.pinned_palette_commands = vec!["gone".into()];
    assert_eq!(
        group_commands(entries(), "", &prefs)[3].section,
        Some("Pane")
    );
}
