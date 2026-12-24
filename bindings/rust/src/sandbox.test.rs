//! Drive owners, views, custom tools and shared budgets through the public `Sandbox`.
#[path = "support.test.rs"]
mod support;

use std::{
    future::{Future, pending},
    task::{Context, Poll, Waker},
    thread,
    time::Duration,
};
use support::{Block, wait};
use zembed::{
    Error, ExecOptions, Limits, Output, RunError, Sandbox, SpawnOptions, Status, TurnLimits,
    TurnOptions, json, sandbox,
};

#[test]
fn machine_tool_defaults() -> Result<(), Box<dyn std::error::Error>> {
    for owner in [
        Sandbox::new()?,
        Sandbox::with_tool(sandbox::fs())?,
        Sandbox::with_tool(sandbox::javascript())?,
    ] {
        assert_eq!(owner.capabilities().languages, ["js"]);
        assert_eq!(owner.capabilities().tools, Vec::<String>::new());
        assert_eq!(
            wait(owner.js.exec("const n: number = 42; text(n)"))?.output,
            [Output::Text("42".into())]
        );
        owner
            .fs
            .write_file(b"log", b"private", sandbox::files::Mode::Create)
            .block()?;
        assert_eq!(owner.fs.read_file(b"log", None).block()?, b"private");
    }
    let plain = Sandbox::with_tool(sandbox::JavaScriptOptions {
        typescript: false,
        ..Default::default()
    })?;
    assert!(matches!(
        wait(plain.js.exec("const n: number = 42; text(n)")),
        Err(RunError::Failed { error, output, .. }) if error.message.starts_with("SyntaxError")
            && output.is_empty()
    ));
    let empty = Sandbox::create_lite(sandbox::Create::default())?;
    assert_eq!(empty.capabilities().languages, Vec::<String>::new());
    assert_eq!(
        empty.fs.read_file(b"log", None).block(),
        Err(sandbox::HostError::Denied)
    );
    Ok(())
}

#[test]
fn tool_registration_rejects_ambiguous_routes() {
    let echo = |_, input| async move { Ok(input) };
    for tool in [
        sandbox::tool("market"),
        sandbox::tool("fs").action("echo", echo),
        sandbox::tool("invoke").action("echo", echo),
        sandbox::tool("revoke").action("echo", echo),
        sandbox::tool("then").action("echo", echo),
        sandbox::tool("market").action("a.b", echo),
        sandbox::tool("market").action("constructor", echo),
        sandbox::tool("market")
            .action("echo", echo)
            .action("echo", echo),
        sandbox::javascript().action("echo", echo),
    ] {
        assert!(matches!(
            Sandbox::with_tool(tool),
            Err(sandbox::HostError::Unsupported)
        ));
    }
}

#[test]
fn declarations_cover_granted_tools_and_refuse_bad_schemas() -> Result<(), sandbox::HostError> {
    let market = || {
        sandbox::tool("market")
            .action("price", |_, _: zembed::Value| async { Ok(json!(21)) })
            .description("Returns a price.")
            .schema(r#"{"type":"string"}"#)
    };
    let owner = Sandbox::with_tool(market())?;
    let tail = "  market: {
    /** Returns a price. */
    price(input: string): Promise<unknown>;
  };
};
";
    let all = owner.declarations()?;
    // The defaults grant `js` and `fs` before the custom tool.
    assert!(all.starts_with("declare const tools: {\n  js: {\n"));
    assert!(all.contains("\n  };\n  fs: {\n"));
    assert!(all.ends_with(tail));
    let view = owner.scope(sandbox::Scope::default().tools(vec!["market".into()]))?;
    assert_eq!(
        view.declarations()?,
        format!("declare const tools: {{\n{tail}")
    );
    let none = owner.scope(sandbox::Scope::default().tools(vec![]))?;
    assert_eq!(none.declarations()?, "declare const tools: {};\n");

    // 127 nested arrays is serde_json's limit, which the shared renderer keeps.
    let deep = format!("{}{}", "[".repeat(127), "]".repeat(127));
    let lite = |tool| Sandbox::create_lite(sandbox::Create::default().tools(vec![tool]));
    let with = |schema: &str| {
        sandbox::tool("market")
            .action("price", |_, _: zembed::Value| async { Ok(json!(21)) })
            .schema(schema)
    };
    assert!(lite(with(&deep)).is_ok());
    for schema in ["{", "{} x", &format!("[{deep}]")] {
        assert_eq!(
            lite(with(schema)).err(),
            Some(sandbox::HostError::Unsupported)
        );
    }
    let bare = sandbox::tool("market").description("No action yet.");
    assert_eq!(lite(bare).err(), Some(sandbox::HostError::Unsupported));
    let reserved = sandbox::tool("declarations")
        .action("price", |_, _: zembed::Value| async { Ok(json!(21)) });
    assert_eq!(lite(reserved).err(), Some(sandbox::HostError::Unsupported));
    Ok(())
}

#[test]
fn search_finds_granted_actions_by_words() -> Result<(), Box<dyn std::error::Error>> {
    let slack = |name: &str| {
        sandbox::tool(name)
            .action("list_users", |_, _: zembed::Value| async { Ok(json!([])) })
            .description("Lists the workspace's users.")
            .action("post_message", |_, _: zembed::Value| async { Ok(json!(1)) })
            .description("Posts a message to a channel.")
    };
    let owner = Sandbox::create(sandbox::Create::default().tools(vec![
        sandbox::javascript(),
        slack("slack"),
        sandbox::search(),
    ]))?;
    // Words rank matches only, and a query without words lists every action by path.
    let script = "const paths = async (q) => (await search(q)).items.map((item) => item.path)
text(JSON.stringify([await paths('post message'), await paths(null)]))";
    assert_eq!(
        wait(owner.js.exec(script))?.output,
        [Output::Text(
            r#"[["tools.slack.post_message"],["tools.slack.list_users","tools.slack.post_message"]]"#
                .into()
        )]
    );

    // A custom tool named `search` would shadow the guest's search.
    let clash =
        Sandbox::create(sandbox::Create::default().tools(vec![slack("search"), sandbox::search()]));
    assert_eq!(clash.err(), Some(sandbox::HostError::Unsupported));
    Ok(())
}

#[test]
fn nested_tools_keep_the_callers_roots_and_grants() -> Result<(), sandbox::HostError> {
    // A handler reads through its invocation view, which keeps the caller's roots and grants.
    let owner = Sandbox::with_tool(sandbox::tool("market").action(
        "read",
        |call, input: zembed::Value| async move {
            let path = input
                .get("path")
                .and_then(zembed::Value::as_str)
                .unwrap_or_default();
            match call.sandbox.fs.read_text(path, None).block() {
                Ok(read) => Ok(json!(read.text)),
                Err(sandbox::HostError::Denied) => Ok(json!("denied")),
                Err(error) => Err(error.to_string().into()),
            }
        },
    ))?;
    let path = json!({"path":"price"});
    assert!(matches!(
        owner
            .fs
            .write_text(sandbox::files::Target::Path("price"), "21")
            .block()?,
        sandbox::files::Commit::Committed { .. }
    ));
    assert_eq!(
        wait(owner.invoke("market.read", path.clone()))?,
        json!("21")
    );
    let restricted = owner.scope(sandbox::Scope {
        permissions: Some(sandbox::files::Permissions {
            read: Some(vec![]),
            write: Some(vec![]),
            ..Default::default()
        }),
        ..Default::default()
    })?;
    assert_eq!(
        wait(restricted.invoke("market.read", path))?,
        json!("denied")
    );
    assert_eq!(
        wait(owner.js.exec_with(
            "import {market} from 'zembed'; text(await market.read({path:'price'}))",
            sandbox::Exec::default().tools(vec!["market".into(), "js".into()])
        )),
        Ok(zembed::Run {
            output: vec![Output::Text("denied".into())],
            stored: zembed::Stored::new(),
            logs: vec![],
            value: None,
        })
    );
    Ok(())
}

#[test]
fn nested_modules_inherit_grants_and_start_fresh() -> Result<(), Box<dyn std::error::Error>> {
    let owner = Sandbox::with_tool(
        sandbox::tool("market").action("price", |_, _: zembed::Value| async { Ok(json!(42)) }),
    )?;
    let mut session = owner.js.new_session()?;
    let source = r"{
        globalThis.secret = 1;
        const script = 'text([typeof secret, await tools.market.price()])';
        const ok = await tools.js.exec(script);
        const denied = await tools.js.exec(script, {tools:['js']});
        const failed = await tools.js.exec('throw 1');
        const limited = await tools.js.exec('for (;;) {}', {limits:{fuel:10000}});
        text([ok.status, ok.output[0].type, ok.output[0].text, denied.status, denied.tool,
            failed.status, failed.error.message, limited.status, limited.limit]);
    }";
    let expected = Output::Text(
        json!([
            "ok",
            "text",
            r#"["undefined",42]"#,
            "denied",
            "market.price",
            "failed",
            "1",
            "limited",
            "fuel"
        ])
        .to_string(),
    );
    assert_eq!(
        wait(owner.js.exec(source)),
        Ok(zembed::Run {
            output: vec![expected.clone()],
            stored: zembed::Stored::new(),
            logs: vec![],
            value: None,
        })
    );
    for _ in 0..2 {
        assert_eq!(
            wait(session.exec(source)),
            Ok(zembed::Run {
                output: vec![expected.clone()],
                stored: zembed::Stored::new(),
                logs: vec![],
                value: None,
            })
        );
    }
    Ok(())
}

