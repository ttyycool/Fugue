//! Per-destination side chat. Reads can be superseded by a mutation, never
//! the other way around. The terminal is authoritative for the open chat.
use super::*;

const GRACE: Duration = Duration::from_secs(15);

#[derive(Default)]
pub(super) struct Remote {
    pending: Option<Uuid>,
    writing: bool,
    last: Option<Instant>,
    dismissed: Option<(Option<String>, String, Instant)>,
    pub(super) sending: Option<String>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(super) fixture: bool,
}

pub(super) fn same(a: &str, b: &str) -> bool {
    let squeeze = |s: &str| s.chars().filter(|c| !c.is_whitespace()).collect::<String>();
    let (a, b) = (squeeze(a), squeeze(b));
    match b.strip_suffix('…') {
        Some(prefix) => !prefix.is_empty() && a.starts_with(prefix),
        None => a == b,
    }
}

fn warning(ask: bool, reason: Option<&str>, zh: bool) -> &'static str {
    match (ask, reason, zh) {
        (_, Some("blocked"), true) => "请先处理终端里等待确认的请求",
        (_, Some("blocked"), false) => "Resolve the pending confirmation in the terminal first.",
        (false, _, true) => "没能关闭这段顺便问，请到终端里关闭",
        (false, _, false) => "Could not close the side chat. Close it in the terminal.",
        (_, Some("gone"), true) => "终端里的这段顺便问已经关闭，没有发送",
        (_, Some("gone"), false) => "The side chat has closed. Your question was not sent.",
        (_, Some("input"), true) => "没能输入到终端的 /btw 输入框，没有发送",
        (_, Some("input"), false) => "Could not enter the question in the terminal’s /btw field.",
        (_, Some("unsent"), true) => "内容还在终端的 /btw 输入框里，没有发出",
        (_, Some("unsent"), false) => "The unsent question is still in the terminal’s /btw field.",
        (_, _, true) => "没能确认是否发出，请先看一下终端再重发",
        (_, _, false) => "Delivery is uncertain. Check the terminal before retrying.",
    }
}

impl Item {
    fn apply(&mut self, card: Card) {
        self.state = State::parse(&card.latest.state);
        self.question.clone_from(&card.latest.question);
        self.answer.clone_from(&card.latest.answer);
        self.open = card.panel_open;
        self.partial = card.partial;
        self.awaiting_server = false;
        self.server = Some(card);
    }

    pub(super) fn chat(&self) -> bool {
        self.server.as_ref().is_some_and(|c| c.chat)
    }

    pub(super) fn asks(&self) -> bool {
        self.server.as_ref().is_some_and(|c| c.chat && c.asks)
    }
}

impl State {
    pub(super) fn parse(state: &str) -> Self {
        match state {
            "answered" => Self::Answered,
            "asking" => Self::Asking,
            _ => Self::Unanswered,
        }
    }
}

impl Questions {
    pub(in crate::workspace_view::deck::composer) fn writing(&self) -> bool {
        self.remote.writing
    }

    fn due(&self, changed: bool) -> bool {
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if self.remote.fixture {
            return false;
        }
        let active = self.list.back().is_some_and(|i| {
            i.state == State::Asking
                || i.open
                || i.server.as_ref().is_some_and(|c| c.chat || c.streaming)
        });
        let interval = if active {
            Duration::from_millis(400)
        } else {
            Duration::from_secs(3)
        };
        self.remote.pending.is_none()
            && (changed || self.remote.last.is_none_or(|t| t.elapsed() >= interval))
    }

    fn begin(&mut self, write: bool) -> Uuid {
        let token = Uuid::new_v4();
        self.remote.pending = Some(token);
        self.remote.writing = write;
        self.remote.last = Some(Instant::now());
        token
    }

    fn finish(&mut self, token: Uuid) -> bool {
        if self.remote.pending != Some(token) {
            return false;
        }
        self.remote.pending = None;
        self.remote.writing = false;
        true
    }

