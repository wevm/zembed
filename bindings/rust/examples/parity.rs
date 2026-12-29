//! Exchange checkpoints with the other SDKs through tests/sdk/parity.ts.
use std::{
    future::Future,
    io::{self, Read, Write},
    pin::pin,
    task::{Context, Poll, Waker},
};
use zembed::{
    Call, Error, Event, ExecOptions, Incompatibility, Output, RunError, Runtime, SpawnOptions,
    State, Status, TurnLimits, TurnOptions, json, runtime,
};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut out = io::stdout().lock();
    let mut args = std::env::args().skip(1);
    let source = args.next();
    if source.as_deref() == Some("--lib") {
        return library(args, &mut out);
    }
    if source.as_deref() == Some("--image-build") {
        return build_image(args, &mut out);
    }
    if source.as_deref() == Some("--image-run") {
        return run_image(&args.next().ok_or("missing source")?, &mut out);
    }
    if source.as_deref() == Some("--declarations") {
        return declarations(&mut out);
    }
    if source.as_deref() == Some("--locales") {
        return locales(&mut out);
    }
    if source.as_deref() == Some("--rules") {
        return rules(&mut out);
    }
    if source.as_deref() == Some("--limits") {
        return cell_limits(&mut out);
    }
    if source.as_deref() == Some("--times") {
        return file_times(&mut out);
    }
    if source.as_deref() == Some("--errors") {
        return error_names(&mut out);
    }
    if source.as_deref() == Some("--reentrant") {
        return reentrant(&mut out);
    }
    if source.as_deref() == Some("--cancel") {
        return cancelled_run(&mut out);
    }
    if source.as_deref() == Some("--abandoned-turn") {
        return abandoned_turn(&mut out);
    }
    if source.as_deref() == Some("--python") {
        // Python reads and writes the seeded file with `x` on stdin.
        let runtime = Runtime::create(
            runtime::Create::default()
                .tools(vec![runtime::fs(), runtime::python()])
                .files(vec![("/work/data.txt".into(), b"3\n4\n".to_vec())]),
        )?;
        let result = block(runtime.py.exec(
            &args.next().ok_or("missing source")?,
            &runtime::PythonOptions::default().stdin("x"),
        ))?;
        let line = format!("{}|{}|{}", result.exit_code, result.stdout, result.stderr);
        out.write_all(line.as_bytes())?;
        return Ok(());
    }
    if source.as_deref() == Some("--shared") {
        let language = args.next().ok_or("missing language")?;
        return shared(&language, &args.next().ok_or("missing source")?, &mut out);
    }
    if source.as_deref() == Some("--host-commands") {
        return host_commands(&args.next().ok_or("missing source")?, &mut out);
    }
    if source.as_deref() == Some("--inspect") {
        return inspect(&args.next().ok_or("missing source")?, &mut out);
    }
    if source.as_deref() == Some("--async-backend") {
        return async_backend(&mut out);
    }
    if source.as_deref() == Some("--stored-scripts") {
        return stored_scripts(&mut out);
    }
    if source.as_deref() == Some("--lazy-script") {
        return lazy_script(&mut out);
    }
    if source.as_deref() == Some("--blocked-sync") {
        return blocked_sync(&mut out);
    }
    if source.as_deref() == Some("--operation-ids") {
        return operation_ids(&mut out);
    }
    if source.as_deref() == Some("--shell-bounds") {
        return shell_bounds(&mut out);
    }
    if source.as_deref() == Some("--nested-budget") {
        return nested_budget(&mut out);
    }
    if source.as_deref() == Some("--live") {
        return live(&mut out);
    }
    if source.as_deref() == Some("--handoff") {
        return handoff(&mut out);
    }
    if source.as_deref() == Some("--mount-metadata") {
        return mount_metadata(&mut out);
    }
    if source.as_deref() == Some("--github") {
        return github(&mut out);
    }
    let runtime = Runtime::new()?;
    let slice = args.next();
    if source.as_deref() == Some("--drain") {
        let mut cell = runtime.js.spawn(&slice.ok_or("missing source")?)?;
        let order = args.next().ok_or("missing order")?;
        let mut ids = order.split(',');
        let first = ids.next().ok_or("missing id")?.parse::<u32>()?;
        let retained = cell.resolve(first, first)?.clone();
        assert_eq!(cell.reject(first, "duplicate"), Err(Error::UnknownCall));
        for id in ids {
            let id = id.parse::<u32>()?;
            cell.resolve(id, id)?;
        }
        describe(&retained, &mut out)?;
        describe(cell.state(), &mut out)?;
        return Ok(());
    }
    if source.as_deref() == Some("--sources") {
        return sources(&slice.ok_or("missing source")?, &mut out);
    }
    if source.as_deref() == Some("--fresh") {
        // A fresh run takes context and bytes and reports its messages through the hook. Its
        // timers fire on an alarm thread, so the run waits for wakes instead of polling.
        let mut line = String::new();
        let run = block(
            runtime.js.exec_with(
                &slice.ok_or("missing source")?,
                runtime::Exec::default()
                    .context(json!({"n": 21}))
                    .bytes("input", [1, 2, 3])
                    .on_event(|event| {
                        if let Event::Message { name, data } = event {
                            let _ = std::fmt::Write::write_fmt(
                                &mut line,
                                format_args!("message:{name}:{data}|"),
                            );
                        }
                    }),
            ),
        )?;
        for item in &run.output {
            let Output::Text(text) = item else {
                return Err("expected text".into());
            };
            line.push_str("text:");
            line.push_str(text);
        }
        write!(out, "{line}")?;
        return Ok(());
    }
    if source.as_deref() == Some("--nested") {
        let run = block(runtime.js.exec(&slice.ok_or("missing source")?))?;
        let Some(Output::Text(text)) = run.output.first() else {
            return Err("expected a successful text result".into());
        };
        write!(out, "{text}")?;
        return Ok(());
    }
    let mut input = Vec::new();
    io::stdin().take(8 << 20).read_to_end(&mut input)?;
    if source.as_deref() == Some("--incompatible") {
        return incompatible(&slice.ok_or("missing language")?, &input, &mut out);
    }
    if source.as_deref() == Some("--manual") {
        return manual(
            &slice.ok_or("missing language")?,
            &args.next().ok_or("missing source")?,
            &input,
            &mut out,
        );
    }
    if source.as_deref() == Some("--loop") {
        return looped(&runtime, &slice.ok_or("missing source")?, &input, &mut out);
    }
    if source.as_deref() == Some("--replay") {
        return replayed(&runtime, &slice.ok_or("missing source")?, &input, &mut out);
    }
    if let Some(next) = args.next() {
        if source.as_deref() == Some("--admission") {
            return admission(&runtime, &slice.ok_or("missing source")?, &next);
        }
        let mut session = if input.is_empty() {
            runtime.js.new_session()?
        } else {
            runtime.js.session().restore(&input)?
        };
        let turn = session.spawn_with(
            if input.is_empty() {
                source.as_deref().ok_or("missing source")?
            } else {
                &next
            },
            TurnOptions {
                typescript: Some(input.is_empty()),
                limits: TurnLimits {
                    slice: slice.ok_or("missing slice")?.parse()?,
                    max_checks: 0,
                },
            },
        )?;
        describe(turn.state(), &mut out)?;
        drop(turn);
        writeln!(out)?;
        if input.is_empty() {
            out.write_all(&session.snapshot()?)?;
        }
        return Ok(());
    }
    if input.is_empty() {
        let mut options = SpawnOptions::default().slice(slice.ok_or("missing slice")?.parse()?);
        if let Ok(context) = std::env::var("ZEMBED_CONTEXT") {
            options = options.context(serde_json::from_str(&context)?);
        }
        // `seed:startedAt` makes the cell deterministic.
        if let Ok(seeded) = std::env::var("ZEMBED_DETERMINISTIC") {
            let (seed, started_at) = seeded.split_once(':').ok_or("bad seed")?;
            options = options.deterministic(seed.parse()?, started_at.parse()?);
        }
        // Comma-separated `name:hex` pairs become the cell's byte handles.
        for pair in std::env::var("ZEMBED_BYTES")
            .unwrap_or_default()
            .split_terminator(',')
        {
            let (name, hex) = pair.split_once(':').ok_or("bad handle")?;
            let data = (0..hex.len())
                .step_by(2)
                .map(|i| u8::from_str_radix(hex.get(i..i + 2).unwrap_or("x"), 16))
                .collect::<Result<Vec<u8>, _>>()?;
            options = options.bytes(name, data);
        }
        let mut cell = runtime
            .js
            .spawn_with(source.as_deref().ok_or("missing source")?, options)?;
        describe(cell.state(), &mut out)?;
        writeln!(out)?;
        out.write_all(&cell.snapshot()?)?;
        return Ok(());
    }
    let mut cell = runtime.js.restore(&input)?;
    // A deterministic scenario settles each call at this time.
    let now: Option<f64> = std::env::var("ZEMBED_NOW")
        .ok()
        .map(|n| n.parse())
        .transpose()?;
    describe(cell.state(), &mut out)?;
    for _ in 0..1024 {
        let state = match cell.state().status {
            Status::Paused => cell.proceed()?,
            Status::Waiting => match cell.state().pending.last().ok_or("no call")?.id() {
                2 => cell.reject(2, "denied")?,
                id => match now {
                    Some(time) => cell.resolve_at(id, json!(42), time)?,
                    None => cell.resolve(id, json!(42))?,
                },
            },
            _ => {
                writeln!(out)?;
                return Ok(());
            }
        };
        if state.status != Status::Paused {
            describe(state, &mut out)?;
        }
    }
    Err("too many steps".into())
}

// Report whether the linked image holds every named library, then run one check of it.
fn library(
    names: impl Iterator<Item = String>,
    out: &mut impl Write,
) -> Result<(), Box<dyn std::error::Error>> {
    use runtime::Library;
    let lib = names
        .map(|name| match name.as_str() {
            "esnext" => Ok(Library::Esnext),
            "esnext.intl" => Ok(Library::EsnextIntl),
            "esnext.temporal" => Ok(Library::EsnextTemporal),
            "node" => Ok(Library::Node),
            "web" => Ok(Library::Web),
            _ => Err("unknown library"),
        })
        .collect::<Result<Vec<_>, _>>()?;
    let machine = match Runtime::with_tool(runtime::JavaScriptOptions {
        lib,
        ..Default::default()
    }) {
        Err(runtime::HostError::Unsupported) => return Ok(write!(out, "unsupported")?),
        other => other?,
    };
    let run = block(machine.js.exec("text(typeof Intl)"))?;
    let Some(Output::Text(text)) = run.output.first() else {
        return Err("expected a successful text result".into());
    };
    Ok(write!(out, "{text}")?)
}

