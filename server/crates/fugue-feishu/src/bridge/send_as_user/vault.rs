//! Only sealed records leave this module on disk. The key follows the app secret, so rotating
//! the app secret requires fresh consent. A revoke also invalidates work already in flight.
use super::*;
use crate::bridge::user_oauth::{CallbackOutcome, EnsureResult, UserOAuthRecord};
use crate::private_file::write_private_file;
use base64::{engine::general_purpose::STANDARD, Engine};
use ring::{aead, hkdf};
use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, fs, path::PathBuf};

pub(super) const SCOPES: [&str; 3] = ["im:message", "im:message.send_as_user", "offline_access"];

#[derive(Default, Serialize, Deserialize, Clone)]
struct Entry {
    epoch: u64,
    sealed: Option<String>,
}

pub(super) struct Vault {
    path: PathBuf,
    entries: Option<BTreeMap<String, Entry>>,
}

fn key_id(cfg: &FeishuConfigDto) -> String {
    format!("{}:{}:{}", cfg.domain.api_base_url(), cfg.app_id.trim(), effective_owner_open_id(cfg))
}

fn key(cfg: &FeishuConfigDto) -> aead::LessSafeKey {
    let salt = hkdf::Salt::new(hkdf::HKDF_SHA256, b"fugue/feishu-send-as-user/v1");
    let prk = salt.extract(cfg.app_secret.trim().as_bytes());
    let id = key_id(cfg);
    let info = [id.as_bytes()];
    let okm = prk.expand(&info, &aead::AES_256_GCM).expect("fixed AES key length");
    aead::LessSafeKey::new(okm.into())
}

fn storage_error() -> CliFailure {
    failure("internal_error", "vault_unavailable", "Cannot read or update the private send-as-user vault.")
}

fn unauthorized() -> CliFailure {
    denied("not_authorized", "Authorize personal sending with fugue feishu user-send auth login.")
}

fn has_scopes(rec: &UserOAuthRecord) -> bool {
    let scopes = rec.granted_scope_set();
    SCOPES[..2].iter().all(|s| scopes.contains(*s))
}

