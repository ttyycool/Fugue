use super::*;

fn size_label(n: u64) -> String {
    if n >= 1_048_576 {
        format!("{:.1} MB", n as f64 / 1_048_576.)
    } else if n >= 1024 {
        format!("{:.1} KB", n as f64 / 1024.)
    } else {
        format!("{n} B")
    }
}

// Windows RPC listings use native separators. Keep literal backslashes in Unix filenames.
fn normalize_paths(listing: &mut Value) {
    let root = listing["root"].as_str().unwrap_or_default();
    if !(root.starts_with("\\\\") || root.as_bytes().get(1) == Some(&b':')) {
        return;
    }
    let fix = |item: &mut Value| {
        if let Some(Value::String(path)) = item.get_mut("rel_path") {
            if path.contains('\\') {
                *path = path.replace('\\', "/");
            }
        }
    };
    fix(listing);
    if let Some(entries) = listing["entries"].as_array_mut() {
        entries.iter_mut().for_each(fix);
    }
}
impl Inspector {
    pub(super) fn accept_listing(&mut self, mut listing: Value) {
        normalize_paths(&mut listing);
        if self
            .data
            .listing
            .as_ref()
            .is_none_or(|prev| prev["rel_path"] != listing["rel_path"])
        {
            self.files_scroll = Default::default();
        }
        if let Some(rel) = listing["rel_path"].as_str() {
            self.data.requested_dir = rel.to_owned();
        }
        self.data.listing = Some(listing);
    }
    fn entries(&self) -> &[Value] {
        self.data
            .listing
            .as_ref()
            .and_then(|d| d["entries"].as_array())
            .map_or(&[], Vec::as_slice)
    }
    fn matches_in_folder(&self) -> Vec<usize> {
        self.entries()
            .iter()
            .enumerate()
            .filter_map(|(k, e)| {
                e["rel_path"].as_str()?;
                self.matches(e["name"].as_str()?).then_some(k)
            })
            .collect()
    }
}

#[derive(PartialEq, Debug, Clone, Copy)]
pub(super) enum Glyph {
    Folder,
    Document,
    Source,
    Config,
    Text,
}
fn file_style(name: &str, folder: bool, p: Palette, c: Colors, dark: bool) -> (Glyph, Hsla) {
    if folder {
        return (Glyph::Folder, c.blue);
    }
    let ext = std::path::Path::new(name)
        .extension()
        .and_then(|x| x.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();
    let glyph = match ext.as_str() {
        "swift" | "rs" | "ts" | "tsx" | "js" | "jsx" | "py" => Glyph::Source,
        "json" | "toml" | "yaml" | "yml" => Glyph::Config,
        "txt" | "md" => Glyph::Text,
        _ => Glyph::Document,
    };
    let color = match ext.as_str() {
        "swift" => rgb(if dark { 0xfbbf24 } else { 0xd97706 }).into(),
        "rs" => c.red,
        "ts" | "tsx" => c.blue,
        "py" | "sh" | "zsh" => c.green,
        _ => p.muted,
    };
    (glyph, color)
}
pub(super) fn icon(glyph: Glyph, color: Hsla, size: f32, outline: bool) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let at =
                |x: f32, y: f32| b.origin + gpui::point(px(x * size / 16.), px(y * size / 16.));
            let mut path = if glyph == Glyph::Folder && !outline {
                gpui::PathBuilder::fill()
            } else {
                gpui::PathBuilder::stroke(px(size * 0.071))
            };
            match glyph {
                Glyph::Folder => {
                    path.move_to(at(1., 4.));
                    path.curve_to(at(2.5, 2.6), at(1., 2.6));
                    path.line_to(at(6., 2.6));
                    path.line_to(at(7.6, 4.2));
                    path.line_to(at(13.6, 4.2));
                    path.curve_to(at(15., 5.6), at(15., 4.2));
                    path.line_to(at(15., 12.));
                    path.curve_to(at(13.5, 13.5), at(15., 13.5));
                    path.line_to(at(2.5, 13.5));
                    path.curve_to(at(1., 12.), at(1., 13.5));
                    path.line_to(at(1., 4.));
                    if outline {
                        path.move_to(at(1., 6.2));
                        path.line_to(at(15., 6.2));
                    }
                }
                Glyph::Config => {
                    for sign in [-1., 1.] {
                        let q = |x: f32, y| at(8. + sign * x, y);
                        path.move_to(q(2., 2.));
                        path.curve_to(q(4., 4.), q(4., 2.));
                        path.line_to(q(4., 6.));
                        path.curve_to(q(6., 8.), q(4., 8.));
                        path.curve_to(q(4., 10.), q(4., 8.));
                        path.line_to(q(4., 12.));
                        path.curve_to(q(2., 14.), q(4., 14.));
                    }
                }
                Glyph::Text => {
                    for (y, end) in [(3., 14.), (6.3, 11.), (9.6, 14.), (13., 9.)] {
                        path.move_to(at(2., y));
                        path.line_to(at(end, y));
                    }
                }
                Glyph::Source | Glyph::Document => {
                    path.move_to(at(3., 2.5));
                    path.curve_to(at(4., 1.5), at(3., 1.5));
                    path.line_to(at(9., 1.5));
                    path.line_to(at(13., 5.5));
                    path.line_to(at(13., 13.5));
                    path.curve_to(at(12., 14.5), at(13., 14.5));
                    path.line_to(at(4., 14.5));
                    path.curve_to(at(3., 13.5), at(3., 14.5));
                    path.line_to(at(3., 2.5));
                    path.move_to(at(9., 1.5));
                    path.line_to(at(9., 5.5));
                    path.line_to(at(13., 5.5));
                    if glyph == Glyph::Source {
                        for y in [8., 10.6] {
                            path.move_to(at(5., y));
                            path.line_to(at(11., y));
                        }
                    }
                }
            }
            if let Ok(path) = path.build() {
                w.paint_path(path, color)
            }
        },
    )
    .size(px(size))
    .flex_none()
}

