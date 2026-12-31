//! Web links of a remote host's terminals and conversations. `http://127.0.0.1:5173` in one is the
//! host's own page: this machine's server opens it through the host. What counts is the server's to
//! say (`net.open_url`, local clients only); one too old for it leaves every address as it is.
use crate::remote::FugueClient;
use serde_json::json;
use std::{sync::Arc, time::Duration};
use uuid::Uuid;

/// The address this machine reaches `url` by, a link of the saved host `host`.
pub(crate) async fn reachable(url: String, host: Uuid, local: Arc<FugueClient>) -> String {
    let asked = json!({"host_id": host.to_string(), "url": url});
    let work = crate::remote::runtime().spawn(async move {
        let answer = local.call_rpc_async("net.open_url", asked);
        tokio::time::timeout(Duration::from_secs(3), answer).await
    });
    match work.await {
        Ok(Ok(Ok(v))) => v["url"].as_str().map_or(url, str::to_owned),
        _ => url,
    }
}

/// The server to ask about a link of `host`: none for this machine's own links, or without one.
pub(crate) fn server_for(
    host: Option<Uuid>,
    local: Option<&Arc<FugueClient>>,
) -> Option<(Uuid, Arc<FugueClient>)> {
    let local = local.filter(|c| c.host_id.is_none() && c.is_connected())?;
    Some((host?, local.clone()))
}
