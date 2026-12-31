//! Resolve old servers once per background refresh. A modern server is
//! authoritative, including when it explicitly reports an unreachable phone.
use super::Language;
use serde_json::{json, Value};
use url::{Host, Url};

fn web(raw: &str) -> Option<Url> {
    Url::parse(raw.trim()).ok().filter(|u| {
        matches!(u.scheme(), "http" | "https")
            && u.host().is_some()
            && u.username().is_empty()
            && u.password().is_none()
    })
}

pub(super) fn resolve_legacy(info: &mut Value, lan: impl FnOnce() -> Option<String>) {
    if !info.is_object() || !info["mobile_pairing"].is_null() {
        return;
    }
    let local = info["mobile_url"].as_str().and_then(web);
    if info["relay_state"] == "connected" {
        if let Some(mut relay) = info["relay_url"].as_str().and_then(web) {
            relay.set_query(None);
            relay.set_fragment(None);
            relay.set_path(&format!("{}/mobile", relay.path().trim_end_matches('/')));
            if let Some((_, value)) = local
                .as_ref()
                .and_then(|u| u.query_pairs().find(|(k, v)| k == "token" && !v.is_empty()))
            {
                relay.query_pairs_mut().append_pair("token", &value);
            }
            info["mobile_pairing"] = json!({"url":relay.as_str(), "via":"relay"});
            return;
        }
    }
    let Some(mut url) = local else {
        info["mobile_pairing"] = json!({"reason":"no_listener"});
        return;
    };
    let (loopback, wildcard) = match url.host() {
        Some(Host::Ipv4(ip)) => (ip.is_loopback(), ip.is_unspecified()),
        Some(Host::Ipv6(ip)) => (ip.is_loopback(), ip.is_unspecified()),
        Some(Host::Domain(host)) => (
            host.trim_end_matches('.').eq_ignore_ascii_case("localhost"),
            false,
        ),
        None => return,
    };
    if loopback {
        info["mobile_pairing"] = json!({"reason":"loopback_only"});
        return;
    }
    if wildcard
        && lan()
            .and_then(|s| s.parse().ok())
            .and_then(|ip| url.set_ip_host(ip).ok())
            .is_none()
    {
        info["mobile_pairing"] = json!({"reason":"no_lan_address"});
        return;
    }
    info["mobile_pairing"] = json!({"url":url.as_str(),"via":"lan"});
}

pub(super) fn phone(info: &Value, language: Language) -> (String, bool) {
    let pairing = &info["mobile_pairing"];
    if let Some(url) = pairing["url"].as_str().filter(|s| web(s).is_some()) {
        return (url.trim().to_owned(), true);
    }
    let relay = pairing["relay_state"]
        .as_str()
        .or_else(|| info["relay_state"].as_str())
        .map(str::trim)
        .filter(|s| !matches!(*s, "" | "connected" | "disconnected"));
    let caption = match pairing["reason"].as_str() {
        Some("no_listener") => "Fugue Server runs without its web port, so phones cannot pair.",
        Some("no_lan_address") => "LAN access is on, but this Mac has no network address. Join a network or set up a relay in Settings › Remote Hosts.",
        _ if pairing["lan_locked"]==true => "Startup options limit Fugue Server to this PC. Set up a relay in Settings › Remote Hosts to pair a phone.",
        _ if relay.is_some() => "The relay is %@, so phones cannot reach this Mac yet. Fugue Server listens on 127.0.0.1 only; allow LAN access to pair on this network.",
        _ => "Phones cannot reach this Mac: Fugue Server listens on 127.0.0.1 only. Set up a relay in Settings › Remote Hosts, or allow LAN access.",
    };
    (
        language
            .text(caption)
            .replace("this Mac", "this PC")
            .replace("%@", relay.unwrap_or_default()),
        false,
    )
}

pub(super) fn feishu(info: &Value, language: Language) -> String {
    if info["feishu_enabled"] != true {
        return language.text("Disabled").to_owned();
    }
    let state = info["feishu_state"].as_str().unwrap_or("—");
    let bot = info["feishu_bot_name"]
        .as_str()
        .map(str::trim)
        .filter(|n| !n.is_empty())
        .map(|n| format!(" ({n})"))
        .unwrap_or_default();
    let count = info["feishu_bindings"].as_u64().unwrap_or_default();
    let bound = language.text("%d bound").replace("%d", &count.to_string());
    format!("{state}{bot} · {bound}")
}

pub(super) fn display_address(raw: &str) -> String {
    raw.split(['?', '#']).next().unwrap_or("").to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pairing_reason_overrides_web_and_falls_back_to_pending_relay() {
        let mut info = json!({"mobile_url":"http://localhost/mobile","relay_state":" reconnecting ",
            "mobile_pairing":{"reason":"loopback_only"}});
        resolve_legacy(&mut info, || panic!("modern server"));
        let (message, copy) = phone(&info, Language::English);
        assert!(!copy && message.contains("reconnecting") && message.contains("this PC"));
        for (reason, en, zh) in [
            ("no_lan_address", "no network address", "网络地址"),
            ("no_listener", "without its web port", "网页端口"),
            ("loopback_only", "127.0.0.1", "127.0.0.1"),
        ] {
            info["mobile_pairing"] = json!({"reason":reason,"relay_state":"disconnected"});
            for (lang, text) in [(Language::English, en), (Language::SimplifiedChinese, zh)] {
                let (caption, copy) = phone(&info, lang);
                assert!(
                    !copy && caption.contains(text) && !caption.contains("reconnecting"),
                    "{caption}"
                );
            }
        }
        info["mobile_pairing"]["lan_locked"] = json!(true);
        assert!(phone(&info, Language::English)
            .0
            .contains("Startup options"));
    }
    #[test]
    fn legacy_urls_resolve_wildcards_and_keep_parameters_out_of_labels() {
        let mut relay = json!({"mobile_url":"http://localhost/mobile?token=demo%26a","relay_url":"https://relay.example/abc/","relay_state":"connected"});
        resolve_legacy(&mut relay, || None);
        let (value, copy) = phone(&relay, Language::English);
        assert!(copy);
        assert_eq!(value, "https://relay.example/abc/mobile?token=demo%26a");
        assert_eq!(display_address(&value), "https://relay.example/abc/mobile");
        let mut lan = json!({"mobile_url":"http://0.0.0.0:17777/mobile#example"});
        resolve_legacy(&mut lan, || Some("2001:db8::2".into()));
        assert_eq!(
            display_address(&phone(&lan, Language::English).0),
            "http://[2001:db8::2]:17777/mobile"
        );
        for host in ["localhost", "127.0.0.2", "[::1]", "[::]", "0.0.0.0"] {
            let mut info = json!({"mobile_url":format!("http://{host}/mobile")});
            resolve_legacy(&mut info, || None);
            assert!(!phone(&info, Language::English).1);
        }
    }
    #[test]
    fn bot_name_and_binding_count_follow_enabled_state() {
        let mut info = json!({"feishu_enabled":true,"feishu_state":"online","feishu_bot_name":" Desk ","feishu_bindings":2});
        assert_eq!(feishu(&info, Language::English), "online (Desk) · 2 bound");
        info["feishu_bot_name"] = Value::Null;
        assert_eq!(
            feishu(&info, Language::SimplifiedChinese),
            "online · 已绑定 2 个"
        );
        info["feishu_enabled"] = json!(false);
        assert_eq!(feishu(&info, Language::English), "Disabled");
    }
}
