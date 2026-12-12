// Shared crate root for hosted Finance and the Community Edition source distribution.
use axum::{Router, extract::State, http::StatusCode, routing::get};
use sqlx::{PgPool, postgres::PgPoolOptions};
use std::{env, time::Duration};

pub static MIGRATIONS: sqlx::migrate::Migrator = sqlx::migrate!();

pub fn pool() -> Result<PgPool, Box<dyn std::error::Error>> {
    let url = env::var("FINANCE_DATABASE_URL")?;
    Ok(PgPoolOptions::new()
        .max_connections(5)
        .acquire_timeout(Duration::from_secs(3))
        .connect_lazy(&url)?)
}

pub async fn schema_ready(pool: &PgPool) -> Result<bool, sqlx::Error> {
    let applied: Vec<(i64, bool, Vec<u8>)> =
        sqlx::query_as("SELECT version, success, checksum FROM _sqlx_migrations ORDER BY version")
            .fetch_all(pool)
            .await?;
    Ok(applied.len() == MIGRATIONS.iter().count()
        && applied
            .iter()
            .zip(MIGRATIONS.iter())
            .all(|((version, success, checksum), m)| {
                *success && *version == m.version && checksum.as_slice() == m.checksum.as_ref()
            }))
}

pub fn router(pool: PgPool) -> Router {
    Router::new()
        .route("/health/live", get(|| async { StatusCode::OK }))
        .route(
            "/health/ready",
            get(|State(pool): State<PgPool>| async move {
                if schema_ready(&pool).await.unwrap_or(false) {
                    StatusCode::OK
                } else {
                    StatusCode::SERVICE_UNAVAILABLE
                }
            }),
        )
        .with_state(pool)
}

pub mod catalog;
#[cfg(feature = "community")]
pub mod community;
#[cfg(feature = "community")]
mod mcp_stdio;
mod store;
pub fn identifier(s: &str) -> bool {
    (1..=128).contains(&s.len())
        && s.as_bytes()[0].is_ascii_alphanumeric()
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._:-".contains(&b))
}
