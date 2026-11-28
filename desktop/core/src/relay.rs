use std::{
    net::{Ipv4Addr, SocketAddr},
    sync::{Arc, Mutex},
    time::Duration,
};

use serde::{de::DeserializeOwned, Deserialize};
use serde_json::Value;
use tokio::time::Instant;
use ureq::{
    config::Config,
    http::Uri,
    unversioned::{
        resolver::{ResolvedSocketAddrs, Resolver},
        transport::{DefaultConnector, NextTimeout},
    },
};
use url::Url;

use crate::DesktopError;

#[derive(Clone)]
pub(crate) struct RelayClient {
    pub url: String,
    token: String,
    pub ipv4: Option<Ipv4Addr>,
    agent: ureq::Agent,
    /// Last history body with its ETag, so an unchanged (up to 16 MB) snapshot is
    /// answered with 304 instead of being downloaded again. Shared by clones.
    history_cache: Arc<Mutex<Option<(String, RelayHistory)>>>,
}

/// Outcome of a history GET, given its status, ETag and a body parser.
fn history_response(
    status: u16,
    etag: Option<&str>,
    parse: impl FnOnce() -> Result<RelayHistory, String>,
    cache: &Mutex<Option<(String, RelayHistory)>>,
) -> Result<Option<RelayHistory>, String> {
    let mut cache = cache.lock().unwrap_or_else(|error| error.into_inner());
    match status {
        200 => {
            let history = parse()?;
            *cache = etag
                .filter(|tag| !tag.is_empty() && tag.len() <= 256)
                .map(|tag| (tag.to_owned(), history.clone()));
            Ok(Some(history))
        }
        304 => cache
            .as_ref()
            .map(|(_, history)| Some(history.clone()))
            .ok_or_else(|| "The relay answered 304 without a cached history".to_owned()),
        status => {
            *cache = None;
            match status {
                401 | 403 => Err("Relay rejected the read token".to_owned()),
                404 => Ok(None),
                status => Err(format!("Relay returned HTTP {status}")),
            }
        }
    }
}

impl RelayClient {
    pub fn new(url: &str, token: &str, ipv4: Option<Ipv4Addr>) -> Result<Self, DesktopError> {
        let url = url::Url::parse(url.trim())
            .ok()
            .filter(|url| {
                url.scheme() == "https"
                    && url.host().is_some()
                    && url.username().is_empty()
                    && url.password().is_none()
                    && url.query().is_none()
                    && url.fragment().is_none()
            })
            .ok_or_else(|| {
                DesktopError::State("Enter an HTTPS relay base URL without credentials".into())
            })?;
        let token = token.trim();
        if token.is_empty()
            || token.len() > 1024
            || !token.bytes().all(|byte| byte.is_ascii_graphic())
        {
            return Err(DesktopError::State("Enter the relay read token".into()));
        }
        let resolver = ipv4.and_then(|ip| RelayResolver::new(&url, ip));
        let ipv4 = resolver.as_ref().map(|resolver| resolver.ipv4);
        Ok(Self {
            url: url.as_str().trim_end_matches('/').to_owned(),
            token: token.to_owned(),
            ipv4,
            agent: https_agent(Duration::from_secs(5), resolver),
            history_cache: Arc::default(),
        })
    }

    pub fn with_ipv4(&self, ipv4: Ipv4Addr) -> Result<Self, DesktopError> {
        Self::new(&self.url, &self.token, Some(ipv4))
    }

    pub fn live(&self) -> Result<Option<RelayLive>, String> {
        self.get("live", 16 * 1024)
    }

