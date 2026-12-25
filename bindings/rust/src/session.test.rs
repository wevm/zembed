//! Drive persistent sessions across turns, restores and manual turns.
#[path = "support.test.rs"]
mod support;

use support::wait;
use zembed::{
    Call, Error, Event, ExecOptions, Limits, Output, RunError, Runtime, SessionOptions, State,
    Status, TurnLimits, TurnOptions, json, runtime,
};

#[test]
fn session_exec_preserves_bindings_and_reports_only_turn_writes()
-> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::with_tool(
        runtime::tool("market").action("echo", |_, input| async move { Ok(input) }),
    )?;
    let mut session = runtime.js.session().create(
        SessionOptions::default().stored(
            [("seed".into(), json!(3))]
                .into_iter()
                .collect::<zembed::Stored>(),
        ),
    )?;
    let mut stores = Vec::new();
    let first = wait(session.exec_with(
        "let n: number = await tools.market.echo(load('seed'));
                 const bump = () => ++n; store('a', bump())",
        ExecOptions::default().on_event(|event| {
            if let Event::Store { key, value } = event {
                stores.push((key.clone(), value.clone()));
            }
        }),
    ))?;
    assert_eq!(stores, [("a".into(), json!(4))]);
    assert_eq!(
        first,
        zembed::Run {
            output: vec![],
            stored: [("a".into(), json!(4))].into_iter().collect(),
            logs: vec![],
            value: None,
        }
    );
    let failed = session.spawn("bump(); throw new Error('oops')")?;
    assert_eq!(failed.state().status, Status::Failed);
    assert!(
        failed
            .state()
            .error
            .as_ref()
            .is_some_and(|e| e.message.contains("oops"))
    );
    drop(failed);
    let mut restored = runtime.js.session().restore(&session.snapshot()?)?;
    assert!(restored.current().is_none());
    let next = wait(restored.exec("text(load('a')); store('b', bump())"))?;
    assert_eq!(
        next,
        zembed::Run {
            output: vec![Output::Text("4".into())],
            stored: [("b".into(), json!(6))].into_iter().collect(),
            logs: vec![],
            value: None,
        }
    );
    Ok(())
}

#[test]
fn session_restores_active_turn_without_replay() -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::new()?;
    let mut session = runtime.js.new_session()?;
    let mut active = session.spawn_with(
        "let n=0; for(let i=1;i<=5000;i++) n+=i; n+=await tools.offset(1)",
        TurnOptions {
            limits: TurnLimits {
                slice: 500,
                ..Default::default()
            },
            ..Default::default()
        },
    )?;
    assert_eq!(active.state().status, Status::Paused);
    let paused = active.snapshot()?;
    // Dropping a paused turn closes the session, as its realm stopped mid-turn.
    drop(active);
    assert_eq!(session.snapshot(), Err(Error::Closed));
    assert!(matches!(session.spawn(""), Err(Error::Closed)));
    assert!(matches!(runtime.js.restore(&paused), Err(Error::Restore)));
    let mut restored = runtime.js.session().restore(&paused)?;
    let mut active = restored.current().ok_or(Error::SessionUnavailable)?;
    for _ in 0..256 {
        if active.proceed()?.status != Status::Paused {
            break;
        }
    }
    assert_eq!(active.state().status, Status::Waiting);
    let mut waiting = runtime.js.session().restore(&active.snapshot()?)?;
    assert!(matches!(waiting.spawn(""), Err(Error::SessionUnavailable)));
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
                omitted: false,
                operation_id: String::new()
            }]
            .into(),
            value: None,
        }
    );
    assert_eq!(current.resolve(2, 42), Err(Error::UnknownCall));
    assert_eq!(current.resolve(1, 42)?.status, Status::Ok);
    drop(current);
    // The inclusive sum is 5000 * 5001 / 2, plus the tool reply.
    assert_eq!(
        waiting.spawn("text(n)")?.state().events,
        [Event::Output(Output::Text("12502542".into()))]
    );
    Ok(())
}