// Write the image of the setup scripts, or the build error and its message.
fn build_image(
    scripts: impl Iterator<Item = String>,
    out: &mut impl Write,
) -> Result<(), Box<dyn std::error::Error>> {
    let built = zembed::image::build(&zembed::image::BuildOptions {
        scripts: scripts.collect(),
        ..Default::default()
    });
    match built {
        Ok(image) => Ok(out.write_all(&image)?),
        Err(runtime::HostError::ImageSetup(text)) => Ok(write!(out, "{text}")?),
        Err(error) => Err(error.into()),
    }
}

// Run one fresh source on the image from stdin, or report that create refused the image.
fn run_image(source: &str, out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    let mut image = Vec::new();
    io::stdin().read_to_end(&mut image)?;
    let machine = match Runtime::with_tool(runtime::JavaScriptOptions {
        image: Some(image.into()),
        ..Default::default()
    }) {
        Err(runtime::HostError::InvalidImage) => return Ok(write!(out, "invalid")?),
        other => other?,
    };
    let run = block(machine.js.exec(source))?;
    let Some(Output::Text(text)) = run.output.first() else {
        return Err("expected a successful text result".into());
    };
    Ok(write!(out, "{text}")?)
}

// Create a runtime with the locale files ZEMBED_LOCALES names as `tag=path` pairs, or with the
// built-in locales when it reads `builtin`. Without input, snapshot a cell waiting on a call and
// print `ok`, a line feed and the snapshot. With input, restore it and print `ok` or
// `stale-snapshot:` and the refusal. A refused file prints `invalid-locale`.
fn locales(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    let pairs = std::env::var("ZEMBED_LOCALES").unwrap_or_default();
    let locales = if pairs == "builtin" {
        runtime::Locales::builtin()
    } else {
        let mut files = std::collections::BTreeMap::new();
        for pair in pairs.split(',').filter(|pair| !pair.is_empty()) {
            let (tag, path) = pair.split_once('=').ok_or("expected tag=path")?;
            files.insert(tag.to_owned(), std::fs::read(path)?.into());
        }
        files.into()
    };
    let mut input = Vec::new();
    io::stdin().read_to_end(&mut input)?;
    let machine = match Runtime::with_tool(runtime::JavaScriptOptions {
        locales,
        ..Default::default()
    }) {
        Err(runtime::HostError::InvalidLocale) => return Ok(write!(out, "invalid-locale")?),
        other => other?,
    };
    if input.is_empty() {
        let mut cell = machine.js.spawn("text(await tools.a(1))")?;
        out.write_all(b"ok\n")?;
        return Ok(out.write_all(&cell.snapshot()?)?);
    }
    match machine.js.restore(&input) {
        Ok(_) => Ok(write!(out, "ok")?),
        Err(error @ Error::StaleSnapshot(_)) => Ok(write!(out, "stale-snapshot:{error}")?),
        Err(error) => Err(error.into()),
    }
}

// A fresh run, a manual cell and a session turn read the same fixed sources.
fn sources(source: &str, out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::create(runtime::Create {
        clock: Some(zembed::Clock {
            wall: std::sync::Arc::new(|| 1234.0),
            monotonic: std::sync::Arc::new(|| 17.0),
        }),
        random: Some(zembed::Random {
            number: Some(std::sync::Arc::new(|| 0.25)),
            bytes: std::sync::Arc::new(|bytes| {
                bytes.fill(9);
                true
            }),
        }),
        tools: vec![runtime::JavaScriptOptions::default().into()],
        ..runtime::Create::default()
    })?;
    let text = |output: &[Output]| match output.first() {
        Some(Output::Text(text)) => Ok(text.clone()),
        _ => Err("expected text"),
    };
    let fresh = block(runtime.js.exec(source))?;
    let cell = runtime.js.spawn(source)?;
    let Some(Event::Output(manual)) = cell.state().events.first() else {
        return Err("expected manual output".into());
    };
    let mut session = runtime.js.new_session()?;
    let turn = block(session.exec(source))?;
    write!(
        out,
        "{}|{}|{}",
        text(&fresh.output)?,
        text(std::slice::from_ref(manual))?,
        text(&turn.output)?
    )?;
    Ok(())
}

// Exchange one unresolved script call with another SDK.
// Restore another release's checkpoint and print the reason the SDK names for its refusal.
fn incompatible(
    language: &str,
    saved: &[u8],
    out: &mut impl Write,
) -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::create(
        runtime::Create::default().tools(vec![runtime::javascript(), runtime::sh()]),
    )?;
    let restored = if language == "sh" {
        runtime.sh.restore_checkpoint(saved, &[])
    } else {
        runtime.js.restore_checkpoint(saved, &[])
    };
    let reason = match restored {
        Ok(_) => "resumed".to_owned(),
        Err(Error::Incompatible(Incompatibility::Format)) => "format".to_owned(),
        Err(Error::Incompatible(Incompatibility::SpecVersion)) => "spec-version".to_owned(),
        Err(Error::Incompatible(Incompatibility::Fingerprint)) => "fingerprint".to_owned(),
        Err(other) => format!("{other:?}"),
    };
    write!(out, "{reason}")?;
    Ok(())
}

fn manual(
    language: &str,
    source: &str,
    saved: &[u8],
    out: &mut impl Write,
) -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::create(runtime::Create::default().tools(vec![
        runtime::javascript(),
        runtime::fs(),
        runtime::sh(),
        runtime::python(),
    ]))?;
    let mut cell = match (language, saved.is_empty()) {
        ("js", true) => runtime.js.spawn(source)?,
        ("sh", true) => runtime.sh.spawn(source)?,
        ("py", true) => runtime.py.spawn(source)?,
        ("js", false) => runtime.js.restore_checkpoint(saved, &[])?,
        ("sh", false) => runtime.sh.restore_checkpoint(saved, &[])?,
        ("py", false) => runtime.py.restore_checkpoint(saved, &[])?,
        _ => return Err("unknown language".into()),
    };
    let wait = block(cell.next())?.ok_or("missing wait")?;
    let [Call::Tool { id, tool, .. }] = wait.pending.as_slice() else {
        return Err("expected one tool".into());
    };
    if saved.is_empty() {
        writeln!(out, "{tool}")?;
        out.write_all(&cell.checkpoint()?)?;
        return Ok(());
    }
    assert_eq!(wait.events, [] as [Event; 0]);
    let id = *id;
    let command = tool.ends_with(".command");
    assert_eq!(cell.reject(id + 1, "late"), Err(Error::UnknownCall));
    let answer = if command {
        json!({"status":1,"stderr":"late\n"})
    } else {
        json!("7")
    };
    cell.resolve(id, answer)?;
    assert!(block(cell.next())?.is_none());
    let value = cell.result().ok_or("no result")??.value.ok_or("no value")?;
    write!(out, "{value}")?;
    Ok(())
}

// Start a cell with `next` and checkpoint it, or restore one and answer each pass with 42.
fn looped(
    runtime: &Runtime,
    source: &str,
    input: &[u8],
    out: &mut impl Write,
) -> Result<(), Box<dyn std::error::Error>> {
    let mut cell = if input.is_empty() {
        runtime.js.spawn(source)?
    } else {
        runtime.js.restore_checkpoint(
            input,
            &[
                zembed::Reply::Reject {
                    id: 3,
                    message: "late".into(),
                    now: None,
                },
                zembed::Reply::Resolve {
                    id: 2,
                    value: json!(42),
                    now: None,
                },
            ],
        )?
    };
    while let Some(state) = block(cell.next())? {
        describe(state, out)?;
        let id = state.pending.first().ok_or("no call")?.id();
        if input.is_empty() {
            writeln!(out)?;
            out.write_all(&cell.checkpoint()?)?;
            return Ok(());
        }
        cell.resolve(id, json!(42))?;
    }
    let run = cell.result().ok_or("no result")??;
    write!(out, "result:")?;
    for item in &run.output {
        let Output::Text(text) = item else {
            return Err("expected text".into());
        };
        write!(out, "text:{text}|")?;
    }
    writeln!(out)?;
    Ok(())
}

// Replay the TypeScript answers in stdin, settle each remaining call with 42, then print the
// answers the replayed cell recorded in their JSON form.
fn replayed(
    runtime: &Runtime,
    source: &str,
    input: &[u8],
    out: &mut impl Write,
) -> Result<(), Box<dyn std::error::Error>> {
    let seeded = std::env::var("ZEMBED_DETERMINISTIC")?;
    let (seed, started) = seeded.split_once(':').ok_or("bad seed")?;
    let options = SpawnOptions::default()
        .deterministic(seed.parse()?, started.parse()?)
        .answers(serde_json::from_slice(input)?)
        .id("replay-1");
    let mut cell = runtime.js.spawn_with(source, options)?;
    describe(cell.state(), out)?;
    for _ in 0..64 {
        let Some(id) = cell.state().pending.last().map(Call::id) else {
            break;
        };
        cell.resolve(id, json!(42))?;
        describe(cell.state(), out)?;
    }
    writeln!(out)?;
    writeln!(out, "{}", serde_json::to_string(&cell.take_answers())?)?;
    Ok(())
}

// Wait for wakes, so a timer's alarm thread can finish a pass or a fresh run.
fn block<F: Future>(future: F) -> F::Output {
    struct Parker(std::thread::Thread);
    impl std::task::Wake for Parker {
        fn wake(self: std::sync::Arc<Self>) {
            self.0.unpark();
        }
    }
    let mut run = pin!(future);
    let waker = Waker::from(std::sync::Arc::new(Parker(std::thread::current())));
    loop {
        if let Poll::Ready(output) = run.as_mut().poll(&mut Context::from_waker(&waker)) {
            return output;
        }
        std::thread::park_timeout(std::time::Duration::from_millis(100));
    }
}

