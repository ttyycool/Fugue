//! Keep QR credentials out of tickets, logs and persisted state. A DM login
//! has a single poller even when a CLI or Settings is also observing it.
use super::*;
use base64::{engine::general_purpose::STANDARD, Engine};
use chrono::{DateTime, Utc};

const MAX_TRANSIENT_RETRIES: u8 = 3;

pub(super) struct Login {
    generation: u64,
    source: String,
    card_id: Option<String>,
    expires: DateTime<Utc>,
    result: Mutex<Value>,
    /// Serializes poll and cancel, and counts consecutive transient failures.
    polling: tokio::sync::Mutex<u8>,
}

fn missing() -> CliFailure {
    failure("not_found", "login_not_found", "Sign-in expired or no longer available.")
}
fn invalid() -> CliFailure {
    bad("Invalid sign-in QR image.")
}

fn png(input: &Value) -> Result<Option<Vec<u8>>, CliFailure> {
    if input.is_null() {
        return Ok(None);
    }
    let data = STANDARD.decode(input.as_str().ok_or_else(invalid)?).map_err(|_| invalid())?;
    if data.len() > 65536 || !data.starts_with(b"\x89PNG\r\n\x1a\n") {
        return Err(invalid());
    }
    Ok(Some(data))
}

fn pending(v: &Value) -> bool {
    matches!(v["status"].as_str(), Some("pending" | "scanned"))
}

impl FeishuService {
    fn finish_login(&self, cfg: &FeishuConfigDto, login: &Login, result: Value) {
        let mut status = login.result.lock();
        if !pending(&status) {
            return;
        }
        *status = result;
        if let (Some(id), Ok(rt)) = (&login.card_id, tokio::runtime::Handle::try_current()) {
            let card = card::render_qr_login_card("", &login.source, "", None, &status);
            let (id, cfg, messenger) = (id.clone(), cfg.clone(), self.messenger());
            rt.spawn(async move {
                if messenger.patch_card(&cfg, &id, &card).await.is_err() {
                    tracing::warn!("Could not clear personal sign-in card");
                }
            });
        }
    }

    pub(super) fn cancel_qr_logins(&self, cfg: &FeishuConfigDto) {
        let logins = std::mem::take(&mut *self.send_as_user.active_qr_logins.lock());
        for login in logins.values() {
            self.finish_login(cfg, login, json!({"status":"cancelled"}))
        }
    }