    fn restore(&mut self) {
        if let Some(text) = self.remote.sending.take() {
            let field = self.follow.get_or_insert_with(|| Box::new(Draft::filter()));
            if field.text.is_empty() && field.line.composition_id().is_none() {
                field.line.commit(&mut field.text, None, &text, false);
            }
        }
    }

    // Return an ID when a question was dismissed before its first poll
    // resolved. Only dismiss the corresponding terminal card.
    fn receive(&mut self, told: Option<Card>, chats: bool) -> (bool, Option<String>) {
        if let Some((id, question, time)) = &mut self.remote.dismissed {
            if id.is_none() && time.elapsed() > GRACE {
                self.remote.dismissed = None;
            } else if let Some(card) = &told {
                if id.as_ref() == Some(&card.id) {
                    return (false, None);
                }
                if id.is_none() && same(question, &card.latest.question) {
                    *id = Some(card.id.clone());
                    return (false, chats.then(|| card.id.clone()));
                }
            }
        }
        let known = told.as_ref().and_then(|card| {
            self.list
                .iter()
                .position(|i| i.server.as_ref().is_some_and(|c| c.id == card.id))
        });
        let mut index = known;
        let mut changed = false;
        let last_index = self.list.len().saturating_sub(1);
        if let Some(sent) = self.list.back_mut().filter(|i| i.server.is_none()) {
            if known.is_none()
                && told
                    .as_ref()
                    .is_some_and(|c| same(&sent.question, &c.latest.question))
            {
                index = Some(last_index);
            } else if sent.asked.elapsed() < GRACE {
                return (false, None);
            } else if sent.state == State::Asking {
                sent.close();
                changed = true;
            }
            if told.is_none() {
                return (changed, None);
            }
        }
        let Some(card) = told else {
            if chats && !self.list.is_empty() {
                self.list.clear();
                self.blur();
                return (true, None);
            }
            return (false, None);
        };
        if index.is_none() && card.followed && !card.chat && !card.panel_open {
            if chats && !self.list.is_empty() {
                self.list.clear();
                self.blur();
                return (true, None);
            }
            return (changed, None);
        }
        if let Some(i) = index {
            if self.list[i].server.as_ref() == Some(&card) && (!chats || self.list.len() == 1) {
                return (changed, None);
            }
        }
        let mut item = index
            .and_then(|i| self.list.remove(i))
            .unwrap_or_else(|| Item::new(card.latest.question.clone(), true));
        if known.is_none() || !card.asks {
            self.blur();
        }
        item.apply(card);
        if chats {
            self.list.clear();
        } else {
            for old in &mut self.list {
                old.close();
            }
            if self.list.len() >= 3 {
                self.list.pop_front();
            }
        }
        self.list.push_back(item);
        (true, None)
    }
}

impl Agents {
    pub(super) fn poll_side(
        &mut self,
        dest: Destination,
        route: Route,
        changed: bool,
        cx: &mut Context<Self>,
    ) {
        let Some(d) = self.composer.draft() else {
            return;
        };
        let due = !d.pending && d.side.due(changed);
        if changed || self.thread.side_id != d.side.list.back().map(|i| i.id) {
            self.refresh_remote_side(cx);
        }
        if due {
            self.side_rpc(dest, route, Request::Read, cx);
        }
    }

    pub(super) fn refresh_remote_side(&mut self, cx: &mut Context<Self>) {
        let item = self.composer.draft().and_then(|d| d.side.list.back());
        self.thread.side_id = item.map(|i| i.id);
        self.thread.side_panel = item.is_some_and(|i| i.open && !i.chat());
        self.refresh_side_text();
        cx.notify();
    }

    pub(super) fn dismiss_remote_side(&mut self, id: Uuid, route: Route, cx: &mut Context<Self>) {
        let Some(dest) = self.composer.active.clone() else {
            return;
        };
        let Some(d) = self.composer.draft_mut() else {
            return;
        };
        if d.pending || d.side.writing() || !d.side.list.back().is_some_and(|i| i.id == id) {
            return;
        }
        let item = d.side.list.pop_back().unwrap();
        let server = item.server.map(|c| c.id);
        d.side.remote.dismissed = Some((server.clone(), item.question, Instant::now()));
        d.side.blur();
        let request = if route.chats {
            server.map(Request::Dismiss)
        } else {
            item.open.then_some(Request::Close)
        };
        self.refresh_remote_side(cx);
        if let Some(request) = request {
            self.side_rpc(dest, route, request, cx);
        }
    }

