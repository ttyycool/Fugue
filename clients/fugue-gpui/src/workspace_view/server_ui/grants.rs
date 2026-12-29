//! The server owns the grant list. Use the returned list after revocation,
//! since another client may have changed the same grant in the meantime.
use super::*;
use fugue_feishu::bridge::grants::{
    FeishuCollaboratorGrant as Grant, FeishuCollaboratorScope as Scope,
};

#[derive(Clone)]
pub(super) enum Revoke {
    One(String),
    All,
}

impl Revoke {
    pub(super) fn params(&self) -> Value {
        match self {
            Self::One(id) => json!({"id": id}),
            Self::All => json!({"all": true}),
        }
    }
}

fn title<'a>(g: &'a Grant, language: Language) -> &'a str {
    if g.grantee_open_id == "*" {
        language.text("All group members")
    } else if g.grantee_name.is_empty() {
        &g.grantee_open_id
    } else {
        &g.grantee_name
    }
}

fn summary(g: &Grant, now_ms: i64, language: Language) -> String {
    let scope = language.text(match g.scope {
        Scope::Topic => "This thread",
        Scope::Chat => "This group",
        Scope::Global => "Global",
    });
    let quota = match g.remaining_messages {
        Some(n) => language
            .text("%d msg(s) left")
            .replace("%d", &n.to_string()),
        None => language.text("Unlimited msgs").to_owned(),
    };
    let expiry = match g.expires_at {
        Some(end) => {
            let ms = (end.timestamp_millis() - now_ms).max(1);
            let minutes = (ms + 59_999) / 60_000;
            language
                .text("%d min left")
                .replace("%d", &minutes.to_string())
        }
        None => language.text("No expiry").to_owned(),
    };
    format!("{scope} · {quota} · {expiry}")
}

impl State {
    fn collaborators(&self) -> Option<&[Grant]> {
        let report = self.report.as_ref()?;
        if report.bot.as_ref().ok()?.availability != Availability::Enabled {
            return None;
        }
        Some(&report.collaborators.as_ref().ok()?.grants)
    }

    pub(super) fn can_revoke(&self, target: &Revoke) -> bool {
        self.collaborators().is_some_and(|rows| match target {
            Revoke::One(id) => !id.is_empty() && rows.iter().any(|g| &g.id == id),
            Revoke::All => rows.len() > 1,
        })
    }

    pub(super) fn accept_revocation(&mut self, updated: Collaborators) {
        self.revoke_error = None;
        if let Some(report) = self.report.as_mut() {
            report.collaborators = Ok(updated);
        }
    }
}

impl FugueWorkspace {
    pub(super) fn collaborator_card(&self, cx: &mut Context<Self>) -> Option<gpui::Div> {
        let s = &self.services;
        let rows = s.collaborators().filter(|rows| !rows.is_empty())?;
        let language = self.prefs.language;
        let now = (time::OffsetDateTime::now_utc().unix_timestamp_nanos() / 1_000_000) as i64;
        let t = self.theme();
        let header = div()
            .flex()
            .items_center()
            .py(px(8.))
            .child(
                div()
                    .flex_1()
                    .text_size(px(12.))
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(self.tr("Collaborator Grants")),
            )
            .when(rows.len() > 1, |d| {
                d.child(
                    div()
                        .id("feishu-revoke-all")
                        .text_size(px(11.))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(rgb(0xe45646))
                        .child(self.tr("Revoke All"))
                        .when(s.loading, |d| d.opacity(0.55))
                        .when(!s.loading, |d| {
                            d.cursor_pointer()
                                .hover(|d| d.opacity(0.8))
                                .active(|d| d.opacity(0.6))
                                .on_click(cx.listener(|this, _, _, cx| {
                                    this.service_action(Action::Revoke(Revoke::All), cx);
                                }))
                        }),
                )
            });
        let mut card = self.panel().mt(px(10.)).child(header);
        for (index, grant) in rows.iter().enumerate() {
            let icon = if grant.grantee_open_id == "*" {
                "M7 6a3 3 0 1 0 6 0a3 3 0 1 0 -6 0 M4 17Q4 11 10 11T16 17Z M4 5Q0 7 4 10M16 5Q20 7 16 10M1 16Q1 13 4 13M19 16Q19 13 16 13"
            } else {
                "M9 18A8 8 0 1 1 18 9M7 7a3 3 0 1 0 6 0a3 3 0 1 0 -6 0M5 15Q6 12 10 12M12 15L14 17L19 12"
            };
            card = card.child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(10.))
                    .py(px(10.))
                    .border_t_1()
                    .border_color(t.fg_alpha(0.08))
                    .child(hosts::symbol(icon, t.secondary, 15.))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .flex()
                            .flex_col()
                            .gap(px(2.))
                            .child(
                                div()
                                    .text_size(px(12.))
                                    .font_weight(FontWeight::MEDIUM)
                                    .truncate()
                                    .child(title(grant, language).to_owned()),
                            )
                            .child(self.detail(summary(grant, now, language)).truncate()),
                    )
                    .child(self.button(
                        ("feishu-revoke", index),
                        "Revoke",
                        Action::Revoke(Revoke::One(grant.id.clone())),
                        false,
                        cx,
                    )),
            );
        }
        Some(
            div()
                .child(card)
                .when_some(s.revoke_error.as_ref(), |d, message| {
                    d.child(
                        self.detail(message.clone())
                            .text_color(rgb(0xe45646))
                            .mt(px(8.))
                            .px(px(10.)),
                    )
                }),
        )
    }
}

