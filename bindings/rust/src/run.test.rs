//! Drive automatic runs: guest stops, cancellation, timers and output budgets.
#[path = "support.test.rs"]
mod support;

use std::{future::poll_fn, task::Poll};
use support::wait;
use zembed::{
    Error, ExecOptions, Output, RunError, Sandbox, SessionOptions, SpawnOptions, Status, json,
    sandbox,
};

#[test]
fn concurrent_tools_and_timers() -> Result<(), Box<dyn std::error::Error>> {
    // A session drains the loser of Promise.race before the next turn can start.
    let slow = |_, _: zembed::Value| {
        let mut first = true;
        poll_fn(move |cx| {
            if std::mem::take(&mut first) {
                cx.waker().wake_by_ref();
                Poll::Pending
            } else {
                Poll::Ready(Ok(json!(0)))
            }
        })
    };
    let sandbox = Sandbox::with_tool(
        sandbox::tool("market")
            .action("slow", slow)
            .action("echo", |_, input| async move { Ok(input) }),
    )?;
    let mut session = sandbox
        .js
        .session()
        .create(SessionOptions::default().stored([("seed".into(), json!(9))].into()))?;
    let result = wait(session.exec(
        r"
            const timer = setTimeout(() => text('bad'), 1000);
            const winner = await Promise.race([tools.market.slow(), tools.market.echo(load('seed'))]);
            clearTimeout(timer); store('answer', winner);
            await new Promise(resolve => setTimeout(resolve, 2));
            text(load('answer')); image('data:image/png;base64,AA==');
            try { await tools.missing() } catch (e) { text(e.message) }
        ",
    ))?;
    assert_eq!(result.stored, [("answer".to_owned(), json!(9))].into());
    assert_eq!(
        result.output,
        [
            Output::Text("9".into()),
            Output::Image {
                data_url: "data:image/png;base64,AA==".into(),
                detail: "high".into()
            },
            Output::Text("Unknown tool: missing".into()),
        ]
    );
    Ok(())
}

#[test]
fn run_errors_match_the_guest_wire_form() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    // The expected strings come from the shared wire contract, not from this host.
    let source = r#"
        const show = async (code, options) => JSON.stringify(await tools.js.exec(code, options));
        text(await show('text(1)'));
        text(await show("text('a'); await tools.fs.readText({path:'x'})", {tools:['js']}));
        text(await show('for (;;) {}', {limits:{fuel:21000}}));
        text(await show('throw 1'));
        const failed = await tools.js.exec('text(1); throw new Error("boom")');
        text([Object.keys(failed), Object.keys(failed.error), failed.error.message]);
    "#;
    let lines = [
        r#"{"status":"ok","output":[{"type":"text","text":"1"}],"stored":{}}"#,
        r#"{"status":"denied","tool":"fs.readText","output":[{"type":"text","text":"a"}],"stored":{}}"#,
        r#"{"status":"limited","limit":"fuel","output":[],"stored":{}}"#,
        r#"{"status":"failed","error":{"message":"1"},"output":[],"stored":{}}"#,
        r#"[["status","error","output","stored"],["message","stack"],"Error: boom"]"#,
    ];
    assert_eq!(
        wait(sandbox.js.exec(source))?.output,
        lines.map(|line| Output::Text(line.into()))
    );
    // A fresh run and its nested run fire timers. The run ends once no promise remains pending,
    // so the 50 ms timer never prints.
    let timers = wait(sandbox.js.exec(
        r#"
            setTimeout(() => text('late'), 50);
            await new Promise((resolve) => setTimeout(resolve, 1));
            const child = await tools.js.exec(
                "await new Promise((resolve) => setTimeout(resolve, 1)); text('nested')");
            text('fired:' + child.status + ':' + child.output[0].text);
        "#,
    ))?;
    assert_eq!(timers.output, [Output::Text("fired:ok:nested".into())]);
    let denied = wait(sandbox.js.exec("text(0); await tools.market.price()"));
    assert_eq!(
        denied,
        Err(RunError::Denied {
            tool: "market.price".into(),
            output: vec![Output::Text("0".into())],
            stored: zembed::Stored::new(),
        })
    );
    assert_eq!(
        denied.map_err(|error| error.to_string()),
        Err("tool denied: market.price".into())
    );

    // Sessions stop a refused child request as fresh runs do.
    let mut session = sandbox.js.new_session()?;
    let denied = wait(session.exec_with(
        "text(0); await tools.js.exec('', {tools:['fs']})",
        ExecOptions {
            tools: Some(vec!["js".into()]),
            ..Default::default()
        },
    ));
    assert_eq!(
        denied,
        Err(RunError::Denied {
            tool: "js.exec".into(),
            output: vec![Output::Text("0".into())],
            stored: zembed::Stored::new(),
        })
    );
    let mut session = sandbox.js.new_session()?;
    let invalid = wait(session.exec("text(0); await tools.js.exec('', {bogus:1})"));
    assert_eq!(
        invalid,
        Err(RunError::Failed {
            error: zembed::Failure {
                message: "Invalid js.exec request.".into(),
                stack: None,
            },
            output: vec![Output::Text("0".into())],
            stored: zembed::Stored::new(),
        })
    );
    assert_eq!(
        wait(session.exec("")),
        Err(RunError::Host(sandbox::HostError::Driver(
            Error::SessionUnavailable
        )))
    );
    Ok(())
}

