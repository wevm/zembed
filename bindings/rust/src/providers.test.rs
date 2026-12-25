//! Drive the Web and Node providers of manual cells and fresh runs.
#[path = "support.test.rs"]
mod support;

use std::sync::Arc;
use support::{Block, wait};
use zembed::{Event, Output, Runtime, SpawnOptions, Status, json, runtime};

#[cfg(feature = "web")]
#[test]
fn synchronous_sources_follow_the_cell() -> Result<(), Box<dyn std::error::Error>> {
    use zembed::{Clock, Random};
    let runtime = Runtime::create(runtime::Create {
        clock: Some(Clock {
            wall: Arc::new(|| 1234.0),
            monotonic: Arc::new(|| 17.0),
        }),
        random: Some(Random {
            number: Some(Arc::new(|| 0.25)),
            bytes: Arc::new(|bytes| {
                bytes.fill(9);
                true
            }),
        }),
        tools: vec![runtime::JavaScriptOptions::default().into()],
        ..Default::default()
    })?;
    let source = "text([Date.now(), performance.now(),
        Math.random(), crypto.getRandomValues(new Uint8Array(1))[0]])";
    // The monotonic source reads 17 at start, which becomes the time origin.
    let expected = [Event::Output(Output::Text("[1234,0,0.25,9]".into()))];
    let mut cell = runtime
        .js
        .spawn(&format!("await tools.resume(); {source}"))?;
    let mut restored = runtime.js.restore(&cell.snapshot()?)?;
    assert_eq!(restored.state().events, []);
    let state = restored.resolve(1, json!(null))?;
    assert_eq!(state.status, Status::Ok, "{state:?}");
    assert_eq!(state.events, expected);
    let fresh = wait(runtime.js.exec(source))?;
    assert_eq!(fresh.output, [Output::Text("[1234,0,0.25,9]".into())]);
    let recycled = runtime
        .js
        .spawn_reusing(source, SpawnOptions::default(), Some(cell))?;
    assert_eq!(recycled.state().events, expected);
    Ok(())
}

#[cfg(feature = "node")]
#[test]
fn workspace_roots_and_environment_only_narrow() -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::create(runtime::Create {
        env: [("KEEP".into(), "yes".into()), ("DROP".into(), "no".into())].into(),
        tools: vec![runtime::JavaScriptOptions::default().into()],
        ..Default::default()
    })?;
    runtime
        .fs
        .write_file(b"item", b"ok", runtime::files::Mode::Create)
        .block()?;
    // A scope that reads one file sees no sibling and writes nothing.
    let reader = runtime.scope(runtime::Scope {
        permissions: Some(runtime::files::Permissions {
            read: Some(vec!["/work/item".into()]),
            write: Some(vec![]),
            ..Default::default()
        }),
        ..Default::default()
    })?;
    let run = wait(reader.js.exec(
        "const fs=require('node:fs');
            text([process.env.KEEP, process.env.DROP, process.env.MISSING,
                  fs.readFileSync('/work/item','utf8'), fs.existsSync('/worker')]);
            try { fs.writeFileSync('/work/item','bad') } catch { text('denied') }",
    ))?;
    assert_eq!(
        run.output,
        [
            Output::Text(r#"["yes","no",null,"ok",false]"#.into()),
            Output::Text("denied".into())
        ]
    );
    assert_eq!(runtime.fs.read_file(b"item", None).block()?, b"ok");
    // A scope keeps only the named variables and cannot add one the owner lacks.
    let env = |names: &[&str]| runtime::Scope {
        permissions: Some(runtime::files::Permissions {
            env: Some(names.iter().map(|&name| name.into()).collect()),
            ..Default::default()
        }),
        ..Default::default()
    };
    let narrow = runtime.scope(env(&["KEEP"]))?;
    assert_eq!(narrow.capabilities().env, ["KEEP"]);
    let read = "text([process.env.KEEP ?? null, process.env.DROP ?? null])";
    let scoped = wait(narrow.js.exec(read))?;
    assert_eq!(scoped.output, [Output::Text(r#"["yes",null]"#.into())]);
    assert_eq!(
        narrow.scope(env(&["DROP"])).err(),
        Some(runtime::HostError::Denied)
    );
    assert_eq!(
        runtime.scope(env(&["MISSING"])).err(),
        Some(runtime::HostError::Denied)
    );
    Ok(())
}

#[test]
fn host_requests_outside_the_protocol_are_denied() -> Result<(), Box<dyn std::error::Error>> {
    // The bridge throws this message for every request the host declines.
    let owner = Runtime::create_lite(runtime::Create {
        tools: vec![runtime::javascript()],
        ..Default::default()
    })?;
    let run = wait(owner.js.exec(
        "const probe = (op, input) => {
          try { __zembedHost(op, input); return 'answered' } catch (e) { return e.message }
        }
        const bytes = crypto.getRandomValues(new Uint8Array(32))
        text([bytes.some((b) => b !== 0), probe('bytes', 'x'), probe('bytes', 1e9),
          probe('bytes', 1e10),
          probe('nope', null), probe('info', 1), probe(1, null),
          probe('fs', { op: 'read', path: '/work' }), probe('exchange', 'read')])",
    ))?;
    let denied = "Host operation denied";
    let expected = json!([
        true, denied, denied, denied, denied, denied, denied, denied, denied
    ]);
    assert_eq!(run.output, [Output::Text(expected.to_string())]);
    Ok(())
}

#[test]
fn a_failing_random_source_denies_crypto() -> Result<(), Box<dyn std::error::Error>> {
    let owner = Runtime::create(runtime::Create {
        random: Some(zembed::Random {
            number: None,
            bytes: Arc::new(|_| false),
        }),
        ..Default::default()
    })?;
    let run = wait(owner.js.exec(
        "text(Math.random())
        try { crypto.getRandomValues(new Uint8Array(4)); text('filled') }
        catch (e) { text(e.message) }",
    ))?;
    assert_eq!(
        run.output,
        [
            Output::Text("0".into()),
            Output::Text("Host operation denied".into())
        ]
    );
    Ok(())
}

#[test]
fn random_numbers_draw_from_bytes() -> Result<(), Box<dyn std::error::Error>> {
    // Bytes 1..=8 split as little-endian 0x04030201 >> 5 and 0x08070605 >> 6, over 2^53.
    let owner = Runtime::create(runtime::Create {
        random: Some(zembed::Random {
            number: None,
            bytes: Arc::new(|bytes| {
                for (i, byte) in bytes.iter_mut().enumerate() {
                    *byte = u8::try_from(i % 255).unwrap_or(0) + 1;
                }
                true
            }),
        }),
        ..Default::default()
    })?;
    let run = wait(owner.js.exec("text(Math.random())"))?;
    assert_eq!(run.output, [Output::Text("0.015670895810106167".into())]);
    Ok(())
}