fn admission(
    runtime: &Runtime,
    source: &str,
    script: &str,
) -> Result<(), Box<dyn std::error::Error>> {
    let mut session = runtime.js.new_session()?;
    let denied = block(session.exec_with(
        source,
        ExecOptions {
            tools: Some(vec![]),
            ..ExecOptions::default()
        },
    ));
    assert_eq!(
        denied,
        Err(RunError::Host(runtime::HostError::Driver(Error::Denied)))
    );
    let allowed = block(session.exec_with(
        source,
        ExecOptions {
            tools: Some(vec!["js".into()]),
            ..ExecOptions::default()
        },
    ))?;
    assert_eq!(allowed.output, [Output::Text("42".into())]);
    // A failed turn still reports the writes the session keeps.
    let failed = block(session.exec("store('checkpoint', 42); throw new Error('oops')"));
    let Err(failed @ RunError::Failed { .. }) = failed else {
        return Err(format!("expected a failed turn: {failed:?}").into());
    };
    assert_eq!(
        failed.stored(),
        &[("checkpoint".into(), zembed::json!(42))]
            .into_iter()
            .collect::<zembed::Stored>()
    );
    let after = block(session.exec("text(load('checkpoint'))"))?;
    assert_eq!(after.output, [Output::Text("42".into())]);

    let result = block(runtime.js.exec(script));
    assert_eq!(
        result,
        Err(RunError::Limited {
            limit: runtime::Limit::Operations,
            output: vec![Output::Text("before".into())],
            logs: vec![],
            stored: Box::default(),
        })
    );
    let probe = block(
        runtime
            .fs
            .write_file(b"partial", b"ok", runtime::files::Mode::Create),
    )?;
    assert!(matches!(probe, runtime::files::Commit::Committed { .. }));
    Ok(())
}

fn describe(state: &State, out: &mut impl Write) -> io::Result<()> {
    write!(out, "{}[", format!("{:?}", state.status).to_lowercase())?;
    for call in &state.pending {
        write!(out, "{},", call.id())?;
    }
    write!(out, "]")?;
    for event in &state.events {
        match event {
            Event::Call(Call::Tool {
                id, tool, input, ..
            }) => write!(out, "{tool}:{id}:{input}|"),
            Event::Call(Call::Timer { id, delay_ms }) => write!(out, "setTimeout:{id}:{delay_ms}|"),
            Event::Output(Output::Text(text)) => write!(out, "text:{text}|"),
            Event::Output(Output::Audio { data_url }) => write!(out, "audio:{data_url}|"),
            Event::Store { key, value } => write!(out, "{key}={value}|"),
            Event::Cleared(id) => write!(out, "clear:{id}|"),
            Event::Message { name, data } => write!(out, "message:{name}:{data}|"),
            Event::Log(line) => write!(out, "log:{}:{}|", line.level.name(), line.text),
            Event::Notice(text) => write!(out, "notice:{text}|"),
            Event::Yield => write!(out, "yield|"),
            Event::Output(Output::Image { .. }) => Err(io::Error::other("unexpected image")),
            Event::Call(Call::Clock) => Err(io::Error::other("unexpected clock run")),
        }?;
    }
    if let Some(value) = &state.value {
        write!(out, "value:{value}|")?;
    }
    Ok(())
}

// The shared declaration case of tests/sdk/parity.ts: two custom tools and a network grant.
fn declarations(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::create_lite(runtime::Create {
        permissions: Some(runtime::files::Permissions {
            net: Some(vec!["api.example.org".into()]),
            ..runtime::files::Permissions::default()
        }),
        tools: vec![
                runtime::network(|_| async { Err("Unreachable".into()) }),
                runtime::tool("market")
                    .action("quote", |_, _: zembed::Value| async { Ok(json!(null)) })
                    .description("Returns the price of `units` units.\nRounds to cents.")
                    .schema(
                        r#"{"type":"object","properties":{
  "units":{"type":"integer","description":"How many"},
  "side":{"enum":["buy","sell"]}
},"required":["units"]}"#,
                    )
                    .action("ping", |_, _: zembed::Value| async { Ok(json!(null)) }),
                runtime::tool("music")
                    .sync_action("track", |_: zembed::Value| Ok(json!(null)))
                    .description("Plays */ now")
                    .schema(r##"{"$ref":"#/$defs/Label","enum":["A"],"$defs":{"Label":{"type":"string"}}}"##),
                runtime::search(),
        ],
        ..runtime::Create::default()
    })?;
    write!(out, "{}", runtime.declarations()?)?;
    Ok(())
}

// One tool and one site that JavaScript, Python and the shell reach. Prints a cell's first text,
// or a script's `code|stdout|stderr`.
fn shared(
    language: &str,
    source: &str,
    out: &mut impl Write,
) -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::create(runtime::Create {
        permissions: Some(runtime::files::Permissions {
            net: Some(vec!["api.example.org".into()]),
            ..runtime::files::Permissions::default()
        }),
        tools: vec![
            runtime::javascript(),
            runtime::fs(),
            runtime::sh(),
            runtime::python(),
            runtime::network(|request| async move {
                let moved = request.url.ends_with("/hop");
                Ok(zembed::net::Response {
                    status: if moved { 307 } else { 200 },
                    location: moved.then(|| "/price".into()),
                    body: if moved { Vec::new() } else { b"21".to_vec() },
                })
            }),
            runtime::tool("market").action("echo", |_, input: zembed::Value| async move {
                if input == "no" {
                    return Err("Refused".into());
                }
                Ok(input)
            }),
        ],
        ..runtime::Create::default()
    })?;
    if language == "js" {
        let run = block(runtime.js.exec(source))?;
        let Some(Output::Text(text)) = run.output.first() else {
            return Err("missing text".into());
        };
        write!(out, "{text}")?;
        return Ok(());
    }
    let (code, stdout, stderr) = if language == "sh" {
        let run = block(runtime.sh.exec(source))?;
        (run.exit_code, run.stdout, run.stderr)
    } else {
        let run = block(runtime.py.exec(source, &runtime::PythonOptions::default()))?;
        (run.exit_code, run.stdout, run.stderr)
    };
    write!(out, "{code}|{stdout}|{stderr}")?;
    Ok(())
}

// Leaves `grep` to the host, answers it once and prints `argv stdin|stdout`.
fn host_commands(source: &str, out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::create(runtime::Create::default().tools(vec![runtime::sh()]))?;
    let mut cell = runtime.sh.spawn_with(
        source,
        runtime::ScriptOptions {
            host_commands: vec!["grep".into()],
            ..runtime::ScriptOptions::default()
        },
    )?;
    let wait = block(cell.next())?.ok_or("missing wait")?;
    let [Call::Tool { id, input, .. }] = wait.pending.as_slice() else {
        return Err("expected one tool".into());
    };
    write!(
        out,
        "{} {}|",
        input.get("argv").ok_or("missing argv")?,
        input
            .get("stdin")
            .and_then(|text| text.as_str())
            .ok_or("missing stdin")?
    )?;
    let id = *id;
    cell.resolve(id, json!({ "status": 0, "stdout": "p\nq\n" }))?;
    assert!(block(cell.next())?.is_none());
    let value = cell
        .result()
        .ok_or("missing result")??
        .value
        .ok_or("missing value")?;
    write!(
        out,
        "{}",
        value
            .get("stdout")
            .and_then(|text| text.as_str())
            .ok_or("missing stdout")?
    )?;
    Ok(())
}

// The shared inspection case of tests/sdk/parity.ts: a file, a tool and a network grant.
fn inspect(source: &str, out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::create(
        runtime::Create {
            permissions: Some(runtime::files::Permissions {
                net: Some(vec!["api.example.org".into()]),
                ..runtime::files::Permissions::default()
            }),
            tools: vec![
                runtime::fs(),
                runtime::sh(),
                runtime::python(),
                runtime::network(|_| async { Err("Unreachable".into()) }),
                runtime::tool("market")
                    .action("quote", |_, _: zembed::Value| async { Ok(json!(null)) }),
            ],
            ..runtime::Create::default()
        }
        .files(vec![("/work/a.txt".into(), b"beta\n".to_vec())]),
    )?;
    // Spawn's verdicts, exec's, then spawn's with two commands left to the host.
    let spawned = summary(runtime.sh.inspect(source)?);
    let exec = runtime::Inspect {
        exec: true,
        ..runtime::Inspect::default()
    };
    let executed = summary(runtime.sh.inspect_with(source, exec)?);
    let left = runtime::Inspect {
        host_commands: vec!["grep".into(), "python3".into()],
        ..runtime::Inspect::default()
    };
    let listed = summary(runtime.sh.inspect_with(source, left)?);
    write!(out, "{spawned}\n{executed}\n{listed}")?;
    Ok(())
}

fn summary(report: runtime::Inspection) -> String {
    let mut parts = vec![format!("{} {}", report.complete, report.runnable)];
    for c in report.commands {
        let reason = c
            .reason
            .map_or("-".into(), |r| format!("{r:?}").to_lowercase());
        let options = c.options.map_or("-".into(), |o| o.to_string());
        let paths: Vec<String> = c
            .paths
            .iter()
            .map(|p| {
                let allowed = p.allowed.map_or("null".into(), |a| a.to_string());
                format!("{}:{}={allowed}", p.access, p.path)
            })
            .collect();
        let urls: Vec<String> = c
            .urls
            .iter()
            .map(|u| format!("{}={}", u.url, u.allowed))
            .collect();
        let kind = format!("{:?}", c.kind).to_lowercase();
        let name = c.name.as_deref().unwrap_or("-");
        parts.push(format!(
            "{} {name} {kind} {reason} {options} [{}] [{}]",
            c.line,
            paths.join(","),
            urls.join(",")
        ));
    }
    parts.join(";")
}

// The core-owned rules case of tests/sdk/parity.ts: a handler's own "Limit" message, a result
// that every read repeats, the store's default id, a tool that mixes sync and async actions,
// and the libraries the image links.
/// Files that answer every request on a later poll and log each request, as parity.ts's do.
#[derive(Default)]
struct Later {
    files: std::sync::Mutex<std::collections::BTreeMap<String, Vec<u8>>>,
    calls: std::sync::Mutex<Vec<String>>,
    /// Keeps writes in the runtime's private tree, as a backend without write methods does.
    read_only: bool,
    /// The revision a checkpoint binds, if any.
    version: Option<String>,
}

impl runtime::files::backend::Backend for Later {
    fn read_only(&self) -> bool {
        self.read_only
    }

    fn version(&self) -> Option<String> {
        self.version.clone()
    }

