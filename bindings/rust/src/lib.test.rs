//! Drive manual cells: spawn, settle, reuse, snapshots and `zembed:cell` inputs.
#[path = "support.test.rs"]
mod support;

use support::wait;
use zembed::{
    Call, Deterministic, Error, Event, ExecOptions, Limits, Output, Sandbox, SessionOptions,
    SpawnOptions, Status, json, sandbox,
};

#[test]
fn reuse_discards_guest_state_and_preserves_order() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let prior = sandbox
        .js
        .spawn("globalThis.x=7; store('n',9); await tools.left(3)")?;
    assert_eq!(prior.state().status, Status::Waiting);
    let mut next = sandbox.js.spawn_reusing(
        "store('n',typeof x+typeof load('n')); text(await tools.right(4))",
        SpawnOptions::default(),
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
    let limited = sandbox.js.spawn_reusing(
        "for (let i=0;i<100;i++) text(i)",
        SpawnOptions::default().slice(1),
        Some(next),
    )?;
    assert_eq!(limited.state().status, Status::Paused);
    Ok(())
}

#[test]
fn drain_single_effects_across_reuse() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let mut previous = None;
    for label in ["é", "😃"] {
        let tools = serde_json::value::to_raw_value(&json!([label]))?;
        let mut cell = sandbox.js.spawn_reusing(
            r#"store('k', await tools['a"b']({label: ALL_TOOLS[0]}))"#,
            SpawnOptions::default().all_tools(&tools),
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
        assert_eq!(cell.settle_json(1, &reply, false)?.status, Status::Ok);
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
fn wait_restore_and_reject() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let mut cell = sandbox.js.spawn_with(
        r"
            const n: number = load('n'); text(n); store('n', n+1);
            const a = tools.a({n}); yield_control();
            const timer = setTimeout(() => text('bad'), 55); clearTimeout(timer);
            const b = tools.b().catch(e => e.message); text([await a, await b]);
        ",
        SpawnOptions {
            stored: [("n".into(), json!(3))].into(),
            ..Default::default()
        },
    )?;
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
    let mut cell = sandbox.js.restore(&snapshot)?;
    snapshot.pop();
    assert!(matches!(sandbox.js.restore(&snapshot), Err(Error::Restore)));
    assert_eq!(cell.state().pending, [a.clone(), b]);
    assert_eq!(cell.state().events, Vec::<Event>::new());
    assert_eq!(cell.reject(3, "denied")?.pending, [a]);
    assert_eq!(
        cell.resolve(1, json!(4))?.events,
        [Event::Output(Output::Text(r#"[4,"denied"]"#.into()))]
    );
    assert_eq!(cell.state().status, Status::Ok);
    assert_eq!(cell.snapshot(), Err(Error::Snapshot));
    Ok(())
}

#[test]
fn deterministic_cells_repeat_across_a_restore() -> Result<(), Box<dyn std::error::Error>> {
    // The clock starts at 1000 and moves only with `now`, never backwards.
    const SOURCE: &str = "
        const before = [Date.now(), performance.now(), Math.random()]
        await tools.wait()
        await tools.wait()
        text(JSON.stringify([...before, Date.now(), performance.now(), Math.random()]))
    ";
    let seeded = || SpawnOptions {
        deterministic: Some(Deterministic {
            seed: 42,
            started_at: 1000.0,
        }),
        ..Default::default()
    };
    let sandbox = Sandbox::new()?;
    let mut straight = sandbox.js.spawn_with(SOURCE, seeded())?;
    straight.resolve_at(1, json!(null), 2500.0)?;
    let first = straight.resolve_at(2, json!(null), 500.0)?.events.clone();
    let [Event::Output(Output::Text(text))] = first.as_slice() else {
        return Err("expected one text".into());
    };
    let values: Vec<serde_json::Value> = serde_json::from_str(text)?;
    assert_eq!(values.get(..2), Some([json!(1000), json!(0)].as_slice()));
    assert_eq!(
        values.get(3..5),
        Some([json!(2500), json!(1500)].as_slice())
    );
    // A restore keeps the clock and the generator, so the rest of the run repeats.
    let mut cell = sandbox.js.spawn_with(SOURCE, seeded())?;
    cell.resolve_at(1, json!(null), 2500.0)?;
    let snapshot = cell.snapshot()?;
    drop(cell);
    let mut restored = sandbox.js.restore(&snapshot)?;
    assert_eq!(restored.resolve_at(2, json!(null), 500.0)?.events, first);
    let zero = SpawnOptions {
        deterministic: Some(Deterministic {
            seed: 0,
            started_at: 0.0,
        }),
        ..Default::default()
    };
    assert!(matches!(sandbox.js.spawn_with("", zero), Err(Error::Limit)));
    Ok(())
}

#[test]
fn paused_restore_recovers_outstanding_sibling() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let mut cell = sandbox.js.spawn_with(
        "text('once'); const b=tools.b(); await tools.a();
             for(let i=0;i<5000;i++){} text(await b)",
        SpawnOptions::default().slice(1000),
    )?;
    assert_eq!(cell.state().status, Status::Waiting);
    assert_eq!(cell.resolve(2, json!(null))?.status, Status::Paused);
    assert_eq!(cell.state().events, Vec::<Event>::new());
    let mut restored = sandbox.js.restore(&cell.snapshot()?)?;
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

#[test]
fn cell_context_stays_with_one_cell() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let cell = sandbox.js.spawn_with(
        "import * as cell from 'zembed:cell'
        text([cell.context.root, Object.isFrozen(cell.context.tags), Object.keys(cell)])",
        SpawnOptions::default().context(json!({"root": "/", "tags": ["a"]})),
    )?;
    assert_eq!(
        cell.state().events,
        [Event::Output(Output::Text(
            r#"["/",true,["context","emit","bytes"]]"#.into()
        ))]
    );
    let mut session = sandbox
        .js
        .session()
        .create(SessionOptions::default().context(json!({"n": 21})))?;
    let turn = wait(session.exec(
        "import * as cell from 'zembed:cell'
        const child = await sandbox.js.exec(
          \"import * as cell from 'zembed:cell'; text(String(cell.context))\")
        text([cell.context.n * 2, child.output[0].text])",
    ))?;
    assert_eq!(turn.output, [Output::Text(r#"[42,"undefined"]"#.into())]);
    // The serialized context may fill 1 MiB, quotes included, and no more.
    let length = "import * as cell from 'zembed:cell'; text(cell.context.length)";
    let full = sandbox.js.spawn_with(
        length,
        SpawnOptions::default().context(json!("x".repeat((1 << 20) - 2))),
    )?;
    assert_eq!(
        full.state().events,
        [Event::Output(Output::Text(((1 << 20) - 2).to_string()))]
    );
    assert!(matches!(
        sandbox.js.spawn_with(
            length,
            SpawnOptions::default().context(json!("x".repeat((1 << 20) - 1))),
        ),
        Err(Error::Limit)
    ));
    Ok(())
}

#[test]
fn cell_messages_arrive_as_events_outside_output() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let mut session = sandbox.js.new_session()?;
    let mut seen = Vec::new();
    let turn = wait(session.exec_with(
        "import * as cell from 'zembed:cell'
        cell.emit('start')
        text('between')
        cell.emit('progress', { done: [1, 2] })",
        ExecOptions::default().on_event(|event| {
            if let Event::Message { name, data } = event {
                seen.push(format!("{name}:{data}"));
            }
        }),
    ))?;
    assert_eq!(turn.output, [Output::Text("between".into())]);
    assert_eq!(seen, ["start:null", r#"progress:{"done":[1,2]}"#]);
    Ok(())
}

#[test]
fn cell_bytes_are_taken_once() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let take = "import * as cell from 'zembed:cell'
        const first = cell.bytes.take('input')
        let again = 'taken'
        try { cell.bytes.take('input') } catch { again = 'refused' }
        text([Array.from(first), again])";
    // Every byte value and each padding length survives the encoding.
    for data in [
        vec![],
        vec![0],
        vec![255, 1],
        (0..=255).collect::<Vec<u8>>(),
    ] {
        let cell = sandbox
            .js
            .spawn_with(take, SpawnOptions::default().bytes("input", data.clone()))?;
        let expected = format!("[{},\"refused\"]", json!(data));
        assert_eq!(cell.state().events, [Event::Output(Output::Text(expected))]);
    }
    let other = sandbox.js.spawn(take)?;
    assert_eq!(other.state().status, Status::Failed);
    let size = "import * as cell from 'zembed:cell'; text(cell.bytes.take('x').length)";
    let over = SpawnOptions::default().bytes("x", vec![0; 8 << 20]);
    assert!(matches!(
        sandbox.js.spawn_with(size, over),
        Err(Error::Limit)
    ));
    let mut many = SpawnOptions::default();
    for i in 0..257 {
        many = many.bytes(i.to_string(), vec![]);
    }
    assert!(matches!(
        sandbox.js.spawn_with(size, many),
        Err(Error::Limit)
    ));
    Ok(())
}

#[test]
fn a_closed_owner_refuses_every_cell_step() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let mut waiting = sandbox.js.spawn("await tools.a()")?;
    let mut paused = sandbox.js.spawn_with(
        "for (let i = 0; i < 5000; i++) {}",
        SpawnOptions::default().slice(1000),
    )?;
    assert_eq!(paused.state().status, Status::Paused);
    let snapshot = waiting.snapshot()?;
    sandbox.close();
    assert_eq!(waiting.resolve(1, json!(null)), Err(Error::Closed));
    assert_eq!(paused.proceed(), Err(Error::Closed));
    assert_eq!(waiting.snapshot(), Err(Error::Closed));
    assert!(matches!(sandbox.js.spawn(""), Err(Error::Closed)));
    assert!(matches!(sandbox.js.restore(&snapshot), Err(Error::Closed)));
    Ok(())
}

#[test]
fn settlement_and_restore_check_their_preconditions() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let mut done = sandbox.js.spawn("text(1)")?;
    assert_eq!(done.state().status, Status::Ok);
    assert_eq!(done.resolve(1, json!(null)), Err(Error::UnknownCall));
    assert_eq!(done.reject(1, "no"), Err(Error::UnknownCall));
    let mut cell = sandbox.js.spawn("text(await tools.a())")?;
    let snapshot = cell.snapshot()?;
    // The engine reserves at least 1 MiB of heap and never rounds a ceiling up.
    let floor = Limits {
        memory_bytes: (1 << 20) - 1,
        ..Limits::default()
    };
    assert!(matches!(
        sandbox.js.restore_with_limits(&snapshot, floor),
        Err(Error::Restore)
    ));
    let mut larger = sandbox.js.restore_with_limits(
        &snapshot,
        Limits {
            memory_bytes: 32 << 20,
            ..Limits::default()
        },
    )?;
    assert_eq!(
        larger.resolve(1, "x")?.events,
        [Event::Output(Output::Text("x".into()))]
    );
    Ok(())
}

#[test]
fn spawn_options_select_language_budget_and_heap() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    // Cells erase types by default, and a module that opts out parses as JavaScript.
    let typed = sandbox.js.spawn("const n: number = 2; text(n)")?;
    assert_eq!(
        typed.state().events,
        [Event::Output(Output::Text("2".into()))]
    );
    let plain = sandbox.js.spawn_with(
        "const n: number = 2; text(n)",
        SpawnOptions::default().typescript(false),
    )?;
    assert_eq!(plain.state().status, Status::Failed);
    // One check allows 20,000 fuel, which this loop exceeds.
    let spent = sandbox.js.spawn_with(
        "for (let i = 0; i < 100000; i++) {}",
        SpawnOptions::default().max_checks(1),
    )?;
    assert_eq!(spent.state().status, Status::Limited(sandbox::Limit::Fuel));
    // About 4 MB of doubles fit the default heap but not a 2 MiB one.
    let array = "const a = new Array(500000).fill(0.5); text(a.length)";
    let small = SpawnOptions {
        limits: Limits {
            memory_bytes: 2 << 20,
            ..Limits::default()
        },
        ..SpawnOptions::default()
    };
    let heap = sandbox.js.spawn_with(array, small)?;
    assert_eq!(
        heap.state().status,
        Status::Limited(sandbox::Limit::MemoryBytes)
    );
    let roomy = sandbox.js.spawn(array)?;
    assert_eq!(
        roomy.state().events,
        [Event::Output(Output::Text("500000".into()))]
    );
    Ok(())
}

#[test]
fn oversized_snapshots_and_reports_fail_with_their_limit() -> Result<(), Box<dyn std::error::Error>>
{
    let sandbox = Sandbox::new()?;
    // A snapshot holds at most 8 MiB, and one report at most 16 MiB.
    let mut large = sandbox
        .js
        .spawn("globalThis.keep = Array.from({ length: 3 << 19 }, Math.random); await tools.a()")?;
    assert_eq!(large.state().status, Status::Waiting);
    assert!(matches!(large.snapshot(), Err(Error::Snapshot)));
    assert!(matches!(
        sandbox.js.spawn("text('x'.repeat(17 << 20))"),
        Err(Error::ReportLimit)
    ));
    assert_eq!(
        wait(sandbox.js.exec("text('x'.repeat(17 << 20))")),
        Err(zembed::RunError::Limited {
            limit: sandbox::Limit::OutputBytes,
            output: vec![],
            stored: zembed::Stored::new(),
        })
    );
    Ok(())
}

#[test]
fn errors_read_as_distinct_lowercase_messages() {
    // Rust error messages are lowercase without trailing punctuation (std::error::Error).
    let errors = [
        Error::Closed,
        Error::Denied,
        Error::Limit,
        Error::Open,
        Error::Restore,
        Error::Snapshot,
        Error::SessionUnavailable,
        Error::UnknownCall,
        Error::NotPaused,
        Error::InvalidReport,
        Error::ReportLimit,
        Error::Canceled,
        Error::Timer,
        Error::TimerLimit,
    ];
    let messages: std::collections::BTreeSet<String> =
        errors.iter().map(ToString::to_string).collect();
    assert_eq!(messages.len(), errors.len());
    for message in &messages {
        assert!(
            message.starts_with(|c: char| c.is_ascii_lowercase()),
            "{message}"
        );
        assert!(!message.ends_with('.'), "{message}");
    }
}
