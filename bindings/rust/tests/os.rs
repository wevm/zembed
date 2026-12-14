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
    Call, Error, Event, ExecOptions, ExecResult, Language, Limits, Os, Output, SessionOptions,
    SpawnOptions, State, Status, TurnLimits, TurnOptions, json, os,
};

#[test]
fn machine_program_defaults() -> Result<(), os::HostError> {
    for owner in [
        Os::new()?,
        Os::with_program(os::fs())?,
        Os::with_program(os::javascript([].into()))?,
    ] {
        assert_eq!(owner.capabilities().languages, ["js"]);
        assert_eq!(owner.capabilities().host_tools, Vec::<String>::new());
        assert_eq!(
            wait(owner.js.exec("text(42)"))?.output,
            [Output::Text("42".into())]
        );
        owner
            .fs
            .write_file(b"log", b"private", os::files::Mode::Create)?;
        assert_eq!(owner.fs.read_file(b"log", None)?, b"private");
    }
    let empty = Os::create_lite(os::Create::default())?;
    assert_eq!(empty.capabilities().languages, Vec::<String>::new());
    assert_eq!(empty.fs.read_file(b"log", None), Err(os::HostError::Denied));
    Ok(())
}

#[test]
fn private_volume_transcript() -> Result<(), os::HostError> {
    use os::files::{Commit, Permissions, Target};
    let os = Os::create_lite(os::Create {
        files: vec![("/work/log".into(), b"A".to_vec())],
        programs: vec![os::fs()],
        ..Default::default()
    })?;
    assert_eq!(os.capabilities().languages, Vec::<String>::new());
    assert!(matches!(os.js.spawn("text(1)"), Err(Error::Denied)));
    let reader = os.scope(os::Scope {
        permissions: Some(Permissions {
            read: vec!["/work".into()],
            ..Default::default()
        }),
        ..Default::default()
    })?;
    let first = reader
        .scope(os::Scope::default())?
        .fs
        .read_text("log", None)?;
    assert_eq!(first.text, "A");
    assert_eq!(
        reader.fs.edit(&first.file, "A", "X", false),
        Err(os::HostError::Denied)
    );
    assert_eq!(
        reader.fs.append_file(b"log", b"B"),
        Err(os::HostError::Denied)
    );
    let bare = reader.scope(os::Scope {
        permissions: Some(Permissions::default()),
        ..Default::default()
    })?;
    assert_eq!(bare.fs.read_text("log", None), Err(os::HostError::Denied));
    assert!(matches!(
        reader.scope(os::Scope {
            permissions: Some(Permissions {
                write: vec!["/work".into()],
                ..Default::default()
            }),
            ..Default::default()
        }),
        Err(os::HostError::Denied)
    ));
    assert_eq!(reader.fs.read_text("log", None)?, first);
    let peer = os.scope(os::Scope::default())?;
    assert!(matches!(
        peer.fs.append_file(b"/work/log", b"B")?,
        Commit::Committed { .. }
    ));
    assert_eq!(os.fs.edit(&first.file, "A", "X", false)?, Commit::Conflict);
    let second = reader.fs.read_text("log", None)?;
    assert_eq!(second.text, "AB");
    assert_ne!(first.file.version, second.file.version);
    let fresh = os.fs.edit(&second.file, "A", "X", false)?;
    assert_eq!(reader.fs.read_file(b"log", None)?, b"XB");
    let current = reader.fs.read_text("log", None)?;
    assert!(current.file.whole);
    assert_eq!(
        fresh,
        Commit::Committed {
            paths: [b"/work/log".to_vec()],
            version: current.file.version.clone()
        }
    );
    let reset = os.fs.write_text(Target::File(&current.file), "A")?;
    assert_eq!(os.fs.edit(&first.file, "A", "X", false)?, Commit::Conflict);
    let reverted = reader.fs.read_text("log", None)?;
    assert_eq!(reverted.text, "A");
    assert_eq!(
        reset,
        Commit::Committed {
            paths: [b"/work/log".to_vec()],
            version: reverted.file.version
        }
    );
    assert!(matches!(
        os.fs.write_text(Target::Path("lines"), "A\nA")?,
        Commit::Committed { .. }
    ));
    assert_eq!(
        os.fs.write_text(Target::Path("lines"), "B")?,
        Commit::Conflict
    );
    let line = reader.fs.read_text("lines", Some((2, 1)))?;
    assert!(!line.file.whole);
    assert!(!line.truncated);
    assert!(matches!(
        os.fs.edit(&line.file, "A", "X", false)?,
        Commit::Committed { .. }
    ));
    assert_eq!(reader.fs.read_text("lines", None)?.text, "A\nX");
    os.close();
    assert_eq!(reader.fs.read_text("log", None), Err(os::HostError::Closed));
    Ok(())
}