    fn call(&self, request: &runtime::files::backend::Request) -> runtime::files::backend::Answer {
        use runtime::files::backend::{Answer, Entry, Failure, Kind, Reply, Request, Stat};
        // A known revision answers at once, which a checkpoint's binding needs.
        if let (Request::Version, Some(version)) = (request, &self.version) {
            return Answer::Now(Ok(Reply::Version(Some(version.clone()))));
        }
        let mut files = self
            .files
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let (call, result) = match request {
            Request::Read(path) => (
                format!("read {path}"),
                files
                    .get(path)
                    .cloned()
                    .map(Reply::Data)
                    .ok_or(Failure::NotFound),
            ),
            Request::Write(path, data) => {
                files.insert(path.clone(), data.clone());
                (format!("write {path}"), Ok(Reply::Done))
            }
            Request::List(path) => (
                format!("list {path}"),
                Ok(Reply::Entries(
                    files
                        .keys()
                        .map(|name| Entry {
                            name: name.trim_start_matches('/').into(),
                            kind: Kind::File,
                        })
                        .collect(),
                )),
            ),
            Request::Stat(path) => (
                format!("stat {path}"),
                match path.as_str() {
                    "/" => Ok(Reply::Stat(Stat {
                        kind: Kind::Directory,
                        size: 0,
                        ..Stat::default()
                    })),
                    "/locked" => Err(Failure::Busy),
                    _ => files
                        .get(path)
                        .map(|data| {
                            Reply::Stat(Stat {
                                kind: Kind::File,
                                size: data.len() as u64,
                                ..Stat::default()
                            })
                        })
                        .ok_or(Failure::NotFound),
                },
            ),
            Request::Mkdir(path) => (format!("mkdir {path}"), Err(Failure::NotFound)),
            Request::Remove(path) => (format!("remove {path}"), Err(Failure::NotFound)),
            Request::Rename(path, _) => (format!("rename {path}"), Err(Failure::NotFound)),
            Request::Version => ("version".into(), Ok(Reply::Version(self.version.clone()))),
            Request::Fetch(url, _) => (format!("fetch {url}"), Err(Failure::Storage)),
        };
        drop(files);
        self.calls
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(call);
        // The answer lands on the next poll, as a network reply would.
        let mut polled = false;
        Answer::Later(Box::pin(std::future::poll_fn(move |cx| {
            if polled {
                return Poll::Ready(result.clone());
            }
            polled = true;
            cx.waker().wake_by_ref();
            Poll::Pending
        })))
    }
}

// A GitHub repository at an async create, against replies written by hand from GitHub's REST
// and raw APIs. Every answer lands later, as an async HTTP client's would.
fn github(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    use runtime::files::backend::{Answer, Reply, Repository};
    use std::sync::{Arc, Mutex, PoisonError};
    let commit = "0123456789abcdef0123456789abcdef01234567";
    let api = "https://api.github.com/repos/wevm/demo";
    let raw = format!("https://raw.githubusercontent.com/wevm/demo/{commit}");
    let blob = |path: &str, sha: &str, size: u32| serde_json::json!({ "mode": "100644", "path": path, "sha": sha, "size": size, "type": "blob" });
    let tree = serde_json::json!({
        "sha": "4412907cd448bb098cc102634288c71090ba14b0",
        "tree": [
            blob("README.md", "45b983be36b73c0788dc9cbcb76cbb80fc7bb057", 3),
            { "mode": "040000", "path": "src", "sha": "7852b8ae2b8ef113cb026e4c03eb0a1c5c24fa92", "type": "tree" },
            blob("src/a.ts", "41715495f45f651e6cf7d38f58a3d512abcfa440", 19),
        ],
        "truncated": false,
    });
    let person = serde_json::json!({ "date": "2023-11-14T22:13:20Z", "email": "ann@example.com", "name": "Ann" });
    let commits = serde_json::json!([{
        "commit": { "author": person, "committer": person, "message": "Start", "tree": { "sha": "4412907cd448bb098cc102634288c71090ba14b0" } },
        "parents": [{ "sha": "3".repeat(40) }],
        "sha": commit,
    }]);
    let older = serde_json::json!([{
        "commit": { "author": person, "committer": person, "message": "Older", "tree": { "sha": "4412907cd448bb098cc102634288c71090ba14b0" } },
        "parents": [{ "sha": "4".repeat(40) }],
        "sha": "3".repeat(40),
    }]);
    let replies: Arc<std::collections::BTreeMap<String, Vec<u8>>> = Arc::new(
        [
            (format!("{api}/commits/main"), commit.as_bytes().to_vec()),
            (
                format!("{api}/git/trees/{commit}?recursive=1"),
                tree.to_string().into_bytes(),
            ),
            (
                format!("{api}/commits?sha={commit}&per_page=1&page=1"),
                commits.to_string().into_bytes(),
            ),
            (
                format!("{api}/commits?per_page=1&sha={}", "3".repeat(40)),
                older.to_string().into_bytes(),
            ),
            (format!("{raw}/README.md"), b"hi\n".to_vec()),
            (format!("{raw}/src/a.ts"), b"export const a = 1\n".to_vec()),
        ]
        .into(),
    );
    let asked: Arc<Mutex<Vec<String>>> = Arc::default();
    let fetch = |asked: &Arc<Mutex<Vec<String>>>| {
        let (asked, replies) = (Arc::clone(asked), Arc::clone(&replies));
        move |url: &str, headers: &[(String, String)]| {
            let auth = headers
                .iter()
                .find(|(name, _)| name.eq_ignore_ascii_case("authorization"));
            let entry = auth.map_or_else(|| url.to_owned(), |(_, value)| format!("{url} {value}"));
            asked
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .push(entry);
            let reply = replies.get(url).map_or_else(
                || Reply::Response(404, b"Not Found".to_vec()),
                |body| Reply::Response(200, body.clone()),
            );
            Answer::Later(Box::pin(async move { Ok(reply) }))
        }
    };
    let mount = |path: &str, repository: Repository| -> runtime::Tool {
        runtime::FsOptions {
            mounts: vec![(
                path.into(),
                Arc::new(zembed::backends::github(repository, fetch(&asked))),
            )],
            ..Default::default()
        }
        .into()
    };
    let repo = Repository {
        owner: "wevm".into(),
        repo: "demo".into(),
        reference: "main".into(),
        preload: vec!["*.md".into()],
        history: 1,
        ..Default::default()
    };
    let runtime = block(Runtime::create_async(runtime::Create {
        cwd: Some("/repo".into()),
        tools: vec![mount("/repo", repo), runtime::sh()],
        ..Default::default()
    }))?;
    let readme = block(runtime.fs.read_file_utf8(b"README.md"))?;
    let a = block(runtime.fs.read_file_utf8(b"src/a.ts"))?;
    let version = block(runtime.fs.changes("/repo"))?
        .version
        .unwrap_or_default();
    let shallow = block(runtime.fs.read_file_utf8(b".git/shallow"))?;
    let git =
        block(runtime.sh.exec(
            "git log -1 --format=\"%an %at %s\"; echo hello > README.md; git status --short",
        ))?;
    let gone = Repository {
        owner: "wevm".into(),
        repo: "gone".into(),
        token: Some("t0k".into()),
        ..Default::default()
    };
    let refused = block(Runtime::create_async(runtime::Create {
        tools: vec![mount("/gone", gone)],
        ..Default::default()
    }));
    let code = match refused {
        Err(runtime::HostError::NotFound) => "not-found",
        Err(_) => "other",
        Ok(_) => "none",
    };
    let log = asked
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .join(",");
    let line = format!(
        "readme:{}|a:{}|version:{version}|shallow:{}|log:{}|gone:{code}|asked:{log}",
        readme.trim(),
        a.trim(),
        shallow.trim(),
        git.stdout.trim()
    );
    out.write_all(line.as_bytes())?;
    Ok(())
}

fn async_backend(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    let later = std::sync::Arc::new(Later::default());
    for (path, text) in [("/a.ts", "A"), ("/c.ts", "C")] {
        later
            .files
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .insert(path.into(), text.into());
    }
    let backend: std::sync::Arc<dyn runtime::files::backend::Backend> = later.clone();
    let runtime = Runtime::create(runtime::Create {
        cwd: Some("/repo".into()),
        tools: vec![
            runtime::javascript(),
            runtime::FsOptions {
                mounts: vec![("/repo".into(), backend)],
                ..Default::default()
            }
            .into(),
        ],
        ..runtime::Create::default()
    })?;
    let read = block(runtime.fs.read_file_utf8(b"a.ts"))?;
    block(
        runtime
            .fs
            .write_file(b"b.ts", b"B", runtime::files::Mode::Upsert),
    )?;
    let guest = block(runtime.js.exec(
        "text(await tools.fs.readFile('b.ts', 'utf8') + await tools.fs.readFile('c.ts', 'utf8'))",
    ))?;
    let Some(Output::Text(text)) = guest.output.first() else {
        return Err("expected text".into());
    };
    let locked = match block(runtime.fs.stat(b"locked")) {
        Err(runtime::HostError::Busy) => "busy".to_owned(),
        other => format!("{other:?}"),
    };
    let calls = later
        .calls
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .join(",");
    write!(out, "a:{read}|guest:{text}|locked:{locked}|calls:{calls}")?;
    Ok(())
}

// Shell and Python commit to a store without a checkpoint, a takeover fences the old owner,
// and a shell wait resumes in the new owner under its journaled operation ID.
fn stored_scripts(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    let store = runtime::Store::memory()?;
    let create = || runtime::Create {
        store: Some(store.clone()),
        tools: vec![
            runtime::javascript(),
            runtime::sh(),
            runtime::python(),
            runtime::fs(),
        ],
        ..runtime::Create::default()
    };
    let old = Runtime::create(create())?;
    block(old.sh.exec("printf 120 >> n"))?;
    block(old.py.exec(
        "v = int(open('n').read())\nopen('n', 'w').write(str(v + 8))",
        &runtime::PythonOptions::default(),
    ))?;
    let mut order = old.sh.spawn_with(
        "printf A >> log; hand build; cat n log",
        runtime::ScriptOptions {
            id: Some("turn-1".into()),
            ..runtime::ScriptOptions::default()
        },
    )?;
    let wait = block(order.next())?.ok_or("missing wait")?;
    let Some(Call::Tool { operation_id, .. }) = wait.pending.first() else {
        return Err("expected one command".into());
    };
    let operation = operation_id.clone();
    let checkpoint = order.checkpoint()?;
    // The old owner dies at the pending action without closing.
    let next = Runtime::restore(create())?;
    let read = block(next.js.exec("text(await tools.fs.readFile('n', 'utf8'))"))?;
    let Some(Output::Text(n)) = read.output.first() else {
        return Err("expected text".into());
    };
    let fenced = matches!(
        block(old.sh.exec("printf 9 >> n")),
        Err(runtime::HostError::OwnershipLost)
    );
    let mut resumed = next.sh.restore_checkpoint(&checkpoint, &[])?;
    let again = block(resumed.next())?.ok_or("missing wait")?;
    let Some(Call::Tool {
        id, operation_id, ..
    }) = again.pending.first()
    else {
        return Err("expected one command".into());
    };
    let same = *operation_id == operation;
    let id = *id;
    resumed.resolve(id, json!({"status": 0, "stdout": "built\n"}))?;
    assert!(block(resumed.next())?.is_none());
    let result = resumed
        .result()
        .ok_or("no result")??
        .value
        .ok_or("no value")?;
    let code = result
        .get("exitCode")
        .and_then(zembed::Value::as_u64)
        .ok_or("no exit code")?;
    let stdout = result
        .get("stdout")
        .and_then(zembed::Value::as_str)
        .ok_or("no stdout")?
        .replace('\n', "/");
    write!(
        out,
        "n:{n}|fenced:{fenced}|operation:{operation}|same:{same}|result:{code}:{stdout}"
    )?;
    Ok(())
}

