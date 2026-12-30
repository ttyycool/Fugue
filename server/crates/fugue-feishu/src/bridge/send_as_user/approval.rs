use super::*;
use crate::bridge::messenger::FeishuMessenger;
use futures_util::future::BoxFuture;

pub(super) trait ApprovalChannel: Send + Sync {
    fn request<'a>(&'a self, cfg: &'a FeishuConfigDto, t: &'a Ticket) -> BoxFuture<'a, anyhow::Result<String>>;
    fn update<'a>(&'a self, cfg: &'a FeishuConfigDto, t: &'a Ticket) -> BoxFuture<'a, anyhow::Result<()>>;
}

pub(super) struct FeishuDmCardChannel(pub Arc<dyn FeishuMessenger>);

impl ApprovalChannel for FeishuDmCardChannel {
    fn request<'a>(&'a self, cfg: &'a FeishuConfigDto, t: &'a Ticket) -> BoxFuture<'a, anyhow::Result<String>> {
        Box::pin(async move { self.0.post_card(cfg, &t.actor, "open_id", &card::render(t)).await })
    }

    fn update<'a>(&'a self, cfg: &'a FeishuConfigDto, t: &'a Ticket) -> BoxFuture<'a, anyhow::Result<()>> {
        Box::pin(async move {
            if let Some(id) = &t.card_id {
                self.0.patch_card(cfg, id, &card::render(t)).await?;
            }
            Ok(())
        })
    }
}

impl FeishuService {
    pub(super) fn channel(&self) -> impl ApprovalChannel {
        FeishuDmCardChannel(self.messenger())
    }

    pub(super) fn patch_send_cards(&self, cfg: &FeishuConfigDto, tickets: Vec<Ticket>) {
        let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
        for t in tickets.into_iter().filter(|t| t.matches(cfg) && t.card_id.is_some()) {
            let channel = self.channel();
            let cfg = cfg.clone();
            runtime.spawn(async move {
                if channel.update(&cfg, &t).await.is_err() {
                    tracing::warn!(ticket_id = %t.id, "Could not update personal send confirmation");
                }
            });
        }
    }
}
