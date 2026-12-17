//! Quote a parcel without sending the order or the sandbox to the carrier.
mod support;
use zembed::{Call, Sandbox, sandbox};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    support::block_on(run())
}

async fn run() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox =
        Sandbox::create(sandbox::Create::default().tools(vec![sandbox::sh(), sandbox::python()]))?;
    let mut order = sandbox
        .sh
        .spawn(r#"python -c 'print(48 + int(tools.freight("Lisbon")))'"#)?;

    while let Some(state) = order.next().await? {
        let call = state.pending.first().ok_or("missing quote")?;
        let id = call.id();
        if matches!(call, Call::Tool { tool, input, .. } if tool == "freight" && input == "Lisbon")
        {
            order.resolve(id, "7")?;
        } else {
            order.reject(id, "No quote")?;
        }
    }

    let result = order.result().ok_or("missing order")??;
    assert_eq!(
        result.value.as_ref().and_then(|v| v.get("stdout")),
        Some(&zembed::json!("55\n"))
    );
    Ok(())
}