impl Agents {
    fn crumbs(&self, p: Palette, c: Colors, cx: &Context<Self>) -> impl IntoElement {
        let listing = self.inspector.data.listing.as_ref().unwrap();
        let zh = self.language.is_chinese();
        let root = listing["root"]
            .as_str()
            .map(basename)
            .filter(|s| !s.is_empty())
            .or_else(|| self.current().map(|r| r.group.as_str()))
            .unwrap_or(if zh { "工作区" } else { "Workspace" })
            .to_owned();
        let dir = listing["rel_path"].as_str().unwrap_or_default();
        let parent = dir.rsplit_once('/').map_or("", |s| s.0).to_owned();
        let theme = self.theme;
        let mut trail = div()
            .id("agents-crumbs")
            .flex_1()
            .min_w_0()
            .flex()
            .items_center()
            .gap(px(4.))
            .overflow_x_scroll();
        let mut path = String::new();
        for (k, part) in std::iter::once(root.as_str())
            .chain(dir.split('/').filter(|part| !part.is_empty()))
            .enumerate()
        {
            if k != 0 {
                if !path.is_empty() {
                    path.push('/');
                }
                path.push_str(part);
                trail = trail.child(div().text_size(px(11.)).text_color(c.weak).child("/"));
            }
            let current = path == dir;
            let next = path.clone();
            trail = trail.child(
                div()
                    .id(("crumb", k))
                    .whitespace_nowrap()
                    .flex_none()
                    .font_weight(if current || k == 0 {
                        FontWeight::SEMIBOLD
                    } else {
                        FontWeight::MEDIUM
                    })
                    .text_color(if current { p.ink } else { p.muted })
                    .child(part.to_owned())
                    .on_click(
                        cx.listener(move |v, _, _, cx| v.inspect(Query::Files(next.clone()), cx)),
                    ),
            );
        }
        div()
            .h(px(if dir.is_empty() { 30. } else { 38. }))
            .w_full()
            .px(px(10.))
            .flex()
            .items_center()
            .gap(px(6.))
            .flex_none()
            .border_b_1()
            .border_color(c.border)
            .text_size(px(11.5))
            .when(!dir.is_empty(), |s| {
                s.child(
                    tool("agents-up", p)
                        .size(px(24.))
                        .tooltip(move |_, cx| {
                            update_notice::detail(
                                if zh {
                                    "返回上一级"
                                } else {
                                    "Go to parent folder"
                                },
                                theme,
                                cx,
                            )
                        })
                        .child(crate::chrome::chevron("left", 10.5))
                        .on_click(cx.listener(move |v, _, _, cx| {
                            v.inspect(Query::Files(parent.clone()), cx)
                        })),
                )
            })
            .child(trail)
    }

