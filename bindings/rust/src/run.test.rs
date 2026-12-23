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
    let mut session = sandbox.js.session().create(
        SessionOptions::default().stored(
            [("seed".into(), json!(9))]
                .into_iter()
                .collect::<zembed::Stored>(),
        ),
    )?;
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
    assert_eq!(
        result.stored,
        [("answer".to_owned(), json!(9))]
            .into_iter()
            .collect::<zembed::Stored>()
    );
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
        text(await show("console.warn('w', 1); audio('data:audio/wav;base64,AA=='); 6 * 7"));
        text(await show("console.log('x'); throw 1"));
        text(await show("return [1, 'a']"));
    "#;
    let lines = [
        r#"{"status":"ok","output":[{"type":"text","text":"1"}],"logs":[],"stored":{}}"#,
        r#"{"status":"denied","tool":"fs.readText","output":[{"type":"text","text":"a"}],"logs":[],"stored":{}}"#,
        r#"{"status":"limited","limit":"fuel","output":[],"logs":[],"stored":{}}"#,
        r#"{"status":"failed","error":{"message":"1"},"output":[],"logs":[],"stored":{}}"#,
        r#"[["status","error","output","logs","stored"],["message","stack"],"Error: boom"]"#,
        r#"{"status":"ok","output":[{"type":"audio","dataUrl":"data:audio/wav;base64,AA=="}],"logs":[{"level":"warn","text":"w 1"}],"stored":{},"value":42}"#,
        r#"{"status":"failed","error":{"message":"1"},"output":[],"logs":[{"level":"log","text":"x"}],"stored":{}}"#,
        r#"{"status":"ok","output":[],"logs":[],"stored":{},"value":[1,"a"]}"#,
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
            stored: Box::default(),
            logs: vec![],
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
            stored: Box::default(),
            logs: vec![],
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
            stored: Box::default(),
            logs: vec![],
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
    assert_eq!(
        result,
        Err(RunError::Cancelled {
            output: vec![],
            logs: vec![],
        })
    );
    let mut session = sandbox.js.new_session()?;
    let result = wait(
        session.exec("text(1); for(let i=0;i<257;i++) tools.f(i); await new Promise(()=>{});"),
    );
    assert_eq!(
        result,
        Err(RunError::Limited {
            limit: sandbox::Limit::Operations,
            output: vec![Output::Text("1".into())],
            stored: Box::default(),
            logs: vec![],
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
            storage_bytes: Some(1),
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
            stored: Box::default(),
            logs: vec![],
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
    assert_eq!(
        failed.stored(),
        &[("k".into(), json!(1))]
            .into_iter()
            .collect::<zembed::Stored>()
    );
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
            stored: Box::default(),
            logs: vec![],
        })
    );
    let cancelled = RunError::Cancelled {
        output: vec![],
        logs: vec![],
    };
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
            stored: Box::default(),
            logs: vec![],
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

#[test]
fn runs_return_their_value_logs_and_notices() -> Result<(), Box<dyn std::error::Error>> {
    use zembed::{Event, Log, LogLevel};
    let sandbox = Sandbox::new()?;
    let value = |source: &str| -> Result<Option<zembed::Value>, RunError> {
        Ok(wait(sandbox.js.exec(source))?.value)
    };
    // A top-level `return` wins over a later expression, and the last expression is the fallback.
    assert_eq!(value("return 42")?, Some(json!(42)));
    assert_eq!(value("6 * 7")?, Some(json!(42)));
    assert_eq!(
        value("if (true) { return 'early' }\n1")?,
        Some(json!("early"))
    );
    assert_eq!(
        value("return { a: [1, null] }")?,
        Some(json!({"a": [1, null]}))
    );
    // Output, declarations, `undefined` and values JSON omits produce no value.
    assert_eq!(value("text(1)")?, None);
    assert_eq!(value("const x = 1")?, None);
    assert_eq!(value("undefined")?, None);
    assert_eq!(value("return () => 1")?, None);
    let mut session = sandbox.js.new_session()?;
    assert_eq!(wait(session.exec("1 + 1"))?.value, Some(json!(2)));
    // A value JSON refuses fails the run with the contract's message.
    let Err(RunError::Failed { error, output, .. }) = wait(sandbox.js.exec("text('a'); 10n"))
    else {
        return Err("expected a failed run".into());
    };
    assert_eq!(
        error.message,
        "TypeError: Unable to return the value. Only plain serializable values can be returned."
    );
    assert_eq!(output, [Output::Text("a".into())]);

    // Each console line joins its arguments with spaces. A notice never enters the output.
    let mut events = Vec::new();
    let run = wait(sandbox.js.exec_with(
        "console.log('a', 1, {b: 2}, [1], null, undefined)
        const e = new Error('e'); e.stack = 'custom stack'; console.error(e)
        notify('note'); audio('data:audio/wav;base64,AA=='); console.debug('d')",
        sandbox::Exec::default().on_event(|event| events.push(event.clone())),
    ))?;
    let log = |level, text: &str| Log {
        level,
        text: text.into(),
    };
    let logs = vec![
        log(LogLevel::Log, r#"a 1 {"b":2} [1] null undefined"#),
        // An error prints its `String` form, then its stack on the next line.
        log(LogLevel::Error, "Error: e\ncustom stack"),
        log(LogLevel::Debug, "d"),
    ];
    let audio = Output::Audio {
        data_url: "data:audio/wav;base64,AA==".into(),
    };
    assert_eq!(
        run,
        zembed::Run {
            output: vec![audio.clone()],
            logs: logs.clone(),
            stored: zembed::Stored::new(),
            value: None,
        }
    );
    let [first, second, third] = logs.try_into().map_err(|_| "three logs")?;
    assert_eq!(
        events,
        [
            Event::Log(first),
            Event::Log(second),
            Event::Notice("note".into()),
            Event::Output(audio),
            Event::Log(third),
        ]
    );
    assert_eq!(LogLevel::Warn.name(), "warn");

    // A nested run returns its value and logs to the parent, which reads them as JSON.
    let nested = wait(sandbox.js.exec(
        "const child = await tools.js.exec(\"console.info('i'); 6 * 7\")
        const plain = await tools.js.exec('text(1)')
        return [child.value, child.logs, 'value' in plain]",
    ))?;
    assert_eq!(
        nested.value,
        Some(json!([42, [{"level": "info", "text": "i"}], false]))
    );
    // A failed run keeps the logs before its failure.
    let failed = wait(sandbox.js.exec("console.warn('w'); throw 1"));
    let Err(failed) = failed else {
        return Err("expected a failure".into());
    };
    assert_eq!(failed.logs(), [log(LogLevel::Warn, "w")]);
    assert_eq!(RunError::Host(sandbox::HostError::Denied).logs(), []);
    Ok(())
}

#[test]
fn logs_notices_and_values_share_the_output_budget() -> Result<(), Box<dyn std::error::Error>> {
    use zembed::{Log, LogLevel};
    let sandbox = Sandbox::with_tool(
        sandbox::tool("market").action("next", |_, _: zembed::Value| async { Ok(json!(null)) }),
    )?;
    // The texts leave 8 bytes of the 16 MiB budget, each in its own report.
    let run = |tail: &str| {
        wait(sandbox.js.exec(&format!(
            "const s = 'x'.repeat(1048576)
            for (let i = 0; i < 16; i++) {{
              text(i < 15 ? s : s.slice(8)); await tools.market.next()
            }}
            {tail}"
        )))
    };
    let summary = |result: Result<zembed::Run, RunError>| match result {
        Ok(run) => format!("ok {} {:?} {:?}", run.output.len(), run.logs, run.value),
        Err(RunError::Limited {
            limit,
            output,
            logs,
            ..
        }) => {
            format!("{limit:?} {} {logs:?}", output.len())
        }
        Err(other) => format!("{other:?}"),
    };
    // The value's JSON text `"abcdef"` takes 8 bytes, and `"abcdefg"` takes 9.
    assert_eq!(
        summary(run("return 'abcdef'")),
        r#"ok 16 [] Some(String("abcdef"))"#
    );
    assert_eq!(summary(run("return 'abcdefg'")), "OutputBytes 16 []");
    // A log line and a notice take their text's bytes.
    let line = Log {
        level: LogLevel::Log,
        text: "abcd".into(),
    };
    assert_eq!(
        summary(run("console.log('abcd'); notify('abcd')")),
        format!("ok 16 {:?} None", [&line])
    );
    assert_eq!(
        summary(run("console.log('abcd'); notify('abcde')")),
        format!("OutputBytes 16 {:?}", [&line])
    );
    Ok(())
}