#[test]
fn output_budget_spans_reports() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::with_tool(
        sandbox::tool("market").action("next", |_, _: zembed::Value| async { Ok(json!(null)) }),
    )?;
    let mut session = sandbox.js.new_session()?;
    let result = wait(session.exec(
        "const s='x'.repeat(1048576);
         for(let i=0;i<16;i++){text(s); await tools.market.next()}
         const child = await tools.js.exec('text(1)');
         if (child.limit !== 'outputBytes') throw 'missing output cap';
         text('!')",
    ));
    let Err(RunError::Limited {
        limit: sandbox::Limit::OutputBytes,
        output,
        ..
    }) = result
    else {
        return Err(format!("expected an output limit: {result:?}").into());
    };
    assert_eq!(output.len(), 16);
    Ok(())
}

#[test]
fn cancellation_and_limits() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let mut first = true;
    let mut session = sandbox.js.new_session()?;
    let result = wait(session.exec_with(
        "for (;;) {}",
        ExecOptions {
            cancel: Some(Box::pin(poll_fn(move |_| {
                if std::mem::take(&mut first) {
                    Poll::Pending
                } else {
                    Poll::Ready(())
                }
            }))),
            ..Default::default()
        },
    ));
    assert_eq!(result, Err(RunError::Cancelled { output: vec![] }));
    let mut session = sandbox.js.new_session()?;
    let result = wait(
        session.exec("text(1); for(let i=0;i<257;i++) tools.f(i); await new Promise(()=>{});"),
    );
    assert_eq!(
        result,
        Err(RunError::Limited {
            limit: sandbox::Limit::Operations,
            output: vec![Output::Text("1".into())],
            stored: zembed::Stored::new(),
        })
    );
    let stalled = sandbox.js.spawn("await new Promise(()=>{})")?;
    assert_eq!(stalled.state().status, Status::Failed);
    assert!(stalled.state().error.is_some());
    assert!(matches!(
        sandbox.js.spawn("setTimeout(() => {}, 4294967296)"),
        Err(Error::TimerLimit)
    ));
    let full = sandbox.js.spawn_with(
        "store('x', 1)",
        SpawnOptions {
            storage_bytes: 1,
            ..Default::default()
        },
    )?;
    assert_eq!(full.state().status, Status::Failed);
    assert!(
        full.state()
            .error
            .as_ref()
            .is_some_and(|e| e.message.contains("Unable to store"))
    );
    Ok(())
}