    pub(super) fn folder_message(&self, failed: bool, p: Palette, c: Colors) -> gpui::AnyElement {
        let zh = self.language.is_chinese();
        let remote = self.current().is_some_and(|r| r.key.host.is_some());
        let (title, hint) = if failed {
            let title = match (zh, remote) {
                (true, true) => "暂无法读取远端目录",
                (true, false) => "暂无法读取本地目录",
                (false, true) => "Cannot read remote folder",
                _ => "Cannot read local folder",
            };
            (title, if zh { "点此重试" } else { "Click to retry" })
        } else if self.inspector.filter.text.trim().is_empty() {
            if zh {
                ("目录为空", "当前路径下没有可显示的文件。")
            } else {
                ("Empty folder", "There are no files to show here.")
            }
        } else if zh {
            ("没有匹配的文件", "尝试更换搜索关键词。")
        } else {
            ("No matching files", "Try a different search term.")
        };
        div()
            .size_full()
            .flex()
            .flex_col()
            .items_center()
            .justify_center()
            .gap(px(8.))
            .p(px(24.))
            .text_center()
            .child(
                div()
                    .relative()
                    .child(icon(Glyph::Folder, c.weak, 24., true))
                    .when(failed, |s| {
                        s.child(
                            div()
                                .absolute()
                                .right(px(-3.))
                                .bottom(px(-3.))
                                .rounded_full()
                                .bg(c.bg)
                                .size(px(13.))
                                .text_size(px(11.))
                                .line_height(px(13.))
                                .text_color(c.weak)
                                .child("?"),
                        )
                    }),
            )
            .child(
                div()
                    .text_color(p.ink)
                    .text_size(px(12.5))
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(title),
            )
            .child(
                div()
                    .max_w(px(260.))
                    .text_size(px(11.5))
                    .text_color(c.weak)
                    .child(hint),
            )
            .into_any_element()
    }

