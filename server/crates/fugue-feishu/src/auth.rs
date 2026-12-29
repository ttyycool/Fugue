use anyhow::{anyhow, Result};
use parking_lot::Mutex;
use serde::Deserialize;
use std::time::{Duration, Instant};

struct CachedToken {
    cache_key: String,
    token: String,
    expires_at: Instant,
}

pub struct FeishuAuthClient {
    http: reqwest::Client,
    cached: Mutex<Option<CachedToken>>,
}

#[derive(Debug, Deserialize)]
struct TokenResponse {
    code: i64,
    #[serde(default)]
    msg: String,
    #[serde(default)]
    tenant_access_token: String,
    #[serde(default = "default_expire")]
    expire: u64,
}

fn default_expire() -> u64 {
    7200
}

impl FeishuAuthClient {
    pub fn new(http: reqwest::Client) -> Self {
        Self {
            http,
            cached: Mutex::new(None),
        }
    }

    pub fn invalidate(&self) {
        *self.cached.lock() = None;
    }

    pub async fn tenant_access_token(
        &self,
        api_base: &str,
        app_id: &str,
        app_secret: &str,
    ) -> Result<String> {
        let base = api_base.trim_end_matches('/');
        let key = format!("{base}|{app_id}|{}", app_secret.len());
        if let Some(c) = self.cached.lock().as_ref() {
            if c.cache_key == key && Instant::now() < c.expires_at {
                return Ok(c.token.clone());
            }
        }

        let url = format!("{base}/open-apis/auth/v3/tenant_access_token/internal");
        let resp = self
            .http
            .post(&url)
            .json(&serde_json::json!({
                "app_id": app_id,
                "app_secret": app_secret,
            }))
            .send()
            .await?;

        let status = resp.status();
        let body: TokenResponse = resp.json().await?;
        if !status.is_success() || body.code != 0 || body.tenant_access_token.is_empty() {
            return Err(anyhow!(
                "Feishu auth failed (http={}, code={}): {}",
                status.as_u16(),
                body.code,
                body.msg
            ));
        }

        let ttl = body.expire.saturating_sub(300).max(60);
        *self.cached.lock() = Some(CachedToken {
            cache_key: key,
            token: body.tenant_access_token.clone(),
            expires_at: Instant::now() + Duration::from_secs(ttl),
        });
        Ok(body.tenant_access_token)
    }
}