/// Writable files that record each change's operation ID. A path without bytes is a directory.
#[derive(Default)]
struct Ledger {
    files: std::sync::Mutex<std::collections::BTreeMap<String, Option<Vec<u8>>>>,
    seen: std::sync::Mutex<Vec<String>>,
}

impl runtime::files::backend::Backend for Ledger {
    fn read(&self, path: &str) -> Result<Vec<u8>, runtime::files::backend::Failure> {
        let files = self
            .files
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        files
            .get(path)
            .cloned()
            .flatten()
            .ok_or(runtime::files::backend::Failure::NotFound)
    }

    fn list(
        &self,
        path: &str,
    ) -> Result<Vec<runtime::files::backend::Entry>, runtime::files::backend::Failure> {
        use runtime::files::backend::{Entry, Kind};
        let files = self
            .files
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let prefix = if path == "/" {
            "/".to_owned()
        } else {
            format!("{path}/")
        };
        Ok(files
            .iter()
            .filter_map(|(key, data)| {
                let name = key.strip_prefix(&prefix)?;
                (!name.contains('/')).then(|| Entry {
                    name: name.into(),
                    kind: if data.is_some() {
                        Kind::File
                    } else {
                        Kind::Directory
                    },
                })
            })
            .collect())
    }

    fn stat(
        &self,
        path: &str,
    ) -> Result<runtime::files::backend::Stat, runtime::files::backend::Failure> {
        use runtime::files::backend::{Failure, Kind, Stat};
        if path == "/" {
            return Ok(Stat {
                kind: Kind::Directory,
                ..Stat::default()
            });
        }
        let files = self
            .files
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        match files.get(path) {
            Some(Some(data)) => Ok(Stat {
                kind: Kind::File,
                size: data.len() as u64,
                ..Stat::default()
            }),
            Some(None) => Ok(Stat {
                kind: Kind::Directory,
                ..Stat::default()
            }),
            None => Err(Failure::NotFound),
        }
    }

    fn change(
        &self,
        request: &runtime::files::backend::Request,
        operation: &str,
    ) -> runtime::files::backend::Answer {
        use runtime::files::backend::{Answer, Failure, Reply, Request};
        let mut files = self
            .files
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let (noted, result) = match request {
            Request::Write(path, data) => {
                files.insert(path.clone(), Some(data.clone()));
                (format!("{operation} write {path}"), Ok(Reply::Done))
            }
            Request::Mkdir(path) => {
                files.insert(path.clone(), None);
                (format!("{operation} mkdir {path}"), Ok(Reply::Done))
            }
            Request::Rename(path, target) => {
                let result = match files.remove(path) {
                    Some(data) => {
                        files.insert(target.clone(), data);
                        Ok(Reply::Done)
                    }
                    None => Err(Failure::NotFound),
                };
                (format!("{operation} rename {path}"), result)
            }
            other => (format!("{operation} {other:?}"), Err(Failure::Denied)),
        };
        self.seen
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(noted);
        Answer::Now(result)
    }
}

/// Each change a writable backend receives carries the operation ID of the guest call that
/// makes it, and a host's own call carries none.
fn operation_ids(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    let ledger = std::sync::Arc::new(Ledger::default());
    let backend: std::sync::Arc<dyn runtime::files::backend::Backend> = ledger.clone();
    let runtime = Runtime::create(runtime::Create {
        tools: vec![
            runtime::FsOptions {
                backend: Some(backend),
                ..Default::default()
            }
            .into(),
            runtime::javascript(),
        ],
        ..runtime::Create::default()
    })?;
    let mut cell = runtime.js.spawn_with(
        concat!(
            "await tools.fs.writeFile({ path: 'b', data: '2' })\n",
            "await tools.fs.mkdir({ path: 'd' })\n",
            "await tools.fs.rename({ path: 'b', dest: 'd/b' })",
        ),
        SpawnOptions::default().id("turn-1"),
    )?;
    if block(cell.next())?.is_some() {
        return Err("expected the cell to finish".into());
    }
    block(
        runtime
            .fs
            .write_file(b"e", b"5", runtime::files::Mode::Upsert),
    )?;
    let seen = ledger
        .seen
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .join(",");
    write!(out, "changes:{seen}")?;
    Ok(())
}

/// A manual cell stops inside a synchronous Node read whose answer lands later, then inside a
/// sync action that no handler supplies. Its checkpoint resumes the action's call. Only a
/// worker built with the `node` feature runs it.
fn blocked_sync(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    if !cfg!(feature = "node") {
        return Err("--blocked-sync needs the node feature".into());
    }
    // A checkpoint binds the mount's revision.
    let later = std::sync::Arc::new(Later {
        read_only: true,
        version: Some("A".into()),
        ..Later::default()
    });
    later
        .files
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .insert("/a.ts".into(), b"A".to_vec());
    let create = || -> runtime::Create {
        let backend: std::sync::Arc<dyn runtime::files::backend::Backend> = later.clone();
        runtime::Create {
            cwd: Some("/repo".into()),
            tools: vec![
                runtime::javascript(),
                runtime::FsOptions {
                    mounts: vec![("/repo".into(), backend)],
                    ..Default::default()
                }
                .into(),
                runtime::tool("ledger").sync_action("total", |(): ()| Ok(json!(42))),
            ],
            ..runtime::Create::default()
        }
    };
    let runtime = Runtime::create(create())?;
    let mut cell = runtime.js.spawn_with(
        concat!(
            "const fs = require('node:fs')\n",
            "fs.appendFileSync('/work/log', 'w')\n",
            "const a = fs.readFileSync('a.ts', 'utf8')\n",
            "const approved = tools.ledger.approve(a)\n",
            "text(a + approved + tools.ledger.total() + fs.readFileSync('/work/log', 'utf8'))",
        ),
        SpawnOptions::default().id("turn-1"),
    )?;
    let load = cell
        .state()
        .pending
        .iter()
        .map(|call| match call {
            Call::Tool { tool, .. } => tool.as_str(),
            _ => "timer",
        })
        .collect::<Vec<_>>()
        .join(",");
    let wait = block(cell.next())?.ok_or("missing wait")?;
    let Some(Call::Tool {
        tool, operation_id, ..
    }) = wait.pending.first()
    else {
        return Err("expected a blocked call".into());
    };
    let (tool, operation) = (tool.clone(), operation_id.clone());
    let checkpoint = cell.checkpoint()?;
    let next = Runtime::create(create())?;
    let mut resumed = next.js.restore_checkpoint(&checkpoint, &[])?;
    let again = block(resumed.next())?.ok_or("missing wait")?;
    let Some(Call::Tool {
        id, operation_id, ..
    }) = again.pending.first()
    else {
        return Err("expected the blocked call".into());
    };
    let same = *operation_id == operation;
    let id = *id;
    resumed.resolve(id, true)?;
    assert!(block(resumed.next())?.is_none());
    let result = resumed.result().ok_or("no result")??;
    let Some(Output::Text(text)) = result.output.first() else {
        return Err("expected text".into());
    };
    write!(
        out,
        "load:{load}|wait:{tool}:{operation}|same:{same}|output:{text}"
    )?;
    Ok(())
}

fn lazy_script(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    let later = std::sync::Arc::new(Later {
        read_only: true,
        ..Later::default()
    });
    for (path, text) in [("/a.ts", "A"), ("/c.ts", "C")] {
        later
            .files
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .insert(path.into(), text.into());
    }
    let backend: std::sync::Arc<dyn runtime::files::backend::Backend> = later.clone();
    let runtime = Runtime::create(runtime::Create {
        cwd: Some("/repo".into()),
        tools: vec![
            runtime::javascript(),
            runtime::sh(),
            runtime::python(),
            runtime::FsOptions {
                mounts: vec![("/repo".into(), backend)],
                ..Default::default()
            }
            .into(),
        ],
        ..runtime::Create::default()
    })?;
    let shell = block(
        runtime
            .sh
            .exec("echo sh >> /work/log; cat a.ts; nosuch; echo $? >> /work/log"),
    )?;
    // A guest's nested shell and Python wait on the unloaded file as the host's do.
    let guest = block(runtime.js.exec(concat!(
        "const s = await tools.sh.exec('cat a.ts; nosuch'); ",
        "const p = await tools.py.exec(\"print(open('c.ts').read(), end='')\"); ",
        "text(s.stdout + s.exitCode + p.stdout)",
    )))?;
    let Some(Output::Text(text)) = guest.output.first() else {
        return Err("expected text".into());
    };
    let py = block(runtime.py.exec(
        "open('/work/log', 'a').write('py\\n')\nprint(open('c.ts').read() + input(), end='')",
        &runtime::PythonOptions::default().stdin("!"),
    ))?;
    let log = block(runtime.fs.read_file_utf8(b"/work/log"))?;
    let calls = later
        .calls
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .join(",");
    let flat = |text: &str| text.replace('\n', "/");
    write!(
        out,
        "sh:{}:{}:{}|guest:{text}|py:{}:{}|log:{}|calls:{calls}",
        shell.exit_code,
        flat(&shell.stdout),
        flat(&shell.stderr),
        py.exit_code,
        flat(&py.stdout),
        flat(&log),
    )?;
    Ok(())
}

