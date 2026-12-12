use crate::catalog::Operation;
use chrono::{DateTime, Utc};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use sqlx::{PgPool, Postgres, Transaction};
use std::future::Future;
use uuid::Uuid;

pub struct Owner<'a> {
    pub organization: &'a str,
    pub account: &'a str,
}
#[derive(Debug)]
pub enum Error {
    Conflict,
    Invalid,
    Missing,
    Expired,
    #[allow(
        dead_code,
        reason = "Only the hosted authority adapter returns this error"
    )]
    AuthorityUnavailable,
    Store,
}
impl From<sqlx::Error> for Error {
    fn from(e: sqlx::Error) -> Self {
        if let Some(db) = e.as_database_error() {
            match db.code().as_deref() {
                Some("F1001" | "23505" | "40001" | "40P01") => return Self::Conflict,
                Some("P0002") => return Self::Missing,
                Some(
                    "F1002" | "P0001" | "22023" | "23503" | "23502" | "23514" | "22P02" | "22007"
                    | "22008" | "22003",
                ) => return Self::Invalid,
                _ => {}
            }
        }
        Self::Store
    }
}
type Tx<'a> = Transaction<'a, Postgres>;
async fn authorize(tx: &mut Tx<'_>, owner: &Owner<'_>, book: Uuid) -> Result<(), Error> {
    sqlx::query_scalar::<_, Uuid>(
        "SELECT id FROM finance_books WHERE id=$1 AND organization_id=$2 AND owner_id=$3 FOR SHARE",
    )
    .bind(book)
    .bind(owner.organization)
    .bind(owner.account)
    .fetch_optional(&mut **tx)
    .await?
    .ok_or(Error::Missing)?;
    Ok(())
}
fn uuid(args: &Value, key: &str) -> Result<Uuid, Error> {
    args[key]
        .as_str()
        .and_then(|s| s.parse().ok())
        .ok_or(Error::Invalid)
}
pub async fn execute(
    db: &PgPool,
    owner: Owner<'_>,
    op: &Operation,
    args: &Value,
    key: Option<&str>,
    recover: bool,
    expires: DateTime<Utc>,
    recheck: impl Future<Output = Result<(), Error>>,
) -> Result<Option<Value>, Error> {
    if op.write != key.is_some() || recover && !op.write {
        return Err(Error::Invalid);
    }
    let mut tx = db.begin().await?;
    sqlx::query("SET LOCAL lock_timeout='3s'")
        .execute(&mut *tx)
        .await?;
    if args.get("book_id").is_some() {
        let book = uuid(args, "book_id")?;
        authorize(&mut tx, &owner, book).await?;
        if (op.write
            || matches!(
                op.name,
                "entries.preview_correction"
                    | "organization.preview"
                    | "entries.preview_batch"
                    | "entries.preview_relation"
                    | "categories.preview_move"
                    | "groups.inspect"
            ))
            && !recover
        {
            // A correction preview briefly simulates a posting and rolls it back.
            sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1,1))")
                .bind(book.to_string())
                .execute(&mut *tx)
                .await?;
        }
    }
    let mut prior = None;
    let arguments_digest = format!("{:x}", Sha256::digest(args.to_string().as_bytes()));
    if let Some(key) = key {
        let lock = json!([owner.organization, owner.account, key]).to_string();
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1,0))")
            .bind(lock)
            .execute(&mut *tx)
            .await?;
        let row:Option<(String,String,Uuid,Value)>=sqlx::query_as("SELECT operation,arguments_digest,book_id,result FROM finance_receipts WHERE organization_id=$1 AND owner_id=$2 AND request_key=$3")
            .bind(owner.organization).bind(owner.account).bind(key).fetch_optional(&mut *tx).await?;
        if let Some((name, original, book, result)) = row {
            if name != op.name || original != arguments_digest {
                return Err(Error::Conflict);
            }
            authorize(&mut tx, &owner, book).await?;
            prior = Some(result);
        }
    }
    let result = if prior.is_some() || recover {
        prior
    } else {
        let mut result: Value = sqlx::query_scalar("SELECT finance_apply($1,$2,$3,$4)")
            .bind(owner.organization)
            .bind(owner.account)
            .bind(op.name)
            .bind(args)
            .fetch_one(&mut *tx)
            .await?;
        if let Some(key) = key {
            let book = if matches!(op.name, "books.create" | "books.open_default") {
                uuid(&result, "book_id")?
            } else {
                uuid(args, "book_id")?
            };
            let receipt = Uuid::new_v4();
            result["receipt_ref"] = json!(receipt);
            sqlx::query("INSERT INTO finance_receipts(organization_id,owner_id,request_key,operation,arguments_digest,book_id,receipt_id,result) VALUES($1,$2,$3,$4,$5,$6,$7,$8)")
                .bind(owner.organization).bind(owner.account).bind(key).bind(op.name).bind(&arguments_digest).bind(book).bind(receipt).bind(&result).execute(&mut *tx).await?;
        }
        Some(result)
    };
    recheck.await?;
    if Utc::now() >= expires {
        return Err(Error::Expired);
    }
    tx.commit().await?;
    Ok(result)
}