#[cfg(any(test, feature = "visual-tests"))]
fn examples() -> Collaborators {
    serde_json::from_value(json!({"grants":[
        {"id":"topic-a","granteeOpenID":"ou_a","granteeName":"Alex Chen","scope":"topic",
         "chatID":"oc_demo","remainingMessages":5,"createdAt":0},
        {"id":"chat-b","granteeOpenID":"*","granteeName":"","scope":"chat",
         "chatID":"oc_demo","createdAt":0},
        {"id":"global-c","granteeOpenID":"ou_demo","granteeName":"","scope":"global",
         "chatID":"","remainingMessages":12,"createdAt":0}
    ]}))
    .unwrap()
}

#[cfg(feature = "visual-tests")]
impl State {
    pub(super) fn fixture_revoke(&mut self, params: Value) {
        let grants = self.collaborators().unwrap();
        let mut updated = examples();
        if params == json!({"all":true}) {
            assert!(grants.len() > 1);
            updated.grants.clear();
        } else {
            let id = params["id"].as_str().unwrap();
            assert!(grants.iter().any(|g| g.id == id));
            updated
                .grants
                .retain(|g| g.id != id && grants.iter().any(|old| old.id == g.id));
        }
        self.accept_revocation(updated);
    }
}

#[cfg(all(windows, feature = "visual-tests"))]
impl FugueWorkspace {
    pub(super) fn fixture_grants(&mut self) {
        let s = &mut self.services;
        s.report.as_mut().unwrap().collaborators = Ok(examples());
        s.scroll.scroll_to_bottom();
    }

    pub(in crate::workspace_view) fn check_grants(
        &mut self,
        remaining: usize,
        cx: &mut Context<Self>,
    ) {
        assert_eq!(self.services.collaborators().unwrap().len(), remaining);
        if remaining == 2 {
            assert!(!self.services.can_revoke(&Revoke::One("topic-a".into())));
            self.prefs.language = Language::SimplifiedChinese;
            self.services.scroll.scroll_to_bottom();
            cx.notify();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use Language::{English, SimplifiedChinese};

    #[test]
    fn labels_preserve_scope_name_fallback_and_limits() {
        let rows = examples().grants;
        assert_eq!(title(&rows[0], English), "Alex Chen");
        assert_eq!(title(&rows[1], SimplifiedChinese), "本群全体成员");
        assert_eq!(title(&rows[2], English), "ou_demo");
        assert_eq!(
            summary(&rows[0], 0, English),
            "This thread · 5 msg(s) left · No expiry"
        );
        assert_eq!(
            summary(&rows[1], 0, SimplifiedChinese),
            "本群聊 · 不限条数 · 长期有效"
        );
        assert_eq!(
            summary(&rows[2], 0, English),
            "Global · 12 msg(s) left · No expiry"
        );
    }

    #[test]
    fn wire_expiration_rounds_up_and_never_shows_zero_minutes() {
        let mut value = serde_json::to_value(&examples().grants[0]).unwrap();
        for end in [json!(60.5), json!("2001-01-01T00:01:00.500Z")] {
            value["expiresAt"] = end;
            let g: Grant = serde_json::from_value(value.clone()).unwrap();
            let start = 978307200000;
            assert!(summary(&g, start, English).ends_with("2 min left"));
            assert!(summary(&g, start + 500, English).ends_with("1 min left"));
            assert!(summary(&g, start + 61000, SimplifiedChinese).ends_with("剩余 1 分钟"));
        }
    }

    #[test]
    fn single_and_bulk_revocation_require_a_current_enabled_grant() {
        let mut s = State::default();
        let mut r = Report::empty();
        r.collaborators = Ok(examples());
        s.report = Some(r);
        let one = Revoke::One("topic-a".into());
        assert!(!s.can_revoke(&one));
        s.report.as_mut().unwrap().bot = Bot::new(
            json!({"enabled":true,"app_id":"demo","app_secret":"fixture"}),
            json!({}),
        );
        assert!(s.can_revoke(&one) && s.can_revoke(&Revoke::All));
        assert_eq!(one.params(), json!({"id":"topic-a"}));
        assert_eq!(Revoke::All.params(), json!({"all":true}));
        let mut remaining = examples();
        remaining.grants.drain(..2);
        s.revoke_error = Some("retry".into());
        s.accept_revocation(remaining);
        assert!(s.revoke_error.is_none() && !s.can_revoke(&one) && !s.can_revoke(&Revoke::All));
        assert!(s.can_revoke(&Revoke::One("global-c".into())));
        s.accept_revocation(Collaborators::default());
        assert!(s.collaborators().unwrap().is_empty());
    }
}
