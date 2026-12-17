//! Resume an order when its freight quote arrives.
mod support;
use zembed::{Reply, Sandbox, json};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    support::block_on(run())
}

async fn run() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let (id, checkpoint) = {
        let mut order = sandbox.js.spawn(
            "const subtotal = 48
             return subtotal + await tools.freight('Lisbon')",
        )?;
        let wait = order.next().await?.ok_or("missing wait")?;
        let id = wait.pending.first().ok_or("missing quote")?.id();
        (id, order.checkpoint()?)
    };

    let mut resumed = sandbox.js.restore_checkpoint(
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
