//! The top-level WebView2 load can outlive a Stop, a newer Navigate or a redirect.
//! Only events belonging to the active document may change its progress.
use super::Status;

#[derive(Default, Debug, Copy, Clone, PartialEq, Eq)]
pub(super) enum Load {
    #[default]
    Idle,
    Queued,
    Started(u64),
    Content(u64),
    DomReady(u64),
}

impl Load {
    pub(super) fn progress(self) -> f32 {
        match self {
            Self::Idle => 0.,
            Self::Queued => 0.06,
            Self::Started(_) => 0.12,
            Self::Content(_) => 0.62,
            Self::DomReady(_) => 0.84,
        }
    }
    fn belongs_to(self, id: u64) -> bool {
        matches!(self,Self::Started(n)|Self::Content(n)|Self::DomReady(n) if n==id)
    }
}

#[derive(Debug, Clone)]
pub(super) enum Failure {
    Page(&'static str, &'static str),
    Engine(u32),
}
impl Failure {
    pub(super) fn describe(&self, zh: bool) -> String {
        match self {
            Self::Page(ch, en) => {
                if zh {
                    format!("无法打开页面：{ch}")
                } else {
                    format!("Could not load page: {en}")
                }
            }
            Self::Engine(code) => {
                if zh {
                    format!("无法打开页面：WebView2 暂不可用（{code:#010x}）")
                } else {
                    format!("Could not load page: WebView2 unavailable ({code:#010x})")
                }
            }
        }
    }
}
impl Status {
    pub(super) fn queue(&mut self, url: String) {
        self.url = url;
        self.failure = None;
        self.title.clear();
        self.load = Load::Queued;
    }
    pub(super) fn start(&mut self, id: u64, url: String) {
        // A provisional automatic retry is not a successful navigation.
        // Explicit Go/Reload already cleared the banner in queue().
        if self.url != url {
            self.failure = None;
        }
        self.url = url;
        self.title.clear();
        self.load = Load::Started(id);
    }
    pub(super) fn content(&mut self, id: u64) {
        if self.load == Load::Started(id) {
            self.failure = None;
            self.load = Load::Content(id)
        }
    }
    pub(super) fn ready(&mut self, id: u64) {
        if self.load.belongs_to(id) {
            self.load = Load::DomReady(id)
        }
    }
    pub(super) fn finish(&mut self, id: u64, failure: Option<Failure>) {
        if !self.load.belongs_to(id) {
            return;
        }
        self.load = Load::Idle;
        if failure.is_some() {
            self.title.clear()
        }
        self.failure = failure;
    }
    pub(super) fn sync_document(&mut self, url: Option<String>, title: String) {
        // WebView2 Source and DocumentTitle may still describe the old document.
        // Never replace the pending address or the failed URL used by Retry with it.
        if self.failure.is_some() || matches!(self.load, Load::Queued | Load::Started(_)) {
            return;
        }
        if let Some(url) = url {
            self.url = url;
            self.title = title;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn superseded_navigation_cannot_update_title_progress_or_error() {
        let mut s = Status::default();
        s.start(1, "http://one/".into());
        s.content(1);
        s.sync_document(Some("http://one/".into()), "One".into());
        s.queue("http://two/".into());
        s.sync_document(Some("http://one/".into()), "One".into());
        assert_eq!(s.title, "");
        assert_eq!(s.url, "http://two/");
        s.ready(1);
        s.finish(1, Some(Failure::Page("超时", "Timed out")));
        assert_eq!(s.load, Load::Queued);
        s.start(2, "http://two/".into());
        s.content(1);
        assert_eq!(s.load, Load::Started(2));
        s.content(2);
        s.ready(2);
        s.content(2);
        assert_eq!(s.load, Load::DomReady(2));
        s.finish(2, None);
        assert!(s.failure.is_none());
        assert_eq!(s.load.progress(), 0.);
    }
    #[test]
    fn automatic_retry_preserves_the_error_until_the_page_commits() {
        let mut s = Status::default();
        s.start(1, "http://one/".into());
        s.finish(1, Some(Failure::Page("超时", "Timed out")));
        s.start(2, "http://one/".into());
        s.content(1);
        assert!(s.failure.is_some());
        s.content(2);
        assert!(s.failure.is_none());
    }
    #[test]
    fn stop_ignores_late_failure_and_failed_retry_keeps_its_address() {
        let mut s = Status::default();
        s.start(42, "http://one/".into());
        s.load = Load::Idle;
        s.finish(42, Some(Failure::Page("超时", "Timed out")));
        assert!(s.failure.is_none());
        s.start(43, "http://two/".into());
        s.finish(43, Some(Failure::Page("超时", "Timed out")));
        s.sync_document(Some("http://one/".into()), "One".into());
        assert_eq!(s.url, "http://two/");
        assert_eq!(
            s.failure.as_ref().unwrap().describe(true),
            "无法打开页面：超时"
        );
        s.queue(s.url.clone());
        assert!(s.failure.is_none());
        assert_eq!(s.load, Load::Queued);
    }
}