/// Wake itself `polls` times before it answers, so a run polls its other work in between.
fn spin(
    polls: u32,
) -> impl std::future::Future<Output = Result<zembed::Value, zembed::ActionError>> {
    let mut left = polls;
    poll_fn(move |cx| {
        if left == 0 {
            return Poll::Ready(Ok(json!("spun")));
        }
        left -= 1;
        cx.waker().wake_by_ref();
        Poll::Pending
    })
}

#[test]
fn simultaneous_replies_and_timers_reach_the_guest_in_order()
-> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::with_tool(
        sandbox::tool("market")
            .action("echo", |_, input| async move { Ok(input) })
            .action("spin", |_, _: zembed::Value| spin(200)),
    )?;
    let mut session = sandbox.js.new_session()?;
    // Both echoes settle in one poll, so the second waits in the ready queue for the next turn.
    let both = wait(
        session.exec("text(await Promise.all([tools.market.echo(1), tools.market.echo(2)]))"),
    )?;
    assert_eq!(both.output, [Output::Text("[1,2]".into())]);
    // The spinning action polls the run while the timer's alarm sleeps.
    let timed = wait(session.exec(
        "const fired = new Promise((resolve) => setTimeout(resolve, 30))
        text(await tools.market.spin()); await fired; text('timer')",
    ))?;
    assert_eq!(
        timed.output,
        [Output::Text("spun".into()), Output::Text("timer".into())]
    );
    // A run that stops with a timer still pending drops its sleeping alarm.
    let limited = wait(session.exec_with(
        "setTimeout(() => {}, 10000); await tools.market.spin(); for (;;) {}",
        ExecOptions {
            spawn: zembed::TurnOptions {
                limits: zembed::TurnLimits {
                    max_checks: 5,
                    slice: 0,
                },
                ..Default::default()
            },
            ..Default::default()
        },
    ));
    assert_eq!(
        limited,
        Err(RunError::Limited {
            limit: sandbox::Limit::Fuel,
            output: vec![],
            stored: zembed::Stored::new(),
        })
    );
    Ok(())
}

#[test]
fn messages_share_the_output_budget() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::with_tool(
        sandbox::tool("market").action("next", |_, _: zembed::Value| async { Ok(json!(null)) }),
    )?;
    let mut session = sandbox.js.new_session()?;
    // The texts leave 8 bytes of the 16 MiB budget. A message costs its name and its JSON data,
    // so `a` and `null` fit in 5 bytes and `b` with `"xyz"` needs 6 more.
    let result = wait(session.exec(
        "import * as cell from 'zembed:cell'
        const s = 'x'.repeat(1048576)
        for (let i = 0; i < 16; i++) {
          text(i < 15 ? s : s.slice(8)); await tools.market.next()
        }
        cell.emit('a'); await tools.market.next(); cell.emit('b', 'xyz')",
    ));
    let Err(RunError::Limited {
        limit: sandbox::Limit::OutputBytes,
        output,
        ..
    }) = result
    else {
        return Err(format!("expected an output limit: {result:?}").into());
    };
    assert_eq!(output.len(), 16);
    Ok(())
}

