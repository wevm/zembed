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
    Call, Error, Event, ExecOptions, Language, Limits, Output, RunError, Sandbox, SessionOptions,
    SpawnOptions, State, Status, TurnLimits, TurnOptions, json, sandbox,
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
            .write_file(b"log", b"private", sandbox::files::Mode::Create)?;
        assert_eq!(owner.fs.read_file(b"log", None)?, b"private");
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
        empty.fs.read_file(b"log", None),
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
fn nested_tools_keep_the_callers_roots_and_grants() -> Result<(), sandbox::HostError> {
    let owner = Sandbox::with_tool(sandbox::tool("market").action(
        "read",
        |call, input| async move {
            let result = call.sandbox.invoke("fs.readText", input).await;
            match result {
                Ok(value) => Ok(value),
                Err(sandbox::HostError::Denied) => Ok(json!("denied")),
                Err(error) => Err(error.to_string().into()),
            }
        },
    ))?;
    let path = json!({"path":"price"});
    assert_eq!(
        wait(owner.invoke("fs.writeText", json!({"path":"price","text":"21"})))?,
        json!({"status":"committed"})
    );
    let read = wait(owner.invoke("market.read", path.clone()))?;
    let version = read
        .pointer("/file/version")
        .and_then(zembed::Value::as_str);
    assert!(version.is_some_and(|value| !value.is_empty()));
    assert_eq!(
        read,
        json!({"file":{"path":"/work/price","startByte":0,"endByte":2,"whole":true,
            "version":version},"lineCount":1,"startLine":1,"text":"21","truncated":false})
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
        })
    );
    Ok(())
}

#[test]
fn nested_modules_inherit_grants_and_start_fresh() -> Result<(), Box<dyn std::error::Error>> {
    let owner = Sandbox::with_tool(
        sandbox::tool("market").action("price", |_, _| async { Ok(json!(42)) }),
    )?;
    let mut session = owner.js.new_session()?;
    let source = r"{
        globalThis.secret = 1;
        const script = 'text([typeof secret, await sandbox.market.price()])';
        const ok = await sandbox.js.exec(script);
        const denied = await sandbox.js.exec(script, {tools:['js']});
        const failed = await sandbox.js.exec('throw 1');
        const limited = await sandbox.js.exec('for (;;) {}', {limits:{fuel:10000}});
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
        })
    );
    for _ in 0..2 {
        assert_eq!(
            wait(session.exec(source)),
            Ok(zembed::Run {
                output: vec![expected.clone()],
                stored: zembed::Stored::new(),
            })
        );
    }
    Ok(())
}

#[test]
fn child_validation_precedes_guest_effects() -> Result<(), sandbox::HostError> {
    let owner = Sandbox::new()?;
    let source = "await sandbox.fs.writeText({path:'marker',text:'bad'})";
    for input in [
        json!({"source":source,"tools":null}),
        json!({"source":source,"limits":{"fuel":1.1}}),
        json!({"source":source,"limits":{"unknown":1}}),
        json!({"source":source,"unknown":true}),
        json!({"source":false}),
    ] {
        assert_eq!(
            wait(owner.invoke("js.exec", input)),
            Err(sandbox::HostError::Unsupported)
        );
    }
    assert_eq!(
        wait(owner.js.exec(
            "text('before'); await Promise.all([
                sandbox.fs.writeText({path:'marker',text:'bad'}),
                sandbox.js.exec('text(42)', {limits:{fuel:0}})
            ])"
        )),
        Err(RunError::Failed {
            error: zembed::Failure {
                message: "Invalid js.exec request.".into(),
                stack: None,
            },
            output: vec![Output::Text("before".into())],
            stored: zembed::Stored::new(),
        })
    );
    assert_eq!(
        owner.fs.read_text("marker", None),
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
                .exec("text((await sandbox.js.exec('text(42)')).limit)")
        ),
        Ok(zembed::Run {
            output: vec![Output::Text("memoryBytes".into())],
            stored: zembed::Stored::new(),
        })
    );
    Ok(())
}

#[test]
fn scoped_js_and_guest_js_each_consume_one_level() -> Result<(), sandbox::HostError> {
    let owner = Sandbox::with_tool(sandbox::tool("market").action(
        "depth",
        |call, _| async move {
            if call.id < 14 {
                return call
                    .sandbox
                    .invoke("market.depth", json!(null))
                    .await
                    .map_err(|e| e.to_string().into());
            }
            // The handler enters level 15, then the guest enters 16 and attempts 17.
            let result = call
                .sandbox
                .js
                .exec(
                    r#"
                        text((await sandbox.js.exec('text(42)')).output[0].text);
                        const source = "await sandbox.js.exec('text(0)')";
                        text((await sandbox.js.exec(source)).limit);
                    "#,
                )
                .await
                .map_err(|e| e.to_string())?;
            assert_eq!(
                result.output,
                vec![Output::Text("42".into()), Output::Text("operations".into())]
            );
            Ok(json!(call.id))
        },
    ))?;
    assert_eq!(wait(owner.invoke("market.depth", json!(null)))?, json!(14));
    Ok(())
}

