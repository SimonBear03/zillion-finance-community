//! Single-owner MCP server for the private Unix socket inside the Community container.
use crate::mcp_stdio::{RpcResult, Service};
use crate::{catalog, identifier, store};
use chrono::{Duration, Utc};
use serde_json::{Value, json};
use sqlx::PgPool;
use uuid::Uuid;

const DATABASE: &str = "postgresql://finance_community@localhost/finance?host=/var/run/postgresql";

struct Server {
    read_only: bool,
    db: PgPool,
    owner: String,
    schemas: Vec<jsonschema::Validator>,
}

fn tool(op: &catalog::Operation) -> Value {
    let mut schema = catalog::schema(op);
    if op.write {
        schema["properties"]["idempotency_key"] = json!({"type":"string","pattern":"^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$","description":"Choose once per intended write. Reuse with identical inputs after interruption."});
        schema["required"]
            .as_array_mut()
            .unwrap()
            .push(json!("idempotency_key"));
        schema["properties"]["recover_receipt"] = json!({"type":"boolean","description":"Look up the original result without executing the write."});
    }
    json!({"name":format!("finance_{}",op.name.replace('.',"_")),"description":op.description,"inputSchema":schema,
        "annotations":{"readOnlyHint":!op.write,"idempotentHint":true,"openWorldHint":false}})
}

fn content(value: Value, error: bool) -> Value {
    json!({"content":[{"type":"text","text":value.to_string()}],"isError":error})
}

impl Service for Server {
    fn name(&self) -> &str {
        "zillion-finance-community"
    }
    fn instructions(&self) -> &str {
        if self.read_only {
            return "Read-only connection. Read finance_guide_get. Writes are unavailable.";
        }
        "Read finance_guide_get. Writes require a stable idempotency_key. The local OS user controls this private installation."
    }
    fn tools(&self) -> Vec<Value> {
        catalog::OPS
            .iter()
            .filter(|op| !self.read_only || !op.write)
            .map(tool)
            .collect()
    }

    async fn call(&self, params: &Value) -> RpcResult {
        let name = params["name"]
            .as_str()
            .ok_or((-32602, "Expected tool name"))?;
        let (index, op) = catalog::OPS
            .iter()
            .enumerate()
            .find(|(_, op)| name.strip_prefix("finance_") == Some(&op.name.replace('.', "_")))
            .ok_or((-32602, "Unknown Finance tool"))?;
        if self.read_only && op.write {
            return Ok(content(
                json!({"error":"read_only","operation":op.name}),
                true,
            ));
        }
        let mut args = params
            .get("arguments")
            .cloned()
            .unwrap_or_else(|| json!({}));
        let invalid = || {
            content(
                json!({"error":"invalid_arguments","operation":op.name}),
                true,
            )
        };
        let Some(obj) = args.as_object_mut() else {
            return Ok(invalid());
        };
        let key = obj.remove("idempotency_key");
        let recover = obj.remove("recover_receipt");
        if (!op.write && (key.is_some() || recover.is_some()))
            || (op.write && !key.as_ref().and_then(Value::as_str).is_some_and(identifier))
            || recover.as_ref().is_some_and(|v| !v.is_boolean())
            || args.to_string().len() > 65536
            || !self.schemas[index].is_valid(&args)
        {
            return Ok(invalid());
        }
        let recovery = recover.and_then(|v| v.as_bool()).unwrap_or(false);
        let result = store::execute(
            &self.db,
            store::Owner {
                organization: "org:community",
                account: &self.owner,
            },
            op,
            &args,
            key.as_ref().and_then(Value::as_str),
            recovery,
            Utc::now() + Duration::seconds(60),
            async { Ok(()) },
        )
        .await;
        Ok(match result {
            Ok(value) if recovery => content(
                json!({"receipt_found":value.is_some(),"result":value}),
                false,
            ),
            Ok(Some(mut value)) => {
                if op.name == "guide.get" {
                    if let Some(guide) = value["guide"].as_str() {
                        value["guide"] = json!(format!(
                            "{guide} Community MCP writes require idempotency_key. For a lost response call the same tool with the same arguments and key plus recover_receipt=true. A missing receipt alone does not prove failure."
                        ));
                    }
                }
                content(value, false)
            }
            Ok(None) => content(Value::Null, false),
            Err(error) => {
                let code = match error {
                    store::Error::Conflict => "contract_conflict",
                    store::Error::Invalid => "invalid_request",
                    store::Error::Missing => "not_found_or_denied",
                    store::Error::Expired => "expired",
                    _ => "unavailable",
                };
                content(json!({"error":code,"operation":op.name}), true)
            }
        })
    }
}

pub async fn serve(read_only: bool) -> Result<(), Box<dyn std::error::Error>> {
    let db = PgPool::connect(DATABASE).await?;
    if !crate::schema_ready(&db).await? {
        return Err("Run the matching Community installer before connecting".into());
    }
    let id: Uuid =
        sqlx::query_scalar("SELECT owner_id FROM finance_community_identity WHERE singleton")
            .fetch_one(&db)
            .await?;
    let schemas = catalog::OPS
        .iter()
        .map(catalog::validator)
        .collect::<Result<Vec<_>, _>>()?;
    let server = Server {
        read_only,
        db,
        owner: format!("acct:{id}"),
        schemas,
    };
    crate::mcp_stdio::serve(server).await
}