#[test]
fn run_errors_expose_their_output_writes_and_cause() -> Result<(), Box<dyn std::error::Error>> {
    use std::error::Error as _;
    let sandbox = Sandbox::new()?;
    let mut session = sandbox.js.new_session()?;
    let failed = wait(session.exec("text('a'); store('k', 1); throw new Error('boom')"));
    let Err(failed) = failed else {
        return Err("expected a failure".into());
    };
    assert_eq!(failed.output(), [Output::Text("a".into())]);
    assert_eq!(failed.stored(), &[("k".into(), json!(1))].into());
    assert!(failed.source().is_none());
    assert!(failed.to_string().contains("Error: boom"));
    let limited = wait(session.exec_with(
        // The fuel stop keeps the text written in the same slice.
        "text('b'); for (;;) {}",
        ExecOptions {
            spawn: zembed::TurnOptions {
                limits: zembed::TurnLimits {
                    max_checks: 2,
                    slice: 0,
                },
                ..Default::default()
            },
            ..Default::default()
        },
    ));
    let Err(limited) = limited else {
        return Err("expected a limit".into());
    };
    assert_eq!(limited.output(), [Output::Text("b".into())]);
    assert!(limited.to_string().contains("fuel"));
    let fresh = wait(sandbox.js.exec_with(
        "text('c'); for (;;) {}",
        sandbox::Exec::default().fuel(50_000),
    ));
    assert_eq!(
        fresh,
        Err(RunError::Limited {
            limit: sandbox::Limit::Fuel,
            output: vec![Output::Text("c".into())],
            stored: zembed::Stored::new(),
        })
    );
    let cancelled = RunError::Cancelled { output: vec![] };
    let host = RunError::Host(sandbox::HostError::Denied);
    for error in [&cancelled, &host] {
        assert_eq!(error.output(), []);
        assert_eq!(error.stored(), &zembed::Stored::new());
    }
    let cause = host.source().map(ToString::to_string);
    assert_eq!(cause, Some(sandbox::HostError::Denied.to_string()));
    assert_eq!(host.to_string(), sandbox::HostError::Denied.to_string());
    assert!(cancelled.to_string().contains("cancel"));
    let action = zembed::ActionError::from("verbatim");
    assert_eq!(action.to_string(), "verbatim");
    Ok(())
}

#[test]
fn a_first_report_over_the_bound_is_an_output_limit() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    // A 17 MiB text exceeds the 16 MiB report bound before any wait ends a report.
    let source = "text('x'.repeat(17 << 20))";
    // Report only the stop's kind and size, since the output itself is 17 MiB.
    let kind = |result: Result<zembed::Run, RunError>| match result {
        Err(RunError::Limited { limit, output, .. }) => format!("{limit:?} {}", output.len()),
        Err(other) => format!("{other:?}"),
        Ok(run) => format!("ok {}", run.output.len()),
    };
    assert_eq!(kind(wait(sandbox.js.exec(source))), "OutputBytes 0");
    let mut session = sandbox.js.new_session()?;
    assert_eq!(kind(wait(session.exec(source))), "OutputBytes 0");
    Ok(())
}

#[test]
fn a_heap_below_the_image_is_a_memory_limit() -> Result<(), Box<dyn std::error::Error>> {
    // The setup keeps 4 MiB of text alive, so the image alone outgrows a 2 MiB heap.
    let image = zembed::image::build(&zembed::image::BuildOptions {
        scripts: vec!["globalThis.kept = 'x'.repeat(4 << 20) + '!'".into()],
        ..Default::default()
    })?;
    let sandbox = Sandbox::with_tool(sandbox::JavaScriptOptions {
        image: Some(image.into()),
        ..Default::default()
    })?;
    let exec = |memory_bytes| {
        wait(sandbox.js.exec_with(
            "text(kept.length)",
            sandbox::Exec {
                limits: sandbox::Limits {
                    memory_bytes: Some(memory_bytes),
                    ..Default::default()
                },
                ..Default::default()
            },
        ))
    };
    assert_eq!(
        exec(2 << 20),
        Err(RunError::Limited {
            limit: sandbox::Limit::MemoryBytes,
            output: vec![],
            stored: zembed::Stored::new(),
        })
    );
    let run = exec(32 << 20)?;
    assert_eq!(run.output, [Output::Text("4194305".into())]);
    // A guest child with the same heap stops at the same limit.
    let child = wait(sandbox.js.exec(
        "const c = await tools.js.exec('text(1)', { limits: { memoryBytes: 2097152 } })
        text(c.status + ' ' + c.limit)",
    ))?;
    assert_eq!(child.output, [Output::Text("limited memoryBytes".into())]);
    Ok(())
}
