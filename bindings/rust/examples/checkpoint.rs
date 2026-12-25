//! Resume an order when its freight quote arrives.
mod support;
use zembed::{Reply, Runtime, json};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    support::block_on(run())
}

async fn run() -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::new()?;
    let (id, checkpoint) = {
        let mut order = runtime.js.spawn(
            "const subtotal = 48
             return subtotal + await tools.freight('Lisbon')",
        )?;
        let wait = order.next().await?.ok_or("missing wait")?;
        let id = wait.pending.first().ok_or("missing quote")?.id();
        (id, order.checkpoint()?)
    };

    let mut resumed = runtime.js.restore_checkpoint(
        &checkpoint,
        &[Reply::Resolve {
            id,
            value: json!(7),
            now: None,
        }],
    )?;
    resumed.next().await?;

    let result = resumed.result().ok_or("missing order")??;
    assert_eq!(result.value, Some(json!(55)));
    Ok(())
}
