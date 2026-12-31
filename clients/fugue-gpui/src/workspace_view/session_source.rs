//! The server-backed session model can live in a terminal window or in
//! Agents itself. Only the former has a terminal presenter.
use super::*;
use gpui::{App, Entity, WindowHandle, WindowId};

struct LocalModel(Entity<FugueWorkspace>);
impl gpui::Global for LocalModel {}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum SessionSource {
    Terminal(WindowHandle<FugueWorkspace>),
    Agents(WindowId),
}

impl SessionSource {
    #[cfg(feature = "agents-ui")]
    pub(super) fn install(model: Entity<FugueWorkspace>, cx: &mut App) {
        cx.set_global(LocalModel(model));
    }

    pub(super) fn all(cx: &App) -> Vec<Self> {
        if let Some(model) = cx.try_global::<LocalModel>() {
            return vec![Self::Agents(model.0.read(cx).window_id)];
        }
        cx.windows()
            .into_iter()
            .filter_map(|w| w.downcast::<FugueWorkspace>().map(Self::Terminal))
            .collect()
    }

    pub(super) fn window_id(self) -> WindowId {
        match self {
            Self::Terminal(handle) => handle.window_id(),
            Self::Agents(id) => id,
        }
    }

    fn model(self, cx: &App) -> anyhow::Result<&Entity<FugueWorkspace>> {
        cx.try_global::<LocalModel>()
            .map(|model| &model.0)
            .filter(|model| model.read(cx).window_id == self.window_id())
            .ok_or_else(|| anyhow::anyhow!("Agents session model is no longer available"))
    }

    pub(super) fn read(self, cx: &App) -> anyhow::Result<&FugueWorkspace> {
        match self {
            Self::Terminal(handle) => handle.read(cx),
            Self::Agents(_) => Ok(self.model(cx)?.read(cx)),
        }
    }

    pub(super) fn update<R>(
        self,
        cx: &mut App,
        update: impl FnOnce(&mut FugueWorkspace, Option<&mut Window>, &mut Context<FugueWorkspace>) -> R,
    ) -> anyhow::Result<R> {
        match self {
            Self::Terminal(handle) => handle.update(cx, |v, w, cx| update(v, Some(w), cx)),
            Self::Agents(_) => {
                let model = self.model(cx)?.clone();
                Ok(model.update(cx, |v, cx| update(v, None, cx)))
            }
        }
    }
}