#[test]
fn child_validation_precedes_guest_effects() -> Result<(), sandbox::HostError> {
    let owner = Sandbox::new()?;
    let source = "await tools.fs.writeText({path:'marker',text:'bad'})";
    for input in [
        json!({"source":source,"tools":null}),
        json!({"source":source,"limits":{"fuel":1.1}}),
        json!({"source":source,"limits":{"unknown":1}}),
        json!({"source":source,"unknown":true}),
        json!({"source":false}),
    ] {
        // Host invoke runs custom actions only, as in the Zig SDK.
        assert_eq!(
            wait(owner.invoke("js.exec", input)),
            Err(sandbox::HostError::Denied)
        );
    }
    assert_eq!(
        wait(owner.js.exec(
            "text('before'); await Promise.all([
                tools.fs.writeText({path:'marker',text:'bad'}),
                tools.js.exec('text(42)', {limits:{fuel:0}})
            ])"
        )),
        Err(RunError::Failed {
            error: zembed::Failure {
                message: "Invalid js.exec request.".into(),
                stack: None,
            },
            output: vec![Output::Text("before".into())],
            stored: Box::default(),
            logs: vec![],
        })
    );
    assert_eq!(
        owner.fs.read_text("marker", None).block(),
        Err(sandbox::HostError::NotFound)
    );
    let small = owner.scope(sandbox::Scope {
        limits: sandbox::Limits {
            memory_bytes: Some(2 << 20),
            fuel: Some(100_000),
        },
        ..Default::default()
    })?;
    assert_eq!(
        wait(
            small
                .js
                .exec("text((await tools.js.exec('text(42)')).limit)")
        ),
        Ok(zembed::Run {
            output: vec![Output::Text("memoryBytes".into())],
            stored: zembed::Stored::new(),
            logs: vec![],
            value: None,
        })
    );
    Ok(())
}

#[test]
fn guest_js_passes_bytes_of_every_padding_to_its_child() -> Result<(), Box<dyn std::error::Error>> {
    let owner = Sandbox::new()?;
    // Lengths 3, 4 and 5 encode with no padding, two `=` and one `=`.
    let run = wait(owner.js.exec(
        r"
        const child = await tools.js.exec(`import * as cell from 'zembed:cell'
          text(JSON.stringify(['a', 'b', 'c', 'd'].map((n) => Array.from(cell.bytes.take(n)))))`,
          { bytes: { a: new Uint8Array(0), b: new Uint8Array([0, 128, 255]),
            c: new Uint8Array([62, 63, 250, 251]), d: new Uint8Array([1, 2, 3, 4, 5]) } })
        text(child.output[0].text)
    ",
    ))?;
    assert_eq!(
        run.output,
        [Output::Text(
            "[[],[0,128,255],[62,63,250,251],[1,2,3,4,5]]".into()
        )]
    );
    Ok(())
}

#[test]
fn scoped_js_and_guest_js_each_consume_one_level() -> Result<(), sandbox::HostError> {
    let owner = Sandbox::with_tool(sandbox::tool("market").action(
        "depth",
        |call, level: zembed::Value| async move {
            let level = level.as_u64().unwrap_or(1);
            if level < 14 {
                return call
                    .sandbox
                    .invoke("market.depth", json!(level + 1))
                    .await
                    .map_err(|e| e.to_string().into());
            }
            // The handler enters level 15, then the guest enters 16 and attempts 17.
            let result = call
                .sandbox
                .js
                .exec(
                    r#"
                        text((await tools.js.exec('text(42)')).output[0].text);
                        const source = "await tools.js.exec('text(0)')";
                        text((await tools.js.exec(source)).limit);
                    "#,
                )
                .await
                .map_err(|e| e.to_string())?;
            assert_eq!(
                result.output,
                vec![Output::Text("42".into()), Output::Text("operations".into())]
            );
            Ok(json!(level))
        },
    ))?;
    assert_eq!(wait(owner.invoke("market.depth", json!(1)))?, json!(14));
    Ok(())
}

#[test]
fn handler_files_share_the_call_budget() -> Result<(), sandbox::HostError> {
    let tool = sandbox::tool("market").action("write", |call, _: zembed::Value| async move {
        // The action itself holds one of the run's 256 calls.
        for _ in 1..256 {
            call.sandbox
                .fs
                .write_file(b"log", b"x", sandbox::files::Mode::Upsert)
                .block()
                .map_err(|e| e.to_string())?;
        }
        let refused = call
            .sandbox
            .fs
            .write_file(b"log", b"y", sandbox::files::Mode::Upsert)
            .block()
            .err();
        assert_eq!(refused, Some(sandbox::HostError::Limit));
        Ok(json!(256))
    });
    let owner = Sandbox::create_lite(sandbox::Create::default().tools(vec![
        tool,
        sandbox::fs(),
        sandbox::javascript(),
    ]))?;
    assert_eq!(wait(owner.invoke("market.write", json!(null)))?, json!(256));
    assert_eq!(owner.fs.read_file_utf8(b"log").block()?, "x");
    Ok(())
}

