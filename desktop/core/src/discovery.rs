use std::{collections::BTreeMap, net::Ipv4Addr, time::Duration};

use serde::Deserialize;
use tokio::{process::Command, task::JoinSet, time::timeout};
use url::Url;

use crate::relay::{
    https_agent, tailnet_host, tailnet_ipv4, tailnet_origin, RelayClient, RelayResolver,
    RelaySetup, RELAY_PORT,
};

const PROBE_LIMIT: usize = 12;

pub(crate) struct DiscoveredRelay {
    pub url: String,
    pub read_token: String,
    pub ipv4: Option<Ipv4Addr>,
}

struct Origin {
    url: Url,
    ipv4: Option<Ipv4Addr>,
}

async fn local_status() -> Result<Vec<u8>, String> {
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

    Ok(output.stdout)
}

pub(crate) async fn address_for(url: &Url) -> Option<Ipv4Addr> {
    let status = local_status().await.ok()?;
    origins(&status)
        .ok()?
        .into_iter()
        .find(|origin| &origin.url == url)?
        .ipv4
}

pub(crate) async fn find_relays() -> Result<Vec<DiscoveredRelay>, String> {
    let mut origins = origins(&local_status().await?)?.into_iter();
    let mut probes = JoinSet::new();
    let spawn = |probes: &mut JoinSet<_>, origin| {
        probes.spawn_blocking(move || probe(origin));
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

fn probe(origin: Origin) -> Option<DiscoveredRelay> {
    let endpoint = origin.url.join("/v1/setup").ok()?;
    let resolver = origin
        .ipv4
        .and_then(|ip| RelayResolver::new(&origin.url, ip));
    let agent = https_agent(Duration::from_secs(3), resolver);
    let mut response = agent
        .post(endpoint.as_str())
        .header("Accept", "application/json")
        .send_json(serde_json::json!({"role": "read"}))
        .ok()?;
    if response.status().as_u16() != 200 {
        return None;
    }
    let setup: RelaySetup = response
        .body_mut()
        .with_config()
        .limit(4096)
        .read_json()
        .ok()?;
    let client = matched_client(&origin.url, &setup, origin.ipv4)?;
    Some(DiscoveredRelay {
        url: client.url,
        read_token: setup.read_token,
        ipv4: client.ipv4,
    })
}

fn matched_client(origin: &Url, setup: &RelaySetup, ipv4: Option<Ipv4Addr>) -> Option<RelayClient> {
    let returned = Url::parse(&setup.url).ok()?;
    if &returned != origin {
        return None;
    }
    RelayClient::new(&setup.url, &setup.read_token, ipv4).ok()
}

#[cfg(target_os = "linux")]
pub(crate) async fn local_phone_address(phone: Ipv4Addr) -> Option<Ipv4Addr> {
    phone_address(&local_status().await.ok()?, phone)
}

#[cfg(any(test, target_os = "linux"))]
fn phone_address(status: &[u8], phone: Ipv4Addr) -> Option<Ipv4Addr> {
    if !tailnet_ipv4(phone) {
        return None;
    }
    let status: TailnetStatus = serde_json::from_slice(status).ok()?;
    let local = status
        .local
        .filter(|node| status.backend_state == "Running" && node.user_id != 0)?;
    let local_ip = local
        .addresses
        .as_ref()?
        .iter()
        .filter_map(|address| address.parse().ok())
        .find(|address| tailnet_ipv4(*address))?;
    if local_ip == phone {
        return None;
    }
    status
        .peers?
        .values()
        .any(|peer| {
            peer.user_id == local.user_id
                && peer.online
                && peer.os.eq_ignore_ascii_case("iOS")
                && peer
                    .addresses
                    .iter()
                    .flatten()
                    .any(|address| address.parse() == Ok(phone))
        })
        .then_some(local_ip)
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
    #[cfg(any(test, target_os = "linux"))]
    #[serde(rename = "OS", default)]
    os: String,
    #[serde(rename = "TailscaleIPs")]
    addresses: Option<Vec<String>>,
}

fn origins(status: &[u8]) -> Result<Vec<Origin>, String> {
    let status: TailnetStatus = serde_json::from_slice(status)
        .map_err(|_| "Tailscale returned unreadable status.".to_owned())?;
    let Some(local) = status.local.filter(|_| status.backend_state == "Running") else {
        return Err("Connect Tailscale to your tailnet, then try again.".to_owned());
    };

    let owner = local.user_id;
    let peers = status
        .peers
        .into_iter()
        .flat_map(BTreeMap::into_values)
        .filter(|peer| owner != 0 && peer.user_id == owner && peer.online);
    let mut hosts: BTreeMap<String, Origin> = BTreeMap::new();
    for node in std::iter::once(local).chain(peers) {
        let Some(url) = host_origin(&node.dns_name) else {
            continue;
        };
        let ipv4 = node
            .addresses
            .iter()
            .flatten()
            .filter_map(|ip| ip.parse().ok())
            .find(|ip| tailnet_ipv4(*ip));
        hosts
            .entry(url.to_string())
            .and_modify(|known| known.ipv4 = known.ipv4.or(ipv4))
            .or_insert(Origin { url, ipv4 });
    }
    Ok(hosts.into_values().collect())
}

fn host_origin(name: &str) -> Option<Url> {
    let host = tailnet_host(name)?;
    Url::parse(&format!("https://{host}:{RELAY_PORT}/"))
        .ok()
        .filter(tailnet_origin)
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
                "a":{"UserID":8,"DNSName":"NORA.tailnet.ts.net.","Online":true,"TailscaleIPs":["192.168.1.2","fd7a:115c:a1e0::1","100.111.4.5"]},
                "b":{"UserID":9,"DNSName":"other.tailnet.ts.net.","Online":true,"TailscaleIPs":["100.111.4.6"]},
                "c":{"UserID":8,"DNSName":"offline.tailnet.ts.net.","Online":false},
                "d":{"UserID":8,"DNSName":"local.tailnet.ts.net","Online":true,"TailscaleIPs":["100.128.4.7"]},
                "e":{"UserID":8,"DNSName":"bad/path.tailnet.ts.net","Online":true}
            }
        }"#;
        let candidates = origins(status).unwrap();
        assert_eq!(candidates.len(), 2);
        assert_eq!(
            candidates[0].url.as_str(),
            "https://local.tailnet.ts.net:8443/"
        );
        assert_eq!(candidates[0].ipv4, None);
        assert_eq!(
            candidates[1].url.as_str(),
            "https://nora.tailnet.ts.net:8443/"
        );
        assert_eq!(candidates[1].ipv4, Some("100.111.4.5".parse().unwrap()));
    }

    #[test]
    fn phone_address_requires_online_ios_peer_with_same_owner() {
        let status = br#"{
            "BackendState":"Running",
            "Self":{"UserID":8,"TailscaleIPs":["100.64.1.1"]},
            "Peer":{
                "a":{"UserID":8,"Online":true,"OS":"iOS","TailscaleIPs":["100.64.1.2"]},
                "b":{"UserID":7,"Online":true,"OS":"iOS","TailscaleIPs":["100.64.1.3"]},
                "c":{"UserID":8,"Online":false,"OS":"iOS","TailscaleIPs":["100.64.1.4"]},
                "d":{"UserID":8,"Online":true,"OS":"linux","TailscaleIPs":["100.64.1.5"]}
            }
        }"#;
        assert_eq!(
            phone_address(status, "100.64.1.2".parse().unwrap()),
            Some("100.64.1.1".parse().unwrap())
        );
        for endpoint in [
            "100.64.1.1",
            "100.64.1.3",
            "100.64.1.4",
            "100.64.1.5",
            "192.168.1.7",
        ] {
            assert_eq!(phone_address(status, endpoint.parse().unwrap()), None);
        }
    }

    #[test]
    fn discovery_accepts_only_setup_for_the_probed_https_origin() {
        let origin = host_origin("nora.tailnet.ts.net.").unwrap();
        let mut setup = RelaySetup {
            url: "https://NORA.tailnet.ts.net:8443".into(),
            read_token: "read-token".into(),
        };
        assert!(matched_client(&origin, &setup, None).is_some());
        for url in [
            "https://other.tailnet.ts.net:8443",
            "https://nora.tailnet.ts.net",
            "http://nora.tailnet.ts.net:8443",
            "https://nora.tailnet.ts.net:8443/path",
            "https://name@nora.tailnet.ts.net:8443",
            "https://nora.tailnet.ts.net:8443/?key=wrong",
        ] {
            setup.url = url.into();
            assert!(matched_client(&origin, &setup, None).is_none());
        }
    }
}