#[test]
fn private_reads_own_split_ranges_through_eof() -> Result<(), os::HostError> {
    use os::files::Mode;
    // Split one scalar across two 192 KiB slabs. The last read requests more than remains.
    let prefix = "x".repeat((192 << 10) - 2);
    let contents = format!("{prefix}🦀\nlast");
    let os = Os::create_lite(os::Create {
        files: vec![("/work/data".into(), contents.as_bytes().to_vec())],
        programs: vec![os::fs()],
        ..Default::default()
    })?;
    let text = os.fs.read_text("data", Some((1, 1)))?;
    let bytes = os
        .fs
        .read_file(b"data", Some((prefix.len() as u64, u32::MAX)))?;
    os.fs.write_file(b"data", b"short", Mode::Replace)?;
    os.close();
    assert_eq!(bytes, "🦀\nlast".as_bytes());
    assert_eq!(text.text, format!("{prefix}🦀\n"));
    assert_eq!(text.file.end_byte, (192 << 10) + 3);
    Ok(())
}

#[test]
fn private_writers_share_one_version() -> Result<(), os::HostError> {
    use os::files::{Commit, Mode};
    let os = Os::create(os::Create {
        programs: vec![os::fs(), os::javascript([].into())],
        ..Default::default()
    })?;
    os.fs.write_file(b"log", b"start", Mode::Create)?;
    let before = os.fs.read_text("log", None)?;
    let a = os.scope(os::Scope::default())?;
    let b = os.scope(os::Scope::default())?;
    let (one, two) = thread::scope(|s| {
        let first = s.spawn(|| a.fs.edit(&before.file, "start", "left", false));
        let other = b.fs.edit(&before.file, "start", "right", false);
        (first.join(), other)
    });
    let one = one.map_err(|_| os::HostError::Unsupported)??;
    let two = two?;
    let text = match (one, two) {
        (Commit::Committed { .. }, Commit::Conflict) => "left",
        (Commit::Conflict, Commit::Committed { .. }) => "right",
        _ => return Err(os::HostError::Unsupported),
    };
    assert_eq!(os.fs.read_text("log", None)?.text, text);
    Ok(())
}

#[test]
fn reuse_discards_guest_state_and_preserves_order() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::new()?;
    let prior = os
        .js
        .spawn("globalThis.x=7; store('n',9); await tools.left(3)")?;
    assert_eq!(prior.state().status, Status::Waiting);
    let mut next = os.js.spawn_reusing(
        SpawnOptions::from("store('n',typeof x+typeof load('n')); text(await tools.right(4))"),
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
    let limited = os.js.spawn_reusing(
        SpawnOptions::from("for (let i=0;i<100;i++) text(i)").slice(1),
        Some(next),
    )?;
    assert_eq!(limited.state().status, Status::Paused);
    Ok(())
}

