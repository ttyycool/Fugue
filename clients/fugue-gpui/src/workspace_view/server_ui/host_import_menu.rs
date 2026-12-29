//! The QR import menu owns its gesture from the opening press through release.
use super::*;
use std::{cell::Cell, rc::Rc};

struct Press {
    // Only a press on the trigger may end in a short click to leave the menu open.
    trigger: Option<Point<Pixels>>,
    live: Rc<Cell<bool>>,
}

#[derive(Default)]
pub(in crate::workspace_view::server_ui) struct ImportMenu {
    pub(in crate::workspace_view::server_ui) selected: Option<usize>,
    pointer: Option<Point<Pixels>>,
    press: Option<Press>,
}

#[derive(Debug, Eq, PartialEq)]
enum Release {
    Stay,
    Cancel,
    Choose(usize),
}

impl ImportMenu {
    fn begin(&mut self, position: Point<Pixels>, row: Option<usize>) -> Rc<Cell<bool>> {
        let live = Rc::new(Cell::new(true));
        self.press = Some(Press {
            trigger: row.is_none().then_some(position),
            live: live.clone(),
        });
        self.pointer = Some(position);
        self.selected = row;
        live
    }

    pub(super) fn cancelled(&self) -> bool {
        self.press.as_ref().is_some_and(|press| !press.live.get())
    }

    fn point_at(&mut self, position: Point<Pixels>, row: Option<usize>) -> bool {
        if self.pointer == Some(position) {
            return false;
        }
        self.pointer = Some(position);
        let changed = self.selected != row;
        self.selected = row;
        changed
    }

    pub(super) fn navigate(&mut self, key: &str) {
        self.selected = Some(match key {
            "home" => 0,
            "end" => 1,
            "up" | "down" => self.selected.map_or(usize::from(key == "up"), |i| 1 - i),
            _ => return,
        });
    }

    fn release(&mut self, at: Point<Pixels>, row: Option<usize>) -> Release {
        let Some(press) = self.press.take() else {
            return Release::Stay;
        };
        if !press.live.get() {
            return Release::Cancel;
        }
        if let Some(origin) = press.trigger {
            let d = at - origin;
            if f32::from(d.x).hypot(f32::from(d.y)) <= 4. {
                return Release::Stay;
            }
        }
        row.map_or(Release::Cancel, Release::Choose)
    }
}

impl FugueWorkspace {
    pub(super) fn import_trigger(
        &self,
        e: &Editor,
        cx: &Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        let (surface, generation) = (e.surface, e.generation);
        let active = EditorButton::Import.active(e, generation);
        div()
            .id(SharedString::from(format!("host-{generation}-import")))
            .when(e.saving, |d| d.opacity(0.45))
            .when(e.menu.is_some(), |d| d.opacity(0.65))
            .when(active, |d| {
                d.cursor_pointer().on_mouse_down(
                    MouseButton::Left,
                    cx.listener(move |this, event: &MouseDownEvent, win, cx| {
                        let Some(editor) = surface
                            .editor_mut(this, generation)
                            .filter(|e| EditorButton::Import.active(e, generation))
                        else {
                            return;
                        };
                        editor.blur_lines();
                        let menu = editor.menu.insert(ImportMenu::default());
                        let live = menu.begin(event.position, None);
                        #[cfg(windows)]
                        settings_switch::watch_button_capture(&live, win, cx);
                        cx.stop_propagation();
                        cx.notify();
                    }),
                )
            })
    }

    pub(super) fn track_import(
        &mut self,
        surface: Surface,
        generation: Uuid,
        at: Point<Pixels>,
        row: Option<usize>,
        cx: &mut Context<Self>,
    ) {
        if let Some(menu) = surface
            .editor_mut(self, generation)
            .and_then(|e| e.menu.as_mut())
        {
            if menu.point_at(at, row) {
                cx.notify();
            }
            cx.stop_propagation();
        }
    }