#[test]
fn nested_actions_share_one_budget() -> Result<(), sandbox::HostError> {
    let tool = sandbox::tool("market")
        .action("echo", |_, value| async move { Ok(value) })
        .action("batch", |call, _: zembed::Value| async move {
            for _ in 1..256 {
                assert_eq!(
                    call.sandbox.invoke("market.echo", json!(1)).await,
                    Ok(json!(1))
                );
            }
            assert_eq!(
                call.sandbox.invoke("market.echo", json!(1)).await,
                Err(sandbox::HostError::Limit)
            );
            Ok(json!(256))
        })
        .action("depth", |call, level: zembed::Value| async move {
            // Each invoke enters one level, and the sixteenth refuses another.
            let level = level.as_u64().unwrap_or(1);
            if level == 16 {
                assert_eq!(
                    call.sandbox.invoke("market.echo", json!(1)).await,
                    Err(sandbox::HostError::Limit)
                );
                return Ok(json!(level));
            }
            call.sandbox
                .invoke("market.depth", json!(level + 1))
                .await
                .map_err(|e| e.to_string().into())
        });
    let owner =
        Sandbox::create_lite(sandbox::Create::default().tools(vec![tool, sandbox::javascript()]))?;
    assert_eq!(wait(owner.invoke("market.batch", json!(null)))?, json!(256));
    assert_eq!(wait(owner.invoke("market.depth", json!(1)))?, json!(16));
    // One child and its 255 calls leave no room for a sibling in the parent.
    assert_eq!(
        wait(owner.js.exec(
            "const result = await tools.js.exec(`
            for (let i = 0; i < 255; i++) await tools.market.echo(i)
        `);
        text(result.status); await tools.market.echo(256)"
        )),
        Err(RunError::Limited {
            limit: sandbox::Limit::Operations,
            output: vec![Output::Text("ok".into())],
            stored: Box::default(),
            logs: vec![],
        })
    );
    // The JSON quotes put the input and its echo four bytes over 64 MiB.
    let large = zembed::Value::String("x".repeat(32 << 20));
    assert_eq!(
        wait(owner.invoke("market.echo", large)),
        Err(sandbox::HostError::Limit)
    );
    Ok(())
}

#[test]
fn machine_scopes_and_stops() -> Result<(), sandbox::HostError> {
    let sandbox = Sandbox::with_tool(sandbox::tool("market").action(
        "price",
        |call, input: zembed::Value| async move {
            if input == "missing" {
                return Err(format!("Unknown item in call {}", call.id).into());
            }
            Ok(json!(21))
        },
    ))?;
    let view = sandbox.scope(sandbox::Scope {
        tools: Some(vec!["js".into(), "market".into()]),
        ..Default::default()
    })?;
    let bare = view.scope(sandbox::Scope::default().tools(vec!["js".into()]))?;
    assert_eq!(
        bare.capabilities(),
        &sandbox::Capabilities {
            cwd: None,
            permissions: None,
            env: vec![],
            net: vec![],
            limits: sandbox::Limits {
                fuel: Some(100_000_000),
                memory_bytes: Some(64 << 20)
            },
            languages: vec!["js".into()],
            tools: vec![],
        }
    );
    assert!(matches!(
        bare.scope(sandbox::Scope::default().tools(vec!["market".into()])),
        Err(sandbox::HostError::Denied)
    ));
    assert_eq!(
        wait(view.js.exec_with(
            "text(42)",
            sandbox::Exec {
                tools: Some(vec![]),
                ..Default::default()
            }
        )),
        Err(RunError::Host(sandbox::HostError::Denied))
    );
    assert_eq!(
        wait(view.js.exec_with(
            "await tools.market.price()",
            sandbox::Exec::default().tools(vec!["js".into()])
        )),
        Err(RunError::Denied {
            tool: "market.price".into(),
            output: vec![],
            stored: Box::default(),
            logs: vec![],
        })
    );
    for (source, text) in [
        ("globalThis.x=1;text(2 * await tools.market.price())", "42"),
        (
            "text(await tools.market.price('missing').catch(e => e.message))",
            "Unknown item in call 1",
        ),
        (
            // A fresh run keeps no globals and reads the host clock.
            "text([typeof x,Date.now()>1.7e12,performance.now()>=0])",
            "[\"undefined\",true,true]",
        ),
    ] {
        assert_eq!(
            wait(view.js.exec(source)),
            Ok(zembed::Run {
                output: vec![Output::Text(text.into())],
                stored: zembed::Stored::new(),
                logs: vec![],
                value: None,
            })
        );
    }
    assert_eq!(
        wait(bare.js.exec("await tools.market.price()")),
        Err(RunError::Denied {
            tool: "market.price".into(),
            output: vec![],
            stored: Box::default(),
            logs: vec![],
        })
    );
    // A net-only scope narrows hosts and keeps file roots. It cannot add a host.
    let net = |names: &[&str]| sandbox::files::Permissions {
        net: Some(names.iter().map(|&name| name.into()).collect()),
        ..Default::default()
    };
    let owner = Sandbox::create(sandbox::Create {
        permissions: Some(net(&["api.example.org", "cdn.example.org"])),
        tools: vec![sandbox::network(|_| async { Err("Offline".into()) })],
        ..Default::default()
    })?;
    assert_eq!(
        owner.capabilities().net,
        ["api.example.org", "cdn.example.org"]
    );
    let narrow = owner.scope(sandbox::Scope {
        permissions: Some(net(&["api.example.org"])),
        ..Default::default()
    })?;
    assert_eq!(narrow.capabilities().net, ["api.example.org"]);
    assert_eq!(
        narrow.capabilities().permissions,
        owner.capabilities().permissions
    );
    let wider = narrow.scope(sandbox::Scope {
        permissions: Some(net(&["cdn.example.org"])),
        ..Default::default()
    });
    assert!(matches!(wider, Err(sandbox::HostError::Denied)));
    let bad = Sandbox::create(sandbox::Create {
        permissions: Some(net(&["Bad"])),
        ..Default::default()
    });
    assert!(matches!(bad, Err(sandbox::HostError::Unsupported)));
    Ok(())
}

#[test]
fn machine_limits_differ_from_guest_errors() -> Result<(), sandbox::HostError> {
    let sandbox = Sandbox::new()?;
    let bare = sandbox.scope(sandbox::Scope {
        limits: sandbox::Limits {
            fuel: Some(100_000),
            memory_bytes: Some(2 << 20),
        },
        ..Default::default()
    })?;
    for memory in [(2 << 20) - 1, (2 << 20) + 1] {
        assert_eq!(
            wait(bare.js.exec_with(
                "",
                sandbox::Exec {
                    limits: sandbox::Limits {
                        memory_bytes: Some(memory),
                        ..Default::default()
                    },
                    ..Default::default()
                }
            )),
            Err(RunError::Host(sandbox::HostError::Limit))
        );
    }
    for (source, error) in [
        (
            "throw 'the cell ran past its step budget'",
            RunError::Failed {
                error: zembed::Failure {
                    message: "the cell ran past its step budget".into(),
                    stack: None,
                },
                output: vec![],
                stored: Box::default(),
                logs: vec![],
            },
        ),
        (
            "for(;;){}",
            RunError::Limited {
                limit: sandbox::Limit::Fuel,
                output: vec![],
                stored: Box::default(),
                logs: vec![],
            },
        ),
        (
            "let a=[];for(;;)a.push(new Array(1000).fill(100))",
            RunError::Limited {
                limit: sandbox::Limit::MemoryBytes,
                output: vec![],
                stored: Box::default(),
                logs: vec![],
            },
        ),
    ] {
        assert_eq!(wait(bare.js.exec(source)), Err(error));
    }
    Ok(())
}

#[test]
fn revoke_only_wakes_the_selected_subtree() -> Result<(), Box<dyn std::error::Error>> {
    let (tx, rx) = std::sync::mpsc::sync_channel(1);
    let owner = Sandbox::with_tool(
        sandbox::tool("market")
            .action("hold", move |_, _: zembed::Value| {
                assert!(tx.try_send(()).is_ok());
                pending()
            })
            .action("price", |_, _: zembed::Value| async { Ok(json!(21)) }),
    )?;
    let parent = owner.scope(sandbox::Scope {
        permissions: Some(sandbox::files::Permissions {
            read: Some(vec!["/work".into()]),
            write: Some(vec![]),
            ..Default::default()
        }),
        ..sandbox::Scope::default().fuel(100_000)
    })?;
    let child = parent.scope(sandbox::Scope::default())?;
    let sibling = owner.scope(sandbox::Scope::default())?;
    assert_eq!(
        child.capabilities(),
        &sandbox::Capabilities {
            cwd: Some("/work".into()),
            env: vec![],
            net: vec![],
            permissions: Some(sandbox::files::Roots {
                read: vec!["/work".into()],
                write: vec![],
            }),
            limits: sandbox::Limits {
                fuel: Some(100_000),
                memory_bytes: Some(64 << 20)
            },
            languages: vec!["js".into()],
            tools: vec!["market".into()],
        }
    );
    let delayed = child.invoke("market.price", json!(null));
    let files = child.fs.clone();
    thread::scope(|scope| {
        scope.spawn(|| {
            assert_eq!(
                wait(
                    child
                        .js
                        .exec("await tools.js.exec('await tools.market.hold()')")
                ),
                Err(RunError::Cancelled {
                    output: vec![],
                    logs: vec![],
                })
            );
        });
        assert_eq!(rx.recv_timeout(Duration::from_secs(5)), Ok(()));
        parent.revoke();
        parent.revoke();
    });
    assert_eq!(wait(delayed), Err(sandbox::HostError::Closed));
    assert_eq!(
        wait(child.js.exec("text(1)")),
        Err(RunError::Host(sandbox::HostError::Closed))
    );
    assert_eq!(
        files.read_text("price", None).block(),
        Err(sandbox::HostError::Closed)
    );
    assert!(matches!(
        child.scope(sandbox::Scope::default()),
        Err(sandbox::HostError::Closed)
    ));
    assert_eq!(
        wait(sibling.invoke("market.price", json!(null)))?,
        json!(21)
    );
    assert_eq!(
        wait(sibling.js.exec("text(await tools.market.price())"))?.output,
        [Output::Text("21".into())]
    );
    Ok(())
}

#[test]
fn invocation_expires_on_return_and_drop() -> Result<(), Box<dyn std::error::Error>> {
    let (tx, rx) = std::sync::mpsc::sync_channel(1);
    let owner = Sandbox::with_tool(sandbox::tool("market").action(
        "retain",
        move |call, hold: zembed::Value| {
            assert!(tx.try_send(call.sandbox).is_ok());
            async move {
                if hold == true {
                    pending::<()>().await;
                }
                Ok(json!(21))
            }
        },
    ))?;
    assert_eq!(
        wait(owner.js.exec("text(await tools.market.retain(false))"))?.output,
        [Output::Text("21".into())]
    );
    let returned = rx.try_recv()?;
    assert_eq!(
        wait(returned.invoke("market.retain", json!(false))),
        Err(sandbox::HostError::Closed)
    );
    let mut task = Box::pin(owner.invoke("market.retain", json!(true)));
    assert_eq!(
        task.as_mut().poll(&mut Context::from_waker(Waker::noop())),
        Poll::Pending
    );
    let retained = rx.try_recv()?;
    let child = retained.scope(sandbox::Scope::default())?;
    let delayed = child.js.exec("text(1)");
    let mut nested = Box::pin(child.invoke("market.retain", json!(true)));
    assert_eq!(
        nested
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop())),
        Poll::Pending
    );
    let nested_view = rx.try_recv()?;
    drop(task);
    assert_eq!(wait(nested), Err(sandbox::HostError::Closed));
    assert_eq!(
        wait(delayed),
        Err(RunError::Host(sandbox::HostError::Closed))
    );
    for files in [&retained.fs, &child.fs, &nested_view.fs] {
        assert_eq!(
            files.append_file(b"log", b"late").block(),
            Err(sandbox::HostError::Closed)
        );
    }
    assert_eq!(
        owner.fs.read_text("log", None).block(),
        Err(sandbox::HostError::NotFound)
    );
    Ok(())
}

#[test]
fn pending_handlers_hold_owner_slots_until_drop() -> Result<(), sandbox::HostError> {
    let owner = Sandbox::with_tool(
        sandbox::tool("market")
            .action("hold", |_, _: zembed::Value| pending())
            .action("price", |_, _: zembed::Value| async { Ok(json!(21)) }),
    )?;
    let view = owner.scope(sandbox::Scope::default())?;
    let mut tasks = Vec::new();
    for _ in 0..256 {
        let mut task = Box::pin(view.invoke("market.hold", json!(null)));
        assert_eq!(
            task.as_mut().poll(&mut Context::from_waker(Waker::noop())),
            Poll::Pending
        );
        tasks.push(task);
    }
    view.revoke();
    assert_eq!(
        wait(owner.invoke("market.price", json!(null))),
        Err(sandbox::HostError::Limit)
    );
    drop(tasks.pop());
    for _ in 0..2 {
        assert_eq!(wait(owner.invoke("market.price", json!(null)))?, json!(21));
    }
    for task in tasks {
        assert_eq!(wait(task), Err(sandbox::HostError::Closed));
    }
    Ok(())
}

#[test]
fn machine_close_interrupts_a_wait() -> Result<(), sandbox::HostError> {
    let (tx, rx) = std::sync::mpsc::sync_channel(1);
    let owner = Sandbox::with_tool(sandbox::tool("market").action(
        "hold",
        move |_, _: zembed::Value| {
            assert!(tx.try_send(()).is_ok());
            pending()
        },
    ))?;
    let view = owner.scope(sandbox::Scope::default())?;
    thread::scope(|scope| {
        scope.spawn(|| {
            assert_eq!(
                wait(view.js.exec("await tools.market.hold()")),
                Err(RunError::Cancelled {
                    output: vec![],
                    logs: vec![],
                })
            );
        });
        assert_eq!(rx.recv_timeout(Duration::from_secs(5)), Ok(()));
        owner.close();
        owner.close();
    });
    assert_eq!(
        wait(view.js.exec("")),
        Err(RunError::Host(sandbox::HostError::Closed))
    );
    Ok(())
}

#[test]
fn libraries_match_the_linked_image() -> Result<(), Box<dyn std::error::Error>> {
    use sandbox::Library;
    let with = |lib: Vec<Library>| {
        Sandbox::with_tool(sandbox::JavaScriptOptions {
            lib,
            ..Default::default()
        })
    };
    let esnext = with(vec![Library::Esnext])?;
    let probe = "text(typeof Intl + typeof Temporal)";
    #[cfg(not(feature = "intl"))]
    {
        // A build without the feature refuses both names before a cell runs.
        for name in [Library::EsnextIntl, Library::EsnextTemporal] {
            assert!(matches!(
                with(vec![Library::Esnext, name]),
                Err(sandbox::HostError::Unsupported)
            ));
        }
        let output = wait(esnext.js.exec(probe))?.output;
        assert_eq!(output, [Output::Text("undefinedundefined".into())]);
    }
    #[cfg(feature = "intl")]
    {
        // Expected values follow ECMA-402 and the Temporal proposal for the UTC epoch.
        let intl = with(vec![Library::EsnextTemporal])?;
        let run = wait(intl.js.exec(
            "text([new Intl.DateTimeFormat('en-US', { timeZone: 'UTC', dateStyle: 'long' })
              .format(0), Temporal.PlainDate.from('2026-12-31').add({ days: 1 })].join('|'))",
        ))?;
        assert_eq!(
            run.output,
            [Output::Text("January 1, 1970|2027-01-01".into())]
        );
        let output = wait(esnext.js.exec(probe))?.output;
        assert_eq!(output, [Output::Text("objectobject".into())]);
    }
    #[cfg(not(feature = "node"))]
    assert!(matches!(
        with(vec![Library::Node]),
        Err(sandbox::HostError::Unsupported)
    ));
    #[cfg(not(feature = "web"))]
    assert!(matches!(
        with(vec![Library::Web]),
        Err(sandbox::HostError::Unsupported)
    ));
    // The node feature links one image with both Node and Web globals.
    #[cfg(feature = "node")]
    {
        let node = with(vec![Library::Node, Library::Web])?;
        let output = wait(node.js.exec("text(typeof require + typeof fetch)"))?.output;
        assert_eq!(output, [Output::Text("functionfunction".into())]);
    }
    // A nested realm shares its parent's frozen image, so even Node with Intl fits it.
    let nested = wait(esnext.js.exec("return (await tools.js.exec('2*21')).value"))?;
    assert_eq!(nested.value, Some(json!(42)));
    Ok(())
}

#[test]
fn a_runtime_image_nests_within_the_default_memory() -> Result<(), Box<dyn std::error::Error>> {
    // A runtime image freezes its code and strings too, so a nested Intl realm fits 64 MiB.
    // A tagged template's site is an object constant, which keeps its code mutable.
    let mut script = String::from("globalThis.hello = () => String.raw`Hallo`;");
    if cfg!(feature = "intl") {
        script.push_str("globalThis.money = new Intl.NumberFormat('de-DE', { currency: 'EUR' });");
    }
    let image = zembed::image::build(&zembed::image::BuildOptions {
        scripts: vec![script],
        ..Default::default()
    })?;
    let owner = Sandbox::with_tool(sandbox::JavaScriptOptions {
        image: Some(image.into()),
        ..Default::default()
    })?;
    let run = wait(
        owner
            .js
            .exec("text(hello()); return (await tools.js.exec('2*21')).value"),
    )?;
    assert_eq!(run.output, [Output::Text("Hallo".into())]);
    assert_eq!(run.value, Some(json!(42)));
    Ok(())
}

#[test]
fn cells_and_sessions_inherit_the_tools_storage() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::create(sandbox::Create {
        tools: vec![
            sandbox::JavaScriptOptions {
                storage_bytes: Some(2 << 20),
                ..Default::default()
            }
            .into(),
        ],
        ..Default::default()
    })?;
    // 1.5 MiB fits the tool's 2 MiB room and overflows the core's default of 1 MiB.
    let source = "store('x', 'x'.repeat(3 << 19)); text(1)";
    let cell = sandbox.js.spawn(source)?;
    assert_eq!(cell.state().status, Status::Ok);
    let mut session = sandbox.js.new_session()?;
    let turn = wait(session.exec(source))?;
    assert_eq!(turn.output, [Output::Text("1".into())]);
    Ok(())
}

#[test]
fn machine_budgets_survive_zero_and_restore() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::create(sandbox::Create {
        tools: vec![
            sandbox::JavaScriptOptions {
                limits: Limits {
                    max_checks: Some(1),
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
    for max_checks in [0, 10, 1_000_000] {
        let mut session = sandbox.js.new_session()?;
        let result = wait(session.exec_with(
            script,
            ExecOptions {
                spawn: TurnOptions {
                    limits: TurnLimits {
                        max_checks,
                        ..Default::default()
                    },
                    ..Default::default()
                },
                ..Default::default()
            },
        ));
        assert_eq!(
            result,
            Err(RunError::Limited {
                limit: sandbox::Limit::Fuel,
                output: vec![],
                stored: Box::default(),
                logs: vec![],
            })
        );
    }
    let other = Sandbox::new()?;
    let mut prior = other
        .js
        .spawn(format!("await tools.a(); {script}").as_str())?;
    let mut restored = sandbox.js.restore(&prior.snapshot()?)?;
    assert_eq!(restored.state().events, []);
    assert_eq!(
        restored.resolve(1, json!(null))?.status,
        Status::Limited(sandbox::Limit::Fuel)
    );
    let full = sandbox.js.spawn_with(
        "store('x', 1)",
        SpawnOptions {
            storage_bytes: Some(200),
            ..Default::default()
        },
    )?;
    assert_eq!(full.state().status, Status::Failed);
    assert!(matches!(
        sandbox.js.spawn_with(
            "",
            SpawnOptions {
                limits: Limits {
                    memory_bytes: Some((1 << 20) - 1),
                    ..Default::default()
                },
                ..Default::default()
            }
        ),
        Err(Error::Limit)
    ));
    Ok(())
}

#[test]
fn fresh_runs_take_context_bytes_and_report_events() -> Result<(), Box<dyn std::error::Error>> {
    let owner = Sandbox::new()?;
    let mut events = Vec::new();
    let run = wait(
        owner.js.exec_with(
            "import * as cell from 'zembed:cell'
        cell.emit('seen', cell.context.n)
        text([cell.context.n, Array.from(cell.bytes.take('b'))])",
            sandbox::Exec::default()
                .fuel(1_000_000)
                .context(json!({"n": 7}))
                .bytes("b", [1, 2])
                .on_event(|event| events.push(event.clone())),
        ),
    )?;
    let output = Output::Text("[7,[1,2]]".into());
    assert_eq!(run.output, std::slice::from_ref(&output));
    assert_eq!(
        events,
        [
            zembed::Event::Message {
                name: "seen".into(),
                data: json!(7)
            },
            zembed::Event::Output(output)
        ]
    );
    // Fresh runs share the bounds of manual cells, and admission refuses with the host's limit.
    let over = sandbox::Exec::default().context(json!("x".repeat(1 << 20)));
    assert_eq!(
        wait(owner.js.exec_with("", over)),
        Err(RunError::Host(sandbox::HostError::Limit))
    );
    Ok(())
}

#[test]
fn a_ready_cancel_starts_no_work() -> Result<(), sandbox::HostError> {
    let (tx, rx) = std::sync::mpsc::sync_channel::<zembed::Value>(1);
    let owner = Sandbox::with_tool(sandbox::tool("log").action("add", move |_, input| {
        let sent = tx.try_send(input);
        async move { sent.map(|()| json!(null)).map_err(|_| "full".into()) }
    }))?;
    let mut events = Vec::new();
    let result = wait(
        owner.js.exec_with(
            "await tools.log.add(1)",
            sandbox::Exec::default()
                .on_event(|event| events.push(event.clone()))
                .cancel(std::future::ready(())),
        ),
    );
    assert_eq!(
        result,
        Err(RunError::Cancelled {
            output: vec![],
            logs: vec![],
        })
    );
    assert_eq!(events, []);
    assert_eq!(rx.try_recv(), Err(std::sync::mpsc::TryRecvError::Empty));
    Ok(())
}

#[test]
fn handler_runs_narrow_their_children() -> Result<(), sandbox::HostError> {
    let tool = sandbox::tool("market")
        .action("echo", |_, input| async move { Ok(input) })
        .action("nest", |call, _: zembed::Value| async move {
            let options = sandbox::Exec {
                tools: Some(vec!["js".into()]),
                limits: sandbox::Limits {
                    fuel: Some(1_000_000),
                    memory_bytes: Some(4 << 20),
                },
                ..sandbox::Exec::default().context(json!({"n": 7}))
            };
            let result = call
                .sandbox
                .js
                .exec_with(
                    "import * as cell from 'zembed:cell'
                    text(cell.context.n); await tools.market.echo(1)",
                    options,
                )
                .await;
            let expected = Err(RunError::Denied {
                tool: "market.echo".into(),
                output: vec![Output::Text("7".into())],
                stored: Box::default(),
                logs: vec![],
            });
            if result != expected {
                return Err(format!("{result:?}").into());
            }
            Err("plain".into())
        });
    let owner = Sandbox::with_tool(tool)?;
    assert_eq!(
        wait(
            owner
                .js
                .exec("text(await tools.market.nest().catch((e) => e.message))")
        ),
        Ok(zembed::Run {
            output: vec![Output::Text("plain".into())],
            stored: zembed::Stored::new(),
            logs: vec![],
            value: None,
        })
    );
    assert_eq!(
        wait(owner.invoke("market.nest", json!(null))),
        Err(sandbox::HostError::Action("plain".into()))
    );
    Ok(())
}

#[test]
fn guest_js_exec_returns_the_wire_form() -> Result<(), Box<dyn std::error::Error>> {
    let owner = Sandbox::new()?;
    let nested = wait(owner.js.exec(
        "text(JSON.stringify(await tools.js.exec(\"text(1); image('data:image/png;base64,AA==')\")))",
    ))?;
    let [Output::Text(nested)] = nested.output.as_slice() else {
        return Err("no output".into());
    };
    assert_eq!(
        serde_json::from_str::<zembed::Value>(nested)?,
        json!({"status": "ok", "output": [{"type": "text", "text": "1"},
            {"type": "image", "dataUrl": "data:image/png;base64,AA==", "detail": "high"}],
            "logs": [], "stored": {}})
    );
    let limits = "const r = await tools.js.exec('text(1)', {limits:{memoryBytes:4194304}});
        text(r.status)";
    assert_eq!(
        wait(owner.js.exec(limits))?.output,
        [Output::Text("ok".into())]
    );
    for memory in ["4294967296", "1"] {
        let source = format!("await tools.js.exec('', {{limits:{{memoryBytes:{memory}}}}})");
        assert_eq!(
            wait(owner.js.exec(&source)),
            Err(RunError::Failed {
                error: zembed::Failure {
                    message: "Invalid js.exec request.".into(),
                    stack: None,
                },
                output: vec![],
                stored: Box::default(),
                logs: vec![],
            })
        );
    }
    assert_eq!(
        wait(owner.invoke("js.exec", json!(["text(1)"]))),
        Err(sandbox::HostError::Denied)
    );
    Ok(())
}

#[test]
fn creation_rejects_invalid_grants() -> Result<(), Box<dyn std::error::Error>> {
    use sandbox::{HostError, files::Permissions};
    let env = |name: &str, value: &str| sandbox::Create {
        env: [(name.into(), value.into())].into(),
        ..Default::default()
    };
    let net = |names: &[&str]| sandbox::Create {
        permissions: Some(Permissions {
            net: Some(names.iter().map(|&name| name.into()).collect()),
            ..Default::default()
        }),
        ..Default::default()
    };
    let unsupported = [
        env("A=B", "x"),
        env("", "x"),
        env("A", "x\0"),
        net(&["api.example.org", "api.example.org"]),
        net(&[""]),
    ];
    for options in unsupported {
        assert!(matches!(
            Sandbox::create(options),
            Err(HostError::Unsupported)
        ));
    }
    // Lite owners without a filesystem refuse every file option.
    let lite = |options: sandbox::Create| {
        Sandbox::create_lite(sandbox::Create {
            tools: vec![sandbox::javascript()],
            ..options
        })
    };
    let fileless = [
        sandbox::Create {
            cwd: Some("/work".into()),
            ..Default::default()
        },
        sandbox::Create::default().files(vec![("/work/a".into(), vec![])]),
        sandbox::Create {
            permissions: Some(Permissions {
                read: Some(vec!["/work".into()]),
                ..Default::default()
            }),
            ..Default::default()
        },
    ];
    for options in fileless {
        assert!(matches!(lite(options), Err(HostError::Unsupported)));
    }
    // A host grant needs a transport, and with one a lite owner holds hosts and no files.
    assert!(matches!(
        Sandbox::create(net(&["api.example.org"])),
        Err(HostError::Unsupported)
    ));
    let hosts = Sandbox::create_lite(sandbox::Create {
        tools: vec![
            sandbox::javascript(),
            sandbox::network(|_| async { Err("Offline".into()) }),
        ],
        ..net(&["api.example.org"])
    })?;
    assert_eq!(hosts.capabilities().net, ["api.example.org"]);
    assert_eq!(hosts.capabilities().permissions, None);
    Ok(())
}

#[test]
fn creation_and_scopes_reject_invalid_ceilings_and_names() -> Result<(), Box<dyn std::error::Error>>
{
    use sandbox::{HostError, files::Permissions};
    // The heap ceiling spans 2 MiB to 64 MiB, and fuel must leave room for one check.
    let small = Sandbox::create(sandbox::Create::default().memory_bytes(2 << 20))?;
    assert_eq!(small.capabilities().limits.memory_bytes, Some(2 << 20));
    for options in [
        sandbox::Create::default().memory_bytes((2 << 20) - 1),
        sandbox::Create::default().memory_bytes((64 << 20) + 1),
        sandbox::Create {
            limits: sandbox::Limits {
                fuel: Some(0),
                ..Default::default()
            },
            ..Default::default()
        },
        sandbox::Create {
            limits: sandbox::Limits {
                fuel: Some(10_000_000_001),
                ..Default::default()
            },
            ..Default::default()
        },
    ] {
        assert!(matches!(Sandbox::create(options), Err(HostError::Limit)));
    }
    // A sandbox grants 100 million units of fuel unless its host raises them to 10 billion.
    let busy = Sandbox::create(sandbox::Create {
        limits: sandbox::Limits {
            fuel: Some(10_000_000_000),
            ..Default::default()
        },
        ..Default::default()
    })?;
    assert_eq!(busy.capabilities().limits.fuel, Some(10_000_000_000));
    let starved = Sandbox::create(sandbox::Create {
        limits: sandbox::Limits {
            fuel: Some(10_000),
            ..Default::default()
        },
        ..Default::default()
    })?;
    assert!(matches!(starved.js.spawn(""), Err(Error::Limit)));
    assert!(matches!(starved.js.new_session(), Err(Error::Limit)));
    // A scope keeps a subset of names and refuses an empty or repeated one.
    let owner = Sandbox::create(sandbox::Create {
        env: [("KEEP".into(), "yes".into())].into(),
        ..Default::default()
    })?;
    for names in [vec!["KEEP", "KEEP"], vec![""]] {
        let scope = owner.scope(sandbox::Scope {
            permissions: Some(Permissions {
                env: Some(names.into_iter().map(Into::into).collect()),
                ..Default::default()
            }),
            ..Default::default()
        });
        assert!(matches!(scope, Err(HostError::Unsupported)));
    }
    assert!(matches!(
        owner.scope(sandbox::Scope::default().tools(vec!["js".into(), "js".into()])),
        Err(HostError::Unsupported)
    ));
    Ok(())
}

#[test]
fn a_zero_check_ceiling_inherits_the_machine_fuel() -> Result<(), Box<dyn std::error::Error>> {
    // 100,000 fuel leaves nine checks after the initial 10,000.
    let owner = Sandbox::create(sandbox::Create {
        limits: sandbox::Limits {
            fuel: Some(100_000),
            ..Default::default()
        },
        tools: vec![
            sandbox::JavaScriptOptions {
                limits: Limits {
                    max_checks: Some(0),
                    ..Default::default()
                },
                ..Default::default()
            }
            .into(),
        ],
        ..Default::default()
    })?;
    let spent = owner.js.spawn("for (let i = 0; i < 1000000; i++) {}")?;
    assert_eq!(spent.state().status, Status::Limited(sandbox::Limit::Fuel));
    let quick = owner.js.spawn("text(1)")?;
    assert_eq!(quick.state().status, Status::Ok);
    Ok(())
}

#[test]
fn an_invalid_timer_is_a_host_error_at_every_level() -> Result<(), Box<dyn std::error::Error>> {
    // A delay past 32 bits has no timer, so the driver fails before the guest continues.
    let source = "setTimeout(() => {}, 4294967296)";
    let timer = RunError::Host(sandbox::HostError::Driver(Error::TimerLimit));
    let owner = Sandbox::with_tool(sandbox::tool("market").action(
        "nest",
        |call, _: zembed::Value| async move {
            let result = call
                .sandbox
                .js
                .exec("setTimeout(() => {}, 4294967296)")
                .await;
            Ok(json!(format!("{result:?}")))
        },
    ))?;
    assert_eq!(wait(owner.js.exec(source)), Err(timer));
    let nested = wait(owner.invoke("market.nest", json!(null)))?;
    assert_eq!(nested, json!("Err(Host(Driver(TimerLimit)))"));
    let guest = wait(owner.js.exec(
        "text(await tools.js.exec('setTimeout(() => {}, 4294967296)').catch((e) => e.message))",
    ))?;
    // The guest reads the driver failure as a tool failure without its private name.
    assert_eq!(guest.output, [Output::Text("Tool failed".into())]);
    Ok(())
}

#[test]
fn guest_tool_failures_name_node_codes_and_denials() -> Result<(), Box<dyn std::error::Error>> {
    // The guest reads a file error as its Node code and a denial by name, keeps a handler's
    // message and hides the rest.
    let owner = Sandbox::create(sandbox::Create {
        files: vec![("/work/m".into(), b"m".to_vec())],
        tools: vec![
            sandbox::fs(),
            sandbox::javascript(),
            sandbox::tool("market").action("fail", |_, _: zembed::Value| async {
                Err("NotFound: kept verbatim".into())
            }),
        ],
        ..Default::default()
    })?;
    let probe = "const m = (f) => f().then(() => 'ok', (e) => e.message)
        text(JSON.stringify([await m(() => tools.fs.readFile('missing')),
          await m(() => tools.fs.truncate('m', 16777217)),
          await m(() => tools.fs.readFile({ path: 'm', range: { offset: -1, length: 1 } })),
          await m(() => tools.market.fail(1)), await m(() => tools.fs.readFile('m'))]))";
    let run = wait(owner.js.exec(probe))?;
    let failed = "Tool failed";
    let expected = json!(["ENOENT", "Limit", failed, "NotFound: kept verbatim", "ok"]);
    assert_eq!(run.output, [Output::Text(expected.to_string())]);
    // The host keeps each kind, and the guest reads a bound as `Limit` and the rest as one message.
    assert_eq!(
        owner.fs.truncate(b"m", 16_777_217).block(),
        Err(sandbox::HostError::Limit)
    );
    assert_eq!(
        owner.fs.read_file(b"missing", None).block(),
        Err(sandbox::HostError::NotFound)
    );
    let reader = owner.scope(sandbox::Scope {
        permissions: Some(sandbox::files::Permissions {
            read: Some(vec![]),
            write: Some(vec![]),
            ..Default::default()
        }),
        ..Default::default()
    })?;
    let denied = wait(reader.js.exec(probe))?;
    let expected = json!([
        "Denied",
        "Denied",
        failed,
        "NotFound: kept verbatim",
        "Denied"
    ]);
    assert_eq!(denied.output, [Output::Text(expected.to_string())]);
    Ok(())
}

#[test]
fn typed_actions_parse_input_before_the_handler() -> Result<(), Box<dyn std::error::Error>> {
    #[derive(serde::Deserialize)]
    struct Quote {
        symbol: String,
        units: u32,
    }
    let owner = Sandbox::with_tool(
        sandbox::tool("market").action("quote", |_, quote: Quote| async move {
            Ok(json!(format!("{} {}", quote.symbol, quote.units * 21)))
        }),
    )?;
    let source = r"
        const reasons = []
        for (const input of [{ symbol: 'A', units: 2 }, { symbol: 'A', units: -1 }, { units: 2 }]) {
            try { reasons.push(await tools.market.quote(input)) }
            catch (error) { reasons.push(error.message) }
        }
        text(JSON.stringify(reasons))";
    let expected = json!([
        "A 42",
        "Invalid input: invalid value: integer `-1`, expected u32",
        "Invalid input: missing field `symbol`"
    ]);
    assert_eq!(
        wait(owner.js.exec(source))?.output,
        [Output::Text(expected.to_string())]
    );
    Ok(())
}

fn script(view: &sandbox::View, source: &str) -> Result<sandbox::ShellResult, sandbox::HostError> {
    view.sh.exec(source).block()
}

#[test]
fn shell_inspect_reports_commands_without_running_them() -> Result<(), sandbox::HostError> {
    let owner =
        Sandbox::create(sandbox::Create::default().tools(vec![sandbox::fs(), sandbox::sh()]))?;
    // `./ls` names a utility only in /bin, and the write grant ends at /work.
    let report = owner
        .sh
        .inspect("cd /bin && ./ls -a\ngrep --bogus x /work/a.txt > /etc/out\ndeploy")?;
    let command = |line, argv: &[&str], kind, options| sandbox::InspectedCommand {
        line,
        name: argv.first().map(|n| (*n).to_owned()),
        argv: Some(argv.iter().map(|a| (*a).to_owned()).collect()),
        kind,
        reason: None,
        options,
        paths: Vec::new(),
        urls: Vec::new(),
    };
    let mut grep = command(
        2,
        &["grep", "--bogus", "x", "/work/a.txt"],
        sandbox::CommandKind::Utility,
        Some(false),
    );
    grep.paths.push(sandbox::PathCheck {
        path: "/etc/out".into(),
        access: "write".into(),
        allowed: Some(false),
    });
    let expected = sandbox::Inspection {
        complete: true,
        runnable: false,
        syntax: None,
        commands: vec![
            command(1, &["cd", "/bin"], sandbox::CommandKind::Builtin, None),
            command(
                1,
                &["./ls", "-a"],
                sandbox::CommandKind::Utility,
                Some(true),
            ),
            grep,
            command(3, &["deploy"], sandbox::CommandKind::Unknown, None),
        ],
    };
    assert_eq!(report, expected);
    // A view without `sh` refuses it.
    let files = owner.scope(sandbox::Scope::default().tools(vec!["fs".into()]))?;
    assert_eq!(files.sh.inspect("true"), Err(sandbox::HostError::Denied));
    Ok(())
}

#[test]
fn shell_inspect_follows_spawn_or_exec_for_python() -> Result<(), sandbox::HostError> {
    let owner = Sandbox::create(sandbox::Create::default().tools(vec![
        sandbox::fs(),
        sandbox::sh(),
        sandbox::python(),
    ]))?;
    let source = "python3 -V || python3 -c 'print(6 * 7)'";
    let kinds = |report: sandbox::Inspection| -> Vec<sandbox::CommandKind> {
        report.commands.iter().map(|c| c.kind).collect()
    };
    // Spawn runs `python3 -c` in the sandbox, and exec's host answers no command.
    assert_eq!(
        kinds(owner.sh.inspect(source)?),
        [sandbox::CommandKind::Unknown, sandbox::CommandKind::Utility]
    );
    let exec = sandbox::Inspect { exec: true };
    assert_eq!(
        kinds(owner.sh.inspect_with(source, exec)?),
        [sandbox::CommandKind::Unknown, sandbox::CommandKind::Unknown]
    );
    assert_eq!(
        owner
            .sh
            .exec("python3 -c 'print(6 * 7)'")
            .block()?
            .exit_code,
        127
    );
    Ok(())
}

#[test]
fn shell_wait_needs_a_checkpoint() -> Result<(), Box<dyn std::error::Error>> {
    let owner = Sandbox::with_tool(sandbox::sh())?;
    let mut cell = owner.sh.spawn("test-runner")?;
    assert!(wait(cell.next())?.is_some());
    assert_eq!(cell.snapshot(), Err(Error::Unsupported));
    let mut restored = owner.sh.restore_checkpoint(&cell.checkpoint()?, &[])?;
    assert_eq!(
        wait(restored.next())?.map(|s| &s.pending),
        Some(&cell.state().pending)
    );
    Ok(())
}

#[test]
fn python_yields_a_missing_module_as_py_command() -> Result<(), Box<dyn std::error::Error>> {
    let owner =
        Sandbox::create(sandbox::Create::default().tools(vec![sandbox::fs(), sandbox::python()]))?;
    let source = "open('log', 'w').write('ran')\nimport numpy as np\nprint(np.ones(2))";
    let mut cell = owner.py.spawn(source)?;
    let Some(zembed::Call::Tool {
        id, tool, input, ..
    }) = wait(cell.next())?.and_then(|s| s.pending.first()).cloned()
    else {
        return Err("missing py.command".into());
    };
    assert_eq!(tool, "py.command");
    assert_eq!(
        input,
        json!({"source": source, "argv": [], "stdin": "", "cwd": "/work", "modules": ["numpy"]})
    );
    let mut resumed = owner.py.restore_checkpoint(&cell.checkpoint()?, &[])?;
    drop(cell);
    assert_eq!(resumed.resolve(id, "[1. 1.]"), Err(Error::InvalidJson));
    resumed.resolve(id, json!({"status": 0, "stdout": "[1. 1.]\n"}))?;
    assert!(wait(resumed.next())?.is_none());
    assert_eq!(
        resumed.result().ok_or("missing result")??.value,
        Some(json!({"exitCode": 0, "stdout": "[1. 1.]\n", "stderr": ""}))
    );
    // No guest code ran before the call, and a declined call runs the script in the cell.
    assert_eq!(
        owner.fs.read_file(b"log", None).block(),
        Err(sandbox::HostError::NotFound)
    );
    let mut declined = owner.py.spawn(source)?;
    let id = wait(declined.next())?
        .and_then(|s| s.pending.first())
        .ok_or("missing py.command")?
        .id();
    declined.reject(id, "no hand")?;
    assert!(wait(declined.next())?.is_none());
    let value = declined.result().ok_or("missing result")??.value;
    assert_eq!(
        value.as_ref().and_then(|v| v["stderr"].as_str()),
        Some(concat!(
            "Traceback (most recent call last):\n",
            "  File \"<string>\", line 2, in <module>\n",
            "ModuleNotFoundError: No module named 'numpy'\n",
        ))
    );
    assert_eq!(owner.fs.read_file(b"log", None).block()?, b"ran");
    Ok(())
}

#[test]
fn python_checkpoint_keeps_prior_writes_after_taking_answers()
-> Result<(), Box<dyn std::error::Error>> {
    let owner = Sandbox::with_tool(sandbox::python())?;
    let source = "open('log', 'a').write('A')\nprint(tools.quote('Lisbon'))";
    let options = || sandbox::ScriptOptions {
        deterministic: Some(zembed::Deterministic {
            seed: 7,
            started_at: 0.0,
        }),
        id: Some("checkpoint-1".to_owned()),
        ..Default::default()
    };
    let mut cell = owner.py.spawn_with(source, options())?;
    let id = wait(cell.next())?
        .and_then(|s| s.pending.first())
        .ok_or("missing quote")?
        .id();
    let mut answers = cell.take_answers();
    let saved = cell.checkpoint()?;
    drop(cell);
    let mut resumed = owner.py.restore_checkpoint(&saved, &[])?;
    assert_eq!(resumed.resolve(id, 7), Err(Error::InvalidJson));
    assert_eq!(resumed.take_answers(), [] as [zembed::Answer; 0]);
    resumed.resolve(id, "7")?;
    assert!(wait(resumed.next())?.is_none());
    let result = resumed.result().ok_or("missing result")??;
    assert_eq!(
        result.value,
        Some(json!({"exitCode":0,"stdout":"7\n","stderr":""}))
    );
    answers.extend(resumed.take_answers());
    let mut replay = owner.py.spawn_with(
        source,
        sandbox::ScriptOptions {
            answers,
            ..options()
        },
    )?;
    assert!(wait(replay.next())?.is_none());
    assert_eq!(replay.result(), Some(Ok(result)));
    assert_eq!(owner.fs.read_file(b"log", None).block()?, b"A");
    Ok(())
}

#[test]
fn python_checkpoint_stops_on_a_non_text_action_reply() -> Result<(), Box<dyn std::error::Error>> {
    let owner = Sandbox::create(sandbox::Create::default().tools(vec![
        sandbox::python(),
        sandbox::tool("freight").action("quote", |_, _: String| async { Ok(json!(7)) }),
    ]))?;
    let mut cell = owner
        .py
        .spawn("tools.freight.quote(tools.city())\nopen('log', 'w').write('quoted')")?;
    let id = wait(cell.next())?
        .and_then(|state| state.pending.first())
        .ok_or("missing city")?
        .id();
    let saved = cell.checkpoint()?;
    drop(cell);
    let mut resumed = owner.py.restore_checkpoint(&saved, &[])?;
    resumed.resolve(id, "Lisbon")?;
    assert_eq!(wait(resumed.next()), Err(Error::InvalidJson));
    assert_eq!(
        owner.fs.read_file(b"log", None).block(),
        Err(sandbox::HostError::NotFound)
    );
    Ok(())
}

#[test]
fn shell_runs_pipelines_and_redirections_on_private_files() -> Result<(), sandbox::HostError> {
    let owner = Sandbox::create(
        sandbox::Create::default()
            .tools(vec![sandbox::javascript(), sandbox::fs(), sandbox::sh()])
            .files(vec![("/work/names".into(), b"Zoe\nAda\n".to_vec())]),
    )?;
    assert_eq!(owner.capabilities().languages, ["js", "sh"]);
    // The file holds the sorted names after exit zero, and the pipe drains before EOF.
    let sorted = script(&owner, "sort names > sorted")?;
    assert_eq!((sorted.exit_code, sorted.stdout.as_str()), (0, ""));
    assert_eq!(owner.fs.read_file(b"sorted", None).block()?, b"Ada\nZoe\n");
    let unique = script(&owner, "printf 'b\\na\\nb\\n' | sort -u | wc -l")?;
    assert_eq!(unique.stdout, "2\n");
    // GNU expr exits 2 on division by zero. The list continues after a failed command.
    assert_eq!(
        script(&owner, "printf x; expr 1 / 0; exit 7; printf y")?,
        sandbox::ShellResult {
            exit_code: 7,
            stdout: "x".into(),
            stderr: "expr: division by zero\n".into(),
        }
    );
    assert_eq!(
        script(&owner, "printf a | grep b || echo none")?.stdout,
        "none\n"
    );
    // A JavaScript write is visible to the next script, and an append sends only its suffix.
    wait(owner.js.exec("await tools.fs.writeFile('log', 'A')"))
        .map_err(|_| sandbox::HostError::Storage)?;
    assert_eq!(script(&owner, "printf B >> log; cat log")?.stdout, "AB");
    Ok(())
}

#[test]
fn shell_reports_failed_commands_as_bash_does() -> Result<(), sandbox::HostError> {
    let owner = Sandbox::create(
        sandbox::Create::default()
            .tools(vec![sandbox::fs(), sandbox::sh()])
            .files(vec![
                ("/work/log".into(), Vec::new()),
                ("/work/secret/key".into(), b"k".to_vec()),
            ]),
    )?;
    let refused = |view: &sandbox::View, source: &str| script(view, source).err();
    let result = |exit_code: u8, stderr: &str| sandbox::ShellResult {
        exit_code,
        stdout: String::new(),
        stderr: stderr.into(),
    };
    // No host PATH: an unknown command exits 127 after the append ran, as `bash -c` does.
    assert_eq!(
        script(&owner, "printf A >> log; cargo build")?,
        result(127, "sh: line 1: cargo: command not found\n")
    );
    assert_eq!(
        script(&owner, "printf 'A")?,
        result(
            2,
            "sh: -c: line 1: unexpected EOF while looking for matching `''\n"
        )
    );
    // A narrower view loses the secret, so the read fails and the list goes on.
    let narrow = owner.scope(sandbox::Scope {
        permissions: Some(sandbox::files::Permissions {
            read: Some(vec!["/work/log".into()]),
            write: Some(vec!["/work".into()]),
            ..Default::default()
        }),
        ..Default::default()
    })?;
    assert_eq!(
        script(&narrow, "cat secret/key; printf B >> log")?,
        result(0, "cat: secret/key: Permission denied\n")
    );
    assert_eq!(owner.fs.read_file(b"log", None).block()?, b"AB");
    assert_eq!(script(&narrow, "cat log")?.stdout, "AB");
    // Without fs a script keeps its utilities but names no file. Without sh it cannot run.
    let streams = owner.scope(sandbox::Scope::default().tools(vec!["sh".into()]))?;
    assert_eq!(script(&streams, "echo hi | tr a-z A-Z")?.stdout, "HI\n");
    assert_eq!(
        script(&streams, "cat log")?,
        result(1, "cat: log: Permission denied\n")
    );
    let files = owner.scope(sandbox::Scope::default().tools(vec!["fs".into()]))?;
    assert_eq!(files.capabilities().languages, Vec::<String>::new());
    assert_eq!(refused(&files, "echo hi"), Some(sandbox::HostError::Denied));
    // A revoked view runs nothing.
    narrow.revoke();
    assert_eq!(
        refused(&narrow, "echo hi"),
        Some(sandbox::HostError::Closed)
    );
    Ok(())
}

#[test]
fn shell_installs_alone_and_commits_to_a_store() -> Result<(), sandbox::HostError> {
    let owner = Sandbox::create_lite(sandbox::Create::default().tools(vec![sandbox::sh()]))?;
    assert_eq!(owner.capabilities().languages, ["sh"]);
    assert_eq!(script(&owner, "seq 3 | wc -l")?.stdout, "3\n");
    assert_eq!(
        script(&owner, "cat x")?.stderr,
        "cat: x: Permission denied\n"
    );
    let declarations = owner.declarations()?;
    assert!(declarations.contains("  sh: {"));
    assert!(!declarations.contains("  js: {"));
    // A script's edits commit before its result returns, so a new owner reads them.
    let store = sandbox::Store::memory()?;
    let create = || sandbox::Create {
        store: Some(store.clone()),
        tools: vec![sandbox::sh(), sandbox::fs()],
        ..Default::default()
    };
    let stored = Sandbox::create(create())?;
    script(&stored, "printf 120 > build")?;
    let next = Sandbox::restore(create())?;
    assert_eq!(script(&next, "cat build")?.stdout, "120");
    assert_eq!(
        script(&stored, "printf 9 > build").err(),
        Some(sandbox::HostError::OwnershipLost)
    );
    Ok(())
}

fn python(view: &sandbox::View, source: &str) -> Result<sandbox::PythonResult, sandbox::HostError> {
    view.py
        .exec(source, &sandbox::PythonOptions::default())
        .block()
}

#[test]
fn python_runs_on_the_files_javascript_and_the_shell_see() -> Result<(), sandbox::HostError> {
    let owner = Sandbox::create(
        sandbox::Create::default()
            .tools(vec![
                sandbox::javascript(),
                sandbox::fs(),
                sandbox::sh(),
                sandbox::python(),
            ])
            .files(vec![("/work/names".into(), b"Zoe\nAda\n".to_vec())]),
    )?;
    assert_eq!(owner.capabilities().languages, ["js", "sh", "py"]);
    // A relative path starts at /work, and the shell reads what Python wrote.
    let sorted = python(
        &owner,
        "open('sorted', 'w').write(''.join(sorted(open('names'))))",
    )?;
    assert_eq!((sorted.exit_code, sorted.stdout.as_str()), (0, ""));
    assert_eq!(script(&owner, "cat /work/sorted")?.stdout, "Ada\nZoe\n");
    wait(
        owner
            .js
            .exec("await tools.fs.appendFile('sorted', 'Bo\\n')"),
    )
    .map_err(|_| sandbox::HostError::Storage)?;
    assert_eq!(
        python(
            &owner,
            "import os\nprint(os.listdir('.'), open('sorted').read().split())"
        )?
        .stdout,
        "['names', 'sorted'] ['Ada', 'Zoe', 'Bo']\n"
    );
    // An uncaught exception prints its traceback and exits 1, as `python -c` does.
    assert_eq!(
        python(&owner, "print('a')\n1/0")?,
        sandbox::PythonResult {
            exit_code: 1,
            stdout: "a\n".into(),
            stderr: "Traceback (most recent call last):\n  File \"<string>\", line 2, in \
                     <module>\nZeroDivisionError: division by zero\n"
                .into(),
        }
    );
    assert_eq!(python(&owner, "import sys\nsys.exit(3)")?.exit_code, 3);
    let piped = owner
        .py
        .exec(
            "import sys\nprint(sys.argv, sys.stdin.read().upper())",
            &sandbox::PythonOptions::default()
                .stdin("hi")
                .argv(vec!["x".into()]),
        )
        .block()?;
    assert_eq!(piped.stdout, "['-c', 'x'] HI\n");
    Ok(())
}

#[test]
fn python_checks_file_grants_at_each_call() -> Result<(), sandbox::HostError> {
    let owner = Sandbox::create(
        sandbox::Create::default()
            .tools(vec![sandbox::fs(), sandbox::python()])
            .files(vec![
                ("/work/log".into(), Vec::new()),
                ("/work/secret/key".into(), b"k".to_vec()),
            ]),
    )?;
    // A narrower view loses the secret, so the read raises and the next write lands.
    let narrow = owner.scope(sandbox::Scope {
        permissions: Some(sandbox::files::Permissions {
            read: Some(vec!["/work/log".into()]),
            write: Some(vec!["/work".into()]),
            ..Default::default()
        }),
        ..Default::default()
    })?;
    let probe = "try:\n    open('secret/key')\nexcept PermissionError as e:\n    print(e)\n\
                 open('log', 'a').write('B')";
    assert_eq!(
        python(&narrow, probe)?.stdout,
        "[Errno 13] Permission denied: 'secret/key'\n"
    );
    assert_eq!(owner.fs.read_file(b"log", None).block()?, b"B");
    assert_eq!(
        python(&owner, "print(open('secret/key').read())")?.stdout,
        "k\n"
    );
    // Without fs a source computes but names no file. Without py it cannot run.
    let compute = owner.scope(sandbox::Scope::default().tools(vec!["py".into()]))?;
    assert_eq!(python(&compute, "print(sum(range(10)))")?.stdout, "45\n");
    assert_eq!(
        python(&compute, "import os\nprint(os.path.exists('log'))")?.stdout,
        "False\n"
    );
    let files = owner.scope(sandbox::Scope::default().tools(vec!["fs".into()]))?;
    assert_eq!(files.capabilities().languages, Vec::<String>::new());
    assert_eq!(
        python(&files, "print(1)").err(),
        Some(sandbox::HostError::Denied)
    );
    // A view's fuel limit stops a loop that never ends.
    let short = owner.scope(sandbox::Scope::default().fuel(1_000_000))?;
    assert_eq!(
        python(&short, "while True: pass").err(),
        Some(sandbox::HostError::Limit)
    );
    // A revoked view runs nothing, and a stored volume refuses Python.
    narrow.revoke();
    assert_eq!(
        python(&narrow, "print(1)").err(),
        Some(sandbox::HostError::Closed)
    );
    // A script's edits commit before its result returns, so a new owner reads them.
    let store = sandbox::Store::memory()?;
    let create = || sandbox::Create {
        store: Some(store.clone()),
        tools: vec![sandbox::python(), sandbox::fs()],
        ..Default::default()
    };
    let stored = Sandbox::create(create())?;
    python(&stored, "open('built', 'w').write('128')")?;
    let next = Sandbox::restore(create())?;
    assert_eq!(
        python(&next, "print(open('built').read(), end='')")?.stdout,
        "128"
    );
    Ok(())
}

#[test]
fn python_serves_guests_through_tools_py_exec() -> Result<(), sandbox::HostError> {
    let owner = Sandbox::create(
        sandbox::Create::default()
            .tools(vec![
                sandbox::javascript(),
                sandbox::fs(),
                sandbox::python(),
            ])
            .files(vec![(
                "/work/prices.csv".into(),
                b"apple,3\npear,5\n".to_vec(),
            )]),
    )?;
    assert!(owner.declarations()?.contains("  py: {"));
    let source = "const r = await tools.py.exec(\"print(sum(int(l.split(',')[1]) for l in \
                  open('prices.csv')))\")\ntext(JSON.stringify(r))";
    assert_eq!(
        wait(owner.js.exec(source))
            .map_err(|_| sandbox::HostError::Storage)?
            .output,
        [Output::Text(
            "{\"exitCode\":0,\"stderr\":\"\",\"stdout\":\"8\\n\"}".into()
        )]
    );
    Ok(())
}

/// Host callbacks that call their sandbox again, as a clock or random source wrapped by an app
/// might.
struct Reentry {
    sandbox: std::sync::OnceLock<Sandbox>,
    armed: std::sync::Mutex<Option<&'static str>>,
    seen: std::sync::Mutex<Vec<String>>,
    parked: std::sync::Mutex<Vec<zembed::Cell>>,
}

impl Reentry {
    /// Spawns from inside the callback named `kind` when armed for it, then drops every parked
    /// handle there.
    fn enter(&self, kind: &'static str) {
        let mut armed = self
            .armed
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if *armed != Some(kind) {
            return;
        }
        *armed = None;
        drop(armed);
        let Some(sandbox) = self.sandbox.get() else {
            return;
        };
        let named = match sandbox.js.spawn("text(1)") {
            Ok(_) => "ok".to_owned(),
            Err(error) => format!("{error:?}"),
        };
        self.seen
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(format!("{kind}:{named}"));
        drop(std::mem::take(
            &mut *self
                .parked
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner),
        ));
    }

    fn arm(&self, kind: &'static str) {
        *self
            .armed
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(kind);
    }
}