    pub(super) fn files(
        &self,
        width: f32,
        p: Palette,
        c: Colors,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let i = &self.inspector;
        let indices = i.matches_in_folder();
        let theme = self.theme;
        let zh = self.language.is_chinese();
        let content = if indices.is_empty() {
            self.folder_message(false, p, c)
        } else {
            gpui::uniform_list(
                "agents-files",
                indices.len(),
                cx.processor(move |v, range: std::ops::Range<usize>, w, cx| {
                    range
                        .filter_map(|idx| {
                            let k = *indices.get(idx)?;
                            let entry = v.inspector.entries().get(k)?;
                            let name = entry["name"].as_str()?;
                            let rel = entry["rel_path"].as_str()?.to_owned();
                            let cite = rel.clone();
                            let folder = entry["is_dir"] == true;
                            let (glyph, color) = file_style(name, folder, p, c, theme.dark);
                            let size = size_label(entry["size"].as_u64().unwrap_or(0));
                            let trailing = if folder {
                                12.
                            } else {
                                (size.len() as f32 * 6.).max(22.)
                            };
                            let title = caption::middle_label(
                                w,
                                name,
                                12.,
                                (width - 70. - trailing).max(24.),
                            );
                            Some(
                                div().h(px(29.)).w_full().child(
                                    div()
                                        .id(("agents-file", k))
                                        .group("agents-entry")
                                        .h(px(27.))
                                        .relative()
                                        .w_full()
                                        .rounded(px(7.))
                                        .flex()
                                        .items_center()
                                        .px(px(9.))
                                        .gap(px(8.))
                                        .hover(move |s| s.bg(p.hover))
                                        .text_size(px(12.))
                                        .text_color(p.ink)
                                        .child(icon(glyph, color, 16., false))
                                        .child(
                                            div()
                                                .flex_1()
                                                .min_w_0()
                                                .overflow_hidden()
                                                .whitespace_nowrap()
                                                .when(folder, |s| s.font_weight(FontWeight::MEDIUM))
                                                .child(title),
                                        )
                                        .when(folder, |s| {
                                            s.child(
                                                div()
                                                    .text_color(c.weak)
                                                    .child(crate::chrome::chevron("right", 9.5)),
                                            )
                                        })
                                        .when(!folder, |s| {
                                            s.child(
                                                div()
                                                    .flex_none()
                                                    .font_family("Consolas")
                                                    .text_size(px(10.5))
                                                    .text_color(c.weak)
                                                    .group_hover("agents-entry", |s| s.opacity(0.))
                                                    .child(size),
                                            )
                                            .child(
                                                div()
                                                    .id(("agents-file-cite", k))
                                                    .absolute()
                                                    .right(px(9.))
                                                    .top(px(2.5))
                                                    .size(px(22.))
                                                    .flex()
                                                    .items_center()
                                                    .justify_center()
                                                    .opacity(0.)
                                                    .group_hover("agents-entry", |s| s.opacity(1.))
                                                    .rounded(px(5.))
                                                    .bg(c.track)
                                                    .text_color(p.muted)
                                                    .text_size(px(10.5))
                                                    .font_weight(FontWeight::MEDIUM)
                                                    .tooltip(move |_, cx| {
                                                        update_notice::detail(
                                                            if zh {
                                                                "引用此文件到输入框"
                                                            } else {
                                                                "Cite file"
                                                            },
                                                            theme,
                                                            cx,
                                                        )
                                                    })
                                                    .child("@")
                                                    .on_click(cx.listener(move |v, _, _, cx| {
                                                        cx.stop_propagation();
                                                        v.cite(&cite, None, cx)
                                                    })),
                                            )
                                        })
                                        .on_click(cx.listener(move |v, _, _, cx| {
                                            if folder {
                                                v.inspector.blur();
                                                v.inspector.filter = Draft::filter();
                                                v.inspect(Query::Files(rel.clone()), cx);
                                            } else {
                                                v.inspect(Query::Preview(rel.clone()), cx);
                                            }
                                        })),
                                ),
                            )
                        })
                        .collect::<Vec<_>>()
                }),
            )
            .track_scroll(i.files_scroll.clone())
            .size_full()
            .into_any_element()
        };
        div()
            .size_full()
            .flex()
            .flex_col()
            .child(self.crumbs(p, c, cx))
            .child(self.filter_box(None, p, c, cx))
            .child(
                div()
                    .flex_1()
                    .min_h_0()
                    .w_full()
                    .px(px(8.))
                    .py(px(6.))
                    .child(content),
            )
            .into_any_element()
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn folder_sample(&self) -> (String, Vec<String>, bool, bool) {
        let i = &self.inspector;
        (
            i.data
                .listing
                .as_ref()
                .and_then(|l| l["rel_path"].as_str())
                .unwrap_or_default()
                .to_owned(),
            i.matches_in_folder()
                .into_iter()
                .map(|k| i.entries()[k]["name"].as_str().unwrap().to_owned())
                .collect(),
            i.data.error[1],
            i.data.pending[1].is_some(),
        )
    }
    pub(in crate::workspace_view) fn sample_missing_folder(&mut self, cx: &mut Context<Self>) {
        self.inspect(Query::Files("app/later".into()), cx)
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn windows_paths_are_consistent_for_navigation_and_citation() {
        let mut listing = json!({"root":r"D:\repo","rel_path":r"src\ui","entries":[{"rel_path":r"src\ui\view.rs"}]});
        normalize_paths(&mut listing);
        assert_eq!(listing["rel_path"], "src/ui");
        assert_eq!(listing["entries"][0]["rel_path"], "src/ui/view.rs");
        let mut other = json!({"root":"/repo","entries":[{"rel_path":r"literal\name"}]});
        normalize_paths(&mut other);
        assert_eq!(other["entries"][0]["rel_path"], r"literal\name");
    }
    #[test]
    fn extensions_match_deck_file_symbols_and_colors() {
        for dark in [true, false] {
            let p = palette(dark);
            let c = colors(dark);
            let style = |n| file_style(n, false, p, c, dark);
            assert_eq!(style("Main.RS"), (Glyph::Source, c.red));
            assert_eq!(style("app.tsx"), (Glyph::Source, c.blue));
            assert_eq!(style("app.sh"), (Glyph::Document, c.green));
            assert_eq!(style("config.yaml"), (Glyph::Config, p.muted));
            assert_eq!(style("notes.md"), (Glyph::Text, p.muted));
            assert_eq!(
                file_style("test.rs", true, p, c, dark),
                (Glyph::Folder, c.blue)
            );
        }
    }
    #[test]
    fn file_sizes_change_units_at_binary_boundaries() {
        assert_eq!(size_label(1023), "1023 B");
        assert_eq!(size_label(1536), "1.5 KB");
        assert_eq!(size_label(1048576), "1.0 MB");
    }
}