    pub(super) fn release_import(
        &mut self,
        surface: Surface,
        generation: Uuid,
        at: Point<Pixels>,
        row: Option<usize>,
        win: &Window,
        cx: &mut Context<Self>,
    ) {
        let Some(editor) = surface.editor_mut(self, generation) else {
            return;
        };
        let Some(menu) = editor.menu.as_mut() else {
            return;
        };
        cx.stop_propagation();
        match menu.release(at, row) {
            Release::Stay => return,
            Release::Choose(i) if win.is_window_active() && !editor.saving => {
                self.choose_import(surface, i, cx);
            }
            _ => editor.menu = None,
        }
        cx.notify();
    }

    pub(super) fn choose_import(&mut self, surface: Surface, row: usize, cx: &mut Context<Self>) {
        match row {
            0 => self.choose_pairing(surface, cx),
            1 => self.paste_pairing(surface, cx),
            _ => {}
        }
    }

    pub(super) fn import_backdrop(
        &self,
        overlay: gpui::Div,
        surface: Surface,
        generation: Uuid,
        cx: &Context<Self>,
    ) -> gpui::Div {
        let mut overlay = overlay
            .on_mouse_move(cx.listener(move |this, ev: &MouseMoveEvent, _, cx| {
                this.track_import(surface, generation, ev.position, None, cx);
            }))
            .on_mouse_up(MouseButton::Left, cx.listener(move |this, ev: &MouseUpEvent, win, cx| {
                this.release_import(surface, generation, ev.position, None, win, cx);
            }));
        for button in [MouseButton::Left, MouseButton::Right] {
            overlay = overlay.on_mouse_down(button, cx.listener(move |this, _, _, cx| {
                if surface.editor_mut(this, generation).and_then(|e| e.menu.take()).is_some() {
                    cx.stop_propagation();
                    cx.notify();
                }
            }));
        }
        overlay
    }

