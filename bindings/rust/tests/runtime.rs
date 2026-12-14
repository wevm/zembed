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
    Call, Error, Event, ExecOptions, ExecResult, Language, Limits, Output, Runtime, RuntimeOptions,
    SessionOptions, SpawnOptions, State, Status, Tool, TurnLimits, TurnOptions, json, os,
};

fn spawn(source: &str) -> SpawnOptions<'_> {
    SpawnOptions {
        source,
        ..Default::default()
    }
}

#[test]
fn reuse_discards_guest_state_and_preserves_order() -> Result<(), Error> {
    let runtime = Runtime::new();
    let prior = runtime.spawn(spawn("globalThis.x=7; store('n',9); await tools.left(3)"))?;
    assert_eq!(prior.state().status, Status::Waiting);
    let mut next = runtime.spawn_reusing(
        spawn("store('n',typeof x+typeof load('n')); text(await tools.right(4))"),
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
    let limited = runtime.spawn_reusing(
        SpawnOptions {
            limits: Limits {
                slice: 1,
                ..Default::default()
            },
            ..spawn("for (let i=0;i<100;i++) text(i)")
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
        let mut cell = runtime.spawn_reusing(
            SpawnOptions {
                all_tools: Some(&tools),
                ..spawn(r#"store('k', await tools['a"b']({label: ALL_TOOLS[0]}))"#)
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
    let mut cell = runtime.spawn(SpawnOptions {
        language: Language::Ts,
        stored: [("n".into(), json!(3))].into(),
        ..spawn(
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
    let mut cell = runtime.spawn(SpawnOptions {
        limits: Limits {
            slice: 1000,
            ..Default::default()
        },
        ..spawn(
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
fn machine_scopes_and_stops() -> Result<(), os::HostError> {
    let price: Tool<'static> = Box::new(|_, _| Box::pin(async { Ok(json!(21)) }));
    let os = zembed::Os::create(os::Create {
        programs: [os::javascript([("price".into(), price)].into())],
        ..Default::default()
    })?;
    let view = os.scope(os::Scope {
        programs: Some(vec!["js".into()]),
        ..Default::default()
    })?;
    let bare = view.scope(os::Scope {
        tools: Some(vec![]),
        ..Default::default()
    })?;
    assert_eq!(
        bare.capabilities(),
        &os::Capabilities {
            languages: vec!["js".into()],
            host_tools: vec![],
        }
    );
    assert!(matches!(
        bare.scope(os::Scope {
            tools: Some(vec!["price".into()]),
            ..Default::default()
        }),
        Err(os::HostError::Denied)
    ));
    assert_eq!(
        wait(view.js.exec(os::Exec {
            programs: Some(vec![]),
            source: "text(42)",
            ..Default::default()
        })),
        Err(os::HostError::Denied)
    );
    assert_eq!(
        wait(view.js.exec(os::Exec {
            tools: Some(vec![]),
            source: "await tools.price()",
            ..Default::default()
        }))?,
        os::Receipt {
            status: os::Outcome::Failed(os::Reason::PermissionDenied),
            output: vec![],
        }
    );
    for (source, text) in [
        ("globalThis.x=1;text(2 * await tools.price())", "42"),
        (
            "text([typeof x,Date.now(),performance.now()])",
            "[\"undefined\",0,0]",
        ),
    ] {
        assert_eq!(
            wait(view.js.exec(os::Exec {
                source,
                ..Default::default()
            }))?,
            os::Receipt {
                status: os::Outcome::Exited(0),
                output: vec![Output::Text(text.into())],
            }
        );
    }
    assert_eq!(
        wait(bare.js.exec(os::Exec {
            source: "await tools.price()",
            ..Default::default()
        }))?,
        os::Receipt {
            status: os::Outcome::Failed(os::Reason::PermissionDenied),
            output: vec![],
        }
    );
    Ok(())
}

#[test]
fn machine_limits_differ_from_guest_errors() -> Result<(), os::HostError> {
    let os = zembed::Os::create(os::Create {
        programs: [os::javascript([].into())],
        ..Default::default()
    })?;
    let bare = os.scope(os::Scope {
        limits: os::Limits {
            fuel: Some(100_000),
            memory_bytes: Some(2 << 20),
        },
        ..Default::default()
    })?;
    for memory in [(2 << 20) - 1, (2 << 20) + 1] {
        assert_eq!(
            wait(bare.js.exec(os::Exec {
                limits: os::Limits {
                    memory_bytes: Some(memory),
                    ..Default::default()
                },
                ..Default::default()
            })),
            Err(os::HostError::Limit)
        );
    }
    for (source, status) in [
        (
            "throw 'the cell ran past its step budget'",
            os::Outcome::Failed(os::Reason::Guest),
        ),
        ("for(;;){}", os::Outcome::Limited(os::Limit::Fuel)),
        (
            "let a=[];for(;;)a.push(new Array(1000).fill(100))",
            os::Outcome::Limited(os::Limit::MemoryBytes),
        ),
    ] {
        assert_eq!(
            wait(bare.js.exec(os::Exec {
                source,
                ..Default::default()
            }))?,
            os::Receipt {
                status,
                output: vec![]
            }
        );
    }
    Ok(())
}

#[test]
fn machine_close_interrupts_a_wait() -> Result<(), os::HostError> {
    let (tx, rx) = std::sync::mpsc::sync_channel(1);
    let hold: Tool<'static> = Box::new(move |_, _| {
        assert!(tx.try_send(()).is_ok());
        Box::pin(pending())
    });
    let owner = zembed::Os::create(os::Create {
        programs: [os::javascript([("hold".into(), hold)].into())],
        ..Default::default()
    })?;
    let view = owner.scope(os::Scope::default())?;
    thread::scope(|scope| {
        scope.spawn(|| {
            assert_eq!(
                wait(view.js.exec(os::Exec {
                    source: "await tools.hold()",
                    ..Default::default()
                })),
                Ok(os::Receipt {
                    status: os::Outcome::Cancelled,
                    output: vec![]
                })
            );
        });
        assert_eq!(rx.recv_timeout(Duration::from_secs(5)), Ok(()));
        owner.close();
        owner.close();
    });
    assert_eq!(
        wait(view.js.exec(os::Exec::default())),
        Err(os::HostError::Closed)
    );
    Ok(())
}

fn turn(source: &str) -> TurnOptions<'_> {
    TurnOptions {
        source,
        ..Default::default()
    }
}

#[test]
fn session_exec_preserves_bindings_and_reports_only_turn_writes() -> Result<(), Error> {
    let echo: Tool<'static> = Box::new(|_, input| Box::pin(async move { Ok(input) }));
    let runtime = Runtime::with_options(RuntimeOptions {
        tools: Some([("echo".into(), echo)].into()),
        ..Default::default()
    });
    let mut session = runtime.sessions().open(SessionOptions {
        stored: [("seed".into(), json!(3))].into(),
        ..Default::default()
    })?;
    let first = wait(session.exec(ExecOptions {
        spawn: TurnOptions {
            language: Language::Ts,
            ..turn(
                "let n: number = await tools.echo(load('seed'));
                    const bump = () => ++n; store('a', bump())",
            )
        },
        ..Default::default()
    }))?;
    assert_eq!(
        first,
        ExecResult {
            status: Status::Done,
            output: vec![],
            stored: [("a".into(), json!(4))].into(),
            error: None,
        }
    );
    let failed = session.spawn(turn("bump(); throw new Error('oops')"))?;
    assert_eq!(failed.state().status, Status::Failed);
    assert!(
        failed
            .state()
            .error
            .as_ref()
            .is_some_and(|e| e.message.contains("oops"))
    );
    drop(failed);
    let mut restored = runtime.sessions().restore(&session.snapshot()?)?;
    assert!(restored.current().is_none());
    let next = wait(restored.exec(ExecOptions {
        spawn: turn("text(load('a')); store('b', bump())"),
        ..Default::default()
    }))?;
    assert_eq!(
        next,
        ExecResult {
            status: Status::Done,
            output: vec![Output::Text("4".into())],
            stored: [("b".into(), json!(6))].into(),
            error: None,
        }
    );
    Ok(())
}

#[test]
fn session_restores_active_turn_without_replay() -> Result<(), Error> {
    let runtime = Runtime::new();
    let mut session = runtime.sessions().open(SessionOptions::default())?;
    let mut active = session.spawn(TurnOptions {
        limits: TurnLimits {
            slice: 500,
            ..Default::default()
        },
        ..turn("let n=0; for(let i=1;i<=5000;i++) n+=i; n+=await tools.offset(1)")
    })?;
    assert_eq!(active.state().status, Status::Paused);
    let paused = active.snapshot()?;
    drop(active);
    assert_eq!(session.snapshot(), Err(Error::SessionUnavailable));
    assert!(matches!(
        session.spawn(turn("")),
        Err(Error::SessionUnavailable)
    ));
    assert!(matches!(runtime.restore(&paused), Err(Error::Restore)));
    let mut restored = runtime.sessions().restore(&paused)?;
    let mut active = restored.current().ok_or(Error::SessionUnavailable)?;
    for _ in 0..256 {
        if active.proceed()?.status != Status::Paused {
            break;
        }
    }
    assert_eq!(active.state().status, Status::Waiting);
    let mut waiting = runtime.sessions().restore(&active.snapshot()?)?;
    assert!(matches!(
        waiting.spawn(turn("")),
        Err(Error::SessionUnavailable)
    ));
    let mut current = waiting.current().ok_or(Error::SessionUnavailable)?;
    assert_eq!(
        current.state(),
        &State {
            status: Status::Waiting,
            events: vec![],
            error: None,
            pending: vec![Call::Tool {
                id: 1,
                tool: "offset".into(),
                input: json!(1),
                omitted: false
            }],
        }
    );
    assert_eq!(current.resolve(2, 42), Err(Error::UnknownCall));
    assert_eq!(current.resolve(1, 42)?.status, Status::Done);
    drop(current);
    // The inclusive sum is 5000 * 5001 / 2, plus the tool reply.
    assert_eq!(
        waiting.spawn(turn("text(n)"))?.state().events,
        [Event::Output(Output::Text("12502542".into()))]
    );
    Ok(())
}

#[test]
fn session_exhaustion_requires_restore() -> Result<(), Error> {
    let runtime = Runtime::new();
    let mut session = runtime.sessions().open(SessionOptions {
        limits: Limits {
            max_checks: 1,
            ..Default::default()
        },
        ..Default::default()
    })?;
    let before = session.snapshot()?;
    let result = wait(session.exec(ExecOptions {
        spawn: TurnOptions {
            limits: TurnLimits {
                max_checks: 100,
                slice: 0,
            },
            ..turn("for(let i=0;i<50000;i++) {}")
        },
        ..Default::default()
    }))?;
    assert_eq!(result.status, Status::Failed);
    assert_eq!(session.snapshot(), Err(Error::SessionUnavailable));
    assert!(matches!(
        session.spawn(turn("")),
        Err(Error::SessionUnavailable)
    ));
    let mut restored = runtime.sessions().restore(&before)?;
    assert_eq!(
        restored.spawn(turn("text(42)"))?.state().events,
        [Event::Output(Output::Text("42".into()))]
    );
    Ok(())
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
        let result = wait(runtime.exec(ExecOptions {
            spawn: spawn(script),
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
    let mut explicit = ExecOptions {
        spawn: spawn(script),
        ..Default::default()
    };
    for name in ["echo", "other"] {
        explicit.tools.insert(
            name.into(),
            Box::new(|_, _| Box::pin(async { Ok(json!(42)) })),
        );
    }
    let result = wait(runtime.exec(explicit))?;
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
        let result = wait(runtime.exec(ExecOptions {
            spawn: SpawnOptions {
                limits: Limits {
                    max_checks,
                    ..Default::default()
                },
                ..spawn(script)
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
    let mut prior = Runtime::new().spawn(spawn(&format!("await tools.a(); {script}")))?;
    let mut restored = runtime.restore(&prior.snapshot()?)?;
    assert_eq!(restored.state().events, []);
    assert_eq!(restored.resolve(1, json!(null))?.status, Status::Failed);
    let full = runtime.spawn(SpawnOptions {
        storage_bytes: 200,
        ..spawn("store('x', 1)")
    })?;
    assert_eq!(full.state().status, Status::Failed);
    assert!(matches!(
        runtime.spawn(SpawnOptions {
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
    let mut cell = runtime.spawn(spawn(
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
    let restricted = runtime.spawn_reusing(
        SpawnOptions {
            sandbox: Grants {
                bytes: Some(false),
                ..Default::default()
            },
            ..spawn("try { crypto.getRandomValues(new Uint8Array(1)) } catch { text(Date.now()) }")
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
    let cell = runtime.spawn(SpawnOptions {
        sandbox: Grants {
            env: Some(vec!["KEEP".into(), "MISSING".into()]),
            read: Some(vec!["/".into()]),
            write: Some(vec![]),
            ..Default::default()
        },
        ..spawn(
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
    let mut options = ExecOptions {
        spawn: SpawnOptions {
            stored: [("seed".into(), json!(9))].into(),
            ..spawn(
                r"
            const timer = setTimeout(() => text('bad'), 1000);
            const winner = await Promise.race([tools.slow(), tools.echo(load('seed'))]);
            clearTimeout(timer); store('answer', winner);
            await new Promise(resolve => setTimeout(resolve, 2));
            text(load('answer')); image('data:image/png;base64,AA==');
            try { await tools.missing() } catch (e) { text(e.message) }
        ",
            )
        },
        ..Default::default()
    };
    options
        .tools
        .insert("slow".into(), Box::new(|_, _| Box::pin(pending())));
    options.tools.insert(
        "echo".into(),
        Box::new(|_, input| Box::pin(async move { Ok(input) })),
    );
    let result = wait(Runtime::new().exec(options))?;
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
    let mut options = ExecOptions {
        spawn: spawn(
            "const s='x'.repeat(1048576);
                      for(let i=0;i<16;i++){text(s); await tools.next()} text('!')",
        ),
        ..Default::default()
    };
    options.tools.insert(
        "next".into(),
        Box::new(|_, _| Box::pin(async { Ok(json!(null)) })),
    );
    let result = wait(Runtime::new().exec(options))?;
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
    let result = wait(runtime.exec(ExecOptions {
        spawn: spawn("for (;;) {}"),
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
    let result = wait(runtime.exec(ExecOptions {
        spawn: spawn("for(let i=0;i<257;i++) tools.f(i); await new Promise(()=>{});"),
        ..Default::default()
    }));
    let result = result?;
    assert_eq!(result.status, Status::Failed);
    assert_eq!(
        result.error.map(|e| e.message),
        Some("More than 256 pending calls.".into())
    );
    let stalled = runtime.spawn(spawn("await new Promise(()=>{})"))?;
    assert_eq!(stalled.state().status, Status::Failed);
    assert!(stalled.state().error.is_some());
    assert!(matches!(
        runtime.spawn(spawn("setTimeout(() => {}, 4294967296)")),
        Err(Error::TimerLimit)
    ));
    let full = runtime.spawn(SpawnOptions {
        storage_bytes: 1,
        ..spawn("store('x', 1)")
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
