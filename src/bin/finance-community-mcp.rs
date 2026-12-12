#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = std::env::args().skip(1);
    let read_only = match (args.next().as_deref(), args.next()) {
        (None, None) => false,
        (Some("--read-only"), None) => true,
        _ => return Err("Expected only optional --read-only".into()),
    };
    zillion_finance::community::serve(read_only).await
}
