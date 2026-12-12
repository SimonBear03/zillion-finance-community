//! Line-delimited stdio MCP transport, independent of storage and Finance operations.
use serde_json::{Value, json};
use std::io::{BufRead, Read, Write};
const MAX_FRAME: usize = 96 * 1024;
const PROTOCOLS: &[&str] = &["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];
pub(crate) type RpcResult = Result<Value, (i32, &'static str)>;
pub(crate) trait Service {
    fn name(&self) -> &str;
    fn instructions(&self) -> &str;
    fn tools(&self) -> Vec<Value>;
    async fn call(&self, params: &Value) -> RpcResult;
}
async fn dispatch(
    service: &impl Service,
    tools: &[Value],
    initialized: &mut bool,
    method: &str,
    params: &Value,
) -> RpcResult {
    match method {
        "initialize" if !*initialized => {
            let requested = params["protocolVersion"]
                .as_str()
                .ok_or((-32602, "Missing protocol version"))?;
            let version = PROTOCOLS
                .iter()
                .copied()
                .find(|v| *v == requested)
                .unwrap_or(PROTOCOLS[0]);
            *initialized = true;
            Ok(
                json!({"protocolVersion":version,"capabilities":{"tools":{}},"serverInfo":{"name":service.name(),"version":env!("CARGO_PKG_VERSION")},"instructions":service.instructions()}),
            )
        }
        "ping" => Ok(json!({})),
        _ if !*initialized => Err((-32600, "Initialize first")),
        "tools/list" => {
            let start = match params.get("cursor") {
                None => 0,
                Some(v) => v
                    .as_str()
                    .and_then(|s| s.parse::<usize>().ok())
                    .filter(|i| *i < tools.len())
                    .ok_or((-32602, "Invalid cursor"))?,
            };
            let end = (start + 32).min(tools.len());
            let mut page = json!({"tools":tools[start..end]});
            if end < tools.len() {
                page["nextCursor"] = json!(end.to_string())
            }
            Ok(page)
        }
        "tools/call" => service.call(params).await,
        _ => Err((-32601, "Method not found")),
    }
}
pub(crate) async fn serve(service: impl Service) -> Result<(), Box<dyn std::error::Error>> {
    let mut initialized = false;
    let tools = service.tools();
    let mut input = std::io::stdin().lock();
    let mut output = std::io::stdout().lock();
    let mut bytes = Vec::new();
    loop {
        bytes.clear();
        let n = (&mut input)
            .take((MAX_FRAME + 1) as u64)
            .read_until(b'\n', &mut bytes)?;
        if n == 0 {
            break;
        }
        if n > MAX_FRAME {
            return Err("MCP frame exceeds Community limit".into());
        }
        let mut id = Value::Null;
        let result = match serde_json::from_slice::<Value>(&bytes) {
            Ok(req) if req["jsonrpc"] == "2.0" && req["method"].is_string() => {
                let Some(request_id) = req.get("id") else {
                    continue;
                };
                id = request_id.clone();
                if id.is_string() || id.is_i64() || id.is_u64() {
                    dispatch(
                        &service,
                        &tools,
                        &mut initialized,
                        req["method"].as_str().unwrap(),
                        &req["params"],
                    )
                    .await
                } else {
                    id = Value::Null;
                    Err((-32600, "Invalid request ID"))
                }
            }
            Ok(_) => Err((-32600, "Invalid JSON-RPC request")),
            Err(_) => Err((-32700, "Invalid JSON")),
        };
        let response = match result {
            Ok(v) => json!({"jsonrpc":"2.0","id":id,"result":v}),
            Err((code, message)) => {
                json!({"jsonrpc":"2.0","id":id,"error":{"code":code,"message":message}})
            }
        };
        serde_json::to_writer(&mut output, &response)?;
        output.write_all(b"\n")?;
        output.flush()?;
    }
    Ok(())
}