    pub fn history(&self) -> Result<Option<RelayHistory>, String> {
        let cached = self
            .history_cache
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .as_ref()
            .map(|(tag, _)| tag.clone());
        let mut request = self
            .agent
            .get(&format!("{}/v1/history", self.url))
            .header("Authorization", &format!("Bearer {}", self.token))
            .header("Accept", "application/json");
        if let Some(tag) = &cached {
            request = request.header("If-None-Match", tag);
        }
        let mut response = request
            .call()
            .map_err(|_| "Could not reach the HTTPS relay".to_owned())?;
        let status = response.status().as_u16();
        let etag = response
            .headers()
            .get("ETag")
            .and_then(|value| value.to_str().ok())
            .map(str::to_owned);
        history_response(
            status,
            etag.as_deref(),
            || {
                response
                    .body_mut()
                    .with_config()
                    .limit(16 * 1024 * 1024)
                    .read_json()
                    .map_err(|_| "The relay response was invalid or too large".to_owned())
            },
            &self.history_cache,
        )
    }

    fn get<T: DeserializeOwned>(&self, path: &str, limit: u64) -> Result<Option<T>, String> {
        let mut response = self
            .agent
            .get(&format!("{}/v1/{path}", self.url))
            .header("Authorization", &format!("Bearer {}", self.token))
            .header("Accept", "application/json")
            .call()
            .map_err(|_| "Could not reach the HTTPS relay".to_owned())?;
        match response.status().as_u16() {
            200 => response
                .body_mut()
                .with_config()
                .limit(limit)
                .read_json()
                .map(Some)
                .map_err(|_| "The relay response was invalid or too large".to_owned()),
            401 | 403 => Err("Relay rejected the read token".to_owned()),
            404 => Ok(None),
            status => Err(format!("Relay returned HTTP {status}")),
        }
    }
}

pub(crate) fn https_agent(timeout: Duration, resolver: Option<RelayResolver>) -> ureq::Agent {
    let config = ureq::Agent::config_builder()
        .https_only(true)
        .max_redirects(0)
        .http_status_as_error(false)
        .proxy(None)
        .timeout_global(Some(timeout))
        .build();
    match resolver {
        Some(resolver) => ureq::Agent::with_parts(config, DefaultConnector::default(), resolver),
        None => config.into(),
    }
}

pub(crate) const RELAY_PORT: u16 = 8443;

pub(crate) fn tailnet_ipv4(address: Ipv4Addr) -> bool {
    let [a, b, ..] = address.octets();
    a == 100 && (64..=127).contains(&b)
}

pub(crate) fn tailnet_host(name: &str) -> Option<String> {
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
    Some(host)
}

pub(crate) fn tailnet_origin(url: &Url) -> bool {
    url.scheme() == "https"
        && url.port() == Some(RELAY_PORT)
        && url.path() == "/"
        && url
            .domain()
            .is_some_and(|host| tailnet_host(host).as_deref() == Some(host))
        && url.username().is_empty()
        && url.password().is_none()
        && url.query().is_none()
        && url.fragment().is_none()
}

#[derive(Debug)]
pub(crate) struct RelayResolver {
    authority: String,
    ipv4: Ipv4Addr,
}

impl RelayResolver {
    pub fn new(origin: &Url, ipv4: Ipv4Addr) -> Option<Self> {
        if !tailnet_origin(origin) || !tailnet_ipv4(ipv4) {
            return None;
        }
        Some(Self {
            authority: format!("{}:{RELAY_PORT}", origin.domain()?),
            ipv4,
        })
    }

    fn address(&self, uri: &Uri) -> Option<SocketAddr> {
        (uri.scheme_str() == Some("https")
            && uri.authority().map(|value| value.as_str()) == Some(self.authority.as_str()))
        .then(|| SocketAddr::from((self.ipv4, RELAY_PORT)))
    }
}