#[test]
fn handler_files_share_the_call_budget() -> Result<(), sandbox::HostError> {
    let tool = sandbox::tool("market").action("write", |call, _| async move {
        // The action itself holds one of the run's 256 calls.
        for _ in 1..256 {
            call.sandbox
                .fs
                .write_file(b"log", b"x", sandbox::files::Mode::Upsert)
                .map_err(|e| e.to_string())?;
        }
        let refused = call
            .sandbox
            .fs
            .write_file(b"log", b"y", sandbox::files::Mode::Upsert)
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
    assert_eq!(owner.fs.read_file_utf8(b"log")?, "x");
    Ok(())
}

#[test]
fn nested_actions_share_one_budget() -> Result<(), sandbox::HostError> {
    let tool = sandbox::tool("market")
        .action("echo", |_, value| async move { Ok(value) })
        .action("batch", |call, _| async move {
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
        .action("depth", |call, _| async move {
            if call.id == 16 {
                assert_eq!(
                    call.sandbox.invoke("market.echo", json!(1)).await,
                    Err(sandbox::HostError::Limit)
                );
                return Ok(json!(call.id));
            }
            call.sandbox
                .invoke("market.depth", json!(null))
                .await
                .map_err(|e| e.to_string().into())
        });
    let owner =
        Sandbox::create_lite(sandbox::Create::default().tools(vec![tool, sandbox::javascript()]))?;
    assert_eq!(wait(owner.invoke("market.batch", json!(null)))?, json!(256));
    assert_eq!(wait(owner.invoke("market.depth", json!(null)))?, json!(16));
    // One child and its 255 calls leave no room for a sibling in the parent.
    assert_eq!(
        wait(owner.js.exec(
            "const result = await sandbox.js.exec(`
            for (let i = 0; i < 255; i++) await sandbox.market.echo(i)
        `);
        text(result.status); await sandbox.market.echo(256)"
        )),
        Err(RunError::Limited {
            limit: sandbox::Limit::Operations,
            output: vec![Output::Text("ok".into())],
            stored: zembed::Stored::new(),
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
fn private_namespace_entry_types() -> Result<(), sandbox::HostError> {
    use sandbox::{
        HostError,
        files::{Dirent, FileType, Mode},
    };
    let owner = Sandbox::new()?;
    let fs = &owner.fs;
    fs.mkdir(b"src/docs", true)?;
    assert_eq!(fs.mkdir(b"src", false), Err(HostError::Exists));
    fs.write_file(b"src/a", b"a\na", Mode::Upsert)?;
    assert_eq!(fs.readdir(b"src/a"), Err(HostError::NotDirectory));
    assert_eq!(fs.rmdir(b"src", false), Err(HostError::NotEmpty));
    assert_eq!(fs.unlink(b"src"), Err(HostError::IsDirectory));
    assert_eq!(
        fs.readdir_with_file_types(b"src")?,
        [
            Dirent {
                name: b"a".to_vec(),
                kind: FileType::File
            },
            Dirent {
                name: b"docs".to_vec(),
                kind: FileType::Directory
            },
        ]
    );
    let dir = fs.mkdtemp(b"build-")?;
    assert!(dir.starts_with(b"/work/build-"));
    assert_eq!(fs.realpath(&dir)?, dir);
    fs.rmdir(&dir, false)?;
    Ok(())
}

#[test]
fn private_namespace_and_guest_edits() -> Result<(), Box<dyn std::error::Error>> {
    use sandbox::HostError;
    let owner = Sandbox::new()?;
    let fs = &owner.fs;
    let result = wait(owner.js.exec(
        r"
        import {fs} from 'zembed';
        await fs.mkdir('src/docs',{recursive:true});
        await fs.writeFile('src/a','a\na');
        const {file} = await fs.readText('src/a', {startLine:2,lineCount:1});
        const first = await fs.edit(file, {oldText:'a',newText:'B'});
        const stale = await fs.edit(file, {oldText:'B',newText:'C'});
        const whole = await fs.readText('src/a');
        const reset = await fs.writeText(whole.file,'ok');
        await fs.cp('src','copy',{recursive:true});
        await fs.rename('copy/a','copy/b');
        await fs.appendFile('copy/b',new Uint8Array([0,255]));
        await fs.copyFile('copy/b','binary');
        await fs.truncate('copy/b',2);
        const names = await fs.readdir('copy',{withFileTypes:true});
        text([first.status,stale.status,whole.text,reset.status,await fs.readFile('copy/b','utf8'),
            names,Array.from(await fs.readFile('binary')),await fs.stat('copy/b')]);
    ",
    ))?;
    let expected = json!(["committed","conflict","a\nB","committed","ok",
        [{"name":"b","type":"file"},{"name":"docs","type":"directory"}],
        [111,107,0,255],{"size":2,"type":"file"}]);
    assert_eq!(result.output, vec![Output::Text(expected.to_string())]);
    assert_eq!(
        fs.glob(b"copy/*")?,
        [b"copy/b".to_vec(), b"copy/docs".to_vec()]
    );
    assert_eq!(fs.read_file_utf8(b"binary")?, "ok\0\u{fffd}");
    assert_eq!(
        fs.copy_file(b"src/a", b"binary", true),
        Err(HostError::Exists)
    );
    fs.rm(b"copy", true, false)?;
    fs.rm(b"copy", false, true)?;
    assert_eq!(fs.access(b"copy/b"), Err(HostError::NotFound));
    Ok(())
}

/// A flat map from backend path to bytes, where `None` marks a directory.
#[derive(Default)]
struct Memory(std::sync::Mutex<std::collections::BTreeMap<String, Option<Vec<u8>>>>);

impl Memory {
    fn map(
        &self,
    ) -> std::sync::MutexGuard<'_, std::collections::BTreeMap<String, Option<Vec<u8>>>> {
        self.0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    #[expect(clippy::option_option, reason = "The inner None marks a directory.")]
    fn get(&self, path: &str) -> Option<Option<Vec<u8>>> {
        self.map().get(path).cloned()
    }
}

fn parent(path: &str) -> &str {
    match path.rfind('/') {
        Some(0) | None => "/",
        Some(index) => &path[..index],
    }
}

impl sandbox::files::backend::Backend for Memory {
    fn read(&self, path: &str) -> Result<Vec<u8>, sandbox::files::backend::Failure> {
        use sandbox::files::backend::Failure;
        match self.map().get(path) {
            Some(Some(data)) => Ok(data.clone()),
            Some(None) => Err(Failure::IsDirectory),
            None => Err(Failure::NotFound),
        }
    }

    fn write(&self, path: &str, data: &[u8]) -> Result<(), sandbox::files::backend::Failure> {
        self.map().insert(path.into(), Some(data.to_vec()));
        Ok(())
    }

    fn list(
        &self,
        path: &str,
    ) -> Result<Vec<sandbox::files::backend::Entry>, sandbox::files::backend::Failure> {
        use sandbox::files::backend::{Entry, Kind};
        let map = self.map();
        Ok(map
            .iter()
            .filter(|(key, _)| key.as_str() != "/" && parent(key) == path)
            .map(|(key, value)| Entry {
                name: key[key.rfind('/').unwrap_or(0) + 1..].into(),
                kind: if value.is_some() {
                    Kind::File
                } else {
                    Kind::Directory
                },
            })
            .collect())
    }

    fn stat(
        &self,
        path: &str,
    ) -> Result<sandbox::files::backend::Stat, sandbox::files::backend::Failure> {
        use sandbox::files::backend::{Failure, Kind, Stat};
        if path == "/" {
            return Ok(Stat {
                kind: Kind::Directory,
                size: 0,
            });
        }
        match self.map().get(path) {
            Some(Some(data)) => Ok(Stat {
                kind: Kind::File,
                size: data.len() as u64,
            }),
            Some(None) => Ok(Stat {
                kind: Kind::Directory,
                size: 0,
            }),
            None => Err(Failure::NotFound),
        }
    }

    fn mkdir(&self, path: &str) -> Result<(), sandbox::files::backend::Failure> {
        self.map().insert(path.into(), None);
        Ok(())
    }

    fn remove(&self, path: &str) -> Result<(), sandbox::files::backend::Failure> {
        self.map().remove(path);
        Ok(())
    }

    fn rename(&self, source: &str, target: &str) -> Result<(), sandbox::files::backend::Failure> {
        let mut map = self.map();
        let prefix = format!("{source}/");
        let moved: Vec<String> = map
            .keys()
            .filter(|key| key.as_str() == source || key.starts_with(&prefix))
            .cloned()
            .collect();
        for key in moved {
            let value = map.remove(&key).flatten();
            let kept = map.entry(format!("{target}{}", &key[source.len()..]));
            *kept.or_default() = value;
        }
        Ok(())
    }
}

#[test]
fn backend_replaces_the_private_tree() -> Result<(), Box<dyn std::error::Error>> {
    use sandbox::{HostError, files::backend::Backend};
    let memory = Arc::new(Memory::default());
    let backend: Arc<dyn Backend> = memory.clone();
    let tool = |backend: &Arc<dyn Backend>| {
        sandbox::Tool::from(sandbox::FsOptions {
            backend: Some(Arc::clone(backend)),
            root: None,
        })
    };
    let refused = Sandbox::create(sandbox::Create {
        store: Some(sandbox::Store::memory()?),
        tools: vec![tool(&backend)],
        ..Default::default()
    });
    assert!(matches!(refused, Err(HostError::Unsupported)));
    let owner = Sandbox::create(sandbox::Create {
        files: vec![("/work/seed".into(), b"S".to_vec())],
        tools: vec![tool(&backend)],
        ..Default::default()
    })?;
    assert_eq!(memory.get("/seed"), Some(Some(b"S".to_vec())));
    let result = wait(owner.js.exec(
        r"
        import {fs} from 'zembed';
        await fs.mkdir('src/docs',{recursive:true});
        await fs.writeFile('src/a','a\na');
        const {file} = await fs.readText('src/a', {startLine:2,lineCount:1});
        const first = await fs.edit(file, {oldText:'a',newText:'B'});
        const stale = await fs.edit(file, {oldText:'B',newText:'C'});
        const whole = await fs.readText('src/a');
        const reset = await fs.writeText(whole.file,'ok');
        await fs.cp('src','copy',{recursive:true});
        await fs.rename('copy/a','copy/b');
        await fs.appendFile('copy/b',new Uint8Array([0,255]));
        await fs.copyFile('copy/b','binary');
        await fs.truncate('copy/b',2);
        const names = await fs.readdir('copy',{withFileTypes:true});
        text([first.status,stale.status,whole.text,reset.status,await fs.readFile('copy/b','utf8'),
            names,Array.from(await fs.readFile('binary')),await fs.stat('copy/b')]);
    ",
    ))?;
    let expected = json!(["committed","conflict","a\nB","committed","ok",
        [{"name":"b","type":"file"},{"name":"docs","type":"directory"}],
        [111,107,0,255],{"size":2,"type":"file"}]);
    assert_eq!(result.output, vec![Output::Text(expected.to_string())]);
    // The guest's writes live in the backend under paths relative to /work.
    assert_eq!(memory.get("/src/a"), Some(Some(b"ok".to_vec())));
    assert_eq!(memory.get("/copy/docs"), Some(None));
    assert_eq!(memory.get("/binary"), Some(Some(vec![111, 107, 0, 255])));
    assert!(memory.map().keys().all(|key| !key.starts_with("/work")));
    // A write the storage makes outside the sandbox reaches the next read.
    memory
        .map()
        .insert("/seed".into(), Some(b"outside".to_vec()));
    assert_eq!(owner.fs.read_file_utf8(b"seed")?, "outside");
    owner.fs.rm(b"copy", true, false)?;
    assert_eq!(owner.fs.access(b"copy/b"), Err(HostError::NotFound));
    assert_eq!(memory.get("/copy/b"), None);
    // A backend can appear at the host's own path. A private tree cannot move.
    let moved = Arc::new(Memory::default());
    let repo = Sandbox::create(sandbox::Create {
        files: vec![("/project/seed".into(), b"21".to_vec())],
        tools: vec![sandbox::Tool::from(sandbox::FsOptions {
            backend: Some(moved.clone()),
            root: Some("/project".into()),
        })],
        ..Default::default()
    })?;
    assert_eq!(repo.capabilities().cwd.as_deref(), Some("/project"));
    let out = wait(repo.js.exec(
        r"
        const seed = await sandbox.fs.readFile('/project/seed', 'utf8')
        await sandbox.fs.writeFile('out', String(2 * Number(seed)))
        text(await sandbox.fs.realpath('out'))
    ",
    ))?;
    assert_eq!(out.output, vec![Output::Text("/project/out".into())]);
    assert_eq!(moved.get("/out"), Some(Some(b"42".to_vec())));
    assert_eq!(
        repo.fs.read_file(b"/work/out", None),
        Err(HostError::Denied)
    );
    let private = Sandbox::create(sandbox::Create {
        tools: vec![sandbox::Tool::from(sandbox::FsOptions {
            backend: None,
            root: Some("/project".into()),
        })],
        ..Default::default()
    });
    assert!(matches!(private, Err(HostError::Unsupported)));
    #[cfg(feature = "node")]
    {
        let node = wait(owner.js.exec(
            "const fs=require('node:fs'); fs.writeFileSync('node','N'); \
             text(fs.readFileSync('seed','utf8'))",
        ))?;
        assert_eq!(node.output, [Output::Text("outside".into())]);
        assert_eq!(memory.get("/node"), Some(Some(b"N".to_vec())));
    }
    Ok(())
}

#[cfg(feature = "node")]
#[test]
fn private_node_workspace_follows_the_view() -> Result<(), Box<dyn std::error::Error>> {
    let owner = Sandbox::new()?;
    owner.fs.mkdir(b"dir", false)?;
    owner.fs.append_file(b"other", b"hidden")?;
    let view = owner.scope(sandbox::Scope {
        cwd: Some("/work/dir".into()),
        permissions: Some(sandbox::files::Permissions {
            read: Some(vec!["/work/dir".into()]),
            write: Some(vec!["/work/dir".into()]),
            ..Default::default()
        }),
        ..Default::default()
    })?;
    let result = wait(view.js.exec(
        r"
        const fs = require('node:fs');
        fs.writeFileSync('a',Buffer.from([0,1,255,128]));
        const child = await sandbox.js.exec(`const fs=require('node:fs');
            fs.renameSync('a','b'); text([fs.existsSync('/work/other'),fs.readdirSync('.')]);`);
        text(child.output[0].text);
    ",
    ))?;
    assert_eq!(result.output, vec![Output::Text(r#"[false,["b"]]"#.into())]);
    assert_eq!(owner.fs.read_file(b"dir/b", None)?, [0, 1, 255, 128]);
    let cell = owner
        .js
        .spawn("text(Array.from(require('fs').readFileSync('dir/b')))")?;
    assert_eq!(
        cell.state().events,
        [Event::Output(Output::Text("[0,1,255,128]".into()))]
    );
    let mut session = owner.js.new_session()?;
    let denied = wait(session.exec_with(
        "text(require('fs').existsSync('other'))",
        ExecOptions {
            tools: Some(vec!["js".into()]),
            ..Default::default()
        },
    ))?;
    assert_eq!(denied.output, [Output::Text("false".into())]);
    let allowed = wait(session.exec(
        r"
        import {fs} from 'zembed';
        require('fs').appendFileSync('other','!');
        text(await fs.readFile('other','utf8'));
    ",
    ))?;
    assert_eq!(allowed.output, [Output::Text("hidden!".into())]);
    assert_eq!(owner.fs.read_file_utf8(b"other")?, "hidden!");
    Ok(())
}

#[test]
fn private_volume_transcript() -> Result<(), sandbox::HostError> {
    use sandbox::files::{Commit, Permissions, Target};
    let sandbox = Sandbox::create_lite(sandbox::Create {
        files: vec![("/work/log".into(), b"A".to_vec())],
        tools: vec![sandbox::fs()],
        ..Default::default()
    })?;
    assert_eq!(sandbox.capabilities().languages, Vec::<String>::new());
    assert!(matches!(sandbox.js.spawn("text(1)"), Err(Error::Denied)));
    let reader = sandbox.scope(sandbox::Scope {
        permissions: Some(Permissions {
            read: Some(vec!["/work".into()]),
            ..Default::default()
        }),
        ..Default::default()
    })?;
    let first = reader
        .scope(sandbox::Scope::default())?
        .fs
        .read_text("log", None)?;
    assert_eq!(first.text, "A");
    assert_eq!(
        reader.fs.edit(&first.file, "A", "X", false),
        Err(sandbox::HostError::Denied)
    );
    assert_eq!(
        reader.fs.append_file(b"log", b"B"),
        Err(sandbox::HostError::Denied)
    );
    let bare = reader.scope(sandbox::Scope {
        permissions: Some(Permissions {
            read: Some(vec![]),
            write: Some(vec![]),
            ..Default::default()
        }),
        ..Default::default()
    })?;
    assert_eq!(
        bare.fs.read_text("log", None),
        Err(sandbox::HostError::Denied)
    );
    assert!(matches!(
        reader.scope(sandbox::Scope {
            permissions: Some(Permissions {
                write: Some(vec!["/work".into()]),
                ..Default::default()
            }),
            ..Default::default()
        }),
        Err(sandbox::HostError::Denied)
    ));
    assert_eq!(reader.fs.read_text("log", None)?, first);
    let peer = sandbox.scope(sandbox::Scope::default())?;
    assert!(matches!(
        peer.fs.append_file(b"/work/log", b"B")?,
        Commit::Committed { .. }
    ));
    assert_eq!(
        sandbox.fs.edit(&first.file, "A", "X", false)?,
        Commit::Conflict
    );
    let second = reader.fs.read_text("log", None)?;
    assert_eq!(second.text, "AB");
    assert_ne!(first.file.version, second.file.version);
    let fresh = sandbox.fs.edit(&second.file, "A", "X", false)?;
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
    let reset = sandbox.fs.write_text(Target::File(&current.file), "A")?;
    assert_eq!(
        sandbox.fs.edit(&first.file, "A", "X", false)?,
        Commit::Conflict
    );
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
        sandbox.fs.write_text(Target::Path("lines"), "A\nA")?,
        Commit::Committed { .. }
    ));
    assert_eq!(
        sandbox.fs.write_text(Target::Path("lines"), "B")?,
        Commit::Conflict
    );
    let line = reader.fs.read_text("lines", Some((2, 1)))?;
    assert!(!line.file.whole);
    assert!(!line.truncated);
    assert!(matches!(
        sandbox.fs.edit(&line.file, "A", "X", false)?,
        Commit::Committed { .. }
    ));
    assert_eq!(reader.fs.read_text("lines", None)?.text, "A\nX");
    sandbox.close();
    assert_eq!(
        reader.fs.read_text("log", None),
        Err(sandbox::HostError::Closed)
    );
    Ok(())
}

#[test]
fn private_reads_own_split_ranges_through_eof() -> Result<(), sandbox::HostError> {
    use sandbox::files::Mode;
    // Split one scalar across two 192 KiB slabs. The last read requests more than remains.
    let prefix = "x".repeat((192 << 10) - 2);
    let contents = format!("{prefix}🦀\nlast");
    let sandbox = Sandbox::create_lite(sandbox::Create {
        files: vec![("/work/data".into(), contents.as_bytes().to_vec())],
        tools: vec![sandbox::fs()],
        ..Default::default()
    })?;
    let text = sandbox.fs.read_text("data", Some((1, 1)))?;
    let bytes = sandbox
        .fs
        .read_file(b"data", Some((prefix.len() as u64, u32::MAX)))?;
    sandbox.fs.write_file(b"data", b"short", Mode::Replace)?;
    sandbox.close();
    assert_eq!(bytes, "🦀\nlast".as_bytes());
    assert_eq!(text.text, format!("{prefix}🦀\n"));
    assert_eq!(text.file.end_byte, (192 << 10) + 3);
    Ok(())
}

#[test]
fn private_writers_share_one_version() -> Result<(), sandbox::HostError> {
    use sandbox::files::{Commit, Mode};
    let sandbox = Sandbox::create(sandbox::Create {
        tools: vec![sandbox::fs(), sandbox::javascript()],
        ..Default::default()
    })?;
    sandbox.fs.write_file(b"log", b"start", Mode::Create)?;
    let before = sandbox.fs.read_text("log", None)?;
    let a = sandbox.scope(sandbox::Scope::default())?;
    let b = sandbox.scope(sandbox::Scope::default())?;
    let (one, two) = thread::scope(|s| {
        let first = s.spawn(|| a.fs.edit(&before.file, "start", "left", false));
        let other = b.fs.edit(&before.file, "start", "right", false);
        (first.join(), other)
    });
    let one = one.map_err(|_| sandbox::HostError::Unsupported)??;
    let two = two?;
    let text = match (one, two) {
        (Commit::Committed { .. }, Commit::Conflict) => "left",
        (Commit::Conflict, Commit::Committed { .. }) => "right",
        _ => return Err(sandbox::HostError::Unsupported),
    };
    assert_eq!(sandbox.fs.read_text("log", None)?.text, text);
    Ok(())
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
            language: Language::Ts,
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
fn machine_scopes_and_stops() -> Result<(), sandbox::HostError> {
    let sandbox = Sandbox::with_tool(sandbox::tool("market").action(
        "price",
        |call, input| async move {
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
                fuel: Some(10_000_000_000),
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
            "await sandbox.market.price()",
            sandbox::Exec::default().tools(vec!["js".into()])
        )),
        Err(RunError::Denied {
            tool: "market.price".into(),
            output: vec![],
            stored: zembed::Stored::new(),
        })
    );
    for (source, text) in [
        (
            "globalThis.x=1;text(2 * await sandbox.market.price())",
            "42",
        ),
        (
            "text(await sandbox.market.price('missing').catch(e => e.message))",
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
            })
        );
    }
    assert_eq!(
        wait(bare.js.exec("await sandbox.market.price()")),
        Err(RunError::Denied {
            tool: "market.price".into(),
            output: vec![],
            stored: zembed::Stored::new(),
        })
    );
    // A net-only scope narrows hosts and keeps file roots. It cannot add a host.
    let net = |names: &[&str]| sandbox::files::Permissions {
        net: Some(names.iter().map(|&name| name.into()).collect()),
        ..Default::default()
    };
    let owner = Sandbox::create(sandbox::Create {
        permissions: Some(net(&["api.example.org", "cdn.example.org"])),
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
                stored: zembed::Stored::new(),
            },
        ),
        (
            "for(;;){}",
            RunError::Limited {
                limit: sandbox::Limit::Fuel,
                output: vec![],
                stored: zembed::Stored::new(),
            },
        ),
        (
            "let a=[];for(;;)a.push(new Array(1000).fill(100))",
            RunError::Limited {
                limit: sandbox::Limit::MemoryBytes,
                output: vec![],
                stored: zembed::Stored::new(),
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
            .action("hold", move |_, _| {
                assert!(tx.try_send(()).is_ok());
                pending()
            })
            .action("price", |_, _| async { Ok(json!(21)) }),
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
                        .exec("await sandbox.js.exec('await sandbox.market.hold()')")
                ),
                Err(RunError::Cancelled { output: vec![] })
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
        files.read_text("price", None),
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
        wait(sibling.js.exec("text(await sandbox.market.price())"))?.output,
        [Output::Text("21".into())]
    );
    Ok(())
}

#[test]
fn invocation_expires_on_return_and_drop() -> Result<(), Box<dyn std::error::Error>> {
    let (tx, rx) = std::sync::mpsc::sync_channel(1);
    let owner = Sandbox::with_tool(sandbox::tool("market").action("retain", move |call, hold| {
        assert!(tx.try_send(call.sandbox).is_ok());
        async move {
            if hold == true {
                pending::<()>().await;
            }
            Ok(json!(21))
        }
    }))?;
    assert_eq!(
        wait(owner.js.exec("text(await sandbox.market.retain(false))"))?.output,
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
            files.append_file(b"log", b"late"),
            Err(sandbox::HostError::Closed)
        );
    }
    assert_eq!(
        owner.fs.read_text("log", None),
        Err(sandbox::HostError::NotFound)
    );
    Ok(())
}

#[test]
fn pending_handlers_hold_owner_slots_until_drop() -> Result<(), sandbox::HostError> {
    let owner = Sandbox::with_tool(
        sandbox::tool("market")
            .action("hold", |_, _| pending())
            .action("price", |_, _| async { Ok(json!(21)) }),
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
    let owner = Sandbox::with_tool(sandbox::tool("market").action("hold", move |_, _| {
        assert!(tx.try_send(()).is_ok());
        pending()
    }))?;
    let view = owner.scope(sandbox::Scope::default())?;
    thread::scope(|scope| {
        scope.spawn(|| {
            assert_eq!(
                wait(view.js.exec("await sandbox.market.hold()")),
                Err(RunError::Cancelled { output: vec![] })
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
fn session_listeners_detach_and_release_captures() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let mut session = sandbox.js.new_session()?;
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
    wait(session.exec_with(
        "store('x', 1); text(2)",
        ExecOptions::default().on_event(observe('c')),
    ))?;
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
    let sandbox = Sandbox::with_tool(
        sandbox::tool("market").action("echo", |_, input| async move { Ok(input) }),
    )?;
    let mut session = sandbox
        .js
        .session()
        .create(SessionOptions::default().stored([("seed".into(), json!(3))].into()))?;
    let mut stores = Vec::new();
    let first = wait(
        session.exec_with(
            "let n: number = await sandbox.market.echo(load('seed'));
                 const bump = () => ++n; store('a', bump())",
            ExecOptions::default()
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
        zembed::Run {
            output: vec![],
            stored: [("a".into(), json!(4))].into(),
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
    let mut restored = sandbox.js.session().restore(&session.snapshot()?)?;
    assert!(restored.current().is_none());
    let next = wait(restored.exec("text(load('a')); store('b', bump())"))?;
    assert_eq!(
        next,
        zembed::Run {
            output: vec![Output::Text("4".into())],
            stored: [("b".into(), json!(6))].into(),
        }
    );
    Ok(())
}

#[test]
fn session_restores_active_turn_without_replay() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let mut session = sandbox.js.new_session()?;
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
    drop(active);
    assert_eq!(session.snapshot(), Err(Error::SessionUnavailable));
    assert!(matches!(session.spawn(""), Err(Error::SessionUnavailable)));
    assert!(matches!(sandbox.js.restore(&paused), Err(Error::Restore)));
    let mut restored = sandbox.js.session().restore(&paused)?;
    let mut active = restored.current().ok_or(Error::SessionUnavailable)?;
    for _ in 0..256 {
        if active.proceed()?.status != Status::Paused {
            break;
        }
    }
    assert_eq!(active.state().status, Status::Waiting);
    let mut waiting = sandbox.js.session().restore(&active.snapshot()?)?;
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
    let sandbox = Sandbox::new()?;
    let mut session = sandbox.js.session().create(SessionOptions {
        limits: Limits {
            max_checks: 1,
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
            limit: sandbox::Limit::Fuel,
            output: vec![],
            stored: zembed::Stored::new(),
        })
    );
    assert_eq!(session.snapshot(), Err(Error::SessionUnavailable));
    assert!(matches!(session.spawn(""), Err(Error::SessionUnavailable)));
    let mut restored = sandbox.js.session().restore(&before)?;
    assert_eq!(
        restored.spawn("text(42)")?.state().events,
        [Event::Output(Output::Text("42".into()))]
    );
    Ok(())
}

#[test]
fn sync_tools_answer_without_await() -> Result<(), Box<dyn std::error::Error>> {
    let saved = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
    let kept = Arc::clone(&saved);
    let bytes = sandbox::tool("bytes").sync_action("put", move |input| {
        let text = input.as_str().ok_or_else(|| String::from("text"))?;
        let mut list = kept.lock().map_err(|_poison| String::from("lock"))?;
        list.push(text.into());
        Ok(json!(list.len() - 1))
    });
    let mixed = sandbox::tool("mixed")
        .sync_action("a", |_| Ok(json!(1)))
        .action("b", |_, _| async { Ok(json!(2)) });
    assert!(matches!(
        Sandbox::create(sandbox::Create::default().tools(vec![mixed])),
        Err(sandbox::HostError::Unsupported)
    ));
    let owner = Sandbox::create(sandbox::Create::default().tools(vec![bytes]))?;
    let source = r"
        const first = sandbox.bytes.put('a')
        let failed
        try { sandbox.bytes.put(1) } catch (error) { failed = error.message }
        text(JSON.stringify([first, sandbox.bytes.put('b'), failed]))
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
            "text(String(sandbox.bytes.put('c')))",
            ExecOptions {
                tools: Some(vec!["js".into()]),
                ..Default::default()
            },
        ));
        assert!(narrowed.is_err());
        let full = wait(session.exec("text(String(sandbox.bytes.put('d')))"))?;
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
    let sandbox = Sandbox::with_tool(
        sandbox::tool("market").action("echo", |_, input| async move { Ok(input) }),
    )?;
    let script = "text(await sandbox.market.echo(7).catch(e=>e.message));
                  text(await tools.other().catch(e=>e.message))";
    let mut session = sandbox.js.new_session()?;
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
    Ok(())
}

#[test]
fn runtime_images_start_every_cell_from_setup() -> Result<(), Box<dyn std::error::Error>> {
    use zembed::image;
    let ledger = "(() => { let total = 5; globalThis.ledger = { add: (n) => total += n } })()";
    let bytes = image::build(&image::BuildOptions {
        scripts: vec![ledger.into(), "globalThis.rate = 2".into()],
        ..Default::default()
    })?;
    image::validate(&bytes)?;
    let shared: Arc<[u8]> = bytes.clone().into();
    let sandbox = Sandbox::with_tool(sandbox::JavaScriptOptions {
        image: Some(Arc::clone(&shared)),
        ..Default::default()
    })?;
    // Each fresh run and child starts at the setup state, so the totals never accumulate.
    let text = |run: zembed::Run| run.output;
    for _ in 0..2 {
        let run = wait(sandbox.js.exec("text(ledger.add(7) * rate)"))?;
        assert_eq!(text(run), [Output::Text("24".into())]);
    }
    let child = "const c = await sandbox.js.exec('text(ledger.add(1))'); text(c.output[0].text)";
    assert_eq!(
        text(wait(sandbox.js.exec(child))?),
        [Output::Text("6".into())]
    );
    let mut session = sandbox.js.session().create(SessionOptions::default())?;
    assert_eq!(
        text(wait(session.exec("text(ledger.add(1))"))?),
        [Output::Text("6".into())]
    );
    assert_eq!(
        text(wait(session.exec("text(ledger.add(1))"))?),
        [Output::Text("7".into())]
    );
    let mut restored = sandbox.js.session().restore(&session.snapshot()?)?;
    assert_eq!(
        text(wait(restored.exec("text(ledger.add(1))"))?),
        [Output::Text("8".into())]
    );
    // The last byte belongs to the heap checksum.
    let mut damaged = bytes.clone();
    if let Some(last) = damaged.last_mut() {
        *last ^= 1;
    }
    let truncated = bytes.get(..bytes.len() - 16).ok_or("short image")?;
    for bad in [damaged.as_slice(), truncated, &[0_u8; 4]] {
        assert_eq!(image::validate(bad), Err(sandbox::HostError::InvalidImage));
        let created = Sandbox::with_tool(sandbox::JavaScriptOptions {
            image: Some(bad.into()),
            ..Default::default()
        });
        assert!(matches!(created, Err(sandbox::HostError::InvalidImage)));
    }
    for (script, name) in [
        ("Date.now()", "ClockDuringSetup: "),
        ("Math.random()", "RandomDuringSetup: "),
        ("Promise.resolve().then(() => {})", "PendingJobs: "),
        ("throw new Error('no ledger')", "ScriptFailed: no ledger"),
        ("let = ;", "InvalidScript: "),
        ("for (;;) {}", "SetupFuelExhausted: "),
    ] {
        let failed = image::build(&image::BuildOptions {
            scripts: vec![script.into()],
            ..Default::default()
        });
        assert!(
            matches!(&failed, Err(sandbox::HostError::ImageSetup(text)) if text.starts_with(name)),
            "{script}: {failed:?}"
        );
    }
    Ok(())
}

#[test]
fn machine_budgets_survive_zero_and_restore() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::create(sandbox::Create {
        tools: vec![
            sandbox::JavaScriptOptions {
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
                stored: zembed::Stored::new(),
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
            storage_bytes: 200,
            ..Default::default()
        },
    )?;
    assert_eq!(full.state().status, Status::Failed);
    assert!(matches!(
        sandbox.js.spawn_with(
            "",
            SpawnOptions {
                limits: Limits {
                    memory_bytes: (1 << 20) - 1,
                    ..Default::default()
                },
                ..Default::default()
            }
        ),
        Err(Error::Open)
    ));
    Ok(())
}

#[cfg(feature = "web")]
#[test]
fn synchronous_sources_follow_the_cell() -> Result<(), Box<dyn std::error::Error>> {
    use zembed::{Clock, Random};
    let sandbox = Sandbox::create(sandbox::Create {
        clock: Some(Clock {
            wall: Arc::new(|| 1234.0),
            monotonic: Arc::new(|| 17.0),
        }),
        random: Some(Random {
            number: Arc::new(|| 0.25),
            bytes: Arc::new(|bytes| {
                bytes.fill(9);
                true
            }),
        }),
        tools: vec![sandbox::JavaScriptOptions::default().into()],
        ..Default::default()
    })?;
    let source = "text([Date.now(), performance.now(),
        Math.random(), crypto.getRandomValues(new Uint8Array(1))[0]])";
    // The monotonic source reads 17 at start, which becomes the time origin.
    let expected = [Event::Output(Output::Text("[1234,0,0.25,9]".into()))];
    let mut cell = sandbox
        .js
        .spawn(&format!("await tools.resume(); {source}"))?;
    let mut restored = sandbox.js.restore(&cell.snapshot()?)?;
    assert_eq!(restored.state().events, []);
    let state = restored.resolve(1, json!(null))?;
    assert_eq!(state.status, Status::Ok, "{state:?}");
    assert_eq!(state.events, expected);
    let fresh = wait(sandbox.js.exec(source))?;
    assert_eq!(fresh.output, [Output::Text("[1234,0,0.25,9]".into())]);
    let recycled = sandbox
        .js
        .spawn_reusing(source, SpawnOptions::default(), Some(cell))?;
    assert_eq!(recycled.state().events, expected);
    Ok(())
}

#[cfg(feature = "node")]
#[test]
fn workspace_roots_and_environment_only_narrow() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::create(sandbox::Create {
        env: [("KEEP".into(), "yes".into()), ("DROP".into(), "no".into())].into(),
        tools: vec![sandbox::JavaScriptOptions::default().into()],
        ..Default::default()
    })?;
    sandbox
        .fs
        .write_file(b"item", b"ok", sandbox::files::Mode::Create)?;
    // A scope that reads one file sees no sibling and writes nothing.
    let reader = sandbox.scope(sandbox::Scope {
        permissions: Some(sandbox::files::Permissions {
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
    assert_eq!(sandbox.fs.read_file(b"item", None)?, b"ok");
    // A scope keeps only the named variables and cannot add one the owner lacks.
    let env = |names: &[&str]| sandbox::Scope {
        permissions: Some(sandbox::files::Permissions {
            env: Some(names.iter().map(|&name| name.into()).collect()),
            ..Default::default()
        }),
        ..Default::default()
    };
    let narrow = sandbox.scope(env(&["KEEP"]))?;
    assert_eq!(narrow.capabilities().env, ["KEEP"]);
    let read = "text([process.env.KEEP ?? null, process.env.DROP ?? null])";
    let scoped = wait(narrow.js.exec(read))?;
    assert_eq!(scoped.output, [Output::Text(r#"["yes",null]"#.into())]);
    assert_eq!(
        narrow.scope(env(&["DROP"])).err(),
        Some(sandbox::HostError::Denied)
    );
    assert_eq!(
        sandbox.scope(env(&["MISSING"])).err(),
        Some(sandbox::HostError::Denied)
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
    let sandbox = Sandbox::with_tool(
        sandbox::tool("market")
            .action("slow", slow)
            .action("echo", |_, input| async move { Ok(input) }),
    )?;
    let mut session = sandbox
        .js
        .session()
        .create(SessionOptions::default().stored([("seed".into(), json!(9))].into()))?;
    let result = wait(session.exec(
        r"
            const timer = setTimeout(() => text('bad'), 1000);
            const winner = await Promise.race([sandbox.market.slow(), sandbox.market.echo(load('seed'))]);
            clearTimeout(timer); store('answer', winner);
            await new Promise(resolve => setTimeout(resolve, 2));
            text(load('answer')); image('data:image/png;base64,AA==');
            try { await tools.missing() } catch (e) { text(e.message) }
        ",
    ))?;
    assert_eq!(result.stored, [("answer".to_owned(), json!(9))].into());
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
        const show = async (code, options) => JSON.stringify(await sandbox.js.exec(code, options));
        text(await show('text(1)'));
        text(await show("text('a'); await sandbox.fs.readText({path:'x'})", {tools:['js']}));
        text(await show('for (;;) {}', {limits:{fuel:21000}}));
        text(await show('throw 1'));
        const failed = await sandbox.js.exec('text(1); throw new Error("boom")');
        text([Object.keys(failed), Object.keys(failed.error), failed.error.message]);
    "#;
    let lines = [
        r#"{"status":"ok","output":[{"type":"text","text":"1"}],"stored":{}}"#,
        r#"{"status":"denied","tool":"fs.readText","output":[{"type":"text","text":"a"}],"stored":{}}"#,
        r#"{"status":"limited","limit":"fuel","output":[],"stored":{}}"#,
        r#"{"status":"failed","error":{"message":"1"},"output":[],"stored":{}}"#,
        r#"[["status","error","output","stored"],["message","stack"],"Error: boom"]"#,
    ];
    assert_eq!(
        wait(sandbox.js.exec(source))?.output,
        lines.map(|line| Output::Text(line.into()))
    );
    let timer = wait(sandbox.js.exec("text(0); setTimeout(() => {}, 1)"));
    assert_eq!(
        timer,
        Err(RunError::Denied {
            tool: "setTimeout".into(),
            output: vec![Output::Text("0".into())],
            stored: zembed::Stored::new(),
        })
    );
    assert_eq!(
        timer.map_err(|error| error.to_string()),
        Err("tool denied: setTimeout".into())
    );

    // Sessions stop a refused child request as fresh runs do.
    let mut session = sandbox.js.new_session()?;
    let denied = wait(session.exec_with(
        "text(0); await sandbox.js.exec('', {tools:['fs']})",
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
            stored: zembed::Stored::new(),
        })
    );
    let mut session = sandbox.js.new_session()?;
    let invalid = wait(session.exec("text(0); await sandbox.js.exec('', {bogus:1})"));
    assert_eq!(
        invalid,
        Err(RunError::Failed {
            error: zembed::Failure {
                message: "Invalid js.exec request.".into(),
                stack: None,
            },
            output: vec![Output::Text("0".into())],
            stored: zembed::Stored::new(),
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
        sandbox::tool("market").action("next", |_, _| async { Ok(json!(null)) }),
    )?;
    let mut session = sandbox.js.new_session()?;
    let result = wait(session.exec(
        "const s='x'.repeat(1048576);
         for(let i=0;i<16;i++){text(s); await sandbox.market.next()}
         const child = await sandbox.js.exec('text(1)');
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
    assert_eq!(result, Err(RunError::Cancelled { output: vec![] }));
    let mut session = sandbox.js.new_session()?;
    let result = wait(
        session.exec("text(1); for(let i=0;i<257;i++) tools.f(i); await new Promise(()=>{});"),
    );
    assert_eq!(
        result,
        Err(RunError::Limited {
            limit: sandbox::Limit::Operations,
            output: vec![Output::Text("1".into())],
            stored: zembed::Stored::new(),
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
            storage_bytes: 1,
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