    pub(super) fn ask_side(&mut self, id: Uuid, cx: &mut Context<Self>) {
        let Some(dest) = self.composer.active.clone() else {
            return;
        };
        let Some(agent) = &dest.agent else {
            return;
        };
        let Some(pane) = self.current().and_then(|r| r.pane.upgrade()) else {
            return;
        };
        if pane.agent().as_ref() != Some(agent) {
            return;
        }
        let Some(route) = pane.side_route(agent).filter(|r| r.chats) else {
            return;
        };
        let Some(d) = self.composer.draft_mut() else {
            return;
        };
        if d.pending || d.side.writing() {
            return;
        }
        let Some(card) = d
            .side
            .list
            .back()
            .filter(|i| i.id == id && i.asks())
            .and_then(|i| i.server.as_ref())
        else {
            return;
        };
        let Some(input) = d.side.follow.as_mut() else {
            return;
        };
        let text = input.text.trim().to_owned();
        if text.is_empty() || input.line.composition_id().is_some() {
            return;
        }
        let request = Request::Ask(card.id.clone(), text.clone());
        d.side.remote.sending = Some(text);
        **input = Draft::filter();
        self.side_rpc(dest, route, request, cx);
        self.refresh_remote_side(cx);
    }

    fn side_rpc(&mut self, dest: Destination, route: Route, op: Request, cx: &mut Context<Self>) {
        let Some(d) = self.composer.drafts.get_mut(&dest) else {
            return;
        };
        let write = !matches!(op, Request::Read);
        let ask = matches!(op, Request::Ask(..));
        let token = d.side.begin(write);
        let chats = route.chats;
        let worker = route.clone();
        let job = crate::remote::runtime().spawn_blocking(move || worker.call(op));
        cx.spawn(async move |weak, cx| {
            let reply = job.await.ok().flatten();
            let _ = weak.update(cx, |v, cx| {
                let Some(d) = v.composer.drafts.get_mut(&dest) else {
                    return;
                };
                let q = &mut d.side;
                if !q.finish(token) || (!write && d.pending) {
                    return;
                }
                let refused = reply.as_ref().and_then(|r| r.refused.as_deref());
                let failed = write && (reply.is_none() || refused.is_some());
                let message = failed.then(|| warning(ask, refused, v.language.is_chinese()));
                if failed {
                    if ask {
                        q.restore();
                    } else {
                        q.remote.dismissed = None;
                        q.remote.last = None;
                    }
                }
                q.remote.sending = None;
                let (changed, dismiss) = match reply {
                    Some(Reply {
                        side_question,
                        chats: reported,
                        ..
                    }) => q.receive(side_question, reported.unwrap_or(chats)),
                    None => (false, None),
                };
                if v.composer.active.as_ref() == Some(&dest) {
                    if changed || write {
                        v.refresh_remote_side(cx);
                    }
                    if let Some(text) = message {
                        v.side_warning(text, cx);
                    }
                }
                if let Some(id) = dismiss {
                    v.side_rpc(dest, route, Request::Dismiss(id), cx);
                }
            });
        })
        .detach();
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn sample_side_chat(
        &mut self,
        wait: bool,
        cx: &mut Context<Self>,
    ) {
        let pane = self.current().unwrap().pane.upgrade().unwrap();
        assert!(pane
            .side_route(&pane.agent().unwrap())
            .is_some_and(|r| r.chats));
        let q = &mut self.composer.draft_mut().unwrap().side;
        q.remote.fixture = true;
        q.remote.pending = None;
        let state = if wait { "asking" } else { "answered" };
        let answer = if wait {
            ""
        } else {
            "Use **Ctrl+B** to toggle the sidebar."
        };
        let card: Card = serde_json::from_value(serde_json::json!({
            "id":"isolated-side-sample","chat":true,"asks":true,
            "waits":wait.then_some("turn"),"streaming":wait,"panel_open":false,
            "markdown":true,"partial":false,"followed":false,
            "question":"How do I hide it?","state":state,"answer":answer,
            "exchanges":[
                {"question":"What changed?","state":"answered","answer":"The **sidebar** now remembers its width."},
                {"question":"How do I hide it?","state":state,"answer":answer}
            ]
        })).unwrap();
        assert!(q.receive(Some(card), true).0);
        self.refresh_remote_side(cx);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn card(id: &str, question: &str) -> Card {
        serde_json::from_value(serde_json::json!({
            "id":id, "chat":true, "asks":true, "question":question, "state":"asking", "answer":"",
            "markdown":true, "partial":false, "streaming":true, "panel_open":false, "followed":false,
            "exchanges":[{"question":"earlier","answer":"done","state":"answered"},
                         {"question":question,"answer":"","state":"asking"}]
        })).unwrap()
    }

    #[test]
    fn stale_read_cannot_clear_a_newer_followup() {
        let mut q = Questions::default();
        let read = q.begin(false);
        let ask = q.begin(true);
        assert!(!q.finish(read));
        assert!(q.writing());
        assert!(q.finish(ask));
        assert!(!q.finish(read));
        assert!(!q.writing());
    }

    #[test]
    fn visible_chat_tracks_streaming_and_deduplicates_optimistic_followup() {
        let mut q = Questions::default();
        let mut c = card("a", "Two?");
        assert!(q.receive(Some(c.clone()), true).0);
        let id = q.list[0].id;
        assert!(!q.receive(Some(c.clone()), true).0);
        q.remote.sending = Some("Two ?".into());
        assert_eq!(q.exchanges(&q.list[0]).len(), 2);
        q.remote.sending = Some("Next?".into());
        assert_eq!(q.exchanges(&q.list[0]).len(), 3);
        c.latest.state = "answered".into();
        c.latest.answer = "done".into();
        q.receive(Some(c), true);
        assert_eq!(q.list[0].id, id);
        assert_eq!(q.list[0].answer, "done");
        assert!(q.receive(None, true).0);
        assert!(q.list.is_empty());
    }

    #[test]
    fn grace_ignores_previous_panel_and_binds_truncated_label() {
        let mut q = Questions::default();
        q.asked("新 问题".into(), true);
        let id = q.list[0].id;
        assert!(!q.receive(Some(card("old", "previous")), true).0);
        assert!(!q.receive(None, true).0);
        assert!(q.receive(Some(card("new", "新问…")), true).0);
        assert_eq!(q.list[0].id, id);
        assert!(q.list[0].asks());
        assert!(!same("next", "…"));
    }

    #[test]
    fn early_dismissal_closes_only_the_corresponding_server_chat_once() {
        let mut q = Questions::default();
        q.remote.dismissed = Some((None, "new question".into(), Instant::now()));
        assert_eq!(
            q.receive(Some(card("123", "new q…")), true),
            (false, Some("123".into()))
        );
        assert_eq!(
            q.receive(Some(card("123", "new question")), true),
            (false, None)
        );
        assert!(q.list.is_empty());
        assert!(q.receive(Some(card("456", "new question")), true).0);
    }

    #[test]
    fn refused_followup_preserves_newer_input_and_legacy_panels_survive_empty_reads() {
        let mut q = Questions::default();
        q.remote.sending = Some("retry".into());
        q.restore();
        assert_eq!(q.follow.as_ref().unwrap().text, "retry");
        q.remote.sending = Some("older".into());
        q.restore();
        assert_eq!(q.follow.as_ref().unwrap().text, "retry");
        let mut c = card("a", "first");
        c.chat = false;
        c.asks = false;
        c.panel_open = true;
        q.receive(Some(c), false);
        q.receive(None, false);
        assert_eq!(q.list.len(), 1);
        assert!(!q.list[0].asks());
    }
}