impl Resolver for RelayResolver {
    fn resolve(
        &self,
        uri: &Uri,
        _config: &Config,
        _timeout: NextTimeout,
    ) -> Result<ResolvedSocketAddrs, ureq::Error> {
        let mut addresses = self.empty();
        addresses.push(self.address(uri).ok_or(ureq::Error::HostNotFound)?);
        Ok(addresses)
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct RelaySetup {
    pub url: String,
    pub read_token: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct RelayLive {
    pub bpm: Option<f64>,
    pub hrv: Option<f64>,
    pub stress: Option<f64>,
    pub updated_at_ms: i64,
    pub state: String,
}

#[derive(Clone, Deserialize)]
pub(crate) struct RelayHistory {
    pub summary: Value,
    #[serde(rename = "hourlyHR")]
    pub hourly_hr: Value,
    #[serde(rename = "updatedAtMs")]
    pub updated_at_ms: i64,
}

pub(crate) struct RelayPoller {
    pub client: RelayClient,
    pub paused: bool,
    pub live_pending: bool,
    pub history_pending: bool,
    pub next_live: Instant,
    pub next_history: Instant,
}

impl RelayPoller {
    pub fn new(client: RelayClient) -> Self {
        let now = Instant::now();
        Self {
            client,
            paused: false,
            live_pending: false,
            history_pending: false,
            next_live: now,
            next_history: now,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_unsafe_inputs_and_normalizes_the_base() {
        for url in [
            "http://relay.example",
            "https://user@relay.example",
            "https://relay.example/?token=value",
            "https://relay.example/#token",
        ] {
            assert!(RelayClient::new(url, "read-token", None).is_err());
        }
        assert!(RelayClient::new("https://relay.example", "not\r\na-token", None).is_err());
        let client = RelayClient::new("https://relay.example/", "read-token", None).unwrap();
        assert_eq!(client.url, "https://relay.example");
    }

    #[test]
    fn maps_only_the_exact_https_origin_to_a_tailnet_address() {
        let url = Url::parse("https://nora.tailnet.ts.net:8443").unwrap();
        let ip: Ipv4Addr = "100.64.10.20".parse().unwrap();
        let resolver = RelayResolver::new(&url, ip).unwrap();
        let requested = "https://nora.tailnet.ts.net:8443/v1/live".parse().unwrap();
        assert_eq!(
            resolver.address(&requested),
            Some(SocketAddr::from((ip, 8443)))
        );
        for requested in [
            "http://nora.tailnet.ts.net:8443/v1/live",
            "https://nora.tailnet.ts.net/v1/live",
            "https://other.tailnet.ts.net:8443/v1/live",
        ] {
            assert_eq!(resolver.address(&requested.parse().unwrap()), None);
        }
        for ip in ["100.63.10.20", "100.128.10.20", "192.168.0.2", "127.0.0.1"] {
            assert!(RelayResolver::new(&url, ip.parse().unwrap()).is_none());
        }
        assert!(RelayResolver::new(&Url::parse("https://example.org:8443").unwrap(), ip).is_none());
    }

    #[test]
    fn history_etag_cache_serves_304_and_resets_on_errors() {
        let cache = Mutex::new(None);
        let body = || {
            Ok(RelayHistory {
                summary: serde_json::json!({"a": 1}),
                hourly_hr: serde_json::json!({}),
                updated_at_ms: 7,
            })
        };
        assert!(history_response(304, None, body, &cache).is_err());
        let first = history_response(200, Some("\"t1\""), body, &cache)
            .unwrap()
            .unwrap();
        assert_eq!(cache.lock().unwrap().as_ref().unwrap().0, "\"t1\"");
        let again = history_response(304, None, || unreachable!(), &cache)
            .unwrap()
            .unwrap();
        assert_eq!(
            (again.updated_at_ms, again.summary),
            (first.updated_at_ms, first.summary)
        );
        assert!(history_response(404, None, body, &cache).unwrap().is_none());
        assert!(cache.lock().unwrap().is_none());
        history_response(200, None, body, &cache).unwrap();
        assert!(cache.lock().unwrap().is_none(), "no ETag, nothing cached");
    }

    #[test]
    fn matches_the_shared_relay_json_contract() {
        let payload = serde_json::from_str::<RelayLive>(
            r#"{"bpm":68,"hrv":null,"stress":null,"updatedAtMs":1760000000000,"state":"streaming"}"#,
        ).unwrap();
        assert_eq!(payload.bpm, Some(68.0));
        let history = serde_json::from_str::<RelayHistory>(
            r#"{"summary":{},"hourlyHR":{"bins":[]},"updatedAtMs":1760000000000}"#,
        )
        .unwrap();
        assert_eq!(history.hourly_hr["bins"], serde_json::json!([]));
    }
}
