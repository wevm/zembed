//! Run real native cells against the manual and automatic Rust hosts.
use std::{
    future::{Future, pending, poll_fn},
    pin::pin,
    sync::Arc,
    task::{Context, Poll, Wake, Waker},
    thread,
    time::{Duration, Instant},
};
use zembed::{
    Call, Error, Event, Language, Limits, Output, RunOptions, Runtime, RuntimeOptions,
    StartOptions, Status, Tool, json,
};

fn start(source: &str) -> StartOptions<'_> {
    StartOptions {
        source,
        ..Default::default()
    }
}

#[test]
fn reuse_discards_guest_state_and_preserves_order() -> Result<(), Error> {
    let runtime = Runtime::new();
    let prior = runtime.start(start("globalThis.x=7; store('n',9); await tools.left(3)"))?;
    assert_eq!(prior.state().status, Status::Waiting);
    let mut next = runtime.start_reusing(
        start("store('n',typeof x+typeof load('n')); text(await tools.right(4))"),
        Some(prior),
    )?;
    let call = Call::Tool {
        id: 1,
        tool: "right".into(),
        omitted: false,
        input: json!(4),
    };
    assert_eq!(next.state().pending, std::slice::from_ref(&call));
    assert_eq!(
        next.state().events,
        [
            Event::Store {
                key: "n".into(),
                value: json!("undefinedundefined")
            },
            Event::Call(call),
        ]
    );
    assert_eq!(
        next.resolve(1, 42)?.events,
        [Event::Output(Output::Text("42".into()))]
    );
    let limited = runtime.start_reusing(
        StartOptions {
            limits: Limits {
                slice: 1,
                ..Default::default()
            },
            ..start("for (let i=0;i<100;i++) text(i)")
        },
        Some(next),
    )?;
    assert_eq!(limited.state().status, Status::Paused);
    Ok(())
}

#[test]
fn drain_single_effects_across_reuse() -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::new();
    let mut previous = None;
    for label in ["é", "😃"] {
        let tools = serde_json::value::to_raw_value(&json!([label]))?;
        let mut cell = runtime.start_reusing(
            StartOptions {
                all_tools: Some(&tools),
                ..start(r#"store('k', await tools['a"b']({label: ALL_TOOLS[0]}))"#)
            },
            previous,
        )?;
        let events: Vec<_> = cell.drain_events().collect();
        assert_eq!(
            events,
            [Event::Call(Call::Tool {
                id: 1,
                tool: "a\"b".into(),
                omitted: false,
                input: json!({"label":label})
            })]
        );
        assert_eq!(cell.state().events, []);
        let reply = serde_json::value::to_raw_value(&json!([label, null]))?;
        assert_eq!(cell.settle_json(1, &reply, false)?.status, Status::Done);
        assert_eq!(
            cell.state().events,
            [Event::Store {
                key: "k".into(),
                value: json!([label, null])
            }]
        );
        previous = Some(cell);
    }
    Ok(())
}