impl Vault {
    pub(super) fn new(dir: &Path) -> Self {
        let path = dir.join("secrets/feishu-send-as-user-oauth.json");
        let entries = match fs::symlink_metadata(&path) {
            Ok(m) if m.is_file() => fs::read(&path).ok().and_then(|raw| serde_json::from_slice(&raw).ok()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Some(BTreeMap::new()),
            _ => None,
        };
        Self { path, entries }
    }

    fn entry(&self, cfg: &FeishuConfigDto) -> Result<Entry, CliFailure> {
        Ok(self.entries.as_ref().ok_or_else(storage_error)?.get(&key_id(cfg)).cloned().unwrap_or_default())
    }

    /// Preflight uses identity and expiry only. Do not pass a bearer credential to the card or CLI.
    pub(super) fn display_name(
        &self,
        cfg: &FeishuConfigDto,
        now: chrono::DateTime<chrono::Utc>,
    ) -> Result<Option<String>, CliFailure> {
        let rec = self.read(cfg)?;
        if !rec.is_access_token_valid(now, 300) && !rec.is_refreshable(now, 60) {
            return Err(unauthorized());
        }
        Ok(rec.user_name)
    }

    pub(super) fn read(&self, cfg: &FeishuConfigDto) -> Result<UserOAuthRecord, CliFailure> {
        let entry = self.entry(cfg)?;
        let blob = entry.sealed.ok_or_else(unauthorized)?;
        let mut bytes = STANDARD.decode(blob).map_err(|_| storage_error())?;
        let (nonce, data) = bytes.split_at_mut_checked(12).ok_or_else(storage_error)?;
        let nonce = aead::Nonce::try_assume_unique_for_key(nonce).map_err(|_| storage_error())?;
        let clear =
            key(cfg).open_in_place(nonce, aead::Aad::from(entry.epoch.to_be_bytes()), data).map_err(|_| unauthorized())?;
        let rec: UserOAuthRecord = serde_json::from_slice(clear).map_err(|_| storage_error())?;
        if rec.app_id != cfg.app_id.trim() || rec.domain != cfg.domain || rec.open_id != effective_owner_open_id(cfg) {
            return Err(unauthorized());
        }
        if !has_scopes(&rec) {
            return Err(denied("missing_user_scopes", "Grant im:message and im:message.send_as_user as user permissions."));
        }
        Ok(rec)
    }

    fn write(&mut self, cfg: &FeishuConfigDto, epoch: u64, record: Option<&UserOAuthRecord>) -> Result<(), CliFailure> {
        if self.entry(cfg)?.epoch != epoch {
            return Err(unauthorized());
        }
        let entry = match record {
            Some(rec) => {
                let mut data = serde_json::to_vec(rec).map_err(|_| storage_error())?;
                let nonce: [u8; 12] = rand::random();
                key(cfg)
                    .seal_in_place_append_tag(
                        aead::Nonce::assume_unique_for_key(nonce),
                        aead::Aad::from(epoch.to_be_bytes()),
                        &mut data,
                    )
                    .map_err(|_| storage_error())?;
                Entry { epoch, sealed: Some(STANDARD.encode([nonce.as_slice(), &data].concat())) }
            }
            None => Entry { epoch: epoch.wrapping_add(1), sealed: None },
        };
        let entries = self.entries.as_mut().ok_or_else(storage_error)?;
        // A failed revoke must still deny use in this process. Report the disk failure to the caller.
        let mut next = entries.clone();
        next.insert(key_id(cfg), entry);
        if record.is_none() {
            entries.clone_from(&next);
        }
        let dir = self.path.parent().ok_or_else(storage_error)?;
        fs::create_dir_all(dir).map_err(|_| storage_error())?;
        if !fs::symlink_metadata(dir).is_ok_and(|m| m.is_dir()) {
            return Err(storage_error());
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).map_err(|_| storage_error())?;
        }
        write_private_file(&self.path, &serde_json::to_vec(&next).map_err(|_| storage_error())?)
            .map_err(|_| storage_error())?;
        *entries = next;
        Ok(())
    }
}

impl FeishuService {
    pub(in crate::bridge) fn complete_user_send_login(
        &self,
        rec: UserOAuthRecord,
        requester: &str,
        epoch: u64,
        generation: u64,
    ) -> CallbackOutcome {
        let _change = self.config_update.lock();
        let cfg = self.get_config();
        let fail = |msg: &str| CallbackOutcome { ok: false, message: msg.into(), record: None, warning: None };
        if rec.open_id != requester || requester != effective_owner_open_id(&cfg) || requester.is_empty() {
            return fail("Authorization failed: browser account does not match paired Fugue owner.");
        }
        if policy::owner(&cfg).is_err()
            || rec.app_id != cfg.app_id.trim()
            || rec.domain != cfg.domain
            || generation != self.send_as_user.generation()
        {
            return fail("Authorization expired or revoked.");
        }
        if !has_scopes(&rec) || rec.refresh_token.is_empty() {
            return fail("Grant im:message, im:message.send_as_user and offline_access, then authorize again.");
        }
        if let Err(e) = self.send_as_user.vault.lock().write(&cfg, epoch, Some(&rec)) {
            return fail(&e.message);
        }
        self.user_oauth.bump();
        CallbackOutcome {
            ok: true,
            message: "Personal sending authorized. Each message still needs your confirmation.".into(),
            record: None,
            warning: None,
        }
    }

