//! Total an order with Python on the private files.
mod support;
use std::{
    error::Error,
    io::{self, Write},
};
use zembed::{Sandbox, sandbox};

fn main() -> Result<(), Box<dyn Error>> {
    support::block_on(run())
}

async fn run() -> Result<(), Box<dyn Error>> {
    let sandbox = Sandbox::create(
        sandbox::Create::default()
            .tools(vec![sandbox::fs(), sandbox::python()])
            .files(vec![(
                "/work/order.csv".into(),
                b"apple,3,0.5\npear,2,1.25\n".to_vec(),
            )]),
    )?;

    // Python reads and writes the files the host sees. No code reaches the host.
    let result = sandbox
        .py
        .exec(
            "rows = [line.split(',') for line in open('order.csv')]\n\
         total = sum(int(n) * float(price) for _, n, price in rows)\n\
         open('total.txt', 'w').write(f'{total:.2f}')\n\
         print(total)",
            &sandbox::PythonOptions::default(),
        )
        .await?;
    assert_eq!(result.stdout, "4.0\n");
    write!(io::stdout(), "{}", result.stdout)?;
    Ok(())
}
