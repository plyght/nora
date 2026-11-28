use std::{collections::BTreeMap, time::Duration};

use serde::Deserialize;
use tokio::{process::Command, task::JoinSet, time::timeout};
use url::Url;

use crate::relay::{https_agent, RelayClient, RelaySetup};

const PROBE_LIMIT: usize = 12;

pub(crate) async fn find_relays() -> Result<Vec<RelaySetup>, String> {
    let output = timeout(
        Duration::from_secs(4),
        Command::new("tailscale")
            .args(["status", "--json"])
            .kill_on_drop(true)
            .output(),
    )
    .await
    .map_err(|_| "Tailscale did not respond. Try again.".to_owned())?
    .map_err(|error| match error.kind() {
        std::io::ErrorKind::NotFound => "Install Tailscale to find your relay.".to_owned(),
        _ => "Could not read Tailscale status.".to_owned(),
    })?;
    if !output.status.success() {
        return Err("Connect Tailscale to your tailnet, then try again.".to_owned());
    }

    let mut origins = origins(&output.stdout)?.into_iter();
    let agent = https_agent(Duration::from_secs(3));
    let mut probes = JoinSet::new();
    let spawn = |probes: &mut JoinSet<_>, origin| {
        let agent = agent.clone();
        probes.spawn_blocking(move || probe(&agent, &origin));
    };

    for origin in origins.by_ref().take(PROBE_LIMIT) {
        spawn(&mut probes, origin);
    }
    let mut relays = Vec::new();
    while let Some(result) = probes.join_next().await {
        if let Ok(Some(relay)) = result {
            relays.push(relay);
        }
        if let Some(origin) = origins.next() {
            spawn(&mut probes, origin);
        }
    }
    relays.sort_unstable_by(|left, right| left.url.cmp(&right.url));
    Ok(relays)
}

fn probe(agent: &ureq::Agent, origin: &Url) -> Option<RelaySetup> {
    let endpoint = origin.join("/v1/setup").ok()?;
    let mut response = agent
        .post(endpoint.as_str())
        .header("Accept", "application/json")
        .send_json(serde_json::json!({"role": "read"}))
        .ok()?;
    if response.status().as_u16() != 200 {
        return None;
    }
    let mut setup: RelaySetup = response
        .body_mut()
        .with_config()
        .limit(4096)
        .read_json()
        .ok()?;
    let client = matched_client(origin, &setup)?;
    setup.url = client.url;
    Some(setup)
}

fn matched_client(origin: &Url, setup: &RelaySetup) -> Option<RelayClient> {
    let returned = Url::parse(&setup.url).ok()?;
    if &returned != origin {
        return None;
    }
    RelayClient::new(&setup.url, &setup.read_token).ok()
}

#[derive(Deserialize)]
struct TailnetStatus {
    #[serde(rename = "BackendState")]
    backend_state: String,
    #[serde(rename = "Self")]
    local: Option<NodeStatus>,
    #[serde(rename = "Peer")]
    peers: Option<BTreeMap<String, NodeStatus>>,
}

#[derive(Deserialize)]
struct NodeStatus {
    #[serde(rename = "DNSName", default)]
    dns_name: String,
    #[serde(rename = "UserID", default)]
    user_id: u64,
    #[serde(rename = "Online", default)]
    online: bool,
}

fn origins(status: &[u8]) -> Result<Vec<Url>, String> {
    let status: TailnetStatus = serde_json::from_slice(status)
        .map_err(|_| "Tailscale returned unreadable status.".to_owned())?;
    let Some(local) = status.local.filter(|_| status.backend_state == "Running") else {
        return Err("Connect Tailscale to your tailnet, then try again.".to_owned());
    };

    let mut hosts = BTreeMap::new();
    if let Some(origin) = host_origin(&local.dns_name) {
        hosts.insert(origin.to_string(), origin);
    }
    for peer in status.peers.into_iter().flat_map(BTreeMap::into_values) {
        if local.user_id != 0 && peer.user_id == local.user_id && peer.online {
            if let Some(origin) = host_origin(&peer.dns_name) {
                hosts.insert(origin.to_string(), origin);
            }
        }
    }
    Ok(hosts.into_values().collect())
}

fn host_origin(name: &str) -> Option<Url> {
    let host = name.strip_suffix('.').unwrap_or(name).to_ascii_lowercase();
    if host.len() > 253
        || !host.ends_with(".ts.net")
        || host.split('.').count() < 4
        || !host.split('.').all(|label| {
            !label.is_empty()
                && label.len() <= 63
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
        })
    {
        return None;
    }
    Url::parse(&format!("https://{host}:8443/")).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn discovery_scopes_candidates_to_local_and_online_same_owner_nodes() {
        let status = br#"{
            "BackendState":"Running",
            "Self":{"UserID":8,"DNSName":"Local.tailnet.ts.net."},
            "Peer":{
                "a":{"UserID":8,"DNSName":"NORA.tailnet.ts.net.","Online":true},
                "b":{"UserID":9,"DNSName":"other.tailnet.ts.net.","Online":true},
                "c":{"UserID":8,"DNSName":"offline.tailnet.ts.net.","Online":false},
                "d":{"UserID":8,"DNSName":"local.tailnet.ts.net","Online":true},
                "e":{"UserID":8,"DNSName":"bad/path.tailnet.ts.net","Online":true}
            }
        }"#;
        let urls: Vec<_> = origins(status)
            .unwrap()
            .into_iter()
            .map(|url| url.to_string())
            .collect();
        assert_eq!(
            urls,
            [
                "https://local.tailnet.ts.net:8443/",
                "https://nora.tailnet.ts.net:8443/"
            ]
        );
    }

    #[test]
    fn discovery_accepts_only_setup_for_the_probed_https_origin() {
        let origin = host_origin("nora.tailnet.ts.net.").unwrap();
        let mut setup = RelaySetup {
            url: "https://NORA.tailnet.ts.net:8443".into(),
            read_token: "read-token".into(),
        };
        assert!(matched_client(&origin, &setup).is_some());
        for url in [
            "https://other.tailnet.ts.net:8443",
            "https://nora.tailnet.ts.net",
            "http://nora.tailnet.ts.net:8443",
            "https://nora.tailnet.ts.net:8443/path",
            "https://name@nora.tailnet.ts.net:8443",
            "https://nora.tailnet.ts.net:8443/?key=wrong",
        ] {
            setup.url = url.into();
            assert!(matched_client(&origin, &setup).is_none());
        }
    }
}