#[test]
fn drain_single_effects_across_reuse() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::new()?;
    let mut previous = None;
    for label in ["é", "😃"] {
        let tools = serde_json::value::to_raw_value(&json!([label]))?;
        let mut cell = os.js.spawn_reusing(
            SpawnOptions::from(r#"store('k', await tools['a"b']({label: ALL_TOOLS[0]}))"#)
                .all_tools(&tools),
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
fn wait_restore_and_reject() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::new()?;
    let mut cell = os.js.spawn(SpawnOptions {
        language: Language::Ts,
        stored: [("n".into(), json!(3))].into(),
        ..SpawnOptions::from(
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
    let mut cell = os.js.restore(&snapshot)?;
    snapshot.pop();
    assert!(matches!(os.js.restore(&snapshot), Err(Error::Restore)));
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
fn paused_restore_recovers_outstanding_sibling() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::new()?;
    let mut cell = os.js.spawn(
        SpawnOptions::from(
            "text('once'); const b=tools.b(); await tools.a();
             for(let i=0;i<5000;i++){} text(await b)",
        )
        .slice(1000),
    )?;
    assert_eq!(cell.state().status, Status::Waiting);
    assert_eq!(cell.resolve(2, json!(null))?.status, Status::Paused);
    assert_eq!(cell.state().events, Vec::<Event>::new());
    let mut restored = os.js.restore(&cell.snapshot()?)?;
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

mod network {
    use super::{Arc, Duration, Instant, Os, Output, os, pending, wait};
    use os::net::{
        Claim, Effect, Error, Fetch, Hop, Host, Method, Options, Reply, Request, Response,
    };
    use std::sync::{Mutex, MutexGuard, PoisonError};

    type Answer = Result<Reply, Error>;

    #[derive(Default)]
    struct Local {
        deadline: Mutex<Option<Instant>>,
        journal: Mutex<Vec<(Effect, Option<Answer>)>>,
        sent: Mutex<Vec<Hop>>,
    }

    fn lock<T>(value: &Mutex<T>) -> MutexGuard<'_, T> {
        value.lock().unwrap_or_else(PoisonError::into_inner)
    }

    impl Host for Local {
        fn binding(&self) -> &'static str {
            "local"
        }
        fn methods(&self) -> &[Method] {
            &[Method::Get, Method::Post]
        }

        fn claim(&self, key: &Effect) -> Claim {
            let mut journal = lock(&self.journal);
            for (old, outcome) in journal.iter() {
                if old.id == key.id && old.hop == key.hop {
                    if key != old {
                        return Claim::Conflict;
                    }
                    return outcome.clone().map_or(Claim::Uncertain, Claim::Saved);
                }
            }
            journal.push((key.clone(), None));
            Claim::Fresh
        }

        fn finish(&self, key: &Effect, outcome: &Answer) -> bool {
            let mut journal = lock(&self.journal);
            let Some((_, answer)) = journal.iter_mut().find(|(old, _)| old == key) else {
                return false;
            };
            answer.replace(outcome.clone()).is_none()
        }

        fn fetch(&self, hop: Hop, deadline: Instant) -> Fetch<'_> {
            *lock(&self.deadline) = Some(deadline);
            let url = hop.url.clone();
            lock(&self.sent).push(hop);
            Box::pin(async move {
                let location = match url.as_str() {
                    "https://local.test/start" => "end",
                    "https://local.test/away" => "https://other.test/",
                    "https://local.test/wait" => return pending().await,
                    "https://local.test/error" => return Err(Error::Transport),
                    "https://local.test/fields" => {
                        return Ok(Reply {
                            headers: vec![("x".into(), String::new()); 65],
                            ..not_found()
                        });
                    }
                    "https://local.test/bound" | "https://local.test/over" => {
                        // HTTP/2 and the header name consume seven bytes. Each accented letter uses two.
                        let extra = usize::from(url.ends_with("over"));
                        return Ok(Reply {
                            protocol: "HTTP/2".into(),
                            reason: "a".repeat(1 + extra),
                            headers: vec![("x".into(), "é".repeat(8188))],
                            ..not_found()
                        });
                    }
                    _ => return Ok(not_found()),
                };
                Ok(Reply {
                    protocol: "HTTP/2".into(),
                    status: 307,
                    reason: String::new(),
                    headers: vec![("Location".into(), location.into())],
                    body: vec![1],
                })
            })
        }
    }

    fn not_found() -> Reply {
        Reply {
            protocol: "HTTP/1.1".into(),
            status: 404,
            reason: "Not Found".into(),
            headers: vec![("X".into(), "a".into()), ("X".into(), "b".into())],
            body: vec![0, 255],
        }
    }

    fn create(host: &Arc<Local>) -> os::Create {
        os::Create {
            net: Some(host.clone()),
            permissions: Some(os::Permissions {
                net: vec!["local.test".into(), "other.test".into()],
                ..Default::default()
            }),
            ..Default::default()
        }
    }

    #[test]
    fn redirects_replay_each_plan() -> Result<(), Box<dyn std::error::Error>> {
        let host = Arc::new(Local::default());
        let argv = [
            "curl",
            "-L",
            "--data-binary",
            "@-",
            "https://local.test/start",
        ]
        .map(String::from);
        for _ in 0..2 {
            let os = Os::create_lite(create(&host))?;
            let mut options = Options::new("upload");
            options.max_response_bytes = 3;
            options.max_request_bytes = 4;
            assert_eq!(
                wait(os.net.command(&argv, &[0, 255], options))?,
                Response {
                    reply: not_found(),
                    url: "https://local.test/end".into(),
                    redirects: 1
                }
            );
        }
        let os = Os::create_lite(create(&host))?;
        assert_eq!(
            wait(
                os.net
                    .request(Request::get("https://local.test/"), Options::new("upload"))
            ),
            Err(Error::Conflict)
        );
        assert_eq!(
            lock(&host.sent)
                .iter()
                .map(|h| (h.method, h.body.clone(), h.max_response_bytes))
                .collect::<Vec<_>>(),
            [
                (Method::Post, vec![0, 255], 3),
                (Method::Post, vec![0, 255], 2)
            ]
        );
        let journal = lock(&host.journal);
        assert_eq!(journal.len(), 2);
        for (index, (effect, answer)) in journal.iter().enumerate() {
            assert_eq!(effect.hop as usize, index);
            assert_eq!(effect.binding, "local");
            assert_eq!(effect.id, "upload");
            assert!(std::str::from_utf8(&effect.plan)?.contains(r#""body":"00ff""#));
            assert!(answer.is_some());
        }
        Ok(())
    }

    #[test]
    fn scope_denies_before_dispatch() -> Result<(), os::HostError> {
        let host = Arc::new(Local::default());
        let empty = Os::create(os::Create {
            net: Some(host.clone()),
            ..Default::default()
        })?;
        assert_eq!(
            wait(
                empty
                    .net
                    .request(Request::get("https://local.test/"), Options::new("empty"))
            ),
            Err(Error::Denied)
        );
        let os = Os::create_lite(create(&host))?;
        let view = os.scope(os::Scope {
            permissions: Some(os::Permissions {
                net: vec!["local.test".into()],
                ..Default::default()
            }),
            ..Default::default()
        })?;
        assert_eq!(view.capabilities().net.methods, [Method::Get, Method::Post]);
        let bare = view.scope(os::Scope {
            permissions: Some(os::Permissions::default()),
            ..Default::default()
        })?;
        assert_eq!(bare.capabilities().net, os::net::Capabilities::default());
        assert!(matches!(
            bare.scope(os::Scope {
                permissions: create(&host).permissions,
                ..Default::default()
            }),
            Err(os::HostError::Denied)
        ));
        for url in [
            "https://sub.local.test/",
            "https://u@local.test/",
            "https://local.test:81/",
            "http://local.test/",
        ] {
            assert_eq!(
                wait(view.net.request(Request::get(url), Options::new("bad"))),
                Err(Error::Denied)
            );
        }
        let mut request = Request::get("https://local.test/away");
        request.method = Method::Put;
        assert_eq!(
            wait(view.net.request(request.clone(), Options::new("put"))),
            Err(Error::Unsupported)
        );
        assert!(lock(&host.journal).is_empty());
        request.method = Method::Get;
        request.follow = true;
        assert_eq!(
            wait(view.net.request(request, Options::new("away"))),
            Err(Error::Denied)
        );
        assert_eq!(lock(&host.sent).len(), 1);
        Ok(())
    }

    #[test]
    fn bounded_guest_get() -> Result<(), os::HostError> {
        let host = Arc::new(Local::default());
        let os = Os::create(create(&host))?;
        let source = "text((await tools.fetch('https://local.test/')).body)";
        assert_eq!(
            wait(os.js.exec(source))?.status,
            os::Outcome::Failed(os::Reason::PermissionDenied)
        );
        let exec = |source| os::Exec {
            network_id: Some("run"),
            source,
            ..Default::default()
        };
        assert_eq!(
            wait(os.js.exec(exec(
                "await tools.fetch({method:'POST',url:'https://local.test/'})"
            )))?
            .status,
            os::Outcome::Failed(os::Reason::Guest)
        );
        assert!(lock(&host.sent).is_empty());
        for _ in 0..2 {
            assert_eq!(
                wait(os.js.exec(exec(source)))?,
                os::Receipt {
                    status: os::Outcome::Exited(0),
                    output: vec![Output::Text("[0,255]".into())]
                }
            );
        }
        assert_eq!(lock(&host.sent).len(), 1);
        assert_eq!(
            lock(&host.journal).first().map(|r| r.0.id.clone()),
            Some(r#"["run",1]"#.into())
        );
        Ok(())
    }

    #[test]
    fn guest_fetch_scope_and_identity() -> Result<(), os::HostError> {
        let host = Arc::new(Local::default());
        let os = Os::create(create(&host))?;
        let bare = os.scope(os::Scope {
            permissions: Some(os::Permissions::default()),
            tools: Some(vec!["fetch".into()]),
            ..Default::default()
        })?;
        assert_eq!(bare.capabilities().host_tools, Vec::<String>::new());
        assert!(matches!(
            bare.scope(os::Scope::default().tools(vec!["fetch".into()])),
            Err(os::HostError::Denied)
        ));
        let source = "text((await tools.fetch('https://local.test/')).status)";
        for id in ["", "a\"b", "a\\b", "\x1f", "\x7f", "é", &"x".repeat(241)] {
            let receipt = wait(os.js.exec(os::Exec {
                network_id: Some(id),
                source,
                ..Default::default()
            }))?;
            assert_eq!(
                receipt.status,
                os::Outcome::Failed(os::Reason::PermissionDenied)
            );
        }
        assert!(lock(&host.journal).is_empty());
        assert_eq!(
            wait(os.js.exec(os::Exec {
                network_id: Some(&" ~".repeat(120)),
                source,
                ..Default::default()
            }))?
            .output,
            [Output::Text("404".into())]
        );
        Ok(())
    }

    #[test]
    fn guest_fetch_spends_one_attempt_per_run() -> Result<(), os::HostError> {
        let host = Arc::new(Local::default());
        let checkpoint = Arc::new(Mutex::new(None));
        let marker = checkpoint.clone();
        let js = os::JavaScriptOptions::default().tool("mark", move |_, value| {
            *lock(&marker) = Some(Instant::now());
            async move { Ok(value) }
        });
        let os = Os::create(os::Create {
            programs: vec![js.into()],
            ..create(&host)
        })?;
        for (id, first, expected) in [
            (
                "invalid",
                "await tools.fetch({}).catch(e=>e.message)",
                "invalid",
            ),
            ("parallel", "tools.fetch(url).then(r=>r.status)", "404"),
        ] {
            let source = format!(
                "await tools.mark(0); const url='https://local.test/';
                 const a={first}; const b=tools.fetch(url).catch(e=>e.message);
                 text(await a); text(await b)"
            );
            let start = Instant::now();
            assert_eq!(
                wait(os.js.exec(os::Exec {
                    network_id: Some(id),
                    source: &source,
                    ..Default::default()
                }))?,
                os::Receipt {
                    status: os::Outcome::Exited(0),
                    output: vec![Output::Text(expected.into()), Output::Text("limit".into())]
                }
            );
            if id == "invalid" {
                assert!(lock(&host.journal).is_empty());
            } else {
                let budget = Duration::from_secs(10);
                assert!(lock(&host.deadline).is_some_and(|d| d >= start + budget
                    && lock(&checkpoint).is_some_and(|mark| d <= mark + budget)));
            }
        }
        assert_eq!(lock(&host.journal).len(), 1);
        assert_eq!(lock(&host.sent).len(), 1);
        Ok(())
    }

    #[test]
    fn bounded_response_metadata() -> Result<(), Box<dyn std::error::Error>> {
        let host = Arc::new(Local::default());
        let os = Os::create(create(&host))?;
        let get = |name| {
            wait(os.net.request(
                Request::get(format!("https://local.test/{name}")),
                Options::new(name),
            ))
        };
        assert_eq!(get("bound")?.reply.status, 404);
        for name in ["over", "fields"] {
            assert_eq!(get(name), Err(Error::Limit));
            assert_eq!(get(name), Err(Error::Limit));
        }
        assert_eq!(get("error"), Err(Error::Transport));
        assert_eq!(get("error"), Err(Error::Transport));
        assert_eq!(lock(&host.sent).len(), 4);
        Ok(())
    }

    #[test]
    fn limits_and_interruption() -> Result<(), os::HostError> {
        let host = Arc::new(Local::default());
        let os = Os::create(create(&host))?;
        let start = Request {
            follow: true,
            ..Request::get("https://local.test/start")
        };
        let mut options = Options::new("size");
        options.max_response_bytes = 2;
        assert_eq!(
            wait(os.net.request(start.clone(), options)),
            Err(Error::Limit)
        );
        let mut options = Options::new("redirect");
        options.max_redirects = 0;
        assert_eq!(wait(os.net.request(start, options)), Err(Error::Redirect));
        let wait_url = Request::get("https://local.test/wait");
        let mut options = Options::new("cancel");
        options.cancel = Some(Box::pin(std::future::ready(())));
        assert_eq!(
            wait(os.net.request(wait_url.clone(), options)),
            Err(Error::Cancelled)
        );
        let mut options = Options::new("late");
        options.deadline = Some(Instant::now());
        assert_eq!(
            wait(os.net.request(wait_url.clone(), options)),
            Err(Error::Timeout)
        );
        assert_eq!(lock(&host.sent).len(), 3);
        let mut options = Options::new("cut");
        options.timeout_ms = 50;
        assert_eq!(
            wait(os.net.request(wait_url.clone(), options)),
            Err(Error::Timeout)
        );
        assert_eq!(
            wait(os.net.request(wait_url, Options::new("cut"))),
            Err(Error::Uncertain)
        );
        assert_eq!(lock(&host.sent).len(), 4);
        Ok(())
    }
}

#[test]
fn machine_scopes_and_stops() -> Result<(), os::HostError> {
    let os = Os::with_tool("price", |id, input| async move {
        if input == "missing" {
            return Err(format!("Unknown item in call {id}").into());
        }
        Ok(json!(21))
    })?;
    let view = os.scope(os::Scope {
        programs: Some(vec!["js".into()]),
        ..Default::default()
    })?;
    let bare = view.scope(os::Scope::default().tools(vec![]))?;
    assert_eq!(
        bare.capabilities(),
        &os::Capabilities {
            net: os::net::Capabilities::default(),
            languages: vec!["js".into()],
            host_tools: vec![],
        }
    );
    assert!(matches!(
        bare.scope(os::Scope::default().tools(vec!["price".into()])),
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
        wait(
            view.js
                .exec(os::Exec::from("await tools.price()").tools(vec![]))
        )?,
        os::Receipt {
            status: os::Outcome::Failed(os::Reason::PermissionDenied),
            output: vec![],
        }
    );
    for (source, text) in [
        ("globalThis.x=1;text(2 * await tools.price())", "42"),
        (
            "text(await tools.price('missing').catch(e => e.message))",
            "Unknown item in call 1",
        ),
        (
            "text([typeof x,Date.now(),performance.now()])",
            "[\"undefined\",0,0]",
        ),
    ] {
        assert_eq!(
            wait(view.js.exec(source))?,
            os::Receipt {
                status: os::Outcome::Exited(0),
                output: vec![Output::Text(text.into())],
            }
        );
    }
    assert_eq!(
        wait(bare.js.exec("await tools.price()"))?,
        os::Receipt {
            status: os::Outcome::Failed(os::Reason::PermissionDenied),
            output: vec![],
        }
    );
    Ok(())
}

#[test]
fn machine_limits_differ_from_guest_errors() -> Result<(), os::HostError> {
    let os = Os::new()?;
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
            wait(bare.js.exec(source))?,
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
    let owner = Os::with_tool("hold", move |_, _| {
        assert!(tx.try_send(()).is_ok());
        pending()
    })?;
    let view = owner.scope(os::Scope::default())?;
    thread::scope(|scope| {
        scope.spawn(|| {
            assert_eq!(
                wait(view.js.exec("await tools.hold()")),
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

#[test]
fn session_listeners_detach_and_release_captures() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::new()?;
    let mut session = os.js.new_session()?;
    let (send, recv) = std::sync::mpsc::sync_channel(6);
    let observe = |tag| {
        let send = send.clone();
        move |event: &Event| {
            assert!(
                send.try_send((tag, matches!(event, Event::Output(_))))
                    .is_ok()
            );
        }
    };
    let first = session.on(zembed::EventKind::Text, observe('a'));
    let second = session.on(zembed::EventKind::All, observe('b'));
    wait(session.exec(ExecOptions::from("store('x', 1); text(2)").on_event(observe('c'))))?;
    drop(first);
    wait(session.exec("text(3)"))?;
    drop(send);
    drop(session);
    assert_eq!(
        recv.try_iter().collect::<Vec<_>>(),
        [
            ('b', false),
            ('c', false),
            ('a', true),
            ('b', true),
            ('c', true),
            ('b', true),
        ]
    );
    assert_eq!(
        recv.try_recv(),
        Err(std::sync::mpsc::TryRecvError::Disconnected)
    );
    drop(second);
    Ok(())
}

#[test]
fn session_exec_preserves_bindings_and_reports_only_turn_writes()
-> Result<(), Box<dyn std::error::Error>> {
    let os = Os::with_tool("echo", |_, input| async move { Ok(input) })?;
    let mut session = os
        .js
        .session()
        .create(SessionOptions::default().stored([("seed".into(), json!(3))].into()))?;
    let mut stores = Vec::new();
    let first = wait(
        session.exec(
            ExecOptions::from(
                "let n: number = await tools.echo(load('seed'));
                 const bump = () => ++n; store('a', bump())",
            )
            .language(Language::Ts)
            .on_event(|event| {
                if let Event::Store { key, value } = event {
                    stores.push((key.clone(), value.clone()));
                }
            }),
        ),
    )?;
    assert_eq!(stores, [("a".into(), json!(4))]);
    assert_eq!(
        first,
        ExecResult {
            status: Status::Done,
            output: vec![],
            stored: [("a".into(), json!(4))].into(),
            error: None,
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
    let mut restored = os.js.session().restore(&session.snapshot()?)?;
    assert!(restored.current().is_none());
    let next = wait(restored.exec("text(load('a')); store('b', bump())"))?;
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
fn session_restores_active_turn_without_replay() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::new()?;
    let mut session = os.js.new_session()?;
    let mut active = session.spawn(TurnOptions {
        limits: TurnLimits {
            slice: 500,
            ..Default::default()
        },
        ..TurnOptions::from("let n=0; for(let i=1;i<=5000;i++) n+=i; n+=await tools.offset(1)")
    })?;
    assert_eq!(active.state().status, Status::Paused);
    let paused = active.snapshot()?;
    drop(active);
    assert_eq!(session.snapshot(), Err(Error::SessionUnavailable));
    assert!(matches!(session.spawn(""), Err(Error::SessionUnavailable)));
    assert!(matches!(os.js.restore(&paused), Err(Error::Restore)));
    let mut restored = os.js.session().restore(&paused)?;
    let mut active = restored.current().ok_or(Error::SessionUnavailable)?;
    for _ in 0..256 {
        if active.proceed()?.status != Status::Paused {
            break;
        }
    }
    assert_eq!(active.state().status, Status::Waiting);
    let mut waiting = os.js.session().restore(&active.snapshot()?)?;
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
                omitted: false
            }],
        }
    );
    assert_eq!(current.resolve(2, 42), Err(Error::UnknownCall));
    assert_eq!(current.resolve(1, 42)?.status, Status::Done);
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
    let os = Os::new()?;
    let mut session = os.js.session().create(SessionOptions {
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
            ..TurnOptions::from("for(let i=0;i<50000;i++) {}")
        },
        ..Default::default()
    }))?;
    assert_eq!(result.status, Status::Failed);
    assert_eq!(session.snapshot(), Err(Error::SessionUnavailable));
    assert!(matches!(session.spawn(""), Err(Error::SessionUnavailable)));
    let mut restored = os.js.session().restore(&before)?;
    assert_eq!(
        restored.spawn("text(42)")?.state().events,
        [Event::Output(Output::Text("42".into()))]
    );
    Ok(())
}

#[test]
fn session_tools_only_narrow() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::with_tool("echo", |_, input| async move { Ok(input) })?;
    let script = "text(await tools.echo(7).catch(e=>e.message));
                  text(await tools.other().catch(e=>e.message))";
    let mut session = os.js.new_session()?;
    for (allow, first) in [
        (None, "7"),
        (Some(vec![]), "Unknown tool: echo"),
        (Some(vec!["echo".into(), "other".into()]), "7"),
    ] {
        let result = wait(session.exec(ExecOptions {
            allowed_tools: allow,
            ..ExecOptions::from(script)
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
    Ok(())
}

#[test]
fn machine_budgets_survive_zero_and_restore() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::create(os::Create {
        programs: vec![
            os::JavaScriptOptions {
                limits: Limits {
                    max_checks: 1,
                    ..Default::default()
                },
                storage_bytes: Some(1),
                ..Default::default()
            }
            .into(),
        ],
        ..Default::default()
    })?;
    let script = "for(let i=0;i<100000;i++){} text(1)";
    for max_checks in [0, 10, Limits::default().max_checks] {
        let mut session = os.js.new_session()?;
        let result = wait(session.exec(ExecOptions {
            spawn: TurnOptions {
                limits: TurnLimits {
                    max_checks,
                    ..Default::default()
                },
                ..TurnOptions::from(script)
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
    let other = Os::new()?;
    let mut prior = other
        .js
        .spawn(format!("await tools.a(); {script}").as_str())?;
    let mut restored = os.js.restore(&prior.snapshot()?)?;
    assert_eq!(restored.state().events, []);
    assert_eq!(restored.resolve(1, json!(null))?.status, Status::Failed);
    let full = os.js.spawn(SpawnOptions {
        storage_bytes: 200,
        ..SpawnOptions::from("store('x', 1)")
    })?;
    assert_eq!(full.state().status, Status::Failed);
    assert!(matches!(
        os.js.spawn(SpawnOptions {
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
fn synchronous_sources_follow_the_cell() -> Result<(), Box<dyn std::error::Error>> {
    use zembed::{Clock, Grants, Sandbox};
    let os = Os::create(os::Create {
        programs: vec![
            os::JavaScriptOptions {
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
            }
            .into(),
        ],
        ..Default::default()
    })?;
    let mut cell = os.js.spawn(SpawnOptions::from(
        "await tools.resume(); text([Date.now(), performance.now(),
        Math.random(), crypto.getRandomValues(new Uint8Array(1))[0]])",
    ))?;
    let mut restored =
        os.js
            .restore_scoped(&cell.snapshot()?, Limits::default(), Grants::default())?;
    assert_eq!(restored.state().events, []);
    let state = restored.resolve(1, json!(null))?;
    assert_eq!(state.status, Status::Done, "{state:?}");
    assert_eq!(
        state.events,
        [Event::Output(Output::Text("[1234,17,0.25,9]".into()))]
    );
    let restricted = os.js.spawn_reusing(
        SpawnOptions {
            sandbox: Grants {
                bytes: Some(false),
                ..Default::default()
            },
            ..SpawnOptions::from(
                "try { crypto.getRandomValues(new Uint8Array(1)) } catch { text(Date.now()) }",
            )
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
fn workspace_roots_and_environment_only_narrow() -> Result<(), Box<dyn std::error::Error>> {
    use zembed::{Grants, Sandbox};
    let os = Os::create(os::Create {
        programs: vec![
            os::JavaScriptOptions {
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
            }
            .into(),
        ],
        ..Default::default()
    })?;
    let cell = os.js.spawn(SpawnOptions {
        sandbox: Grants {
            env: Some(vec!["KEEP".into(), "MISSING".into()]),
            read: Some(vec!["/".into()]),
            write: Some(vec![]),
            ..Default::default()
        },
        ..SpawnOptions::from(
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
fn concurrent_tools_and_timers() -> Result<(), Box<dyn std::error::Error>> {
    // A session drains the loser of Promise.race before the next turn can start.
    let slow = |_, _| {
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
    let os = Os::with_program(
        os::JavaScriptOptions::default()
            .tool("slow", slow)
            .tool("echo", |_, input| async move { Ok(input) }),
    )?;
    let mut session = os
        .js
        .session()
        .create(SessionOptions::default().stored([("seed".into(), json!(9))].into()))?;
    let result = wait(session.exec(
        r"
            const timer = setTimeout(() => text('bad'), 1000);
            const winner = await Promise.race([tools.slow(), tools.echo(load('seed'))]);
            clearTimeout(timer); store('answer', winner);
            await new Promise(resolve => setTimeout(resolve, 2));
            text(load('answer')); image('data:image/png;base64,AA==');
            try { await tools.missing() } catch (e) { text(e.message) }
        ",
    ))?;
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
fn output_budget_spans_reports() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::with_tool("next", |_, _| async { Ok(json!(null)) })?;
    let mut session = os.js.new_session()?;
    let result = wait(session.exec(
        "const s='x'.repeat(1048576);
         for(let i=0;i<16;i++){text(s); await tools.next()} text('!')",
    ))?;
    assert_eq!(result.status, Status::Failed);
    assert_eq!(result.output.len(), 16);
    assert_eq!(
        result.error.map(|e| e.message),
        Some("Output exceeds 16 MiB.".into())
    );
    Ok(())
}

#[test]
fn cancellation_and_limits() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::new()?;
    let mut first = true;
    let mut session = os.js.new_session()?;
    let result = wait(session.exec(ExecOptions {
        cancel: Some(Box::pin(poll_fn(move |_| {
            if std::mem::take(&mut first) {
                Poll::Pending
            } else {
                Poll::Ready(())
            }
        }))),
        ..ExecOptions::from("for (;;) {}")
    }));
    assert_eq!(result, Err(Error::Canceled));
    let mut session = os.js.new_session()?;
    let result =
        wait(session.exec("for(let i=0;i<257;i++) tools.f(i); await new Promise(()=>{});"));
    let result = result?;
    assert_eq!(result.status, Status::Failed);
    assert_eq!(
        result.error.map(|e| e.message),
        Some("More than 256 pending calls.".into())
    );
    let stalled = os.js.spawn("await new Promise(()=>{})")?;
    assert_eq!(stalled.state().status, Status::Failed);
    assert!(stalled.state().error.is_some());
    assert!(matches!(
        os.js.spawn("setTimeout(() => {}, 4294967296)"),
        Err(Error::TimerLimit)
    ));
    let full = os.js.spawn(SpawnOptions {
        storage_bytes: 1,
        ..SpawnOptions::from("store('x', 1)")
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