/// The shared shell bounds case: a scoped view's variables, a write through a link to a
/// read-only file, a pipe at its bound and one byte past it, the same narrowing in the view's
/// nested script, and git's refusal of a URL remote.
fn shell_bounds(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::create(runtime::Create {
        cwd: Some("/work/app".into()),
        env: [("STAGE", "prod"), ("TOKEN", "t0")]
            .into_iter()
            .map(|(name, value)| (name.into(), value.into()))
            .collect(),
        files: vec![
            ("/work/app/README".into(), Vec::new()),
            ("/work/etc/hosts".into(), b"kept\n".to_vec()),
        ],
        tools: vec![runtime::javascript(), runtime::fs(), runtime::sh()],
        ..runtime::Create::default()
    })?;
    let view = runtime.scope(runtime::Scope {
        limits: runtime::Limits {
            memory_bytes: Some(16 << 20),
            ..Default::default()
        },
        permissions: Some(runtime::files::Permissions {
            env: Some(vec!["STAGE".into()]),
            read: Some(vec!["/work/app".into(), "/work/etc".into()]),
            write: Some(vec!["/work/app".into()]),
            ..Default::default()
        }),
        ..Default::default()
    })?;
    let env = block(view.sh.exec(concat!(
        "echo \"$STAGE:${TOKEN-unset}\"; (pwd); ",
        "ln -s /work/etc/hosts link; echo pwn > link; cat link",
    )))?;
    let at = block(
        view.sh
            .exec("yes | head -c 2097152 > at; cat at | tail -c 4194304 | wc -c"),
    )?;
    let over = match block(view.sh.exec("echo >> at; cat at | tail -c 4194304 | wc -c")) {
        Ok(_) => "ran",
        Err(runtime::HostError::Limit) => "limit",
        Err(error) => return Err(error.into()),
    };
    let stream = block(view.sh.exec(concat!(
        "seq 1 2000000 | tail -c 1048576 | wc -c; seq 1 2000000 | tail -n 2; ",
        "seq 1 1000000 | tail -n +999999 | wc -l",
    )))?;
    let whole = match block(view.sh.exec("seq 1 2000000 | tail -c 2097152 | wc -c")) {
        Ok(_) => "ran",
        Err(runtime::HostError::Limit) => "limit",
        Err(error) => return Err(error.into()),
    };
    let nested = block(view.js.exec(concat!(
        "const s = await tools.sh.exec('echo \"$STAGE:${TOKEN-unset}\"; ",
        "echo pwn > /work/etc/hosts; cd /work/etc && (pwd)'); ",
        "const fit = await tools.sh.exec('yes | head -c 1048576 > n; cat n | tail -c 4194304 | wc -c'); ",
        "const past = await tools.sh.exec('yes | head -c 2097153 > n; cat n | tail -c 4194304 | wc -c')",
        ".then(() => 'ran', e => e.message); ",
        "text(s.exitCode + ':' + s.stdout + s.stderr + fit.stdout + past)",
    )))?;
    let Some(Output::Text(guest)) = nested.output.first() else {
        return Err("expected text".into());
    };
    let push = block(view.sh.exec(concat!(
        "export GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=a@b GIT_COMMITTER_NAME=a ",
        "GIT_COMMITTER_EMAIL=a@b; git init -q -b main r && cd r && echo a > f && git add f && ",
        "git commit -qm a; git push https://api.example.org/r.git main; echo $?",
    )))?;
    let flat = |text: &str| text.replace('\n', "/");
    write!(
        out,
        "env:{}:{}:{}|at:{}|over:{over}|stream:{}|whole:{whole}|nested:{}|push:{}{}",
        env.exit_code,
        flat(&env.stdout),
        flat(&env.stderr),
        flat(&at.stdout),
        flat(&stream.stdout),
        flat(guest),
        flat(&push.stdout),
        flat(&push.stderr),
    )?;
    Ok(())
}

/// The shared budget case: a cell's nested scripts share its fuel and count as levels, as
/// `--nested-budget` in tests/sdk/parity.ts describes.
fn nested_budget(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    const LOOP: &str = "i=0; while [ $i -lt 40000 ]; do i=$((i+1)); done";
    let runtime = Runtime::create(runtime::Create {
        limits: runtime::Limits {
            fuel: Some(10_000_000_000),
            ..Default::default()
        },
        tools: vec![
            runtime::javascript(),
            runtime::fs(),
            runtime::sh(),
            runtime::python(),
        ],
        ..runtime::Create::default()
    })?;
    let scoped = |fuel: u64| {
        runtime.scope(runtime::Scope {
            limits: runtime::Limits {
                fuel: Some(fuel),
                ..Default::default()
            },
            ..Default::default()
        })
    };
    let mut alone = Vec::new();
    for fuel in [400_000, 1_000_000] {
        alone.push(match block(scoped(fuel)?.sh.exec(LOOP)) {
            Ok(_) => "ok",
            Err(runtime::HostError::Limit) => "limit",
            Err(error) => return Err(error.into()),
        });
    }
    let nested = block(scoped(2_000_000)?.js.exec(&format!(
        "const why = e => e.message\n\
         const a = await tools.sh.exec('while :; do :; done').catch(why)\n\
         const b = await tools.py.exec('while True: pass').catch(why)\n\
         const c = await tools.sh.exec('{LOOP}').then(() => 'ok', why)\n\
         const d = await tools.sh.exec('echo $((6 * 7))').then(r => r.stdout.trim(), why)\n\
         text([a, b, c, d].join('/'))"
    )))?;
    let depth = block(runtime.js.exec(concat!(
        "const chain = `import * as cell from 'zembed:cell'\n",
        "const c = cell.context\n",
        "if (c.n > 0) {\n",
        "  const r = await tools.js.exec(c.chain, { context: { ...c, n: c.n - 1 } })\n",
        "  text(r.status === 'ok' ? r.output[0].text : r.status + ':' + r.limit)\n",
        "} else text(await tools.sh.exec('echo sh').then(r => r.stdout.trim(), e => e.message))`\n",
        "const level = async n => {\n",
        "  const r = await tools.js.exec(chain, { context: { chain, n: n - 1 } })\n",
        "  return r.status === 'ok' ? r.output[0].text : r.status\n",
        "}\n",
        "text([await level(15), await level(16)].join('/'))",
    )))?;
    let (Some(Output::Text(nested)), Some(Output::Text(depth))) =
        (nested.output.first(), depth.output.first())
    else {
        return Err("expected text".into());
    };
    write!(
        out,
        "alone:{}|nested:{nested}|depth:{depth}",
        alone.join("/")
    )?;
    Ok(())
}

/// The shared metadata case: a read-only backend's modes, times and links, a lazy rename, a
/// link into the private tree and the edits that report them.
fn mount_metadata(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    use runtime::{HostError, files::Mode};
    use std::sync::{Arc, atomic::Ordering};
    let tree = Arc::new(Tree::default());
    let backend: Arc<dyn runtime::files::backend::Backend> = tree.clone();
    let box_ = Runtime::create(runtime::Create {
        cwd: Some("/repo".into()),
        tools: vec![
            runtime::sh(),
            runtime::FsOptions {
                mounts: vec![("/repo".into(), backend)],
                ..Default::default()
            }
            .into(),
        ],
        ..runtime::Create::default()
    })?;
    let fs = &box_.fs;
    let q = block(fs.stat(b"sql/q.sql"))?;
    let link = block(fs.lstat(b"latest"))?.mode;
    let target = String::from_utf8(block(fs.readlink(b"latest"))?)?;
    let content = block(fs.read_file_utf8(b"latest"))?;
    block(fs.chmod(b"sql/q.sql", 0o600))?;
    let chmod = block(fs.stat(b"sql/q.sql"))?.mode;
    tree.reads.store(0, Ordering::SeqCst);
    block(fs.rename(b"sql", b"queries"))?;
    let before = tree.reads.load(Ordering::SeqCst);
    block(fs.read_file_utf8(b"queries/deep/c.sql"))?;
    block(fs.write_file(b"/work/todo", b"ship", Mode::Upsert))?;
    block(fs.symlink(b"/work/todo", b"todo"))?;
    let todo = block(fs.read_file_utf8(b"todo"))?;
    let exdev = match block(fs.rename(b"queries", b"/work/q")) {
        Ok(()) => "none".to_owned(),
        Err(HostError::CrossDevice) => "cross-device".to_owned(),
        Err(other) => format!("{other:?}"),
    };
    let shell = block(box_.sh.exec("mv queries/deep queries/inner && ls queries"))?;
    let edits = block(fs.changes("/repo"))?;
    let joined = |items: Vec<String>| items.join(",");
    write!(
        out,
        "q:{:o}:{}|latest:{link:o}:{target}:{content}|chmod:{chmod:o}|reads:{before},{}|todo:{todo}\
         |exdev:{exdev}|sh:{}:{}|files:{}|deleted:{}|links:{}|modes:{}|moved:{}",
        q.mode,
        q.mtime_ms,
        tree.reads.load(Ordering::SeqCst),
        shell.exit_code,
        shell.stdout.replace('\n', "/"),
        joined(edits.files.keys().cloned().collect()),
        edits.deleted.join(","),
        joined(
            edits
                .links
                .iter()
                .map(|(p, t)| format!("{p}>{t}"))
                .collect()
        ),
        joined(
            edits
                .modes
                .iter()
                .map(|(p, m)| format!("{p}:{m:o}"))
                .collect()
        ),
        joined(
            edits
                .moved
                .iter()
                .map(|(to, from)| format!("{to}<{from}"))
                .collect()
        ),
    )?;
    Ok(())
}

/// The metadata case's backend: `/sql` at 0o750 with `q.sql` at 0o755 and `deep/c.sql`, and a
/// link `/latest` to `sql/q.sql`, each stamped at 1,700,000,000,000 ms. It counts reads.
#[derive(Default)]
struct Tree {
    reads: std::sync::atomic::AtomicU32,
}

impl Tree {
    const FILES: [(&'static str, &'static str); 3] = [
        ("/latest", "sql/q.sql"),
        ("/sql/deep/c.sql", "select 2;"),
        ("/sql/q.sql", "select 1;"),
    ];
    const DIRECTORIES: [&'static str; 3] = ["/", "/sql", "/sql/deep"];

    fn file(path: &str) -> Option<&'static str> {
        Self::FILES
            .iter()
            .find(|(name, _)| *name == path)
            .map(|(_, data)| *data)
    }

    fn kind(path: &str) -> runtime::files::backend::Kind {
        use runtime::files::backend::Kind;
        if Self::DIRECTORIES.contains(&path) {
            Kind::Directory
        } else if path == "/latest" {
            Kind::Symlink
        } else {
            Kind::File
        }
    }

    fn parent(path: &str) -> &str {
        match path.rfind('/') {
            Some(0) | None => "/",
            Some(cut) => &path[..cut],
        }
    }
}

impl runtime::files::backend::Backend for Tree {
    fn read(&self, path: &str) -> Result<Vec<u8>, runtime::files::backend::Failure> {
        self.reads.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Self::file(path)
            .map(|data| data.as_bytes().to_vec())
            .ok_or(runtime::files::backend::Failure::NotFound)
    }
    fn list(
        &self,
        path: &str,
    ) -> Result<Vec<runtime::files::backend::Entry>, runtime::files::backend::Failure> {
        let names = Self::DIRECTORIES[1..]
            .iter()
            .copied()
            .chain(Self::FILES.iter().map(|(name, _)| *name));
        Ok(names
            .filter(|name| Self::parent(name) == path)
            .map(|name| runtime::files::backend::Entry {
                name: name[name.rfind('/').unwrap_or(0) + 1..].into(),
                kind: Self::kind(name),
            })
            .collect())
    }
    fn stat(
        &self,
        path: &str,
    ) -> Result<runtime::files::backend::Stat, runtime::files::backend::Failure> {
        use runtime::files::backend::{Failure, Stat};
        if !Self::DIRECTORIES.contains(&path) && Self::file(path).is_none() {
            return Err(Failure::NotFound);
        }
        let mode = match path {
            "/sql" => Some(0o750),
            "/sql/q.sql" => Some(0o755),
            _ => None,
        };
        let modified_ms = 1_700_000_000_000;
        let modified = std::time::UNIX_EPOCH + std::time::Duration::from_millis(modified_ms);
        Ok(Stat {
            kind: Self::kind(path),
            size: Self::file(path).map_or(0, |data| data.len() as u64),
            mode,
            modified: Some(modified),
        })
    }
    fn read_only(&self) -> bool {
        true
    }
    fn version(&self) -> Option<String> {
        Some("v1".into())
    }
}

