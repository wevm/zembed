//! Answer an agent's pandas script from the harness, as a Hand on the host would.
mod support;
use std::{
    error::Error,
    io::{self, Write},
};
use zembed::{Call, Sandbox, Value, json, sandbox};

fn main() -> Result<(), Box<dyn Error>> {
    support::block_on(run())
}

async fn run() -> Result<(), Box<dyn Error>> {
    let sandbox = Sandbox::create(
        sandbox::Create::default()
            .tools(vec![sandbox::fs(), sandbox::python()])
            .files(vec![(
                "/work/sales.csv".into(),
                b"region,total\neast,5\nwest,7\neast,7\n".to_vec(),
            )]),
    )?;
    let mut report = sandbox.py.spawn(
        "import pandas as pd\n\
         sales = pd.read_csv('sales.csv')\n\
         print(sales.groupby('region')['total'].sum())",
    )?;

    // pandas is a C extension, so the cell yields the whole script before it runs.
    let wait = report.next().await?.ok_or("missing wait")?;
    let Some(Call::Tool {
        id, tool, input, ..
    }) = wait.pending.first().cloned()
    else {
        return Err("missing call".into());
    };
    assert_eq!(tool, "py.command");
    assert_eq!(input.get("modules"), Some(&json!(["pandas"])));
    report.resolve(
        id,
        json!({
            "status": 0,
            "stdout": "region\neast    12\nwest     7\nName: total, dtype: int64\n",
        }),
    )?;
    report.next().await?;

    let result = report.result().ok_or("missing report")??;
    let value = result.value.ok_or("missing value")?;
    let stdout = value.get("stdout").and_then(Value::as_str);
    assert_eq!(
        stdout,
        Some("region\neast    12\nwest     7\nName: total, dtype: int64\n")
    );
    write!(io::stdout(), "{}", stdout.unwrap_or_default())?;
    Ok(())
}
