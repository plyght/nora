use std::io::{self, BufRead, ErrorKind, Read, Write};

use serde_json::{json, Value};

const PROTOCOL: &str = "2025-11-25";
const VERSIONS: [&str; 4] = [PROTOCOL, "2025-06-18", "2025-03-26", "2024-11-05"];
const MAX_REQUEST: u64 = 65_536;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Source {
    Iphone,
    Direct,
}

impl Source {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Iphone => "iphone",
            Self::Direct => "direct",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Query {
    Sources,
    History { source: Source, days: u32 },
    RecentHeartRate { source: Source, minutes: u32 },
}

pub fn serve(
    enabled: impl Fn() -> bool,
    provider: impl Fn(Query) -> Result<Value, String>,
) -> io::Result<()> {
    serve_with(io::stdin().lock(), io::stdout().lock(), enabled, provider)
}

fn serve_with(
    mut input: impl BufRead,
    mut output: impl Write,
    enabled: impl Fn() -> bool,
    provider: impl Fn(Query) -> Result<Value, String>,
) -> io::Result<()> {
    if !enabled() {
        return Err(io::Error::new(
            ErrorKind::PermissionDenied,
            "Enable Local MCP in Nora Settings before connecting this client.",
        ));
    }

    let mut line = Vec::new();
    let mut version: Option<&str> = None;
    loop {
        line.clear();
        let length = (&mut input)
            .take(MAX_REQUEST + 1)
            .read_until(b'\n', &mut line)?;
        if length == 0 {
            return Ok(());
        }
        if length as u64 > MAX_REQUEST {
            return Err(io::Error::new(
                ErrorKind::InvalidData,
                "MCP request is too large",
            ));
        }
        let response = match serde_json::from_slice::<Value>(&line) {
            Ok(message) => handle(&message, &mut version, &enabled, &provider),
            Err(_) => Some(error(&Value::Null, -32700, "Parse error")),
        };
        if let Some(response) = response {
            serde_json::to_writer(&mut output, &response)?;
            output.write_all(b"\n")?;
            output.flush()?;
        }
    }
}

fn handle(
    message: &Value,
    version: &mut Option<&'static str>,
    enabled: &impl Fn() -> bool,
    provider: &impl Fn(Query) -> Result<Value, String>,
) -> Option<Value> {
    let id = message.get("id").unwrap_or(&Value::Null);
    if message["jsonrpc"] != "2.0" || !message.is_object() {
        return Some(error(id, -32600, "Invalid request"));
    }
    let Some(method) = message["method"].as_str() else {
        if message.get("result").is_some() || message.get("error").is_some() {
            return None;
        }
        return Some(error(id, -32600, "Invalid request"));
    };
    if message.get("id").is_none() {
        return None;
    }
    if !(id.is_string() || id.as_i64().is_some() || id.as_u64().is_some()) {
        return Some(error(&Value::Null, -32600, "Invalid request ID"));
    }
    let params = &message["params"];
    let result = match method {
        "initialize" => {
            let requested = params["protocolVersion"].as_str().unwrap_or(PROTOCOL);
            let selected = VERSIONS
                .into_iter()
                .find(|version| *version == requested)
                .unwrap_or(PROTOCOL);
            *version = Some(selected);
            json!({
                "protocolVersion": selected,
                "capabilities": {"tools":{"listChanged":false}},
                "serverInfo": {"name":"nora","version":env!("CARGO_PKG_VERSION")},
                "instructions": "Read cached Nora data only. Choose iPhone sync or direct ring sync explicitly."
            })
        }
        "ping" => json!({}),
        _ if version.is_none() => {
            return Some(error(id, -32002, "Initialize the MCP connection first."))
        }
        "tools/list" => json!({"tools": tools()}),
        "tools/call" => {
            if !enabled() {
                tool_error("Local MCP is disabled in Nora Settings.")
            } else {
                match query(params) {
                    Ok(query) => match provider(query) {
                        Ok(data) if version.is_some_and(|value| value >= "2025-06-18") => json!({
                            "content":[{"type":"text","text":data.to_string()}],
                            "structuredContent":data
                        }),
                        Ok(data) => json!({"content":[{"type":"text","text":data.to_string()}]}),
                        Err(message) => tool_error(&message),
                    },
                    Err(message) => return Some(error(id, -32602, message)),
                }
            }
        }
        _ => return Some(error(id, -32601, "Method not found")),
    };
    Some(json!({"jsonrpc":"2.0","id":id,"result":result}))
}

fn query(params: &Value) -> Result<Query, &'static str> {
    let method = params["name"].as_str().ok_or("A tool name is required.")?;
    let args = &params["arguments"];
    if !args.is_null() && !args.is_object() {
        return Err("Tool arguments must be an object.");
    }
    if method == "nora_sources" {
        return if args.as_object().is_none_or(serde_json::Map::is_empty) {
            Ok(Query::Sources)
        } else {
            Err("nora_sources takes no arguments.")
        };
    }
    let (field, default, max): (&str, u32, u32) = match method {
        "nora_history" => ("days", 7, 30),
        "nora_recent_heart_rate" => ("minutes", 60, 1_440),
        _ => return Err("Unknown Nora tool."),
    };
    let source = match args["source"].as_str() {
        Some("iphone") => Source::Iphone,
        Some("direct") => Source::Direct,
        _ => return Err("Choose source iphone or direct."),
    };
    if args
        .as_object()
        .is_some_and(|args| args.keys().any(|key| key != "source" && key != field))
    {
        return Err("Unexpected tool argument.");
    }
    let span = match args.get(field) {
        Some(value) => value
            .as_u64()
            .filter(|value| (1..=u64::from(max)).contains(value))
            .map(|value| value as u32)
            .ok_or("The requested time range is out of bounds.")?,
        None => default,
    };
    Ok(match field {
        "days" => Query::History { source, days: span },
        _ => Query::RecentHeartRate {
            source,
            minutes: span,
        },
    })
}

