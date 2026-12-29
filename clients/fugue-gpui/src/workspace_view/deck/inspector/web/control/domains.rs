//! Consent is scoped to one normalized host for the lifetime of the
//! Agents window. Keep the original destination and thread while waiting.
use super::*;
use std::collections::VecDeque;

struct Ticket {
    key: Uuid,
    host: String,
    owner: Owner,
    expires: Instant,
    request: pipe::Request,
}

#[derive(Default)]
pub(super) struct Domains {
    allowed: HashSet<String>,
    queue: VecDeque<Ticket>,
}
impl Domains {
    pub(super) fn check(&self, url: &str) -> Option<String> {
        let parsed = Url::parse(url).ok()?;
        let host = parsed.host_str()?.to_ascii_lowercase();
        if matches!(host.as_str(), "localhost" | "127.0.0.1" | "[::1]")
            || host.ends_with(".local")
            || self.allowed.contains(&host)
        {
            return None;
        }
        Some(host)
    }
    pub(super) fn ask(&mut self, host: String, owner: Owner, request: pipe::Request) {
        self.queue.push_back(Ticket {
            key: Uuid::new_v4(),
            host,
            owner,
            request,
            expires: Instant::now() + Duration::from_secs(25),
        });
    }
    pub(super) fn prompt(&self) -> Option<(Uuid, &str)> {
        let t = self.queue.front()?;
        Some((t.key, &t.host))
    }
    pub(super) fn decide(&mut self, key: Uuid, allow: bool) -> Option<(Owner, pipe::Request)> {
        if self.queue.front()?.key != key {
            return None;
        }
        let t = self.queue.pop_front()?;
        if t.request.reply.is_closed() {
            return None;
        }
        if Instant::now() >= t.expires {
            let _ = t
                .request
                .reply
                .send(error("external domain approval timed out"));
        } else if allow {
            self.allowed.insert(t.host);
            return Some((t.owner, t.request));
        } else {
            let _ = t.request.reply.send(error(&format!(
                "the user declined access to the external domain {}",
                t.host
            )));
        }
        None
    }
    pub(super) fn ready(&mut self) -> Option<(Owner, pipe::Request)> {
        let n = self
            .queue
            .iter()
            .position(|t| self.allowed.contains(&t.host))?;
        let t = self.queue.remove(n)?;
        Some((t.owner, t.request))
    }
    pub(super) fn expire(&mut self, now: Instant) -> bool {
        let mut changed = false;
        while self
            .queue
            .front()
            .is_some_and(|t| t.request.reply.is_closed() || now >= t.expires)
        {
            let t = self.queue.pop_front().unwrap();
            let _ = t
                .request
                .reply
                .send(error("external domain approval timed out"));
            changed = true;
        }
        changed
    }
    pub(super) fn stop(&mut self) {
        for t in self.queue.drain(..) {
            let _ = t.request.reply.send(error(STOPPED));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn ask(g: &mut Domains, host: &str) -> (Owner, oneshot::Receiver<Value>) {
        let owner = (
            Key {
                host: None,
                pane: Uuid::new_v4(),
            },
            None,
        );
        let (reply, rx) = oneshot::channel();
        g.ask(
            host.into(),
            owner.clone(),
            pipe::Request {
                data: json!({}),
                reply,
            },
        );
        (owner, rx)
    }
    #[test]
    fn local_exceptions_match_deck_and_approval_does_not_cover_subdomains() {
        let mut g = Domains::default();
        for url in [
            "http://127.0.0.1:8000/",
            "https://LOCALHOST",
            "http://[::1]/x",
            "http://Meridian.local:8080",
        ] {
            assert_eq!(g.check(url), None)
        }
        for host in [
            "127.0.0.2",
            "localhost.example",
            "notlocal",
            "a.local.example",
            "example.org",
        ] {
            assert_eq!(g.check(&format!("https://{host}/")).as_deref(), Some(host))
        }
        let (_, rx) = ask(&mut g, "example.org");
        assert!(g.decide(g.prompt().unwrap().0, true).is_some());
        assert_eq!(g.check("https://EXAMPLE.ORG:9000/a"), None);
        assert!(g.check("https://assets.example.org").is_some());
        drop(rx);
    }
    #[test]
    fn approval_is_bound_to_the_visible_prompt_and_the_original_owner() {
        let mut g = Domains::default();
        let (a, _a) = ask(&mut g, "one.test");
        let (b, mut denied) = ask(&mut g, "two.test");
        let (c, _c) = ask(&mut g, "one.test");
        let key = g.prompt().unwrap().0;
        assert_eq!(g.decide(key, true).unwrap().0, a);
        assert!(g.decide(key, true).is_none());
        assert_eq!(g.ready().unwrap().0, c);
        assert_ne!(a, b);
        assert_eq!(g.prompt().unwrap().1, "two.test");
        assert!(g.decide(g.prompt().unwrap().0, false).is_none());
        assert_eq!(denied.try_recv().unwrap()["ok"], false);
        assert!(g.check("https://two.test/").is_some());
    }
    #[test]
    fn cancellation_expiry_and_stop_never_grant_permission() {
        let mut g = Domains::default();
        drop(ask(&mut g, "gone.test"));
        assert!(g.decide(g.prompt().unwrap().0, true).is_none());
        let (_, mut late) = ask(&mut g, "late.test");
        assert!(g.expire(Instant::now() + Duration::from_secs(26)));
        assert_eq!(late.try_recv().unwrap()["ok"], false);
        let (_, mut blocked) = ask(&mut g, "blocked.test");
        g.stop();
        assert_eq!(blocked.try_recv().unwrap()["error"], STOPPED);
        assert!(g.allowed.is_empty() && g.prompt().is_none());
    }
}