    pub(super) fn import_menu(&self, e: &Editor, cx: &Context<Self>) -> gpui::Div {
        let (surface, generation) = (e.surface, e.generation);
        let selected = e.menu.as_ref().and_then(|m| m.selected);
        let t = self.theme();
        // The shield blocks the fields, but also the sheet's own backdrop.
        // Track the release here too, including the menu's padding. A command
        // row consumes its event before it bubbles to this shield.
        let shield = div().absolute().inset_0().occlude();
        self.import_backdrop(shield, surface, generation, cx).child(
            div()
                .absolute()
                .left(px(18.))
                .bottom(px(49.))
                .w(px(176.))
                .bg(t.raised_surface)
                .p(px(5.))
                .rounded(px(10.))
                .shadow_lg()
                .border_1()
                .border_color(t.fg_alpha(0.14))
                .flex()
                .flex_col()
                .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                .children(
                    ["From Image File…", "From Clipboard"]
                        .into_iter()
                        .enumerate()
                        .map(|(i, label)| {
                            div()
                                .h(px(26.))
                                .flex()
                                .items_center()
                                .px(px(8.))
                                .rounded(px(5.))
                                .child(self.tr(label))
                                .when(selected == Some(i), |d| {
                                    d.bg(t.accent_solid).text_color(t.accent_on_solid)
                                })
                                .on_mouse_down(
                                    MouseButton::Left,
                                    cx.listener(move |this, ev: &MouseDownEvent, win, cx| {
                                        if let Some(menu) = surface
                                            .editor_mut(this, generation)
                                            .and_then(|e| e.menu.as_mut())
                                        {
                                            let live = menu.begin(ev.position, Some(i));
                                            #[cfg(windows)]
                                            settings_switch::watch_button_capture(&live, win, cx);
                                            cx.notify();
                                        }
                                        cx.stop_propagation();
                                    }),
                                )
                                .on_mouse_move(cx.listener(
                                    move |this, ev: &MouseMoveEvent, _, cx| {
                                        this.track_import(
                                            surface,
                                            generation,
                                            ev.position,
                                            Some(i),
                                            cx,
                                        )
                                    },
                                ))
                                .on_mouse_up(
                                    MouseButton::Left,
                                    cx.listener(move |this, ev: &MouseUpEvent, win, cx| {
                                        this.release_import(
                                            surface,
                                            generation,
                                            ev.position,
                                            Some(i),
                                            win,
                                            cx,
                                        )
                                    }),
                                )
                        }),
                ),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pt(x: f32, y: f32) -> Point<Pixels> {
        gpui::point(px(x), px(y))
    }

    #[test]
    fn short_click_stays_open_and_trigger_drag_chooses_only_the_release_row() {
        let mut menu = ImportMenu::default();
        let trigger = pt(190., 350.);
        menu.begin(trigger, None);
        assert_eq!(menu.release(pt(190., 346.), None), Release::Stay);
        assert_eq!(menu.release(pt(190., 292.), Some(0)), Release::Stay);

        menu.begin(trigger, None);
        assert!(menu.point_at(pt(190., 315.), Some(1)));
        assert_eq!(menu.release(pt(190., 292.), Some(0)), Release::Choose(0));
        assert_eq!(menu.release(pt(190., 292.), Some(0)), Release::Stay);
        menu.begin(pt(190., 292.), Some(0));
        assert_eq!(menu.release(pt(190., 315.), Some(1)), Release::Choose(1));
        menu.begin(pt(190., 315.), Some(1));
        assert_eq!(menu.release(pt(190., 315.), Some(1)), Release::Choose(1));
    }

    #[test]
    fn menu_cancels_outside_or_on_lost_capture_even_before_the_next_frame() {
        let mut menu = ImportMenu::default();
        menu.begin(pt(190., 350.), None);
        assert_eq!(menu.release(pt(340., 345.), None), Release::Cancel);
        menu.begin(pt(190., 315.), Some(1));
        assert_eq!(menu.release(pt(340., 315.), None), Release::Cancel);
        let live = menu.begin(pt(190., 350.), None);
        live.set(false);
        assert!(menu.cancelled());
        assert_eq!(menu.release(pt(190., 292.), Some(0)), Release::Cancel);

        let mut editor = Editor::default();
        menu.begin(pt(190., 315.), Some(1)).set(false);
        editor.menu = Some(menu);
        editor.advance(Instant::now(), false);
        assert!(editor.menu.is_none());
    }

    #[test]
    fn keyboard_tracks_home_end_and_wrap_until_the_pointer_really_moves() {
        let mut menu = ImportMenu::default();
        let at = pt(190., 292.);
        assert!(menu.point_at(at, Some(0)));
        menu.navigate("end");
        assert_eq!(menu.selected, Some(1));
        assert!(!menu.point_at(at, Some(0)));
        assert_eq!(menu.selected, Some(1));
        for (key, index) in [("down", 0), ("up", 1), ("home", 0), ("up", 1)] {
            menu.navigate(key);
            assert_eq!(menu.selected, Some(index));
        }
        assert!(menu.point_at(pt(193., 292.), Some(0)));
        assert!(menu.point_at(pt(400., 292.), None));
        assert_eq!(menu.selected, None);
    }

    #[test]
    fn open_menu_blocks_input_and_route_changes_without_losing_selection() {
        let mut form = State::default();
        let mut e = Editor {
            address: "https://relay.example/t/demo_1234".into(),
            routes: vec!["https://direct.example".into()],
            ..Default::default()
        };
        e.menu = Some(ImportMenu::default());
        e.select_route(0);
        assert_eq!(e.address, "https://relay.example/t/demo_1234");
        form.editor = Some(e);
        form.focus = Some(Field::HostAddress);
        assert!(form.active_line().is_none());
        assert!(form.blocks_text_input());
        form.editor.as_mut().unwrap().menu = None;
        assert!(form.active_line().is_some());
    }
}