#[test]
fn session_exhaustion_requires_restore() -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::new()?;
    let mut session = runtime.js.session().create(SessionOptions {
        limits: Limits {
            max_checks: Some(1),
            ..Default::default()
        },
        ..Default::default()
    })?;
    let before = session.snapshot()?;
    let result = wait(session.exec_with(
        "for(let i=0;i<50000;i++) {}",
        ExecOptions {
            spawn: TurnOptions {
                limits: TurnLimits {
                    max_checks: 100,
                    slice: 0,
                },
                ..Default::default()
            },
            ..Default::default()
        },
    ));
    assert_eq!(
        result,
        Err(RunError::Limited {
            limit: runtime::Limit::Fuel,
            output: vec![],
            stored: Box::default(),
            logs: vec![],
        })
    );
    assert_eq!(session.snapshot(), Err(Error::SessionUnavailable));
    assert!(matches!(session.spawn(""), Err(Error::SessionUnavailable)));
    let mut restored = runtime.js.session().restore(&before)?;
    assert_eq!(
        restored.spawn("text(42)")?.state().events,
        [Event::Output(Output::Text("42".into()))]
    );
    Ok(())
}

#[test]
fn sync_tools_answer_without_await() -> Result<(), Box<dyn std::error::Error>> {
    let saved = std::sync::Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
    let kept = std::sync::Arc::clone(&saved);
    let bytes = runtime::tool("bytes").sync_action("put", move |input: zembed::Value| {
        let text = input.as_str().ok_or_else(|| String::from("text"))?;
        let mut list = kept.lock().map_err(|_poison| String::from("lock"))?;
        list.push(text.into());
        Ok(json!(list.len() - 1))
    });
    let mixed = runtime::tool("mixed")
        .sync_action("a", |_: zembed::Value| Ok(json!(1)))
        .action("b", |_, _: zembed::Value| async { Ok(json!(2)) });
    assert!(matches!(
        Runtime::create(runtime::Create::default().tools(vec![mixed])),
        Err(runtime::HostError::Unsupported)
    ));
    let owner = Runtime::create(runtime::Create::default().tools(vec![bytes]))?;
    let source = r"
        const first = tools.bytes.put('a')
        let failed
        try { tools.bytes.put(1) } catch (error) { failed = error.message }
        text(JSON.stringify([first, tools.bytes.put('b'), failed]))
    ";
    #[cfg(feature = "web")]
    {
        let run = wait(owner.js.exec(source))?;
        assert_eq!(
            run.output,
            vec![Output::Text(r#"[0,1,"Tool failed"]"#.into())]
        );
        assert_eq!(wait(owner.invoke("bytes.put", json!("host")))?, json!(2));
        let mut session = owner.js.new_session()?;
        let narrowed = wait(session.exec_with(
            "text(String(tools.bytes.put('c')))",
            ExecOptions {
                tools: Some(vec!["js".into()]),
                ..Default::default()
            },
        ));
        assert!(narrowed.is_err());
        let full = wait(session.exec("text(String(tools.bytes.put('d')))"))?;
        assert_eq!(full.output, [Output::Text("3".into())]);
        let list = saved.lock().map_err(|_poison| "lock")?.clone();
        assert_eq!(list, ["a", "b", "host", "d"]);
    }
    #[cfg(not(feature = "web"))]
    assert!(wait(owner.js.exec(source)).is_err());
    Ok(())
}

#[test]
fn session_tools_only_narrow() -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::with_tool(
        runtime::tool("market").action("echo", |_, input| async move { Ok(input) }),
    )?;
    let script = "text(await tools.market.echo(7).catch(e=>e.message));
                  text(await tools.other().catch(e=>e.message))";
    let mut session = runtime.js.new_session()?;
    for (allow, first) in [
        (None, "7"),
        (Some(vec!["js".into()]), "Unknown tool: market.echo"),
        (Some(vec!["js".into(), "market".into()]), "7"),
    ] {
        let result = wait(session.exec_with(
            script,
            ExecOptions {
                tools: allow,
                ..Default::default()
            },
        ))?;
        assert_eq!(result.stored, zembed::Stored::new());
        assert_eq!(
            result.output,
            [
                Output::Text(first.into()),
                Output::Text("Unknown tool: other".into())
            ]
        );
    }
    Ok(())
}

#[test]
fn manual_turns_drain_reject_and_settle_raw_json() -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::new()?;
    let mut session = runtime
        .js
        .session()
        .create(SessionOptions::default().bytes("in", [5]))?;
    let mut turn = session.spawn(
        "import * as cell from 'zembed:cell'
        const a = tools.a(); const b = tools.b()
        text([await a.catch((e) => e.message), await b, Array.from(cell.bytes.take('in'))])",
    )?;
    let call = |id, tool: &str| Call::Tool {
        id,
        tool: tool.into(),
        input: json!(null),
        omitted: true,
        operation_id: String::new(),
    };
    let drained: Vec<Event> = turn.drain_events().collect();
    assert_eq!(
        drained,
        [Event::Call(call(1, "a")), Event::Call(call(2, "b"))]
    );
    assert_eq!(turn.state().events, []);
    assert_eq!(turn.state().pending, [call(1, "a"), call(2, "b")]);
    assert_eq!(turn.reject(1, "no")?.pending, [call(2, "b")]);
    let reply = serde_json::value::to_raw_value(&json!([1]))?;
    let state = turn.settle_json(2, &reply, false)?;
    assert_eq!(state.status, Status::Ok);
    assert_eq!(
        state.events,
        [Event::Output(Output::Text(r#"["no",[1],[5]]"#.into()))]
    );
    drop(turn);
    // A realm's byte handle is taken once across all turns, which share the `cell` binding.
    let again =
        wait(session.exec("try { cell.bytes.take('in'); text('again') } catch { text('taken') }"))?;
    assert_eq!(again.output, [Output::Text("taken".into())]);
    Ok(())
}

#[test]
fn a_session_needs_js_and_an_open_owner() -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::with_tool(
        runtime::tool("market").action("echo", |_, input| async move { Ok(input) }),
    )?;
    let mut session = runtime.js.new_session()?;
    for tools in [vec!["market".into()], vec![]] {
        let result = wait(session.exec_with(
            "text(1)",
            ExecOptions {
                tools: Some(tools),
                ..Default::default()
            },
        ));
        assert_eq!(
            result,
            Err(RunError::Host(runtime::HostError::Driver(Error::Denied)))
        );
    }
    // A refused turn never starts, so the session stays available.
    assert_eq!(
        wait(session.exec("text(1)"))?.output,
        [Output::Text("1".into())]
    );
    runtime.close();
    assert_eq!(
        wait(session.exec("text(1)")),
        Err(RunError::Host(runtime::HostError::Driver(Error::Closed)))
    );
    assert_eq!(session.snapshot(), Err(Error::Closed));
    assert!(matches!(session.spawn(""), Err(Error::Closed)));
    assert!(matches!(runtime.js.new_session(), Err(Error::Closed)));
    Ok(())
}

#[test]
fn owner_close_cancels_a_waiting_turn() -> Result<(), Box<dyn std::error::Error>> {
    let (tx, rx) = std::sync::mpsc::sync_channel(1);
    let owner = Runtime::with_tool(runtime::tool("market").action(
        "hold",
        move |_, _: zembed::Value| {
            assert!(tx.try_send(()).is_ok());
            std::future::pending()
        },
    ))?;
    let mut session = owner.js.new_session()?;
    std::thread::scope(|scope| {
        scope.spawn(|| {
            assert_eq!(
                wait(session.exec("await tools.market.hold()")),
                Err(RunError::Cancelled {
                    output: vec![],
                    logs: vec![],
                })
            );
        });
        assert_eq!(rx.recv_timeout(std::time::Duration::from_secs(5)), Ok(()));
        owner.close();
    });
    assert_eq!(session.snapshot(), Err(Error::Closed));
    Ok(())
}
