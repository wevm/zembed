//! Drive manual cells: spawn, settle, reuse, snapshots and `zembed:cell` inputs.
#[path = "support.test.rs"]
mod support;

use std::sync::{
    Arc,
    atomic::{AtomicU32, Ordering},
};
use support::wait;
use zembed::{
    Answer, Call, Clock, Deterministic, Error, Event, ExecOptions, Incompatibility, Limits, Output,
    Refusal, Reply, RunError, SPEC_VERSION, Sandbox, SessionOptions, SpawnOptions, Status, Timers,
    Value, json, sandbox,
};

// A clock that reads 41, below each test's `startedAt` and every `now`.
fn low_clock() -> Clock {
    Clock {
        wall: Arc::new(|| 41.0),
        monotonic: Arc::new(|| 9.0),
    }
}

#[test]
fn reuse_discards_guest_state_and_preserves_order() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let prior = sandbox
        .js
        .spawn("globalThis.x=7; store('n',9); await tools.left(3)")?;
    assert_eq!(prior.state().status, Status::Waiting);
    let mut next = sandbox.js.spawn_reusing(
        "store('n',typeof x+typeof load('n')); text(await tools.right(4))",
        SpawnOptions::default().id("turn-1"),
        Some(prior),
    )?;
    let call = Call::Tool {
        id: 1,
        tool: "right".into(),
        omitted: false,
        operation_id: "turn-1/1".into(),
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
            SpawnOptions::default().all_tools(&tools).id("turn-2"),
            previous,
        )?;
        let events: Vec<_> = cell.drain_events().collect();
        assert_eq!(
            events,
            [Event::Call(Call::Tool {
                id: 1,
                tool: "a\"b".into(),
                omitted: false,
                operation_id: "turn-2/1".into(),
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
fn batch_reads_inputs_that_look_like_fields() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let mut cell = sandbox.js.spawn_with(
        r#"const p = [tools.a('}],"omitted":true'), tools.b(5), tools.c(), tools.d({s: 'é\n'})]
        text(JSON.stringify(await Promise.all(p)))"#,
        SpawnOptions::default().id("turn-9"),
    )?;
    let call = |id: u32, tool: &str, input: Value, omitted: bool| Call::Tool {
        id,
        tool: tool.into(),
        input,
        omitted,
        operation_id: format!("turn-9/{id}"),
    };
    let calls = [
        call(1, "a", json!(r#"}],"omitted":true"#), false),
        call(2, "b", json!(5), false),
        call(3, "c", json!(null), true),
        call(4, "d", json!({"s": "é\n"}), false),
    ];
    assert_eq!(cell.state().pending, calls);
    assert_eq!(
        cell.state().events,
        calls.iter().cloned().map(Event::Call).collect::<Vec<_>>()
    );
    for id in 1..=4 {
        cell.resolve(id, json!(id))?;
    }
    assert_eq!(
        cell.state().events,
        [Event::Output(Output::Text("[1,2,3,4]".into()))]
    );
    Ok(())
}

#[test]
fn settle_one_call_and_keep_the_rest() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let mut cell = sandbox.js.spawn_with(
        r"const [a, b, c] = [tools.a(1), tools.b(2), tools.c(3)]
        text(`a=${await a}`)
        text(`${await b},${await c}`)",
        SpawnOptions::default().id("turn-3"),
    )?;
    let call = |id: u32, tool: &str| Call::Tool {
        id,
        tool: tool.into(),
        input: json!(id),
        omitted: false,
        operation_id: format!("turn-3/{id}"),
    };

    // Settling the first call emits output while the other two stay outstanding in order.
    cell.resolve(1, json!("x"))?;
    let state = cell.state();
    assert_eq!(state.events, [Event::Output(Output::Text("a=x".into()))]);
    assert!(!state.pending.is_empty());
    assert_eq!(state.pending.len(), 2);
    assert_eq!(state.pending, [call(2, "b"), call(3, "c")]);
    let borrowed: Vec<u32> = (&state.pending).into_iter().map(Call::id).collect();
    assert_eq!(borrowed, [2, 3]);
    assert_eq!(
        format!("{:?}", state.pending),
        format!("{:?}", [call(2, "b"), call(3, "c")])
    );
    let owned: Vec<Call> = state.pending.clone().into_iter().collect();
    assert_eq!(owned, [call(2, "b"), call(3, "c")]);

    cell.resolve(3, json!(30))?;
    assert_eq!(cell.state().pending, [call(2, "b")]);
    cell.resolve(2, json!(20))?;
    assert!(cell.state().pending.is_empty());
    assert_eq!(
        cell.state().events,
        [Event::Output(Output::Text("20,30".into()))]
    );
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
            stored: [("n".into(), json!(3))].into_iter().collect(),
            id: Some("turn-3".into()),
            ..Default::default()
        },
    )?;
    let a = Call::Tool {
        id: 1,
        tool: "a".into(),
        omitted: false,
        operation_id: "turn-3/1".into(),
        input: json!({"n":3}),
    };
    let b = Call::Tool {
        id: 3,
        tool: "b".into(),
        omitted: true,
        operation_id: "turn-3/3".into(),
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
    // A raw snapshot holds no run name, so the restored calls carry no operation ID.
    let unnamed = |call: &Call| match call.clone() {
        Call::Tool {
            id,
            tool,
            input,
            omitted,
            ..
        } => Call::Tool {
            id,
            tool,
            input,
            omitted,
            operation_id: String::new(),
        },
        other => other,
    };
    assert_eq!(cell.state().pending, [unnamed(&a), unnamed(&b)]);
    // The pending list carries the calls. Only the stored value becomes an event.
    assert_eq!(
        cell.state().events,
        [Event::Store {
            key: "n".into(),
            value: json!(4)
        }]
    );
    assert_eq!(cell.reject(3, "denied")?.pending, [unnamed(&a)]);
    assert_eq!(
        cell.resolve(1, json!(4))?.events,
        [Event::Output(Output::Text(r#"[4,"denied"]"#.into()))]
    );
    assert_eq!(cell.state().status, Status::Ok);
    assert_eq!(cell.snapshot(), Err(Error::Snapshot));
    Ok(())
}

#[test]
fn restore_reports_stored_values_and_keeps_them_in_the_result()
-> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let mut cell = sandbox.js.spawn_with(
        "store('k', 'kept'); store('n', 1); text(await tools.wait()); store('n', 2)",
        SpawnOptions::default().timers(Timers::Manual),
    )?;
    let mut restored = sandbox.js.restore(&cell.snapshot()?)?;
    let mut seen = vec![];
    while let Some(state) = wait(restored.next())? {
        seen.push(state.events.clone());
        restored.resolve(1, json!("done"))?;
    }
    let k = Event::Store {
        key: "k".into(),
        value: json!("kept"),
    };
    let n = Event::Store {
        key: "n".into(),
        value: json!(1),
    };
    assert_eq!(seen, [vec![k, n]]);
    let run = restored.result().ok_or("no result")??;
    assert_eq!(run.output, [Output::Text("done".into())]);
    assert_eq!(run.stored.get("k"), Some(&json!("kept")));
    assert_eq!(run.stored.get("n"), Some(&json!(2)));
    Ok(())
}

#[test]
fn restore_binds_the_sandbox_locale_files() -> Result<(), Box<dyn std::error::Error>> {
    // The relabeled file keeps de's body, so its SHA-256 still matches its header.
    let de: std::sync::Arc<[u8]> = include_bytes!("../../../src/intl/data/de.zint")
        .as_slice()
        .into();
    let mut other = de.to_vec();
    other.get_mut(24..40).ok_or("short file")?.fill(0);
    other
        .get_mut(24..29)
        .ok_or("short file")?
        .copy_from_slice(b"de-AT");
    let with = |files: &[(&str, &std::sync::Arc<[u8]>)]| {
        Sandbox::with_tool(sandbox::JavaScriptOptions {
            locales: files
                .iter()
                .map(|(tag, data)| ((*tag).to_owned(), std::sync::Arc::clone(data)))
                .collect(),
            ..Default::default()
        })
    };
    let german = with(&[("de", &de)])?;
    let snapshot = german.js.spawn("text(await tools.price())")?.snapshot()?;
    assert!(with(&[("de", &de)])?.js.restore(&snapshot).is_ok());
    let refusal =
        |files: &[(&str, &std::sync::Arc<[u8]>)]| -> Result<String, Box<dyn std::error::Error>> {
            match with(files)?.js.restore(&snapshot) {
                Err(error @ Error::StaleSnapshot(_)) => Ok(error.to_string()),
                other => Err(format!("expected a stale snapshot, got {:?}", other.err()).into()),
            }
        };
    let austrian: std::sync::Arc<[u8]> = other.clone().into();
    assert_eq!(refusal(&[])?, "locale de missing");
    assert_eq!(
        refusal(&[("de", &de), ("de-AT", &austrian)])?,
        "locale de-AT extra"
    );
    // A file under another tag's key, or with a body its SHA-256 no longer matches, fails.
    assert!(matches!(
        with(&[("fr", &de)]),
        Err(sandbox::HostError::InvalidLocale)
    ));
    *other.last_mut().ok_or("empty file")? ^= 1;
    let damaged: std::sync::Arc<[u8]> = other.into();
    assert!(matches!(
        with(&[("de-AT", &damaged)]),
        Err(sandbox::HostError::InvalidLocale)
    ));
    builtin_locales_bind_as_their_files(&snapshot)
}

// The built-in locales bind a snapshot as the 59 files of src/intl/data supplied by hand do,
// in both directions. `german` is a snapshot of a sandbox given de alone.
fn builtin_locales_bind_as_their_files(german: &[u8]) -> Result<(), Box<dyn std::error::Error>> {
    let dir = concat!(env!("CARGO_MANIFEST_DIR"), "/../../src/intl/data");
    let mut files = std::collections::BTreeMap::new();
    for entry in std::fs::read_dir(dir)? {
        let path = entry?.path();
        let tag = path
            .file_stem()
            .and_then(|stem| stem.to_str())
            .unwrap_or("");
        // The shared locale, collation and zone tables are core data, not locale files.
        if !["locale", "collation", "zones"].contains(&tag) {
            files.insert(tag.to_owned(), std::fs::read(&path)?.into());
        }
    }
    assert_eq!(files.len(), 59);
    let make = |locales: sandbox::Locales| {
        let lib = if cfg!(feature = "intl") {
            vec![sandbox::Library::EsnextIntl]
        } else {
            Vec::new()
        };
        Sandbox::with_tool(sandbox::JavaScriptOptions {
            lib,
            locales,
            ..Default::default()
        })
    };
    let restore = |locales: sandbox::Locales, snapshot: &[u8]| -> Result<String, Error> {
        match make(locales).map_err(|_| Error::Open)?.js.restore(snapshot) {
            Ok(_) => Ok(String::new()),
            Err(error @ Error::StaleSnapshot(_)) => Ok(error.to_string()),
            Err(error) => Err(error),
        }
    };
    let by_hand = || sandbox::Locales::from(files.clone());
    // A map, an array of pairs and an iterator build the same files, and none is the shortcut.
    let de = files.get("de").ok_or("no de file")?.clone();
    let pairs = sandbox::Locales::from([("de".to_owned(), de.clone())]);
    let collected: sandbox::Locales = [("de".to_owned(), de)].into_iter().collect();
    assert_eq!(pairs, collected);
    assert_eq!(collected.files().keys().collect::<Vec<_>>(), ["de"]);
    assert!(!by_hand().is_builtin());
    assert!(sandbox::Locales::builtin().is_builtin());
    assert!(sandbox::Locales::builtin().files().is_empty());
    let builtin = make(sandbox::Locales::builtin())?;
    if cfg!(feature = "intl") {
        // CLDR's de data groups thousands with a period and marks decimals with a comma.
        let run = wait(
            builtin
                .js
                .exec("text(new Intl.NumberFormat('de-DE').format(1234.5))"),
        )?;
        assert_eq!(run.output, [Output::Text("1.234,5".into())]);
    }
    let shortcut = builtin.js.spawn("text(await tools.price())")?.snapshot()?;
    let hand = make(by_hand())?
        .js
        .spawn("text(await tools.price())")?
        .snapshot()?;
    assert_eq!(restore(by_hand(), &shortcut)?, "");
    assert_eq!(restore(sandbox::Locales::builtin(), &hand)?, "");
    // The tags sort with `ar` first, so a sandbox with fewer files misses it first.
    assert_eq!(
        restore(sandbox::Locales::default(), &shortcut)?,
        "locale ar missing"
    );
    assert_eq!(
        restore(sandbox::Locales::builtin(), german)?,
        "locale ar extra"
    );
    Ok(())
}

#[test]
fn checkpoint_delivers_replies_in_journal_order() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::create(sandbox::Create {
        clock: Some(low_clock()),
        ..Default::default()
    })?;
    let mut cell = sandbox.js.spawn_with(
        "const first = tools.first().catch(e => e.message), second = tools.second()
         const winner = await Promise.race([first, second])
         return [winner, await first, await second, Date.now()]",
        SpawnOptions::default().deterministic(7, 1000.0),
    )?;
    assert_eq!(cell.checkpoint(), Err(Error::NotPaused));
    let waiters = wait(cell.next())?.ok_or("missing wait")?;
    let [first, second] = waiters.pending.as_slice() else {
        return Err("expected two calls".into());
    };
    let (first, second) = (first.id(), second.id());
    let saved = cell.checkpoint()?;

    // Both replies land in the same millisecond. Only their order picks the winner.
    cell.settle_json_at(second, serde_json::from_str("42")?, false, 1010.0)?;
    cell.reject_at(first, "late", 1010.0)?;
    assert!(wait(cell.next())?.is_none());
    let replies = [
        Reply::Resolve {
            id: second,
            value: json!(42),
            now: Some(1010.0),
        },
        Reply::Reject {
            id: first,
            message: "late".into(),
            now: Some(1010.0),
        },
    ];
    let mut resumed = sandbox.js.restore_checkpoint(&saved, &replies)?;
    assert_eq!(resumed.resolve(second, 0), Err(Error::Busy));
    assert!(wait(resumed.next())?.is_none());
    let result = resumed.result().ok_or("missing result")??;
    assert_eq!(result.value, Some(json!([42, "late", 42, 1010])));
    assert_eq!(cell.result(), Some(Ok(result)));
    assert_eq!(resumed.take_answers(), cell.take_answers());
    Ok(())
}

#[test]
fn restore_refuses_another_checkpoint_format_before_running()
-> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let mut cell = sandbox
        .js
        .spawn("return 48 + await tools.freight('Lisbon')")?;
    let id = wait(cell.next())?
        .and_then(|state| state.pending.first())
        .ok_or("missing freight")?
        .id();
    let mut saved = cell.checkpoint()?;
    assert_eq!(saved.get(..4), Some(&b"ZCP5"[..]));
    assert_eq!(saved.get(4..8), Some(&SPEC_VERSION.to_le_bytes()[..]));
    let format = saved.get_mut(3).ok_or("short checkpoint")?;
    *format = b'4';
    let refused = sandbox.js.restore_checkpoint(&saved, &[]).err();
    assert_eq!(refused, Some(Error::Incompatible(Incompatibility::Format)));
    let format = saved.get_mut(3).ok_or("short checkpoint")?;
    *format = b'5';
    let mut resumed = sandbox.js.restore_checkpoint(&saved, &[])?;
    resumed.resolve(id, 7)?;
    assert!(wait(resumed.next())?.is_none());
    assert_eq!(
        resumed.result().ok_or("missing result")??.value,
        Some(json!(55))
    );
    Ok(())
}

#[test]
fn deterministic_cells_repeat_across_a_restore() -> Result<(), Box<dyn std::error::Error>> {
    // The sandbox clock reads 41, so the clock starts at 1000 and moves only with `now`, never
    // backwards.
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
    let sandbox = Sandbox::create(sandbox::Create {
        clock: Some(low_clock()),
        ..Default::default()
    })?;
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
fn deterministic_cells_record_clock_reads_and_replay_them() -> Result<(), Box<dyn std::error::Error>>
{
    // The clock moves 0.5 ms at each read. The reads return 1000.5, 1001, 1001.5, 1002 and
    // 1002.5, which floor to 1000, 1001, 1001, 1002 and 1002. The loop ends at 1002.
    let reads = Arc::new(AtomicU32::new(0));
    let counted = Arc::clone(&reads);
    let wall: Arc<dyn Fn() -> f64 + Send + Sync> = Arc::new(move || {
        let n = counted.fetch_add(1, Ordering::SeqCst) + 1;
        1000.0 + f64::from(n) * 0.5
    });
    let sandbox = Sandbox::create(sandbox::Create {
        clock: Some(Clock {
            wall,
            monotonic: Arc::new(|| 0.0),
        }),
        ..Default::default()
    })?;
    let source = "const t = Date.now()
while (Date.now() - t < 2) {}
const p = performance.now()
const a = await tools.ask('x')
text(JSON.stringify([t, Date.now(), p, a]))";
    let seeded = || {
        SpawnOptions::default()
            .deterministic(3, 1000.0)
            .id("turn-3")
    };
    let run = json!([[1000, 1], [1001, 2], [1002, 2]]);
    // A frozen clock would spin the loop until these checks run out.
    let limits = Limits {
        max_checks: Some(1000),
        ..Limits::default()
    };
    let mut cell = sandbox
        .js
        .spawn_with(source, SpawnOptions { limits, ..seeded() })?;
    let first = cell.take_answers();
    assert_eq!(
        serde_json::to_value(&first)?,
        json!([{ "call": { "type": "clock" }, "value": run }])
    );
    let output = vec![Event::Output(Output::Text("[1000,1003,2,7]".into()))];
    assert_eq!(cell.resolve(1, 7)?.events, output);
    let second = serde_json::to_value(cell.take_answers())?;
    let ask =
        json!({ "call": { "id": 1, "input": "x", "name": "ask", "type": "tool" }, "value": 7 });
    assert_eq!(
        second,
        json!([ask, { "call": { "type": "clock" }, "value": [[1003, 1]] }])
    );
    assert_eq!(reads.load(Ordering::SeqCst), 6);
    // The replay returns the stored readings without reading the clock.
    let mut again = sandbox
        .js
        .spawn_with(source, seeded().answers(first.clone()))?;
    assert_eq!(again.state().status, Status::Waiting);
    assert_eq!(reads.load(Ordering::SeqCst), 6);
    assert_eq!(again.take_answers(), first);
    assert_eq!(again.resolve(1, 7)?.events, output);
    // A read the answers lack, one read too few or too many, and an empty reading diverge.
    let clocked = |value: Value| json!({ "call": { "type": "clock" }, "value": value });
    for bad in [
        json!([ask]),
        json!([clocked(json!([[1000, 1], [1001, 2], [1002, 1]])), ask]),
        json!([clocked(json!([[1000, 1], [1001, 2], [1002, 3]]))]),
        json!([clocked(json!([[1000, 0]]))]),
    ] {
        let answers: Vec<Answer> = serde_json::from_value(bad)?;
        let spawned = sandbox.js.spawn_with(source, seeded().answers(answers));
        assert_eq!(spawned.err(), Some(Error::Diverged));
    }
    // On the host's real clock, a busy wait ends and adds about one reading per millisecond.
    let real = Sandbox::new()?;
    let mut busy = real.js.spawn_with(
        "const t = Date.now(); let n = 0; while (Date.now() - t < 20) n++; text(n)",
        seeded(),
    )?;
    assert_eq!(busy.state().status, Status::Ok);
    let [Event::Output(Output::Text(n))] = busy.state().events.as_slice() else {
        return Err("expected one text".into());
    };
    let n: u64 = n.parse()?;
    let answers = busy.take_answers();
    let [
        Answer {
            value: Some(Value::Array(readings)),
            ..
        },
    ] = answers.as_slice()
    else {
        return Err("expected one clock run".into());
    };
    let ms = |at: usize| {
        readings
            .get(at)
            .and_then(|pair| pair.get(0)?.as_u64())
            .unwrap_or(0)
    };
    let span = ms(readings.len() - 1) - ms(0);
    let total: u64 = readings
        .iter()
        .filter_map(|pair| pair.get(1)?.as_u64())
        .sum();
    assert!(span >= 20);
    assert!(u64::try_from(readings.len())? <= span + 1);
    assert_eq!(total, n + 2);
    Ok(())
}

#[test]
fn paused_restore_recovers_outstanding_sibling() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let mut cell = sandbox.js.spawn_with(
        "store('j', 'before'); store('k', 'before'); text('once'); const b=tools.b();
             await tools.a(); for(let i=0;i<5000;i++){} store('k', 'after'); text(await b)",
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
    // The first wait reports `j` from before the snapshot, and only the slice's write of `k`.
    let stores: Vec<_> = restored
        .state()
        .events
        .iter()
        .filter(|event| matches!(event, Event::Store { .. }))
        .collect();
    let j = Event::Store {
        key: "j".into(),
        value: json!("before"),
    };
    let k = Event::Store {
        key: "k".into(),
        value: json!("after"),
    };
    assert_eq!(stores, [&j, &k]);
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
        const child = await tools.js.exec(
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
        memory_bytes: Some((1 << 20) - 1),
        ..Limits::default()
    };
    assert!(matches!(
        sandbox.js.restore_with_limits(&snapshot, floor),
        Err(Error::Restore)
    ));
    let mut larger = sandbox.js.restore_with_limits(
        &snapshot,
        Limits {
            memory_bytes: Some(32 << 20),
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
            memory_bytes: Some(2 << 20),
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
            stored: Box::default(),
            logs: vec![],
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
        Error::Diverged,
        Error::StaleSnapshot(Refusal::default()),
        Error::Snapshot,
        Error::SessionUnavailable,
        Error::UnknownCall,
        Error::NotPaused,
        Error::InvalidJson,
        Error::InvalidReport,
        Error::ReportLimit,
        Error::Canceled,
        Error::Timer,
        Error::TimerLimit,
        Error::Unanswered,
        Error::Busy,
        Error::OwnershipLost,
        Error::Storage,
        Error::Uncertain,
        Error::Corrupt,
        Error::Unsupported,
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

#[test]
fn next_runs_supplied_tools_and_timers_and_returns_only_host_calls()
-> Result<(), Box<dyn std::error::Error>> {
    let ticks = Arc::new(AtomicU32::new(0));
    let counter = Arc::clone(&ticks);
    let sandbox = Sandbox::create(sandbox::Create {
        tools: vec![
            sandbox::javascript(),
            sandbox::fs(),
            sandbox::tool("math")
                .action("price", |_, _: Value| async { Ok(json!(21)) })
                .action("tick", move |_, _: Value| {
                    let n = counter.fetch_add(1, Ordering::SeqCst) + 1;
                    async move { Ok(json!(n)) }
                }),
        ],
        ..Default::default()
    })?;
    let source = "const t = await new Promise(r => setTimeout(() => r('timer'), 5))
        const [a, b] = await Promise.all([tools.math.tick(), tools.read({ path: 'a' })])
        const child = await tools.js.exec('text(6 * 7)', { tools: ['js'] })
        text(JSON.stringify([t, a, b, await tools.math.price(), child.output[0].text]))";
    let want = vec![Output::Text(r#"["timer",1,"B",21,"42"]"#.into())];
    let mut cell = sandbox.js.spawn(source)?;
    let mut snapshot = vec![];
    let mut passes = 0;
    while let Some(state) = wait(cell.next())? {
        passes += 1;
        let [Call::Tool { id, tool, .. }] = state.pending.as_slice() else {
            return Err(format!("{:?}", state.pending).into());
        };
        assert_eq!(tool, "read");
        let id = *id;
        snapshot = cell.snapshot()?;
        cell.resolve(id, "B")?;
    }
    assert_eq!(passes, 1);
    assert_eq!(cell.result().ok_or("no result")??.output, want);
    // The core keeps the result, so a second read returns it again.
    assert_eq!(cell.result().ok_or("no result")??.output, want);
    assert_eq!(ticks.load(Ordering::SeqCst), 1);
    // The snapshot holds no supplied call in flight, so the restored cell runs each one once.
    let mut restored = sandbox.js.restore(&snapshot)?;
    while let Some(state) = wait(restored.next())? {
        let id = state.pending.first().ok_or("no call")?.id();
        restored.resolve(id, "B")?;
    }
    assert_eq!(restored.result().ok_or("no result")??.output, want);
    assert_eq!(ticks.load(Ordering::SeqCst), 1);
    Ok(())
}

#[test]
fn replay_repeats_a_deterministic_cell_or_reports_divergence()
-> Result<(), Box<dyn std::error::Error>> {
    // The clock reads 41, below every `now`, so both runs read the same time.
    let sandbox = Sandbox::create(sandbox::Create {
        clock: Some(low_clock()),
        tools: vec![
            sandbox::javascript(),
            sandbox::tool("math").action("price", |_, input: Value| async move {
                Ok(json!(input.as_f64().unwrap_or(0.0) * 21.0))
            }),
        ],
        ..Default::default()
    })?;
    let source = "const r = Math.random()
const a = await tools.math.price(2)
let e = ''
try { await tools.ask('x') } catch (error) { e = error.message }
const b = await tools.ask({ n: a })
text(JSON.stringify([r, a, e, b, Date.now(), await tools.ask('end')]))";
    let seeded = || {
        SpawnOptions::default()
            .deterministic(7, 1000.0)
            .id("turn-7")
    };
    let mut cell = sandbox.js.spawn_with(source, seeded())?;
    let mut answers = vec![];
    let mut pass = 0;
    while let Some(state) = wait(cell.next())? {
        let id = state.pending.first().ok_or("no call")?.id();
        pass += 1;
        match pass {
            1 => drop(cell.reject(id, "no")?),
            2 => drop(cell.resolve_at(id, 5, 3000.0)?),
            _ => {
                answers = cell.take_answers();
                cell.resolve(id, "done")?;
            }
        }
    }
    let output = cell.result().ok_or("no result")??.output;
    // The JSON form is the TypeScript SDK's, including the loop's answer to the price call.
    assert_eq!(
        serde_json::to_value(&answers)?,
        json!([
            { "call": { "id": 1, "input": 2, "name": "math.price", "type": "tool" }, "value": 42 },
            { "call": { "id": 2, "input": "x", "name": "ask", "type": "tool" }, "message": "no" },
            {
                "call": { "id": 3, "input": { "n": 42 }, "name": "ask", "type": "tool" },
                "now": 3000.0,
                "value": 5
            },
            // `Date.now()` runs before the last call, so its reading precedes that wait.
            { "call": { "type": "clock" }, "value": [[41, 1]] }
        ])
    );
    let stored: Vec<Answer> = serde_json::from_str(&serde_json::to_string(&answers)?)?;
    let mut again = sandbox
        .js
        .spawn_with(source, seeded().answers(stored.clone()).id("turn-4"))?;
    assert_eq!(again.state().status, Status::Waiting);
    assert_eq!(again.state().events, [] as [Event; 0]);
    assert_eq!(
        again.state().pending,
        [Call::Tool {
            id: 4,
            tool: "ask".into(),
            input: json!("end"),
            omitted: false,
            operation_id: "turn-4/4".into()
        }]
    );
    assert_eq!(again.take_answers(), answers);
    let events = &again.resolve(4, "done")?.events;
    let texts: Vec<Output> = events
        .iter()
        .filter_map(|event| match event {
            Event::Output(out) => Some(out.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(texts, output);
    // A changed input, a moved id and an answer past the run's end each diverge.
    let mut changed = stored.clone();
    changed.truncate(2);
    if let Some(Answer {
        call: Call::Tool { input, .. },
        ..
    }) = changed.get_mut(1)
    {
        *input = json!("y");
    }
    let mut moved = stored.clone();
    moved.truncate(1);
    if let Some(Answer {
        call: Call::Tool { id, .. },
        ..
    }) = moved.get_mut(0)
    {
        *id = 2;
    }
    let mut extra = stored.clone();
    extra.push(Answer {
        call: Call::Tool {
            id: 4,
            tool: "ask".into(),
            input: json!("end"),
            omitted: false,
            operation_id: String::new(),
        },
        value: Some(json!(1)),
        message: None,
        now: None,
        sync: false,
    });
    extra.extend(stored.first().cloned());
    for bad in [changed, moved, extra] {
        let spawned = sandbox.js.spawn_with(source, seeded().answers(bad));
        assert_eq!(spawned.err(), Some(Error::Diverged));
    }
    // Without the run's ID, a replay would issue fresh operation IDs for calls a Hand has seen.
    let unnamed = sandbox.js.spawn_with(
        source,
        SpawnOptions::default()
            .deterministic(7, 1000.0)
            .answers(stored.clone()),
    );
    assert_eq!(unnamed.err(), Some(Error::Diverged));
    let unseeded = sandbox
        .js
        .spawn_with(source, SpawnOptions::default().answers(stored));
    assert_eq!(unseeded.err(), Some(Error::Limit));
    // A cell without a seed records nothing.
    let mut plain = sandbox.js.spawn("await tools.ask('x')")?;
    plain.resolve(1, Value::Null)?;
    assert_eq!(plain.take_answers(), [] as [Answer; 0]);
    // Only the web feature's bridge carries synchronous tools.
    #[cfg(feature = "web")]
    replay_sync(seeded)?;
    Ok(())
}

// Sync tool calls record in order with the others, in the first step and after a settle. A
// replay answers them from the tape, and the action runs only past its end.
#[cfg(feature = "web")]
fn replay_sync(
    seeded: impl Fn() -> SpawnOptions<'static>,
) -> Result<(), Box<dyn std::error::Error>> {
    let tracks = Arc::new(AtomicU32::new(0));
    let counted = Arc::clone(&tracks);
    let sandbox = Sandbox::create(sandbox::Create {
        tools: vec![
            sandbox::tool("music").sync_action("track", move |input: String| {
                counted.fetch_add(1, Ordering::SeqCst);
                if input.is_empty() {
                    return Err("empty".into());
                }
                Ok(json!(format!("{input}!")))
            }),
        ],
        ..Default::default()
    })?;
    let source = "const k = tools.music.track('kick')
const a = await tools.ask(k)
let f = ''
try { tools.music.track('') } catch (error) { f = error.message }
const b = await tools.ask('end')
text(JSON.stringify([k, a, f, b, tools.music.track('hat')]))";
    let text = |events: &[Event]| {
        events.iter().find_map(|event| match event {
            Event::Output(Output::Text(text)) => Some(text.clone()),
            _ => None,
        })
    };
    let ended = Some(r#"["kick!",1,"Tool failed",2,"hat!"]"#.to_owned());
    let mut cell = sandbox.js.spawn_with(source, seeded())?;
    cell.resolve(1, 1)?;
    let answers = cell.take_answers();
    assert_eq!(text(&cell.resolve(2, 2)?.events), ended);
    assert_eq!(tracks.load(Ordering::SeqCst), 3);
    let kick = json!({ "id": 0, "input": "kick", "name": "music.track", "type": "tool" });
    assert_eq!(
        serde_json::to_value(&answers)?,
        json!([
            { "call": kick, "sync": true, "value": "kick!" },
            { "call": { "id": 1, "input": "kick!", "name": "ask", "type": "tool" }, "value": 1 },
            {
                "call": { "id": 0, "input": "", "name": "music.track", "type": "tool" },
                "message": "Tool failed",
                "sync": true
            }
        ])
    );
    let stored: Vec<Answer> = serde_json::from_str(&serde_json::to_string(&answers)?)?;
    let mut again = sandbox
        .js
        .spawn_with(source, seeded().answers(stored.clone()))?;
    assert_eq!(again.state().pending.first().map(Call::id), Some(2));
    assert_eq!(tracks.load(Ordering::SeqCst), 3);
    assert_eq!(again.take_answers(), answers);
    assert_eq!(text(&again.resolve(2, 2)?.events), ended);
    assert_eq!(tracks.load(Ordering::SeqCst), 4);
    // A changed sync input, a sync call the answers lack and a sync answer the run never asks
    // for each diverge, in the first step and after a settle.
    let mut snare = stored.clone();
    if let Some(Answer {
        call: Call::Tool { input, .. },
        ..
    }) = snare.first_mut()
    {
        *input = json!("snare");
    }
    let end = Answer {
        call: Call::Tool {
            id: 2,
            tool: "ask".into(),
            input: json!("end"),
            omitted: false,
            operation_id: String::new(),
        },
        value: Some(Value::Null),
        message: None,
        now: None,
        sync: false,
    };
    let [kick, asked, _] = <[Answer; 3]>::try_from(stored.clone()).map_err(|_| "3 answers")?;
    let missing = vec![asked.clone(), stored.last().cloned().ok_or("no answer")?];
    let unasked = vec![kick.clone(), kick.clone(), asked.clone()];
    let late = vec![kick, asked, end];
    for bad in [snare, missing, unasked, late] {
        let spawned = sandbox.js.spawn_with(source, seeded().answers(bad));
        assert_eq!(spawned.err(), Some(Error::Diverged));
    }
    assert_eq!(tracks.load(Ordering::SeqCst), 4);
    Ok(())
}

#[test]
fn next_needs_an_answer_each_pass_and_leaves_manual_timers_to_the_host()
-> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::create(sandbox::Create {
        tools: vec![
            sandbox::javascript(),
            sandbox::tool("math").action("price", |_, _: Value| async { Ok(json!(21)) }),
        ],
        ..Default::default()
    })?;
    let mut stuck = sandbox.js.spawn("await tools.other()")?;
    assert!(wait(stuck.next())?.is_some());
    assert!(stuck.result().is_none());
    assert_eq!(wait(stuck.next()).err(), Some(Error::Unanswered));
    assert_eq!(stuck.resolve(1, 1).err(), Some(Error::Closed));
    assert_eq!(stuck.snapshot().err(), Some(Error::Closed));
    // A host that drives the cell by hand still answers supplied calls itself.
    let mut hand = sandbox.js.spawn("text(await tools.math.price())")?;
    let events = &hand.resolve(1, 3)?.events;
    assert_eq!(events, &[Event::Output(Output::Text("3".into()))]);
    let mut timed = sandbox.js.spawn_with(
        "await new Promise(r => setTimeout(r, 1)); text('fired')",
        SpawnOptions::default().timers(Timers::Manual),
    )?;
    let mut fired = vec![];
    while let Some(state) = wait(timed.next())? {
        fired.push(state.pending.clone());
        timed.resolve(1, Value::Null)?;
    }
    assert_eq!(fired, [vec![Call::Timer { id: 1, delay_ms: 1 }]]);
    let run = timed.result().ok_or("no result")??;
    assert_eq!(run.output, [Output::Text("fired".into())]);
    // A host that owns time decides how long a cell with nothing pending waits.
    let mut idle = sandbox.js.spawn_with(
        "await new Promise(() => {})",
        SpawnOptions::default().timers(Timers::Manual),
    )?;
    let quiet = wait(idle.next())?.ok_or("no state")?;
    assert_eq!((quiet.status, quiet.pending.len()), (Status::Waiting, 0));
    assert_eq!(quiet.error, None);
    let snapshot = idle.snapshot()?;
    // The restored cell keeps waiting, though restore leaves timers automatic.
    let thawed = sandbox.js.restore(&snapshot)?;
    assert_eq!(thawed.state().status, Status::Waiting);
    assert_eq!(thawed.state().pending, []);
    let mut failing = sandbox
        .js
        .spawn("text(await tools.math.price()); throw new Error('boom')")?;
    assert!(wait(failing.next())?.is_none());
    let Some(Err(RunError::Failed { error, output, .. })) = failing.result() else {
        return Err("expected a failure".into());
    };
    assert_eq!(error.message, "Error: boom");
    assert_eq!(output, [Output::Text("21".into())]);
    Ok(())
}

#[test]
fn a_cell_state_holds_its_value_once_the_run_ends() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let mut cell = sandbox.js.spawn_with(
        "console.log('wait'); const n = await tools.a(); notify('got'); return { n }",
        SpawnOptions::default().id("turn-5"),
    )?;
    assert_eq!(cell.state().status, Status::Waiting);
    assert_eq!(cell.state().value, None);
    assert_eq!(
        cell.state().events,
        [
            Event::Log(zembed::Log {
                level: zembed::LogLevel::Log,
                text: "wait".into(),
            }),
            Event::Call(Call::Tool {
                id: 1,
                tool: "a".into(),
                omitted: true,
                operation_id: "turn-5/1".into(),
                input: json!(null),
            }),
        ]
    );
    // A restored cell reports its value after the answer, as the original does.
    let mut cell = sandbox.js.restore(&cell.snapshot()?)?;
    let state = cell.resolve(1, json!(7))?;
    assert_eq!(state.status, Status::Ok);
    assert_eq!(state.events, [Event::Notice("got".into())]);
    assert_eq!(state.value, Some(json!({"n": 7})));
    // A value JSON refuses fails the cell and leaves no value.
    let cell = sandbox.js.spawn("10n")?;
    assert_eq!(cell.state().status, Status::Failed);
    assert_eq!(cell.state().value, None);
    // The `next` loop returns the logs and the value with its result.
    let mut cell = sandbox
        .js
        .spawn("console.log(await tools.read({ path: 'a' })); 6 * 7")?;
    while let Some(state) = wait(cell.next())? {
        let id = state.pending.first().ok_or("no call")?.id();
        cell.resolve(id, "B")?;
    }
    assert_eq!(
        cell.result().ok_or("no result")??,
        zembed::Run {
            output: vec![],
            logs: vec![zembed::Log {
                level: zembed::LogLevel::Log,
                text: "B".into(),
            }],
            stored: zembed::Stored::new(),
            value: Some(json!(42)),
        }
    );
    Ok(())
}

#[test]
fn json_keeps_the_guests_key_order() -> Result<(), Box<dyn std::error::Error>> {
    // Unsorted keys catch a sorted map in a pending input, a resolve value and an answer.
    let sandbox = Sandbox::create(sandbox::Create::default())?;
    let source = "const v = await tools.lookup({z: 1, a: 2}); text(JSON.stringify(v))";
    let options = SpawnOptions::default().deterministic(1, 1_797_292_800_000.0);
    let mut cell = sandbox.js.spawn_with(source, options)?;
    let Some(Call::Tool { input, .. }) = cell.state().pending.first() else {
        return Err("expected the lookup call".into());
    };
    assert_eq!(serde_json::to_string(input)?, r#"{"z":1,"a":2}"#);
    let value: Value = serde_json::from_str(r#"{"b":1,"a":0.0000001}"#)?;
    let output = vec![Event::Output(Output::Text(r#"{"b":1,"a":1e-7}"#.into()))];
    assert_eq!(cell.resolve(1, value)?.events, output);
    let answers = serde_json::to_string(&cell.take_answers())?;
    let expected = r#"[{"call":{"type":"tool","id":1,"name":"lookup","input":{"z":1,"a":2}},"#;
    assert!(answers.starts_with(expected), "{answers}");
    assert!(answers.contains(r#""value":{"b":1,"a":1e-7}"#), "{answers}");
    Ok(())
}

#[test]
fn spawn_seeds_stored_values_and_keeps_write_order() -> Result<(), Box<dyn std::error::Error>> {
    // `z` before `y` catches a sorted map, and 100 bytes cross the 64-byte room.
    let sandbox = Sandbox::create(sandbox::Create::default())?;
    let mut stored = zembed::Stored::new();
    stored.insert("b".into(), json!(1));
    stored.insert("a".into(), json!(2));
    let source = "store('z', load('b')); store('y', load('a'))";
    let options = SpawnOptions {
        stored,
        storage_bytes: Some(64),
        ..Default::default()
    };
    let mut cell = sandbox.js.spawn_with(source, options)?;
    assert!(wait(cell.next())?.is_none());
    let run = cell.result().ok_or("expected a result")??;
    assert_eq!(serde_json::to_string(&run.stored)?, r#"{"z":1,"y":2}"#);
    let full = SpawnOptions {
        storage_bytes: Some(64),
        ..Default::default()
    };
    let mut cell = sandbox.js.spawn_with("store('k', 'x'.repeat(100))", full)?;
    assert!(wait(cell.next())?.is_none());
    assert!(matches!(cell.result(), Some(Err(RunError::Failed { .. }))));
    Ok(())
}
