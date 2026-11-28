//! Ask Nora for desktops: "Sign in with ChatGPT" (OpenAI's flow for open-source,
//! locally hosted apps) and the streaming Responses API, as on iPhone
//! (ios/Nora/Intelligence). Blocking calls; run them off the UI thread.
//!
//! The sign-in listens on 127.0.0.1:1455, opens the browser, exchanges the code
//! with PKCE and keeps the tokens in `chatgpt.json` (mode 0600) in Nora's data
//! folder. The ID token's claims come straight from OpenAI's token endpoint over
//! TLS, which OpenID Connect allows in place of a signature check.

use std::{
    io::{BufRead, BufReader, Write},
    net::TcpListener,
    path::{Path, PathBuf},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use ring::rand::SecureRandom;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

const AUTHORIZE: &str = "https://auth.openai.com/api/accounts/authorize";
const TOKEN: &str = "https://auth.openai.com/api/accounts/oauth/token";
const REVOKE: &str = "https://auth.openai.com/api/accounts/oauth/revoke";
const RESOURCE: &str = "https://api.openai.com/v1";
const MODELS: &str = "https://api.openai.com/v1/models";
const RESPONSES: &str = "https://api.openai.com/v1/responses";
const SCOPES: &str =
    "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct";
const PLAN_SCOPE: &str = "chatgpt.tokens.use.direct";
const REGISTRATION_CLIENT: &str = "dynamic_agent_client";
const PORT: u16 = 1455;
const CALLBACK: &str = "/auth/callback";

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Credentials {
    pub client_id: String,
    pub email: Option<String>,
    pub id_token: String,
    pub access_token: String,
    pub refresh_token: String,
    pub scopes: Vec<String>,
    /// Unix seconds.
    pub expires_at: u64,
}

impl Credentials {
    pub fn grants_plan(&self) -> bool {
        self.scopes.iter().any(|scope| scope == PLAN_SCOPE)
    }
}

#[derive(Clone, Debug)]
pub struct Model {
    pub slug: String,
    pub name: String,
    pub efforts: Vec<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Role {
    User,
    Assistant,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Turn {
    pub role: Role,
    pub text: String,
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn path(dir: &Path) -> PathBuf {
    dir.join("chatgpt.json")
}

pub fn load(dir: &Path) -> Option<Credentials> {
    serde_json::from_slice(&std::fs::read(path(dir)).ok()?).ok()
}

pub fn save(dir: &Path, credentials: &Credentials) -> Result<(), String> {
    let data = serde_json::to_vec(credentials).map_err(|e| e.to_string())?;
    write_private(&path(dir), &data)
}

fn write_private(file: &Path, data: &[u8]) -> Result<(), String> {
    use std::fs::OpenOptions;
    #[cfg(unix)]
    use std::os::unix::fs::OpenOptionsExt;
    let mut options = OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    options.mode(0o600);
    let mut handle = options
        .open(file)
        .map_err(|_| "Nora couldn't save your ChatGPT sign-in.".to_owned())?;
    handle
        .write_all(data)
        .map_err(|_| "Nora couldn't save your ChatGPT sign-in.".to_owned())
}

/// Signs out: forgets the tokens here and revokes the refresh token.
pub fn sign_out(dir: &Path) {
    if let Some(credentials) = load(dir) {
        let _ = agent()
            .post(REVOKE)
            .header("Accept", "application/json")
            .send_form([
                ("token", credentials.refresh_token.as_str()),
                ("token_type_hint", "refresh_token"),
                ("client_id", credentials.client_id.as_str()),
            ]);
    }
    let _ = std::fs::remove_file(path(dir));
}

fn agent() -> ureq::Agent {
    ureq::Agent::config_builder()
        .timeout_global(Some(Duration::from_secs(30)))
        .http_status_as_error(false)
        .build()
        .into()
}

fn random(bytes: usize) -> String {
    let mut buffer = vec![0u8; bytes];
    let _ = ring::rand::SystemRandom::new().fill(&mut buffer);
    base64url(&buffer)
}

fn base64url(data: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::with_capacity(data.len() * 4 / 3 + 4);
    for chunk in data.chunks(3) {
        let n = (u32::from(chunk[0]) << 16)
            | (u32::from(*chunk.get(1).unwrap_or(&0)) << 8)
            | u32::from(*chunk.get(2).unwrap_or(&0));
        let sextets = [(n >> 18) & 63, (n >> 12) & 63, (n >> 6) & 63, n & 63];
        for sextet in sextets.iter().take(chunk.len() + 1) {
            out.push(TABLE[*sextet as usize] as char);
        }
    }
    out
}

fn base64url_decode(text: &str) -> Option<Vec<u8>> {
    let mut bits = 0u32;
    let mut count = 0;
    let mut out = Vec::new();
    for c in text.bytes() {
        let value = match c {
            b'A'..=b'Z' => c - b'A',
            b'a'..=b'z' => c - b'a' + 26,
            b'0'..=b'9' => c - b'0' + 52,
            b'-' | b'+' => 62,
            b'_' | b'/' => 63,
            b'=' => break,
            _ => return None,
        };
        bits = (bits << 6) | u32::from(value);
        count += 6;
        if count >= 8 {
            count -= 8;
            out.push((bits >> count) as u8);
        }
    }
    Some(out)
}

/// RFC 3986 unreserved characters only.
fn escape(value: &str) -> String {
    value
        .bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => {
                (b as char).to_string()
            }
            _ => format!("%{b:02X}"),
        })
        .collect()
}

fn unescape(value: &str) -> String {
    let bytes = value.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'%' if i + 2 < bytes.len() => match u8::from_str_radix(&value[i + 1..i + 3], 16) {
                Ok(b) => {
                    out.push(b);
                    i += 3;
                    continue;
                }
                Err(_) => out.push(b'%'),
            },
            b'+' => out.push(b' '),
            b => out.push(b),
        }
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn host_id(dir: &Path) -> String {
    let file = dir.join("chatgpt-host-id");
    if let Ok(id) = std::fs::read_to_string(&file) {
        if !id.trim().is_empty() {
            return id.trim().to_owned();
        }
    }
    let raw = random(16);
    let id = format!("urn:nora:{raw}");
    let _ = write_private(&file, id.as_bytes());
    id
}

/// Signs in: opens the browser at OpenAI's sign-in, waits up to five minutes for the
/// loopback callback, exchanges the code and saves the tokens.
pub fn sign_in(dir: &Path) -> Result<Credentials, String> {
    let listener = TcpListener::bind(("127.0.0.1", PORT))
        .map_err(|_| "Nora couldn't start its sign-in listener. Close other apps using port 1455 and try again.".to_owned())?;
    let returning = load(dir)
        .map(|c| c.client_id)
        .filter(|id| id.starts_with("oaiapp_"));
    let state = random(32);
    let nonce = random(32);
    let verifier = random(32);
    let challenge =
        base64url(ring::digest::digest(&ring::digest::SHA256, verifier.as_bytes()).as_ref());
    let redirect = format!("http://127.0.0.1:{PORT}{CALLBACK}");
    let mut query = vec![(
        "client_id",
        returning
            .clone()
            .unwrap_or_else(|| REGISTRATION_CLIENT.to_owned()),
    )];
    if returning.is_none() {
        query.push(("agent_name_hint", "Nora".to_owned()));
    }
    query.extend([
        ("ext_agent_host_id", host_id(dir)),
        ("response_type", "code".to_owned()),
        ("redirect_uri", redirect.clone()),
        ("scope", SCOPES.to_owned()),
        ("resource", RESOURCE.to_owned()),
        ("state", state.clone()),
        ("nonce", nonce),
        ("code_challenge", challenge),
        ("code_challenge_method", "S256".to_owned()),
    ]);
    let url = format!(
        "{AUTHORIZE}?{}",
        query
            .iter()
            .map(|(k, v)| format!("{k}={}", escape(v)))
            .collect::<Vec<_>>()
            .join("&")
    );
    open_browser(&url)?;

    listener.set_nonblocking(true).map_err(|e| e.to_string())?;
    let deadline = Instant::now() + Duration::from_secs(300);
    let (code, client_id) = loop {
        if Instant::now() > deadline {
            return Err("Sign-in timed out. Please try again.".into());
        }
        let Ok((mut stream, _)) = listener.accept() else {
            std::thread::sleep(Duration::from_millis(150));
            continue;
        };
        let _ = stream.set_nonblocking(false);
        let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
        let mut head = String::new();
        let _ = BufReader::new(&stream).read_line(&mut head);
        let target = head.split(' ').nth(1).unwrap_or("").to_owned();
        let Some(params) = target
            .strip_prefix(CALLBACK)
            .and_then(|rest| rest.strip_prefix('?'))
        else {
            let _ = stream.write_all(
                b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            );
            continue;
        };
        let pairs: Vec<(String, String)> = params
            .split('&')
            .filter_map(|pair| pair.split_once('='))
            .map(|(k, v)| (k.to_owned(), unescape(v)))
            .collect();
        let get = |key: &str| pairs.iter().find(|(k, _)| k == key).map(|(_, v)| v.clone());
        let page = "<!doctype html><title>Nora</title><body style=\"font:17px system-ui;background:#0f0f0f;color:#f2f1ee;display:flex;align-items:center;justify-content:center;height:90vh\"><p>You're signed in. You can return to Nora.</p></body>";
        let _ = stream.write_all(
            format!("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{page}", page.len())
                .as_bytes(),
        );
        if get("state").as_deref() != Some(state.as_str()) {
            return Err("Sign-in didn't complete. Please try again.".into());
        }
        if let Some(error) = get("error") {
            return Err(if error == "access_denied" {
                "ChatGPT access wasn't allowed. You can try again any time.".into()
            } else {
                get("error_description").unwrap_or_else(|| format!("Sign-in failed ({error})."))
            });
        }
        let Some(code) = get("code").filter(|c| !c.is_empty()) else {
            return Err("Sign-in didn't complete. Please try again.".into());
        };
        let returned = get("client_id").filter(|c| !c.is_empty());
        let client = match (&returning, returned) {
            (Some(saved), Some(id)) if &id != saved => {
                return Err("Sign-in didn't complete. Please try again.".into())
            }
            (Some(saved), _) => saved.clone(),
            (None, Some(id)) if id != REGISTRATION_CLIENT => id,
            _ => return Err("Sign-in didn't complete. Please try again.".into()),
        };
        break (code, client);
    };

    let token = token_request(&[
        ("grant_type", "authorization_code"),
        ("client_id", &client_id),
        ("code", &code),
        ("code_verifier", &verifier),
        ("redirect_uri", &redirect),
        ("resource", RESOURCE),
    ])?;
    let id_token = token["id_token"].as_str().unwrap_or("").to_owned();
    let claims = id_token
        .split('.')
        .nth(1)
        .and_then(base64url_decode)
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .unwrap_or(Value::Null);
    let credentials = Credentials {
        client_id,
        email: claims["email"].as_str().map(str::to_owned),
        id_token,
        access_token: token["access_token"]
            .as_str()
            .ok_or("ChatGPT's sign-in response was incomplete.")?
            .to_owned(),
        refresh_token: token["refresh_token"]
            .as_str()
            .ok_or("ChatGPT's sign-in response was incomplete.")?
            .to_owned(),
        scopes: scopes(&token),
        expires_at: now() + token["expires_in"].as_f64().unwrap_or(3600.0) as u64,
    };
    save(dir, &credentials)?;
    if !credentials.grants_plan() {
        return Err("Signed in, but ChatGPT plan usage wasn't granted. Try again and allow it, or check that your plan is Plus or Pro.".into());
    }
    Ok(credentials)
}

fn scopes(token: &Value) -> Vec<String> {
    token["scope"]
        .as_str()
        .unwrap_or("")
        .split(' ')
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .collect()
}

fn open_browser(url: &str) -> Result<(), String> {
    std::process::Command::new("xdg-open")
        .arg(url)
        .spawn()
        .map(|_| ())
        .map_err(|_| "Nora couldn't open your browser to sign in.".to_owned())
}

fn token_request(form: &[(&str, &str)]) -> Result<Value, String> {
    let mut response = agent()
        .post(TOKEN)
        .header("Accept", "application/json")
        .send_form(form.iter().copied())
        .map_err(|_| "Couldn't reach ChatGPT. Check your connection.".to_owned())?;
    let status = response.status().as_u16();
    let body: Value = response.body_mut().read_json().unwrap_or(Value::Null);
    if status != 200 {
        return Err(body["error_description"]
            .as_str()
            .map(str::to_owned)
            .unwrap_or_else(|| "ChatGPT sign-in failed. Please sign in again.".into()));
    }
    Ok(body)
}

/// Fresh credentials: refreshed (and saved) a few minutes before they expire.
pub fn fresh(dir: &Path) -> Result<Credentials, String> {
    let mut credentials = load(dir).ok_or("Sign in with ChatGPT to ask Nora.")?;
    if now() + 180 < credentials.expires_at {
        return Ok(credentials);
    }
    let token = token_request(&[
        ("grant_type", "refresh_token"),
        ("client_id", &credentials.client_id),
        ("refresh_token", &credentials.refresh_token),
        ("resource", RESOURCE),
    ])
    .map_err(|_| "Your ChatGPT session ended. Sign in again.".to_owned())?;
    if let Some(access) = token["access_token"].as_str() {
        credentials.access_token = access.to_owned();
    }
    if let Some(refresh) = token["refresh_token"].as_str() {
        credentials.refresh_token = refresh.to_owned();
    }
    if let Some(id) = token["id_token"].as_str() {
        credentials.id_token = id.to_owned();
    }
    if token["scope"].is_string() {
        credentials.scopes = scopes(&token);
    }
    credentials.expires_at = now() + token["expires_in"].as_f64().unwrap_or(3600.0) as u64;
    save(dir, &credentials)?;
    Ok(credentials)
}

/// The listed models, in the server's order (the first is the default).
pub fn models(credentials: &Credentials) -> Result<Vec<Model>, String> {
    let mut response = agent()
        .get(MODELS)
        .header(
            "Authorization",
            &format!("Bearer {}", credentials.access_token),
        )
        .header("Accept", "application/json")
        .call()
        .map_err(|_| "Couldn't reach ChatGPT. Check your connection.".to_owned())?;
    if response.status().as_u16() != 200 {
        return Err("ChatGPT didn't list any models for this account.".into());
    }
    let root: Value = response
        .body_mut()
        .with_config()
        .limit(4 * 1024 * 1024)
        .read_json()
        .map_err(|_| "ChatGPT's model list couldn't be read.".to_owned())?;
    let list = root["models"]
        .as_array()
        .or_else(|| root["data"].as_array())
        .cloned()
        .unwrap_or_default();
    Ok(list
        .iter()
        .filter(|m| m["visibility"].as_str().is_none_or(|v| v == "list"))
        .filter_map(|m| {
            let slug = m["slug"].as_str().or_else(|| m["id"].as_str())?.to_owned();
            let efforts = m["supported_reasoning_levels"]
                .as_array()
                .map(|levels| {
                    levels
                        .iter()
                        .filter_map(|l| {
                            l.as_str()
                                .or_else(|| l["effort"].as_str())
                                .map(str::to_owned)
                        })
                        .collect()
                })
                .unwrap_or_default();
            Some(Model {
                name: m["display_name"]
                    .as_str()
                    .filter(|n| !n.is_empty())
                    .unwrap_or(&slug)
                    .to_owned(),
                slug,
                efforts,
            })
        })
        .collect())
}

/// The supported effort nearest the one wanted (as on iPhone).
pub fn effort(desired: &str, supported: &[String]) -> Option<String> {
    const ORDER: [&str; 6] = ["minimal", "none", "low", "medium", "high", "xhigh"];
    if supported.is_empty() {
        return Some(desired.to_owned());
    }
    if supported.iter().any(|s| s == desired) {
        return Some(desired.to_owned());
    }
    let target = ORDER.iter().position(|o| *o == desired)? as i32;
    supported
        .iter()
        .filter_map(|s| {
            ORDER
                .iter()
                .position(|o| o == s)
                .map(|i| (s, (i as i32 - target).abs(), i))
        })
        .min_by_key(|(_, distance, index)| (*distance, *index))
        .map(|(s, _, _)| s.clone())
        .or_else(|| supported.first().cloned())
}

/// Streams one answer: `on_text` gets each piece of the reply as it arrives.
/// Returns when the response completes, fails, or `cancelled()` turns true.
pub fn stream(
    credentials: &Credentials,
    model: &Model,
    instructions: &str,
    turns: &[Turn],
    mut on_text: impl FnMut(&str),
    cancelled: impl Fn() -> bool,
) -> Result<(), String> {
    let input: Vec<Value> = turns
        .iter()
        .map(|turn| {
            json!({
                "type": "message",
                "role": match turn.role { Role::User => "user", Role::Assistant => "assistant" },
                "content": [{
                    "type": if turn.role == Role::User { "input_text" } else { "output_text" },
                    "text": turn.text,
                }],
            })
        })
        .collect();
    let mut body = json!({
        "model": model.slug,
        "instructions": instructions,
        "input": input,
        "store": false,
        "stream": true,
    });
    if let Some(effort) = effort("high", &model.efforts) {
        body["reasoning"] = json!({ "effort": effort });
    }
    let agent: ureq::Agent = ureq::Agent::config_builder()
        .timeout_global(Some(Duration::from_secs(180)))
        .http_status_as_error(false)
        .build()
        .into();
    let mut response = agent
        .post(RESPONSES)
        .header(
            "Authorization",
            &format!("Bearer {}", credentials.access_token),
        )
        .header("Accept", "text/event-stream")
        .send_json(&body)
        .map_err(|_| "Couldn't reach ChatGPT. Check your connection.".to_owned())?;
    let status = response.status().as_u16();
    if status != 200 {
        let error: Value = response.body_mut().read_json().unwrap_or(Value::Null);
        let code = error["error"]["code"].as_str().unwrap_or("");
        return Err(match (status, code) {
            (_, "subscription_sharing_usage_limit_exceeded") => {
                "You've reached your ChatGPT usage limit for now. It resets soon.".into()
            }
            (401, _) | (_, "token_expired") => "Your ChatGPT session ended. Sign in again.".into(),
            (429, _) => "ChatGPT is busy. Try again in a moment.".into(),
            _ => "ChatGPT couldn't answer right now. Try again in a moment.".into(),
        });
    }
    let reader = BufReader::new(response.body_mut().as_reader());
    let mut data = String::new();
    for line in reader.lines() {
        if cancelled() {
            return Ok(());
        }
        let line = line.map_err(|_| "The answer was cut off. Try again.".to_owned())?;
        if let Some(value) = line.strip_prefix("data:") {
            data.push_str(value.trim_start());
            continue;
        }
        if !line.is_empty() || data.is_empty() {
            continue;
        }
        let event: Value = serde_json::from_str(&std::mem::take(&mut data)).unwrap_or(Value::Null);
        match event["type"].as_str().unwrap_or("") {
            "response.output_text.delta" => {
                if let Some(delta) = event["delta"].as_str() {
                    on_text(delta);
                }
            }
            "response.completed" | "response.done" => return Ok(()),
            "response.incomplete" => return Ok(()),
            "response.failed" | "error" => {
                return Err(event["response"]["error"]["message"]
                    .as_str()
                    .or_else(|| event["message"].as_str())
                    .unwrap_or("ChatGPT couldn't finish the answer.")
                    .to_owned())
            }
            _ => {}
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64url_round_trips_and_matches_rfc7636() {
        // RFC 7636 appendix B: the S256 challenge of the sample verifier.
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
        let challenge =
            base64url(ring::digest::digest(&ring::digest::SHA256, verifier.as_bytes()).as_ref());
        assert_eq!(challenge, "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM");
        assert_eq!(base64url_decode(&base64url(b"nora!")).unwrap(), b"nora!");
    }

    #[test]
    fn escaping_round_trips() {
        let value = "a b&c=d/é";
        assert_eq!(unescape(&escape(value)), value);
    }

    #[test]
    fn effort_picks_the_nearest_supported_level() {
        let supported = vec!["low".to_owned(), "medium".to_owned()];
        assert_eq!(effort("high", &supported).as_deref(), Some("medium"));
        assert_eq!(effort("low", &supported).as_deref(), Some("low"));
        assert_eq!(effort("high", &[]).as_deref(), Some("high"));
    }
}