#[test]
fn wait_restore_and_reject() -> Result<(), Error> {
    let runtime = Runtime::new();
    let mut cell = runtime.start(StartOptions {
        language: Language::Ts,
        stored: [("n".into(), json!(3))].into(),
        ..start(
            r"
            const n: number = load('n'); text(n); store('n', n+1);
            const a = tools.a({n}); yield_control();
            const timer = setTimeout(() => text('bad'), 55); clearTimeout(timer);
            const b = tools.b().catch(e => e.message); text([await a, await b]);
        ",
        )
    })?;
    let a = Call::Tool {
        id: 1,
        tool: "a".into(),
        omitted: false,
        input: json!({"n":3}),
    };
    let b = Call::Tool {
        id: 3,
        tool: "b".into(),
        omitted: true,
        input: json!(null),
    };
    assert_eq!(
        cell.state().events,
        [
            Event::Output(Output::Text("3".into())),
            Event::Store {
                key: "n".into(),
                value: json!(4)
            },
            Event::Call(a.clone()),
            Event::Yield,
            Event::Call(Call::Timer {
                id: 2,
                delay_ms: 55
            }),
            Event::Cleared(2),
            Event::Call(b.clone()),
        ]
    );
    assert_eq!(cell.proceed(), Err(Error::NotPaused));
    assert_eq!(cell.resolve(2, json!(null)), Err(Error::UnknownCall));
    let mut snapshot = cell.snapshot()?;
    drop(cell);
    let mut cell = runtime.restore(&snapshot)?;
    snapshot.pop();
    assert!(matches!(runtime.restore(&snapshot), Err(Error::Restore)));
    assert_eq!(cell.state().pending, [a.clone(), b]);
    assert_eq!(cell.state().events, Vec::<Event>::new());
    assert_eq!(cell.reject(3, "denied")?.pending, [a]);
    assert_eq!(
        cell.resolve(1, json!(4))?.events,
        [Event::Output(Output::Text(r#"[4,"denied"]"#.into()))]
    );
    assert_eq!(cell.state().status, Status::Done);
    assert_eq!(cell.snapshot(), Err(Error::Snapshot));
    Ok(())
}

#[test]
fn paused_restore_recovers_outstanding_sibling() -> Result<(), Error> {
    let runtime = Runtime::new();
    let mut cell = runtime.start(StartOptions {
        limits: Limits {
            slice: 1000,
            ..Default::default()
        },
        ..start(
            "text('once'); const b=tools.b(); await tools.a();
                 for(let i=0;i<5000;i++){} text(await b)",
        )
    })?;
    assert_eq!(cell.state().status, Status::Waiting);
    assert_eq!(cell.resolve(2, json!(null))?.status, Status::Paused);
    assert_eq!(cell.state().events, Vec::<Event>::new());
    let mut restored = runtime.restore(&cell.snapshot()?)?;
    assert_eq!(restored.state().status, Status::Paused);
    for _ in 0..256 {
        if restored.proceed()?.status != Status::Paused {
            break;
        }
    }
    assert_eq!(restored.state().status, Status::Waiting);
    assert_eq!(restored.state().pending.first().map(Call::id), Some(1));
    assert_eq!(
        restored.resolve(1, json!(7))?.events,
        [Event::Output(Output::Text("7".into()))]
    );
    Ok(())
}

// Require a wake for progress, including the timer path, without an executor dependency.
struct Parker(thread::Thread);
impl Wake for Parker {
    fn wake(self: Arc<Self>) {
        self.0.unpark();
    }
}

fn wait<F: Future + Send>(future: F) -> F::Output {
    let mut future = pin!(future);
    let waker = Waker::from(Arc::new(Parker(thread::current())));
    let until = Instant::now() + Duration::from_secs(10);
    loop {
        if let Poll::Ready(output) = future.as_mut().poll(&mut Context::from_waker(&waker)) {
            return output;
        }
        assert!(Instant::now() < until);
        thread::park_timeout(until.saturating_duration_since(Instant::now()));
    }
}

#[test]
fn runtime_tools_only_narrow() -> Result<(), Error> {
    let echo: Tool<'static> = Box::new(|_, input| Box::pin(async move { Ok(input) }));
    let runtime = Runtime::with_options(RuntimeOptions {
        tools: Some([("echo".into(), echo)].into()),
        ..Default::default()
    });
    let script = "text(await tools.echo(7).catch(e=>e.message));
                  text(await tools.other().catch(e=>e.message))";
    for (allow, first) in [(None, "7"), (Some(vec![]), "Unknown tool: echo")] {
        let result = wait(runtime.run(RunOptions {
            start: start(script),
            allowed_tools: allow,
            ..Default::default()
        }))?;
        assert_eq!(result.status, Status::Done);
        assert_eq!(result.error, None);
        assert_eq!(result.stored, zembed::Stored::new());
        assert_eq!(
            result.output,
            [
                Output::Text(first.into()),
                Output::Text("Unknown tool: other".into())
            ]
        );
    }
    let mut explicit = RunOptions {
        start: start(script),
        ..Default::default()
    };
    for name in ["echo", "other"] {
        explicit.tools.insert(
            name.into(),
            Box::new(|_, _| Box::pin(async { Ok(json!(42)) })),
        );
    }
    let result = wait(runtime.run(explicit))?;
    assert_eq!(result.status, Status::Done);
    assert_eq!(
        result.output,
        [
            Output::Text("7".into()),
            Output::Text("Unknown tool: other".into())
        ]
    );
    Ok(())
}

#[test]
fn runtime_budgets_survive_zero_and_restore() -> Result<(), Error> {
    let runtime = Runtime::with_options(RuntimeOptions {
        limits: Some(Limits {
            max_checks: 1,
            ..Default::default()
        }),
        storage_bytes: Some(1),
        ..Default::default()
    });
    let script = "for(let i=0;i<100000;i++){} text(1)";
    for max_checks in [0, 10, Limits::default().max_checks] {
        let result = wait(runtime.run(RunOptions {
            start: StartOptions {
                limits: Limits {
                    max_checks,
                    ..Default::default()
                },
                ..start(script)
            },
            ..Default::default()
        }))?;
        assert_eq!(result.status, Status::Failed);
        assert_eq!(
            result.error.map(|e| e.message).as_deref(),
            Some("the cell ran past its step budget")
        );
        assert_eq!(result.output, []);
    }
    let mut prior = Runtime::new().start(start(&format!("await tools.a(); {script}")))?;
    let mut restored = runtime.restore(&prior.snapshot()?)?;
    assert_eq!(restored.state().events, []);
    assert_eq!(restored.resolve(1, json!(null))?.status, Status::Failed);
    let full = runtime.start(StartOptions {
        storage_bytes: 200,
        ..start("store('x', 1)")
    })?;
    assert_eq!(full.state().status, Status::Failed);
    assert!(matches!(
        runtime.start(StartOptions {
            limits: Limits {
                memory_bytes: (1 << 20) - 1,
                ..Default::default()
            },
            ..Default::default()
        }),
        Err(Error::Open)
    ));
    Ok(())
}

#[cfg(feature = "web")]
#[test]
fn synchronous_sources_follow_the_cell() -> Result<(), Error> {
    use zembed::{Clock, Grants, Sandbox};
    let runtime = Runtime::with_options(RuntimeOptions {
        sandbox: Sandbox {
            clock: Some(Clock {
                wall: Arc::new(|| 1234.0),
                monotonic: Arc::new(|| 17.0),
            }),
            random: Some(Arc::new(|| 0.25)),
            bytes: Some(Arc::new(|bytes| {
                bytes.fill(9);
                true
            })),
            ..Default::default()
        },
        ..Default::default()
    });
    let mut cell = runtime.start(start(
        "await tools.resume(); text([Date.now(), performance.now(),
        Math.random(), crypto.getRandomValues(new Uint8Array(1))[0]])",
    ))?;
    let mut restored =
        runtime.restore_scoped(&cell.snapshot()?, Limits::default(), Grants::default())?;
    assert_eq!(restored.state().events, []);
    let state = restored.resolve(1, json!(null))?;
    assert_eq!(state.status, Status::Done, "{state:?}");
    assert_eq!(
        state.events,
        [Event::Output(Output::Text("[1234,17,0.25,9]".into()))]
    );
    let restricted = runtime.start_reusing(
        StartOptions {
            sandbox: Grants {
                bytes: Some(false),
                ..Default::default()
            },
            ..start("try { crypto.getRandomValues(new Uint8Array(1)) } catch { text(Date.now()) }")
        },
        Some(cell),
    )?;
    assert_eq!(
        restricted.state().events,
        [Event::Output(Output::Text("1234".into()))]
    );
    Ok(())
}

#[cfg(feature = "node")]
#[test]
fn workspace_roots_and_environment_only_narrow() -> Result<(), Error> {
    use zembed::{Grants, Sandbox};
    let runtime = Runtime::with_options(RuntimeOptions {
        sandbox: Sandbox {
            env: [("KEEP".into(), "yes".into()), ("DROP".into(), "no".into())].into(),
            read: vec!["/work".into()],
            write: vec!["/work".into()],
            fs: Some(Arc::new(|request| match request.get("path")?.as_str()? {
                "/work" => Some(json!({"kind":"dir"})),
                _ => Some(json!({"kind":"file", "data":"b2s="})),
            })),
            ..Default::default()
        },
        ..Default::default()
    });
    let cell = runtime.start(StartOptions {
        sandbox: Grants {
            env: Some(vec!["KEEP".into(), "MISSING".into()]),
            read: Some(vec!["/".into()]),
            write: Some(vec![]),
            ..Default::default()
        },
        ..start(
            "const fs=require('node:fs');
            text([process.env.KEEP, process.env.DROP, process.env.MISSING,
                  fs.readFileSync('/work/item','utf8'), fs.existsSync('/worker')]);
            try { fs.writeFileSync('/work/item','bad') } catch { text('denied') }",
        )
    })?;
    assert_eq!(cell.state().status, Status::Done, "{:?}", cell.state());
    assert_eq!(
        cell.state().events,
        [
            Event::Output(Output::Text(r#"["yes",null,null,"ok",false]"#.into())),
            Event::Output(Output::Text("denied".into()))
        ]
    );
    Ok(())
}

#[test]
fn concurrent_tools_and_timers() -> Result<(), Error> {
    let mut options = RunOptions {
        start: start(
            r"
            const timer = setTimeout(() => text('bad'), 1000);
            const winner = await Promise.race([tools.slow(), tools.echo(9)]);
            clearTimeout(timer); store('answer', winner);
            await new Promise(resolve => setTimeout(resolve, 2));
            text(load('answer')); image('data:image/png;base64,AA==');
            try { await tools.missing() } catch (e) { text(e.message) }
        ",
        ),
        ..Default::default()
    };
    options
        .tools
        .insert("slow".into(), Box::new(|_, _| Box::pin(pending())));
    options.tools.insert(
        "echo".into(),
        Box::new(|_, input| Box::pin(async move { Ok(input) })),
    );
    let result = wait(Runtime::new().run(options))?;
    assert_eq!(result.status, Status::Done);
    assert_eq!(result.stored, [("answer".to_owned(), json!(9))].into());
    assert_eq!(result.error, None);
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
fn output_budget_spans_reports() -> Result<(), Error> {
    let mut options = RunOptions {
        start: start(
            "const s='x'.repeat(1048576);
                      for(let i=0;i<16;i++){text(s); await tools.next()} text('!')",
        ),
        ..Default::default()
    };
    options.tools.insert(
        "next".into(),
        Box::new(|_, _| Box::pin(async { Ok(json!(null)) })),
    );
    let result = wait(Runtime::new().run(options))?;
    assert_eq!(result.status, Status::Failed);
    assert_eq!(result.output.len(), 16);
    assert_eq!(
        result.error.map(|e| e.message),
        Some("Output exceeds 16 MiB.".into())
    );
    Ok(())
}

#[test]
fn cancellation_and_limits() -> Result<(), Error> {
    let runtime = Runtime::new();
    let mut first = true;
    let result = wait(runtime.run(RunOptions {
        start: start("for (;;) {}"),
        cancel: Some(Box::pin(poll_fn(move |_| {
            if std::mem::take(&mut first) {
                Poll::Pending
            } else {
                Poll::Ready(())
            }
        }))),
        ..Default::default()
    }));
    assert_eq!(result, Err(Error::Canceled));
    let result = wait(runtime.run(RunOptions {
        start: start("for(let i=0;i<257;i++) tools.f(i); await new Promise(()=>{});"),
        ..Default::default()
    }));
    let result = result?;
    assert_eq!(result.status, Status::Failed);
    assert_eq!(
        result.error.map(|e| e.message),
        Some("More than 256 pending calls.".into())
    );
    let stalled = runtime.start(start("await new Promise(()=>{})"))?;
    assert_eq!(stalled.state().status, Status::Failed);
    assert!(stalled.state().error.is_some());
    assert!(matches!(
        runtime.start(start("setTimeout(() => {}, 4294967296)")),
        Err(Error::TimerLimit)
    ));
    let full = runtime.start(StartOptions {
        storage_bytes: 1,
        ..start("store('x', 1)")
    })?;
    assert_eq!(full.state().status, Status::Failed);
    assert!(
        full.state()
            .error
            .as_ref()
            .is_some_and(|e| e.message.contains("Unable to store"))
    );
    Ok(())
}