    pub(super) async fn start_qr_login(
        self: &Arc<Self>,
        cfg: &FeishuConfigDto,
        generation: u64,
        mut reply: Value,
        dm: bool,
        block: Option<&str>,
    ) -> Result<Value, CliFailure> {
        let data = png(&reply["qr_png_base64"])?;
        reply.as_object_mut().unwrap().remove("qr_png_base64");
        let id = reply["login_id"].as_str().ok_or_else(missing)?.to_owned();
        let expires: DateTime<Utc> = serde_json::from_value(reply["expires_at"].clone()).map_err(|_| missing())?;
        if expires <= Utc::now() {
            return Err(missing());
        }
        let source = block.map(str::to_owned).unwrap_or_else(|| crate::i18n::l("External CLI without a terminal"));
        let card_id = if dm {
            let owner = policy::owner(cfg)?;
            let messenger = self.messenger();
            let failed =
                || failure("internal_error", "confirmation_failed", "Could not deliver the sign-in QR to your bot DM.");
            let image =
                messenger.upload_image(cfg, "login.png", data.ok_or_else(invalid)?).await.map_err(|_| failed())?;
            if generation != self.send_as_user.generation() {
                return Err(missing());
            }
            self.check_source(block)?;
            let card = card::render_qr_login_card(&id, &source, &expires.to_rfc3339(), Some(&image), &Value::Null);
            Some(messenger.post_card(cfg, &owner, "open_id", &card).await.map_err(|_| failed())?)
        } else {
            None
        };
        let login = Arc::new(Login {
            generation,
            source,
            card_id,
            expires,
            result: Mutex::new(json!({"status":"pending"})),
            polling: Default::default(),
        });
        {
            let _guard = self.config_update.lock();
            let mut active = self.send_as_user.active_qr_logins.lock();
            if generation != self.send_as_user.generation() || active.contains_key(&id) {
                self.finish_login(cfg, &login, json!({"status":"cancelled"}));
                return Err(missing());
            }
            active.insert(id.clone(), login.clone());
        }
        let weak = Arc::downgrade(self);
        let interval = Duration::from_millis(reply["poll_interval_ms"].as_u64().unwrap_or(2000));
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(interval).await;
                let Some(svc) = weak.upgrade() else { return };
                if !pending(&login.result.lock()) {
                    break;
                }
                if dm || Utc::now() >= expires {
                    let _ = svc.advance_login(&id, &login, false).await;
                }
            }
            // Keep the terminal response briefly for a slower foreground observer.
            tokio::time::sleep(Duration::from_secs(60)).await;
            if let Some(svc) = weak.upgrade() {
                svc.send_as_user.active_qr_logins.lock().retain(|_, v| !Arc::ptr_eq(v, &login));
            }
        });
        reply["dm_card_sent"] = json!(dm);
        Ok(reply)
    }

    async fn advance_login(self: &Arc<Self>, id: &str, login: &Login, cancel: bool) -> Result<Value, CliFailure> {
        let mut failures = login.polling.lock().await;
        if !pending(&login.result.lock()) {
            return Ok(login.result.lock().clone());
        }
        let cfg = self.get_config();
        let provider = self.provider(&cfg, login.generation)?;
        let result = if cancel {
            provider.auth_login_cancel(id).await
        } else if Utc::now() >= login.expires {
            Ok(json!({"status":"expired"}))
        } else {
            provider.auth_login_poll(id).await
        };
        match &result {
            Ok(v) if pending(v) => {
                *failures = 0;
                let mut old = login.result.lock();
                if pending(&old) {
                    *old = v.clone();
                }
                return result;
            }
            Err(error)
                if !cancel
                    && login.card_id.is_some()
                    && Utc::now() < login.expires
                    && *failures < MAX_TRANSIENT_RETRIES
                    && error.details.as_ref().and_then(|d| d.get("reason")).and_then(Value::as_str)
                        == Some("upstream_unavailable") =>
            {
                // The single DM poller will retry on the next scheduled tick.
                *failures += 1;
                return Ok(login.result.lock().clone());
            }
            _ => {}
        }
        let terminal = result.as_ref().cloned().unwrap_or_else(|_| json!({"status":"failed"}));
        if !cancel && terminal["status"] != "completed" {
            // Best effort even if the plugin already discarded this login.
            let _ = provider.auth_login_cancel(id).await;
        }
        self.finish_login(&cfg, login, terminal);
        result
    }

    pub(super) async fn poll_qr_login(self: &Arc<Self>, args: &Value, cancel: bool) -> Result<Value, CliFailure> {
        let id = args["login_id"].as_str().ok_or_else(missing)?;
        let login = self.send_as_user.active_qr_logins.lock().get(id).cloned().ok_or_else(missing)?;
        if !cancel && login.card_id.is_some() {
            return Ok(login.result.lock().clone());
        }
        self.advance_login(id, &login, cancel).await
    }

    pub(super) fn handle_qr_cancel(self: &Arc<Self>, action: &FeishuInboundCardAction) -> Option<Value> {
        let id = action.value_map.get("login_id")?.clone();
        let login = self.send_as_user.active_qr_logins.lock().get(&id)?.clone();
        if !self.is_owner_operator(&action.operator_open_id)
            || login.generation != self.send_as_user.generation()
            || login.card_id.as_deref() != Some(&action.open_message_id)
            || !pending(&login.result.lock())
        {
            return None;
        }
        let svc = self.clone();
        tokio::spawn(async move {
            let _ = svc.advance_login(&id, &login, true).await;
        });
        Some(crate::toast("info", &crate::i18n::l("Cancelling sign-in…")))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rejects_invalid_and_oversize_png() {
        for data in [vec![1; 12], [b"\x89PNG\r\n\x1a\n".as_slice(), &vec![0; 65529]].concat()] {
            assert!(png(&json!(STANDARD.encode(data))).is_err());
        }
        assert!(png(&json!("invalid!")).is_err());
    }
}
