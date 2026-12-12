use zillion_finance::{MIGRATIONS, pool};
#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    MIGRATIONS.run(&pool()?).await?;
    Ok(())
}
