//! Windows uses the same offline Help command as AppKit. Publish the
//! embedded files under the user's cache, never next to an installed exe.
use super::FugueWorkspace;
use gpui::Context;
use std::{
    fs,
    io::Write,
    path::{Path, PathBuf},
};
use url::Url;

const MANUAL: &[(&str, &[u8])] = include!(concat!(env!("OUT_DIR"), "/help_pages.rs"));
const HOME: &[(&str, &[u8])] = &[
    ("index.html", include_bytes!("../../assets/help/index.html")),
    (
        "zh-Hans.html",
        include_bytes!("../../assets/help/zh-Hans.html"),
    ),
];

fn directory() -> anyhow::Result<PathBuf> {
    #[cfg(debug_assertions)]
    if let Some(dir) = std::env::var_os("FUGUE_GPUI_DEV_DIR") {
        return Ok(PathBuf::from(dir).join("Help"));
    }
    Ok(dirs::cache_dir()
        .ok_or_else(|| anyhow::anyhow!("No cache directory"))?
        .join("Fugue")
        .join("Help"))
}

fn publish(root: &Path, chinese: bool) -> anyhow::Result<Url> {
    let reference = root.join("macos");
    fs::create_dir_all(&reference)?;
    for (dir, files) in [(reference.as_path(), MANUAL), (root, HOME)] {
        for &(name, data) in files {
            let target = dir.join(name);
            if fs::read(&target).is_ok_and(|old| old == data) {
                continue;
            }
            // Two windows may request the same language at once.
            let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
            tmp.write_all(data)?;
            tmp.persist(&target)?;
        }
    }
    let page = root.join(if chinese {
        "zh-Hans.html"
    } else {
        "index.html"
    });
    Url::from_file_path(page).map_err(|_| anyhow::anyhow!("Invalid help path"))
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
pub(super) struct Delivered(pub Url);
#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl gpui::Global for Delivered {}

impl FugueWorkspace {
    pub(super) fn open_help(&mut self, cx: &mut Context<Self>) {
        let chinese = self.prefs.language.is_chinese();
        cx.spawn(async move |view, cx| {
            let result = cx
                .background_executor()
                .spawn(async move { publish(&directory()?, chinese) })
                .await;
            let _ = view.update(cx, |this, cx| match result {
                Ok(url) => {
                    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
                    if std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some() {
                        cx.set_global(Delivered(url));
                        return;
                    }
                    cx.open_url(url.as_str());
                }
                Err(error) => {
                    eprintln!("Fugue Help: {error}");
                    this.status_toast = Some((
                        this.tr("Could not open Fugue Help.").into(),
                        std::time::Instant::now(),
                    ));
                    cx.notify();
                }
            });
        })
        .detach();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn both_languages_resolve_all_offline_links_in_non_ascii_paths() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("会话 #1 %");
        for chinese in [false, true] {
            let url = publish(&dir, chinese).unwrap();
            assert_eq!(url.scheme(), "file");
            assert!(url.fragment().is_none());
            let title = if chinese {
                "Fugue 帮助"
            } else {
                "Fugue Help"
            };
            let page = fs::read_to_string(url.to_file_path().unwrap()).unwrap();
            assert!(page.contains(&format!("<title>{title} · Windows</title>")));
            for link in page.split("href=\"").skip(1) {
                let href = link.split('"').next().unwrap();
                let target = url.join(href).unwrap().to_file_path().unwrap();
                assert!(target.is_file() && target.starts_with(&dir), "{href}");
            }
        }
        for &(name, bytes) in MANUAL {
            assert_eq!(fs::read(dir.join("macos").join(name)).unwrap(), bytes);
        }
    }

    #[test]
    fn a_later_open_repairs_missing_or_stale_resources_without_touching_other_files() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        publish(root, false).unwrap();
        let doc = root.join("macos/reference-actions.html");
        fs::remove_file(&doc).unwrap();
        fs::write(root.join("index.html"), "old").unwrap();
        fs::write(root.join("unrelated"), "keep").unwrap();
        publish(root, true).unwrap();
        assert!(fs::read_to_string(doc).unwrap().contains("client.help"));
        assert_eq!(fs::read(root.join("index.html")).unwrap(), HOME[0].1);
        assert_eq!(fs::read_to_string(root.join("unrelated")).unwrap(), "keep");
    }
}
