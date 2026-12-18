//! Quote an order again when another release wrote its checkpoint.
mod support;
use std::io::{self, Write};
use zembed::{Error, Incompatibility, Sandbox, json};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    support::block_on(run())
}

async fn run() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let order = "const subtotal = 48
                 return subtotal + await tools.freight('Lisbon')";
    let mut checkpoint = {
        let mut saved = sandbox.js.spawn(order)?;
        saved.next().await?;
        saved.checkpoint()?
    };
    // The format byte the previous release wrote.
    *checkpoint.get_mut(3).ok_or("short checkpoint")? = b'4';

    let restored = sandbox.js.restore_checkpoint(&checkpoint, &[]);
    let mut resumed = match restored {
        Err(Error::Incompatible(reason @ Incompatibility::Format)) => {
            writeln!(io::stdout(), "{reason:?}")?; // Format
            sandbox.js.spawn(order)?
        }
        other => other?,
    };
    let wait = resumed.next().await?.ok_or("missing wait")?;
    let id = wait.pending.first().ok_or("missing quote")?.id();
    resumed.resolve(id, json!(7))?;
    resumed.next().await?;

    let result = resumed.result().ok_or("missing order")??;
    assert_eq!(result.value, Some(json!(55)));
    Ok(())
}