#[test]
fn host_callbacks_reach_the_core_and_release_dropped_handles_after_the_call() {
    // A callback that waits on its own call's lock hangs, so the calls run on a thread and the
    // test fails at the bound.
    let (tx, rx) = std::sync::mpsc::sync_channel(1);
    thread::spawn(move || {
        assert!(
            tx.send(reenter_every_callback().map_err(|error| error.to_string()))
                .is_ok()
        );
    });
    assert_eq!(rx.recv_timeout(Duration::from_secs(30)), Ok(Ok(())));
}

fn reenter_every_callback() -> Result<(), Box<dyn std::error::Error>> {
    let reentry = std::sync::Arc::new(Reentry {
        sandbox: std::sync::OnceLock::new(),
        armed: std::sync::Mutex::new(None),
        seen: std::sync::Mutex::new(Vec::new()),
        parked: std::sync::Mutex::new(Vec::new()),
    });
    let (wall, monotonic, number, bytes) = (
        std::sync::Arc::clone(&reentry),
        std::sync::Arc::clone(&reentry),
        std::sync::Arc::clone(&reentry),
        std::sync::Arc::clone(&reentry),
    );
    let created = Sandbox::create(sandbox::Create {
        clock: Some(zembed::Clock {
            wall: std::sync::Arc::new(move || {
                wall.enter("wall");
                77.0
            }),
            monotonic: std::sync::Arc::new(move || {
                monotonic.enter("monotonic");
                5.0
            }),
        }),
        random: Some(zembed::Random {
            number: Some(std::sync::Arc::new(move || {
                number.enter("number");
                0.5
            })),
            bytes: std::sync::Arc::new(move |filled| {
                bytes.enter("bytes");
                filled.fill(7);
                true
            }),
        }),
        tools: vec![sandbox::javascript()],
        ..sandbox::Create::default()
    })?;
    let sandbox = reentry.sandbox.get_or_init(|| created);
    // A manual cell runs its first slice inside `spawn`, so each callback runs under the call.
    let mut sources = vec![
        ("wall", "text(Date.now())", "77"),
        ("monotonic", "text(performance.now())", "0"),
        ("number", "text(Math.random())", "0.5"),
    ];
    // Guests reach the byte source through `crypto`, which the `web` bridge installs.
    if cfg!(feature = "web") {
        sources.push((
            "bytes",
            "text(crypto.getRandomValues(new Uint8Array(1))[0])",
            "7",
        ));
    }
    for &(kind, source, text) in &sources {
        let parked = [sandbox.js.spawn("text(0)")?, sandbox.js.spawn("text(1)")?];
        reentry
            .parked
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .extend(parked);
        reentry.arm(kind);
        let cell = sandbox.js.spawn(source)?;
        assert_eq!(cell.state().status, Status::Ok);
        assert_eq!(
            cell.state().events,
            [zembed::Event::Output(Output::Text(text.into()))]
        );
    }
    assert_eq!(
        *reentry
            .seen
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner),
        sources
            .iter()
            .map(|(kind, _, _)| format!("{kind}:Busy"))
            .collect::<Vec<_>>()
    );
    // The handles dropped inside the callbacks released, so the sandbox still runs.
    assert_eq!(
        wait(sandbox.js.exec("text(2)"))?.output,
        [Output::Text("2".into())]
    );
    Ok(())
}
