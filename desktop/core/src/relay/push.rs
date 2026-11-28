//! Receives what Nora on the iPhone pushes on every wake (live readings, synced
//! history), so this computer stays current while the iPhone app is in the
//! background, when iOS won't let it answer polls. Listens only on this machine's
//! tailnet address, accepts only the paired iPhone's address and pairing token,
//! and caps sizes. Polling continues alongside.

use std::net::{Ipv4Addr, SocketAddr};

use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    time::{timeout, Duration},
};

use super::{RelayHistory, RelayLive};

pub(crate) const PUSH_PORT: u16 = 8744;
const MAX_HEADER: usize = 8192;
const MAX_LIVE: usize = 4096;
const MAX_HISTORY: usize = 32 * 1024 * 1024;

pub(crate) enum Pushed {
    Live(RelayLive),
    History(RelayHistory),
}

/// Listens until the task is aborted (the relay changes or is forgotten).
pub(crate) async fn listen(
    local: Ipv4Addr,
    phone: Ipv4Addr,
    token: String,
    deliver: impl Fn(Pushed) + Send + Sync + 'static,
) {
    let Ok(listener) = TcpListener::bind(SocketAddr::from((local, PUSH_PORT))).await else {
        return;
    };
    let deliver = std::sync::Arc::new(deliver);
    loop {
        let Ok((stream, peer)) = listener.accept().await else {
            continue;
        };
        if peer.ip() != phone {
            continue;
        }
        let token = token.clone();
        let deliver = deliver.clone();
        tokio::spawn(async move {
            if let Ok(Some(pushed)) =
                timeout(Duration::from_secs(20), receive(stream, &token)).await
            {
                deliver(pushed);
            }
        });
    }
}

async fn receive(mut stream: TcpStream, token: &str) -> Option<Pushed> {
    let mut buffer = Vec::with_capacity(4096);
    let mut chunk = [0u8; 16 * 1024];
    let end = loop {
        let read = stream.read(&mut chunk).await.ok()?;
        if read == 0 {
            return None;
        }
        buffer.extend_from_slice(&chunk[..read]);
        if let Some(end) = find(&buffer, b"\r\n\r\n") {
            break end;
        }
        if buffer.len() > MAX_HEADER {
            return respond(&mut stream, "400 Bad Request").await;
        }
    };
    let Some((path, length)) = header(&buffer[..end], token) else {
        return respond(&mut stream, "401 Unauthorized").await;
    };
    let mut body = buffer.split_off(end + 4);
    while body.len() < length {
        let read = stream.read(&mut chunk).await.ok()?;
        if read == 0 {
            return None;
        }
        body.extend_from_slice(&chunk[..read]);
    }
    body.truncate(length);
    let pushed = match path {
        "/v1/live" => serde_json::from_slice(&body).ok().map(Pushed::Live),
        _ => serde_json::from_slice(&body).ok().map(Pushed::History),
    };
    let status = if pushed.is_some() {
        "204 No Content"
    } else {
        "400 Bad Request"
    };
    let _ = stream
        .write_all(
            format!("HTTP/1.1 {status}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                .as_bytes(),
        )
        .await;
    pushed
}

async fn respond(stream: &mut TcpStream, status: &str) -> Option<Pushed> {
    let _ = stream
        .write_all(
            format!("HTTP/1.1 {status}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                .as_bytes(),
        )
        .await;
    None
}

fn find(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack
        .windows(needle.len())
        .position(|window| window == needle)
}

/// The request line and headers: a POST to a known path, the pairing token, and a
/// Content-Length within the path's limit.
fn header(raw: &[u8], token: &str) -> Option<(&'static str, usize)> {
    let text = std::str::from_utf8(raw).ok()?;
    let mut lines = text.split("\r\n");
    let mut request = lines.next()?.split(' ');
    if request.next()? != "POST" {
        return None;
    }
    let (path, limit) = match request.next()? {
        "/v1/live" => ("/v1/live", MAX_LIVE),
        "/v1/history" => ("/v1/history", MAX_HISTORY),
        _ => return None,
    };
    let expected = format!("Bearer {token}");
    let mut authorized = false;
    let mut length = None;
    for line in lines {
        let Some((key, value)) = line.split_once(':') else {
            continue;
        };
        let value = value.trim();
        match key.trim().to_ascii_lowercase().as_str() {
            "authorization" => {
                authorized = value.len() == expected.len()
                    && value
                        .bytes()
                        .zip(expected.bytes())
                        .fold(0u8, |acc, (a, b)| acc | (a ^ b))
                        == 0;
            }
            "content-length" => length = value.parse::<usize>().ok(),
            _ => {}
        }
    }
    let length = length.filter(|length| *length <= limit)?;
    authorized.then_some((path, length))
}

#[cfg(test)]
mod tests {
    use super::header;

    #[test]
    fn accepts_only_a_known_post_with_the_token_and_a_sane_length() {
        let token = "ab".repeat(32);
        let ok = format!(
            "POST /v1/live HTTP/1.1\r\nAuthorization: Bearer {token}\r\nContent-Length: 40"
        );
        assert_eq!(header(ok.as_bytes(), &token), Some(("/v1/live", 40)));
        for bad in [
            ok.replace("POST", "GET"),
            ok.replace("/v1/live", "/v1/other"),
            ok.replace(&token, &"cd".repeat(32)),
            ok.replace("Content-Length: 40", "Content-Length: 99999"),
            ok.replace("\r\nContent-Length: 40", ""),
        ] {
            assert_eq!(header(bad.as_bytes(), &token), None, "{bad}");
        }
    }
}