/// The shared handoff case's backend: one file `/main` at "A", revision "A", read-only.
struct Pinned;

impl runtime::files::backend::Backend for Pinned {
    fn read(&self, path: &str) -> Result<Vec<u8>, runtime::files::backend::Failure> {
        match path {
            "/main" => Ok(b"A".to_vec()),
            _ => Err(runtime::files::backend::Failure::NotFound),
        }
    }
    fn list(
        &self,
        _: &str,
    ) -> Result<Vec<runtime::files::backend::Entry>, runtime::files::backend::Failure> {
        Ok(vec![runtime::files::backend::Entry {
            name: "main".into(),
            kind: runtime::files::backend::Kind::File,
        }])
    }
    fn stat(
        &self,
        path: &str,
    ) -> Result<runtime::files::backend::Stat, runtime::files::backend::Failure> {
        use runtime::files::backend::{Failure, Kind, Stat};
        match path {
            "/" => Ok(Stat {
                kind: Kind::Directory,
                size: 0,
                ..Stat::default()
            }),
            "/main" => Ok(Stat {
                kind: Kind::File,
                size: 1,
                ..Stat::default()
            }),
            _ => Err(Failure::NotFound),
        }
    }
    fn read_only(&self) -> bool {
        true
    }
    fn version(&self) -> Option<String> {
        Some("A".into())
    }
}

fn handoff(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    use runtime::files::{Applied, Mode};
    let seen = std::sync::Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
    let mount = || -> runtime::Tool {
        runtime::FsOptions {
            mounts: vec![("/repo".into(), std::sync::Arc::new(Pinned))],
            ..Default::default()
        }
        .into()
    };
    let (leaf, nest) = (seen.clone(), seen.clone());
    let brain = Runtime::create(runtime::Create {
        cwd: Some("/repo".into()),
        tools: vec![
            runtime::javascript(),
            mount(),
            runtime::tool("ops")
                .action("leaf", move |call, _: zembed::Value| {
                    lock(&leaf).push(call.operation_id.clone());
                    async { Ok(json!(1)) }
                })
                .action("nest", move |call, _: zembed::Value| {
                    lock(&nest).push(call.operation_id.clone());
                    async move {
                        call.runtime
                            .invoke("ops.leaf", json!(null))
                            .await
                            .map_err(|e| e.to_string().into())
                    }
                }),
        ],
        ..runtime::Create::default()
    })?;
    let hand = Runtime::create(runtime::Create {
        cwd: Some("/repo".into()),
        tools: vec![mount()],
        ..runtime::Create::default()
    })?;
    block(brain.js.exec_with(
        r#"await tools.ops.leaf(); await tools.js.exec("await tools.ops.leaf()"); await tools.ops.nest()"#,
        runtime::Exec::default().id("turn-1"),
    ))?;
    let shown = |applied: Applied| {
        let (status, paths, version) = match applied {
            Applied::Committed { paths, version } => ("committed", paths, version),
            Applied::Conflict { paths, version } => ("conflict", paths, version),
        };
        format!(
            "{status}:{}@{}",
            paths.join(","),
            version.unwrap_or_default()
        )
    };
    block(brain.fs.write_file(b"main", b"brain-v1", Mode::Upsert))?;
    let base = block(brain.fs.changes("/repo"))?;
    let empty = block(hand.fs.changes("/repo"))?;
    let start = shown(block(hand.fs.apply("/repo", &base, &empty))?);
    block(brain.fs.write_file(b"main", b"brain-v2", Mode::Upsert))?;
    block(hand.fs.write_file(b"result", b"passed", Mode::Upsert))?;
    let reply = block(hand.fs.changes("/repo"))?;
    let applied = shown(block(brain.fs.apply("/repo", &reply, &base))?);
    let main = block(brain.fs.read_file_utf8(b"main"))?;
    block(hand.fs.write_file(b"main", b"hand", Mode::Upsert))?;
    let reply = block(hand.fs.changes("/repo"))?;
    let clash = shown(block(brain.fs.apply("/repo", &reply, &base))?);
    let mut moved = base.clone();
    moved.version = Some("B".into());
    let stale = shown(block(brain.fs.apply("/repo", &reply, &moved))?);
    let ops = lock(&seen).join(",");
    write!(
        out,
        "ops:{ops}|start:{start}|apply:{applied}|main:{main}|clash:{clash}|stale:{stale}"
    )?;
    Ok(())
}

