use std::time::Duration;

use serde::{de::DeserializeOwned, Deserialize};
use serde_json::Value;
use tokio::time::Instant;

use crate::DesktopError;

#[derive(Clone)]
pub(crate) struct RelayClient {
    pub url: String,
    token: String,
    agent: ureq::Agent,
}

impl RelayClient {
    pub fn new(url: &str, token: &str) -> Result<Self, DesktopError> {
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
        Ok(Self {
            url: url.as_str().trim_end_matches('/').to_owned(),
            token: token.to_owned(),
            agent: https_agent(Duration::from_secs(5)),
        })
    }

    pub fn live(&self) -> Result<Option<RelayLive>, String> {
        self.get("live", 16 * 1024)
    }

    pub fn history(&self) -> Result<Option<RelayHistory>, String> {
        self.get("history", 16 * 1024 * 1024)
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

pub(crate) fn https_agent(timeout: Duration) -> ureq::Agent {
    ureq::Agent::config_builder()
        .https_only(true)
        .max_redirects(0)
        .http_status_as_error(false)
        .proxy(None)
        .timeout_global(Some(timeout))
        .build()
        .into()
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

#[derive(Deserialize)]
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
            assert!(RelayClient::new(url, "read-token").is_err());
        }
        assert!(RelayClient::new("https://relay.example", "not\r\na-token").is_err());
        let client = RelayClient::new("https://relay.example/", "read-token").unwrap();
        assert_eq!(client.url, "https://relay.example");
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