fn tools() -> [Value; 3] {
    [
        tool(
            "nora_sources",
            "List available cached Nora data sources.",
            json!({
                "type":"object","properties":{},"additionalProperties":false
            }),
        ),
        tool(
            "nora_history",
            "Read synced sleep, activity, scores and heart rate history for one source.",
            schema("days", 7, 30),
        ),
        tool(
            "nora_recent_heart_rate",
            "Read recent cached heart rate measurements for one source.",
            schema("minutes", 60, 1440),
        ),
    ]
}

fn schema(field: &str, default: u32, max: u32) -> Value {
    json!({
        "type":"object","required":["source"],"additionalProperties":false,
        "properties":{
            "source":{"type":"string","enum":["iphone","direct"]},
            (field):{"type":"integer","minimum":1,"maximum":max,"default":default}
        }
    })
}

fn tool(name: &str, description: &str, schema: Value) -> Value {
    json!({
        "name":name,"description":description,"inputSchema":schema,
        "annotations":{"readOnlyHint":true,"destructiveHint":false,"openWorldHint":false}
    })
}

fn tool_error(message: &str) -> Value {
    json!({"content":[{"type":"text","text":message}],"isError":true})
}

fn error(id: &Value, code: i32, message: &str) -> Value {
    json!({"jsonrpc":"2.0","id":id,"error":{"code":code,"message":message}})
}

#[cfg(test)]
mod tests {
    use std::{cell::Cell, io::Cursor};

    use super::*;

    #[test]
    fn stdio_negotiates_and_routes_both_sources_without_emitting_notifications() {
        let lines = concat!(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\"}}\n",
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}\n",
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"nora_history\",\"arguments\":{\"source\":\"iphone\"}}}\n",
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"nora_recent_heart_rate\",\"arguments\":{\"source\":\"direct\",\"minutes\":15}}}\n",
        );
        let mut output = Vec::new();
        serve_with(
            Cursor::new(lines),
            &mut output,
            || true,
            |query| {
                Ok(match query {
                    Query::History {
                        source: Source::Iphone,
                        days: 7,
                    } => json!({"source":"iphone"}),
                    Query::RecentHeartRate {
                        source: Source::Direct,
                        minutes: 15,
                    } => json!({"source":"direct"}),
                    other => panic!("Unexpected query: {other:?}"),
                })
            },
        )
        .unwrap();
        let values: Vec<Value> = std::str::from_utf8(&output)
            .unwrap()
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        assert_eq!(values.len(), 4);
        assert_eq!(values[0]["result"]["protocolVersion"], PROTOCOL);
        assert_eq!(values[1]["result"]["tools"].as_array().unwrap().len(), 3);
        assert_eq!(values[2]["result"]["structuredContent"]["source"], "iphone");
        assert_eq!(values[3]["result"]["structuredContent"]["source"], "direct");
    }

    #[test]
    fn disabling_in_settings_revokes_existing_sessions() {
        let enabled = Cell::new(true);
        let mut version = Some(PROTOCOL);
        let message =
            json!({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"nora_sources"}});
        let provide = |_| Ok(json!({"sources":[]}));
        assert_eq!(
            handle(&message, &mut version, &|| enabled.get(), &provide).unwrap()["result"]
                ["structuredContent"]["sources"],
            json!([])
        );
        enabled.set(false);
        assert_eq!(
            handle(&message, &mut version, &|| enabled.get(), &|_| panic!(
                "Disabled data was read"
            ))
            .unwrap()["result"]["isError"],
            true
        );
    }

    #[test]
    fn invalid_arguments_never_reach_the_provider() {
        assert!(
            query(&json!({"name":"nora_history","arguments":{"source":"direct","days":31}}))
                .is_err()
        );
        assert!(query(
            &json!({"name":"nora_recent_heart_rate","arguments":{"source":"iphone","minutes":0}})
        )
        .is_err());
        assert!(query(&json!({"name":"nora_history","arguments":{"source":"other"}})).is_err());
        assert!(query(&json!({"name":"nora_sources","arguments":{"path":"/tmp"}})).is_err());
    }
}