fn lock<T>(mutex: &std::sync::Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

fn rules(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::create(runtime::Create {
        tools: vec![
            runtime::javascript(),
            runtime::tool("t").action("a", |_, _: zembed::Value| async {
                Err(zembed::ActionError::from("Limit"))
            }),
        ],
        ..runtime::Create::default()
    })?;
    match block(runtime.invoke("t.a", json!(null))) {
        Err(runtime::HostError::Action(error)) => write!(out, "message:action:{error}|")?,
        other => write!(out, "message:{other:?}|")?,
    }
    let mut cell = runtime.js.spawn("text(1)")?;
    while block(cell.next())?.is_some() {}
    write!(out, "result:")?;
    for _ in 0..2 {
        let run = cell.result().ok_or("no result")??;
        let Some(Output::Text(text)) = run.output.first() else {
            return Err("expected text".into());
        };
        write!(out, "{text},")?;
    }
    let stored = Runtime::create(runtime::Create {
        store: Some(runtime::Store::memory()?),
        ..runtime::Create::default()
    })?;
    write!(out, "|id:{}|", stored.id.as_deref().unwrap_or("none"))?;
    let mixed = Runtime::create(runtime::Create {
        tools: vec![
            runtime::tool("m")
                .action("a", |_, _: zembed::Value| async { Ok(json!(null)) })
                .sync_action("b", |_: zembed::Value| Ok(json!(null))),
        ],
        ..runtime::Create::default()
    });
    match mixed {
        Err(runtime::HostError::Unsupported) => write!(out, "mixed:unsupported|")?,
        Err(error) => write!(out, "mixed:{error:?}|")?,
        Ok(_) => write!(out, "mixed:created|")?,
    }
    let names = [
        (runtime::Library::Esnext, "esnext"),
        (runtime::Library::EsnextIntl, "esnext.intl"),
        (runtime::Library::EsnextTemporal, "esnext.temporal"),
        (runtime::Library::Node, "node"),
        (runtime::Library::Web, "web"),
    ];
    let linked: Vec<&str> = names
        .iter()
        .filter(|(library, _)| library.linked())
        .map(|(_, name)| *name)
        .collect();
    write!(out, "libraries:{}", linked.join(","))?;
    Ok(())
}

/// A cell limit outside 0 to 2^32 - 1, which the core refuses, as tests/sdk/parity.ts checks.
fn cell_limits(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::create(runtime::Create {
        tools: vec![runtime::javascript()],
        ..runtime::Create::default()
    })?;
    let attempt = |slice: u64| match runtime
        .js
        .spawn_with("text(1)", SpawnOptions::default().slice(slice))
    {
        Ok(_) => "ok",
        Err(Error::Limit) => "limit",
        Err(_) => "other",
    };
    write!(
        out,
        "limits:{},{}|",
        attempt(1 << 32),
        attempt((1 << 32) - 1)
    )?;
    Ok(())
}

/// The core refuses a host's file time that is not finite or lies past the year 2262.
fn file_times(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::create(
        runtime::Create::default()
            .tools(vec![runtime::fs()])
            .files(vec![("/work/a".into(), b"a".to_vec())]),
    )?;
    let attempt = |ms: f64| match block(runtime.fs.utimes(b"a", ms, 0.0)) {
        Ok(()) => "ok",
        Err(runtime::HostError::InvalidRange) => "refused",
        Err(_) => "other",
    };
    let line = [f64::NAN, 9.3e12, 9.2e12].map(attempt).join(",");
    write!(out, "times:{line}|")?;
    Ok(())
}

/// Prints the name each SDK raises for one status of every fold in the contract's `errors`
/// table: a file status, an image, a policy, a limit, a snapshot, two cell-only statuses, a
/// spawn and a restore below the heap floor, and a finished cell's snapshot.
fn error_names(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::create(
        runtime::Create::default()
            .tools(vec![runtime::fs(), runtime::javascript()])
            .files(vec![
                ("/work/a".into(), b"a".to_vec()),
                ("/work/b".into(), b"b".to_vec()),
            ]),
    )?;
    let policy = runtime::JavaScriptOptions {
        limits: zembed::Limits {
            memory_bytes: Some(1 << 19),
            ..zembed::Limits::default()
        },
        ..runtime::JavaScriptOptions::default()
    };
    let mut done = runtime.js.spawn("text(1)")?;
    let mut waiting = runtime.js.spawn("text(await tools.a())")?;
    let snapshot = waiting.snapshot()?;
    let floor = zembed::Limits {
        memory_bytes: Some((1 << 20) - 1),
        ..zembed::Limits::default()
    };
    let names = [
        block(runtime.fs.read_text("missing", None))
            .map(drop)
            .map_err(name),
        block(runtime.fs.copy_file(b"a", b"b", true)).map_err(name),
        zembed::image::validate(b"not an image").map_err(name),
        Runtime::with_tool(policy).map(drop).map_err(name),
        (runtime
            .js
            .spawn_with("text(1)", SpawnOptions::default().slice(1 << 32)))
        .map(drop)
        .map_err(name),
        runtime
            .js
            .restore(b"not a snapshot")
            .map(drop)
            .map_err(name),
        done.proceed().map(drop).map_err(name),
        done.resolve(1, json!(null)).map(drop).map_err(name),
        (runtime.js.spawn_with(
            "text(1)",
            SpawnOptions {
                limits: floor,
                ..SpawnOptions::default()
            },
        ))
        .map(drop)
        .map_err(name),
        runtime
            .js
            .restore_with_limits(&snapshot, floor)
            .map(drop)
            .map_err(name),
        done.snapshot().map(drop).map_err(name),
    ]
    .map(|named| named.err().unwrap_or_else(|| "ok".into()));
    write!(out, "errors:{}|", names.join(","))?;
    Ok(())
}

/// A call from inside a host callback reaches the core, which refuses it as busy, so the
/// callback's thread never waits on its own lock.
fn reentrant(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    let holder = std::sync::Arc::new(std::sync::OnceLock::<Runtime>::new());
    let seen = std::sync::Arc::new(std::sync::Mutex::new(None::<String>));
    let (inner, noted) = (std::sync::Arc::clone(&holder), std::sync::Arc::clone(&seen));
    let runtime = Runtime::create(runtime::Create {
        clock: Some(zembed::Clock {
            wall: std::sync::Arc::new(move || {
                if let Some(runtime) = inner.get() {
                    let named = runtime.js.spawn("text(1)").map(drop).map_err(name);
                    let mut slot = noted
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    slot.get_or_insert(named.err().unwrap_or_else(|| "ok".into()));
                }
                77.0
            }),
            monotonic: std::sync::Arc::new(|| 1.0),
        }),
        tools: vec![runtime::javascript()],
        ..runtime::Create::default()
    })?;
    let runtime = holder.get_or_init(|| runtime);
    // A manual cell runs its first slice inside `spawn`, which holds the step lock.
    let cell = runtime.js.spawn("text(Date.now())")?;
    let text = match cell.state().events.first() {
        Some(Event::Output(Output::Text(text))) => text.clone(),
        _ => String::new(),
    };
    let named = seen
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .clone();
    write!(out, "reentrant:{text},{}|", named.unwrap_or_default())?;
    Ok(())
}

/// The variant an error names, without its value, and the cell's error inside `Driver`.
fn name(error: impl std::fmt::Debug) -> String {
    let text = format!("{error:?}");
    let inner = text.strip_prefix("Driver(").unwrap_or(&text);
    inner.split('(').next().unwrap_or_default().to_owned()
}

/// A run whose signal already fired ends with the core's cancelled result.
fn cancelled_run(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::create(runtime::Create {
        tools: vec![runtime::javascript()],
        ..runtime::Create::default()
    })?;
    let run = block(runtime.js.exec_with(
        "text('started')",
        runtime::Exec {
            cancel: Some(Box::pin(std::future::ready(()))),
            ..runtime::Exec::default()
        },
    ));
    let line = match run {
        Ok(_) => "ok",
        Err(RunError::Cancelled { output, logs }) if output.is_empty() && logs.is_empty() => {
            "cancelled"
        }
        Err(_) => "other",
    };
    write!(out, "cancel:{line}|")?;
    Ok(())
}

/// Dropping a waiting turn closes its session in the core.
fn abandoned_turn(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::new()?;
    let mut session = runtime.js.new_session()?;
    let turn = session.spawn("text(await tools.ask('a'))")?;
    assert_eq!(turn.state().status, Status::Waiting);
    drop(turn);
    let line = match session.spawn("text(1)") {
        Ok(_) => "ok",
        Err(Error::Closed) => "closed",
        Err(_) => "other",
    };
    write!(out, "session:{line}|")?;
    Ok(())
}

/// The live mount worker of the shared case: one file `/log`, a journal keyed by ID, and an epoch
/// check before the journal. Every answer lands later.
#[derive(Clone, Default)]
struct Journal {
    state: std::sync::Arc<std::sync::Mutex<JournalState>>,
}

#[derive(Default)]
struct JournalState {
    epoch: u32,
    file: runtime::files::live::Reply,
    entries: Vec<(runtime::files::live::Request, runtime::files::live::Reply)>,
    calls: Vec<String>,
}

impl runtime::files::live::Worker for Journal {
    fn binding(&self) -> runtime::files::live::Answer<runtime::files::live::Binding> {
        runtime::files::live::Answer::Later(Box::pin(async { Ok(journal_binding()) }))
    }

    fn claim(
        &self,
        _: Option<&runtime::files::live::Binding>,
        grants: runtime::files::live::Grants,
    ) -> runtime::files::live::Answer<u32> {
        let mut state = self.lock();
        let (read, write, max) = (grants.read, grants.write, grants.max_bytes);
        state.calls.push(format!("claim {read} {write} {max}"));
        state.epoch += 1;
        let epoch = state.epoch;
        runtime::files::live::Answer::Later(Box::pin(async move { Ok(epoch) }))
    }

    fn execute(
        &self,
        epoch: u32,
        request: &runtime::files::live::Request,
    ) -> runtime::files::live::Answer<runtime::files::live::Reply> {
        let result = self.effect(epoch, request);
        runtime::files::live::Answer::Later(Box::pin(async move { result }))
    }
}

impl Journal {
    fn lock(&self) -> std::sync::MutexGuard<'_, JournalState> {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    fn effect(
        &self,
        epoch: u32,
        request: &runtime::files::live::Request,
    ) -> Result<runtime::files::live::Reply, runtime::files::live::Refusal> {
        use runtime::files::live::{Op, Refusal, Reply};
        let mut state = self.lock();
        let op = format!("{:?}", request.op).to_lowercase();
        state
            .calls
            .push(format!("{op} {} {}", request.id, request.path));
        if epoch != state.epoch {
            return Err(Refusal::Fenced);
        }
        if let Some((prior, reply)) = state
            .entries
            .iter()
            .find(|(prior, _)| prior.id == request.id)
        {
            return if prior.op == request.op && prior.bytes == request.bytes {
                Ok(reply.clone())
            } else {
                Err(Refusal::Conflict)
            };
        }
        if request.op == Op::Replace && request.expected_revision != Some(state.file.revision) {
            return Err(Refusal::Conflict);
        }
        let mut bytes = if request.op == Op::Replace {
            Vec::new()
        } else {
            state.file.bytes.clone()
        };
        bytes.extend_from_slice(&request.bytes);
        let revision = state.file.revision + u32::from(request.op != Op::Read);
        state.file = Reply { bytes, revision };
        let reply = state.file.clone();
        state.entries.push((request.clone(), reply.clone()));
        Ok(reply)
    }
}

fn journal_binding() -> runtime::files::live::Binding {
    runtime::files::live::Binding {
        tenant: "team".into(),
        provider: "local".into(),
        workspace: "project".into(),
        incarnation: "one".into(),
    }
}

// A live mount's claims, fencing and saved replies, as the TypeScript case records them.
fn live(out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    use runtime::files::live::{Op, Reply, Request};
    use std::sync::Arc;
    let journal = Journal::default();
    journal.lock().file = Reply {
        bytes: b"A".to_vec(),
        revision: 1,
    };
    let runtime = Runtime::create(runtime::Create {
        tools: vec![
            runtime::javascript(),
            runtime::FsOptions {
                mounts: vec![(
                    "/w".into(),
                    Arc::new(
                        zembed::backends::live(16, journal.clone()).binding(journal_binding()),
                    ),
                )],
                ..Default::default()
            }
            .into(),
        ],
        ..Default::default()
    })?;
    let code = |result: Result<Reply, runtime::HostError>| match result {
        Ok(_) => "none".to_owned(),
        Err(error) => format!("{error:?}").to_lowercase(),
    };
    let shown = |reply: &Reply| {
        format!(
            "{}@{}",
            String::from_utf8_lossy(&reply.bytes),
            reply.revision
        )
    };
    let append = |id: &str, text: &str| Request {
        id: id.into(),
        path: "/w/log".into(),
        op: Op::Append,
        bytes: text.as_bytes().to_vec(),
        expected_revision: None,
    };
    let guest =
        block(runtime.js.exec(
            "try { await tools.fs.readFile('/w/log', 'utf8') } catch (e) { text(e.message) }",
        ))?;
    let first = block(runtime.fs.claim("/w"))?;
    let one = shown(&block(first.execute(&append("b", "B")))?);
    let stale = code(block(first.execute(&Request {
        id: "stale".into(),
        op: Op::Replace,
        expected_revision: Some(1),
        ..append("stale", "X")
    })));
    let second = block(runtime.fs.claim("/w"))?;
    let fenced = code(block(first.execute(&append("b", "B"))));
    let bulk = block(second.bulk(&[append("c", "C"), append("b", "B")]))?
        .iter()
        .map(shown)
        .collect::<Vec<_>>()
        .join(",");
    let reused = code(block(second.execute(&append("b", "D"))));
    let reader = runtime.scope(runtime::Scope {
        permissions: Some(runtime::files::Permissions {
            read: Some(vec!["/w".into()]),
            write: Some(Vec::new()),
            ..Default::default()
        }),
        ..Default::default()
    })?;
    let denied = code(block(
        block(reader.fs.claim("/w"))?.execute(&append("e", "E")),
    ));
    let text = match guest.output.first() {
        Some(Output::Text(text)) => text.clone(),
        _ => "none".into(),
    };
    let calls = journal.lock().calls.join(",");
    // A worker with only `execute` takes the core's epochs, and the core fences the old session.
    let epochs = Plain::default();
    let plain = Runtime::create(runtime::Create {
        tools: vec![
            runtime::FsOptions {
                mounts: vec![(
                    "/x".into(),
                    Arc::new(zembed::backends::live(16, epochs.clone())),
                )],
                ..Default::default()
            }
            .into(),
        ],
        ..Default::default()
    })?;
    let old = block(plain.fs.claim("/x"))?;
    let current = block(plain.fs.claim("/x"))?;
    let at_x = || Request {
        path: "/x/log".into(),
        ..append("x", "")
    };
    let core = code(block(old.execute(&at_x())));
    block(current.execute(&at_x()))?;
    let seen = epochs
        .0
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .iter()
        .map(u32::to_string)
        .collect::<Vec<_>>()
        .join(",");
    let line = format!(
        "guest:{text}|first:{one}|stale:{stale}|fenced:{fenced}|bulk:{bulk}|reused:{reused}\
         |reader:{denied}|calls:{calls}|core:{core},{seen}"
    );
    out.write_all(line.as_bytes())?;
    Ok(())
}

/// A live worker with only `execute`, which records each epoch it receives.
#[derive(Clone, Default)]
struct Plain(std::sync::Arc<std::sync::Mutex<Vec<u32>>>);

impl runtime::files::live::Worker for Plain {
    fn execute(
        &self,
        epoch: u32,
        _: &runtime::files::live::Request,
    ) -> runtime::files::live::Answer<runtime::files::live::Reply> {
        self.0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(epoch);
        runtime::files::live::Answer::Later(Box::pin(async {
            Ok(runtime::files::live::Reply {
                bytes: b"A".to_vec(),
                revision: 1,
            })
        }))
    }
}