    pub(super) async fn send_credential(&self, cfg: &FeishuConfigDto, force: bool) -> Result<UserOAuthRecord, CliFailure> {
        let state = &self.send_as_user;
        let generation = state.generation();
        let (observed, epoch) = {
            let vault = state.vault.lock();
            (vault.read(cfg)?, vault.entry(cfg)?.epoch)
        };
        let _flight = self.user_oauth.refresh_flight(&observed).await;
        let latest = state.vault.lock().read(cfg)?;
        if generation != state.generation() {
            return Err(unauthorized());
        }
        let now = self.user_oauth.now();
        if (!force || observed != latest) && latest.is_access_token_valid(now, 300) {
            return Ok(latest);
        }
        if !latest.is_refreshable(now, 60) {
            return Err(unauthorized());
        }
        let next = self.rotate_oauth(&latest, cfg.app_secret.trim()).await.map_err(|_| unauthorized())?;
        let _change = self.config_update.lock();
        let mut vault = state.vault.lock();
        if state.generation() != generation || vault.read(cfg)? != latest || !has_scopes(&next) {
            return Err(unauthorized());
        }
        vault.write(cfg, epoch, Some(&next))?;
        self.user_oauth.bump();
        Ok(next)
    }

    pub(in crate::bridge) async fn keep_user_send_alive(&self, cfg: &FeishuConfigDto) -> bool {
        if policy::owner(cfg).is_err() {
            return false;
        }
        let needed =
            self.send_as_user.vault.lock().read(cfg).is_ok_and(|r| r.needs_keepalive_refresh(self.user_oauth.now()));
        needed && self.send_credential(cfg, true).await.is_ok()
    }

    pub(super) async fn user_send_auth(self: &Arc<Self>, action: &str, args: &Value) -> Result<Value, CliFailure> {
        let state = &self.send_as_user;
        let (generation, cfg) = {
            let _change = self.config_update.lock();
            (state.generation(), self.get_config())
        };
        let now = self.user_oauth.now();
        if action == "auth_revoke" {
            let _change = self.config_update.lock();
            if generation != state.generation() || effective_owner_open_id(&cfg).is_empty() {
                return Err(unauthorized());
            }
            self.invalidate_user_sends(&cfg);
            let mut vault = state.vault.lock();
            let entry = vault.entry(&cfg)?;
            vault.write(&cfg, entry.epoch, None)?;
            self.user_oauth.bump();
            return Ok(json!({"status":"revoked","revoked":entry.sealed.is_some()}));
        }
        if action == "auth_status" {
            let enabled = BridgeSettings::from_config(&cfg).allow_send_as_user;
            let account = state.vault.lock().read(&cfg).ok();
            let authorized =
                account.as_ref().is_some_and(|r| r.is_access_token_valid(now, 300) || r.is_refreshable(now, 60));
            let audit =
                if enabled && policy::owner(&cfg).is_ok() { self.audit_send_scopes(&cfg).await } else { Value::Null };
            return Ok(json!({"status":"auth_status","enabled":enabled,"authorized":authorized,
                "pending":state.tickets.lock().pending_count(), "user_scopes":audit,
                "account":account.map(|r| r.redacted_summary(now))}));
        }
        let owner = policy::owner(&cfg)?;
        match action {
            "auth_login" => {
                let epoch = state.vault.lock().entry(&cfg)?.epoch;
                if args["force"] != true {
                    if let Ok(rec) = self.send_credential(&cfg, false).await {
                        return Ok(json!({"status":"reused","authorized":true,"account":rec.redacted_summary(now)}));
                    }
                }
                let scopes = SCOPES.iter().copied().map(String::from).collect::<Vec<_>>();
                let start = self
                    .begin_oauth(&cfg, owner, scopes.clone(), scopes, epoch, Some(generation))
                    .await
                    .map_err(|_| unauthorized())?;
                let EnsureResult::AuthorizationRequired { auth_url, redirect_uri, expires_at, .. } = start else {
                    return Err(unauthorized());
                };
                Ok(
                    json!({"status":"authorization_required","auth_url":auth_url,"redirect_uri":redirect_uri,"expires_at":expires_at}),
                )
            }
            "auth_refresh" => {
                let rec = self.send_credential(&cfg, true).await?;
                Ok(json!({"status":"refreshed","authorized":true,"account":rec.redacted_summary(now)}))
            }
            _ => Err(bad("Use user-send auth login|status|refresh|revoke.")),
        }
    }
}
