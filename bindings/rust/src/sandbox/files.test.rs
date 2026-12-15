//! Drive the private volume through the Rust API, guest `sandbox.fs`, Node `fs` and backends.
#[path = "../support.test.rs"]
mod support;

use std::{sync::Arc, thread};
use support::wait;
use zembed::{Error, Output, Sandbox, json, sandbox};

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
fn backend_appears_at_a_chosen_root() -> Result<(), Box<dyn std::error::Error>> {
    use sandbox::HostError;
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
    Ok(())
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
        [zembed::Event::Output(Output::Text("[0,1,255,128]".into()))]
    );
    let mut session = owner.js.new_session()?;
    let denied = wait(session.exec_with(
        "text(require('fs').existsSync('other'))",
        zembed::ExecOptions {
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
fn guest_file_requests_are_validated_before_the_volume() -> Result<(), Box<dyn std::error::Error>> {
    // The sequence and its results follow the TypeScript suite's guest request table.
    let owner = Sandbox::create(
        sandbox::Create::default().files(vec![("/work/a".into(), b"hello".to_vec())]),
    )?;
    let run = wait(owner.js.exec(
        r"
        const fs = sandbox.fs
        const seen = []
        async function r(f) {
          try { seen.push(await f()) } catch (e) { seen.push('E:' + e.message) }
        }
        await r(() => tools['fs.readFile'](5))
        await r(() => fs.readFile({ path: 1 }))
        await r(() => fs.readFile({ path: 'a', encoding: 'latin1' }))
        await r(() => fs.readFile({ path: 'a', range: { offset: -1, length: 1 } }))
        await r(() => fs.readFile({ path: 'a', range: null }))
        await r(() => fs.readFile({ path: 'a', range: { offset: 1, length: 3 }, encoding: 'utf8' }))
        await r(() =>
          fs.readFile({ path: 'a', range: { offset: 4, length: 1 }, encoding: 'buffer' }))
        await r(() => fs.writeFile({ path: 'b', data: [256] }))
        await r(() => fs.writeFile({ path: 'b', data: { length: 1 } }))
        await r(() => fs.writeFile({ path: 'b', data: [104, 105] }))
        await r(() => fs.writeFile({ path: 'b', data: 'x', mode: 'merge' }))
        await r(() => fs.writeFile({ path: 'b', data: 'x', flag: 'r' }))
        await r(() => fs.writeFile({ path: 'b', data: 'x', flag: 'wx' }))
        await r(() => fs.writeFile({ path: 'c', data: 'x', mode: 'replace' }))
        await r(() => fs.writeFile({ path: 'b', data: 'yo', mode: 'replace' }))
        await r(() => fs.appendFile({ path: 'b', data: '!', flag: 'a+' }))
        await r(() => fs.rename({ path: 'b' }))
        await r(() => fs.copyFile('b', 'c'))
        await r(() => fs.cp('c', 'd'))
        await r(() => fs.truncate('d', 1))
        await r(() => fs.readFile('d', 'utf8'))
        await r(() => fs.mkdir('e/f', { recursive: true }))
        await r(() => fs.readdir('.'))
        await r(() => fs.rm('e', { recursive: true }))
        await r(() => fs.stat('b'))
        const { file } = await fs.readText('c')
        await r(() => fs.writeText(file, 'bye').then((commit) => commit.status))
        text(JSON.stringify(seen))
    ",
    ))?;
    let failed = "E:Unsupported";
    let expected = json!([
        failed, failed, failed, failed, failed, "ell", [111], failed, failed, null, failed,
        failed, "E:Exists", "E:NotFound", null, null, failed, null, null, null, "y", null,
        ["a", "b", "c", "d", "e"], null, {"size": 3, "type": "file"}, "committed"
    ]);
    assert_eq!(run.output, [Output::Text(expected.to_string())]);
    assert_eq!(owner.fs.read_file_utf8(b"b")?, "yo!");
    assert_eq!(owner.fs.read_file_utf8(b"c")?, "bye");
    assert_eq!(
        owner.fs.readdir(b".")?,
        [b"a".to_vec(), b"b".to_vec(), b"c".to_vec(), b"d".to_vec()]
    );
    Ok(())
}

/// Guest file calls in the object and positional forms, one result per call.
const GUEST_ACTIONS: &str = r"
        const fs = sandbox.fs
        const seen = []
        async function r(f) {
          try { seen.push(await f()) } catch (e) { seen.push('E:' + e.message) }
        }
        await fs.mkdir('d')
        await fs.writeFile('d/x', 'xx\nxx')
        await r(() => fs.glob('d/*'))
        await r(() => fs.readdir('d'))
        await r(() => fs.realpath('d/x'))
        await r(() => fs.access('d/x'))
        await r(() => fs.access('missing'))
        await r(() => fs.mkdtemp('t-').then((path) => path.startsWith('/work/t-')))
        await r(() => fs.copyFile('d/x', 'd/y', { exclusive: true }))
        await r(() => fs.copyFile('d/x', 'd/y', { mode: 1 }))
        await r(() => fs.copyFile('d/x', 'd/y'))
        await r(() => fs.cp('d/x', 'd/y', { force: false }))
        await r(() => fs.cp('d', 'e'))
        await r(() => fs.writeFile('d/x', 'z', { mode: 'create' }))
        await r(() => fs.writeFile('n', 'z', { flag: 'ax' }))
        await r(() => fs.writeFile('n', 'z', { flag: 'a' }))
        await r(() => fs.appendFile('n', new Uint8Array([33])))
        await r(() => fs.readFile('n', 'utf8'))
        await r(() => fs.unlink('d'))
        await r(() => fs.rmdir('d'))
        await r(() => fs.rm('missing'))
        await r(() => fs.rm('missing', { force: true }))
        await r(() => fs.unlink('d/y'))
        await r(() => fs.rename('n', 'n'))
        await r(() => fs.rename('n', 'm'))
        await r(() => fs.truncate('m', 16777217))
        await r(() => fs.readdir({ path: 'd', withFileTypes: 'yes' }))
        await r(() => fs.readFile({ path: 'm', range: { offset: 0 } }))
        await r(() => fs.readText({ path: 'd/x', startLine: 2, lineCount: 1 }).then((t) =>
          [t.text, t.startLine, t.lineCount, t.file.whole, t.file.startByte, t.file.endByte]))
        await r(() => fs.readText({ path: 'd/x', startLine: 'two' }))
        await r(() => fs.readText({ startLine: 1 }))
        await r(() => fs.writeText('d/x', 'q').then((commit) => commit.status))
        await r(() => fs.writeText({ path: 'w' }))
        const { file } = await fs.readText('d/x')
        const edit = (value) => fs.edit(file, value).then((commit) => commit.status)
        await r(() => edit({ oldText: 'xx', newText: 'y' }))
        await r(() => edit({ oldText: 'q', newText: 'y' }))
        await r(() => edit({ oldText: 'xx', newText: 'y', request: { stream: 's', sequence: 1 } }))
        await r(() => edit({ oldText: 'xx', newText: 'y', request: { stream: 's' } }))
        await r(() => edit({ newText: 'y' }))
        await r(() => fs.edit({ path: 'd/x', oldText: 'xx', newText: 'y' }))
        await r(() => fs.edit({ file: { ...file, whole: 'yes' }, oldText: 'xx', newText: 'y' }))
        await r(() => edit({ oldText: 'xx', newText: 'y', replaceAll: true }))
        await r(() => fs.readFile('d/x', 'utf8'))
        text(JSON.stringify(seen))
";

#[test]
fn guest_file_actions_match_the_rust_api() -> Result<(), Box<dyn std::error::Error>> {
    let owner = Sandbox::new()?;
    let run = wait(owner.js.exec(GUEST_ACTIONS))?;
    let unsupported = "E:Unsupported";
    let expected = json!([
        ["d/x"],
        ["x"],
        "/work/d/x",
        null,
        "E:NotFound",
        true,
        null,
        "E:Exists",
        null,
        "E:Exists",
        "E:IsDirectory",
        "E:Exists",
        null,
        null,
        null,
        "zz!",
        "E:IsDirectory",
        "E:NotEmpty",
        "E:NotFound",
        null,
        null,
        null,
        null,
        "E:limit",
        unsupported,
        unsupported,
        ["xx", 2, 1, false, 3, 5],
        unsupported,
        unsupported,
        "conflict",
        unsupported,
        "ambiguous",
        "no-match",
        unsupported,
        unsupported,
        unsupported,
        unsupported,
        unsupported,
        "committed",
        "y\ny"
    ]);
    assert_eq!(run.output, [Output::Text(expected.to_string())]);
    // A name that is not UTF-8 has no guest form, so listings refuse it.
    owner
        .fs
        .write_file(b"\xff", b"", sandbox::files::Mode::Create)?;
    let names = wait(owner.js.exec(
        "for (const f of [() => sandbox.fs.readdir('.'), () => sandbox.fs.glob('*'),
            () => sandbox.fs.readdir('.', { withFileTypes: true })])
          text(await f().catch((e) => e.message))",
    ))?;
    assert_eq!(names.output, vec![Output::Text("InvalidPath".into()); 3]);
    Ok(())
}

#[test]
fn observations_check_machine_freshness_range_and_coverage() -> Result<(), sandbox::HostError> {
    use sandbox::{
        HostError,
        files::{Commit, File, Target},
    };
    // The cases follow the TypeScript suite's observation checks.
    let create = || {
        Sandbox::create(
            sandbox::Create::default()
                .files(vec![("/work/a".into(), b"aaa\naaa".to_vec())])
                .tools(vec![sandbox::fs()]),
        )
    };
    let (os, other) = (create()?, create()?);
    let file = os.fs.read_text("a", None)?.file;
    assert!(file.whole);
    assert_eq!(other.fs.edit(&file, "aa", "bb", false)?, Commit::Conflict);
    assert_eq!(os.fs.edit(&file, "aa", "bb", false)?, Commit::Ambiguous);
    assert_eq!(os.fs.edit(&file, "z", "bb", false)?, Commit::NoMatch);
    let partial = os.fs.read_text("a", Some((1, 1)))?.file;
    assert!(!partial.whole);
    let forged = File {
        whole: true,
        ..partial
    };
    assert_eq!(
        os.fs.write_text(Target::File(&forged), "lost"),
        Err(HostError::InvalidRange)
    );
    assert_eq!(
        os.fs.edit(&forged, "aa", "bb", true),
        Err(HostError::InvalidRange)
    );
    assert_eq!(
        os.fs.edit(&file, "", "bb", false),
        Err(HostError::InvalidText)
    );
    assert!(matches!(
        os.fs.edit(&file, "aa", "bb", true)?,
        Commit::Committed { .. }
    ));
    let after = os.fs.read_text("a", None)?;
    assert_eq!(after.text, "bba\nbba");
    assert!(matches!(
        os.fs.write_text(Target::Path("b"), "peer")?,
        Commit::Committed { .. }
    ));
    // A write to another file leaves this observation current.
    assert!(matches!(
        os.fs.edit(&after.file, "bba\n", "y", false)?,
        Commit::Committed { .. }
    ));
    assert_eq!(os.fs.read_file_utf8(b"a")?, "ybba");
    assert_eq!(os.fs.write_text(Target::Path("a"), "x")?, Commit::Conflict);
    // Without a store an observation names one live machine and has no stored form.
    assert_eq!(after.file.version.stored(), None);
    Ok(())
}

#[test]
fn binary_ranges_are_owned_and_text_is_strict() -> Result<(), sandbox::HostError> {
    use sandbox::{
        HostError,
        files::{Commit, Mode},
    };
    // The cases follow the TypeScript suite's readFile checks.
    let os = Sandbox::create(sandbox::Create::default().tools(vec![sandbox::fs()]))?;
    let path = [255];
    let Commit::Committed { paths, .. } = os.fs.write_file(&path, &[0, 255, 254], Mode::Create)?
    else {
        return Err(HostError::Unsupported);
    };
    assert_eq!(paths, [vec![47, 119, 111, 114, 107, 47, 255]]);
    assert_eq!(
        os.fs.write_file(&path, b"", Mode::Create)?,
        Commit::Conflict
    );
    let copy = os.fs.read_file(&path, Some((1, 9)))?;
    assert_eq!(copy, [255, 254]);
    assert_eq!(os.fs.read_file(&path, Some((1 << 54, 1)))?, b"");
    os.fs.write_file(&path, b"", Mode::Replace)?;
    assert_eq!(copy, [255, 254]);
    assert_eq!(os.fs.read_file(&path, None)?, b"");
    os.fs.append_file(b"x", &[0xc3])?;
    assert_eq!(os.fs.read_text("x", None), Err(HostError::InvalidText));
    let appended = os.fs.append_file(b"x", &[0xa9])?;
    let text = os.fs.read_text("x", None)?;
    assert_eq!(text.text, "é");
    assert_eq!(
        appended,
        Commit::Committed {
            paths: [b"/work/x".to_vec()],
            version: text.file.version,
        }
    );
    // The invalid byte lies outside the requested line, at the end of an ASCII run.
    let mut invalid = [65; 128];
    invalid[1] = 10;
    invalid[127] = 255;
    os.fs.write_file(b"x", &invalid, Mode::Replace)?;
    assert_eq!(
        os.fs.read_text("x", Some((1, 1))),
        Err(HostError::InvalidText)
    );
    assert_eq!(
        os.fs.read_text("x", Some((0, 1))),
        Err(HostError::InvalidRange)
    );
    Ok(())
}

#[test]
fn malformed_paths_seeds_and_roots_fail_before_changes() -> Result<(), sandbox::HostError> {
    use sandbox::{
        HostError,
        files::{Permissions, Target},
    };
    let seeded = |files: Vec<(String, Vec<u8>)>| {
        Sandbox::create(
            sandbox::Create::default()
                .files(files)
                .tools(vec![sandbox::fs()]),
        )
    };
    assert!(matches!(
        seeded(vec![("/tmp/bad".into(), b"x".to_vec())]),
        Err(HostError::Denied)
    ));
    assert!(matches!(
        seeded(vec![
            ("/work/a".into(), b"a".to_vec()),
            ("/work/a/b".into(), b"b".to_vec())
        ]),
        Err(HostError::InvalidPath)
    ));
    let os = seeded(vec![])?;
    for path in ["", "a\0b", "x//y", "x/./y", "x\\y"] {
        assert_eq!(
            os.fs.write_text(Target::Path(path), "x"),
            Err(HostError::InvalidPath),
            "{path:?}"
        );
    }
    assert_eq!(
        os.fs.append_file(b"missing/log", b"x"),
        Err(HostError::NotFound)
    );
    let read = |roots: Vec<String>| {
        os.scope(sandbox::Scope {
            permissions: Some(Permissions {
                read: Some(roots),
                ..Default::default()
            }),
            ..Default::default()
        })
    };
    for roots in [vec!["/work\0/tmp".into()], vec![String::new()]] {
        assert!(matches!(read(roots), Err(HostError::InvalidPath)));
    }
    // The joined roots may hold 8 KiB of names.
    let long = format!("/work/{}", "x".repeat(8192));
    assert!(matches!(read(vec![long]), Err(HostError::Limit)));
    let two = read(vec!["/work/a".into(), "/work/b".into()])?;
    assert_eq!(
        two.capabilities().permissions,
        Some(sandbox::files::Roots {
            read: vec!["/work/a".into(), "/work/b".into()],
            write: vec![],
        })
    );
    Ok(())
}

#[test]
fn write_past_the_file_limit_keeps_the_old_observation() -> Result<(), sandbox::HostError> {
    use sandbox::{HostError, files::Commit};
    // A file holds at most 16 MiB, as in the TypeScript suite.
    let os = Sandbox::create(sandbox::Create::default().tools(vec![sandbox::fs()]))?;
    os.fs
        .append_file(b"limit", "a\n".repeat(8 << 20).as_bytes())?;
    let last = os.fs.read_text("limit", Some((8 << 20, 1)))?;
    assert_eq!(last.text, "a\n");
    assert_eq!(os.fs.append_file(b"limit", b"b"), Err(HostError::Limit));
    assert_eq!(
        os.fs.edit(&last.file, "a", "bb", false),
        Err(HostError::Limit)
    );
    assert!(matches!(
        os.fs.edit(&last.file, "a", "c", false)?,
        Commit::Committed { .. }
    ));
    assert_eq!(
        os.fs.read_file(b"limit", Some((16_777_213, 8)))?,
        [10, 99, 10]
    );
    assert_eq!(
        os.fs.truncate(b"limit", (16 << 20) + 1),
        Err(HostError::Limit)
    );
    Ok(())
}

#[test]
fn an_absolute_observation_survives_a_change_of_directory() -> Result<(), sandbox::HostError> {
    use sandbox::{HostError, files::Commit};
    let os = Sandbox::create(
        sandbox::Create::default()
            .files(vec![
                ("/work/a/log".into(), b"A".to_vec()),
                ("/work/b/log".into(), b"B".to_vec()),
            ])
            .tools(vec![sandbox::fs()]),
    )?;
    let cwd = |path: &str| {
        os.scope(sandbox::Scope {
            cwd: Some(path.into()),
            ..Default::default()
        })
    };
    let (a, b) = (cwd("/work/a")?, cwd("/work/b")?);
    let file = a.fs.read_text("log", None)?.file;
    assert!(matches!(
        b.fs.edit(&file, "A", "Y", false)?,
        Commit::Committed { .. }
    ));
    assert_eq!(b.fs.edit(&file, "A", "Z", false)?, Commit::Conflict);
    assert_eq!(a.fs.read_text("log", None)?.text, "Y");
    assert_eq!(b.fs.read_text("log", None)?.text, "B");
    os.close();
    assert_eq!(a.fs.read_file(b"log", None), Err(HostError::Closed));
    Ok(())
}

/// Reports one stat below the root, lists an invalid name and refuses every other call.
struct Refusing {
    stat: Result<sandbox::files::backend::Stat, sandbox::files::backend::Failure>,
    failure: sandbox::files::backend::Failure,
}

impl sandbox::files::backend::Backend for Refusing {
    fn read(&self, path: &str) -> Result<Vec<u8>, sandbox::files::backend::Failure> {
        // The bridge must contain a backend that panics.
        assert_ne!(path, "/panic", "backend panic");
        Err(self.failure)
    }

    fn write(&self, _: &str, _: &[u8]) -> Result<(), sandbox::files::backend::Failure> {
        Err(self.failure)
    }

    fn list(
        &self,
        _: &str,
    ) -> Result<Vec<sandbox::files::backend::Entry>, sandbox::files::backend::Failure> {
        Ok(vec![sandbox::files::backend::Entry {
            name: "a/b".into(),
            kind: sandbox::files::backend::Kind::File,
        }])
    }

    fn stat(
        &self,
        _: &str,
    ) -> Result<sandbox::files::backend::Stat, sandbox::files::backend::Failure> {
        self.stat
    }

    fn mkdir(&self, _: &str) -> Result<(), sandbox::files::backend::Failure> {
        Err(self.failure)
    }

    fn remove(&self, _: &str) -> Result<(), sandbox::files::backend::Failure> {
        Err(self.failure)
    }

    fn rename(&self, _: &str, _: &str) -> Result<(), sandbox::files::backend::Failure> {
        Err(self.failure)
    }
}

#[test]
fn backend_refusals_keep_their_kind() -> Result<(), sandbox::HostError> {
    use sandbox::{
        HostError,
        files::{
            Mode,
            backend::{Failure, Kind, Stat},
        },
    };
    let serve = |stat, failure| {
        let backend: Arc<dyn sandbox::files::backend::Backend> =
            Arc::new(Refusing { stat, failure });
        Sandbox::create_lite(sandbox::Create::default().tools(vec![
            sandbox::FsOptions {
                backend: Some(backend),
                root: None,
            }
            .into(),
        ]))
    };
    let file = Ok(Stat {
        kind: Kind::File,
        size: 3,
    });
    // The backend contract names one host error per refusal.
    let kind = |failure| match failure {
        Failure::NotFound => HostError::NotFound,
        Failure::Exists => HostError::Exists,
        Failure::NotDirectory => HostError::NotDirectory,
        Failure::IsDirectory => HostError::IsDirectory,
        Failure::NotEmpty => HostError::NotEmpty,
        Failure::Denied => HostError::Denied,
        Failure::Storage => HostError::Storage,
    };
    for failure in [
        Failure::NotFound,
        Failure::Exists,
        Failure::NotDirectory,
        Failure::IsDirectory,
        Failure::NotEmpty,
        Failure::Denied,
        Failure::Storage,
    ] {
        let present = serve(file, failure)?;
        assert_eq!(present.fs.read_file(b"x", None), Err(kind(failure)));
        assert_eq!(present.fs.rm(b"x", false, false), Err(kind(failure)));
        assert_eq!(present.fs.rename(b"x", b"y"), Err(kind(failure)));
        let missing = serve(Err(Failure::NotFound), failure)?;
        let upsert = missing.fs.write_file(b"x", b"x", Mode::Upsert).err();
        assert_eq!(upsert, Some(kind(failure)));
        assert_eq!(missing.fs.mkdir(b"d", false), Err(kind(failure)));
        if failure != Failure::NotFound {
            let refused = serve(Err(failure), Failure::Storage)?;
            assert_eq!(refused.fs.read_file(b"x", None), Err(kind(failure)));
        }
    }
    let owner = serve(file, Failure::Storage)?;
    // A listed name with a slash, a name that is not UTF-8 and a panic all read as storage.
    assert_eq!(owner.fs.readdir(b"."), Err(HostError::Storage));
    assert_eq!(owner.fs.read_file(b"\xff", None), Err(HostError::Storage));
    assert_eq!(owner.fs.read_file(b"panic", None), Err(HostError::Storage));
    let large = Ok(Stat {
        kind: Kind::File,
        size: (16 << 20) + 1,
    });
    assert_eq!(
        serve(large, Failure::Storage)?.fs.read_file(b"x", None),
        Err(HostError::Limit)
    );
    Ok(())
}

#[cfg(feature = "node")]
#[test]
fn node_fs_maps_each_request_to_the_private_volume() -> Result<(), Box<dyn std::error::Error>> {
    let owner = Sandbox::new()?;
    // These bytes encode to base64 with every symbol class: letters, digits, `+` and `/`.
    let run = wait(owner.js.exec(
        r"
        const fs = require('node:fs')
        fs.mkdirSync('n/m', { recursive: true })
        fs.writeFileSync('n/bin', Buffer.from([0xfb, 0xef, 0xbe, 0xd3, 0x4d, 0x34, 255, 255, 255]))
        fs.appendFileSync('n/bin', Buffer.from([0x7e]))
        fs.renameSync('n/bin', 'n/moved')
        const entries = fs.readdirSync('n', { withFileTypes: true })
          .map((e) => [e.name, e.isDirectory()])
        const code = (f) => { try { f(); return 'none' } catch (e) { return e.code } }
        const dir = code(() => fs.readFileSync('n'))
        const missing = code(() => fs.readFileSync('n/none'))
        fs.rmSync('n/m', { recursive: true })
        text([entries, dir, missing, fs.existsSync('n/m'), Array.from(fs.readFileSync('n/moved'))])
    ",
    ))?;
    let expected = json!([
        [["m", true], ["moved", false]],
        "EISDIR",
        "ENOENT",
        false,
        [251, 239, 190, 211, 77, 52, 255, 255, 255, 126]
    ]);
    assert_eq!(run.output, [Output::Text(expected.to_string())]);
    assert_eq!(
        owner.fs.read_file(b"n/moved", None)?,
        [251, 239, 190, 211, 77, 52, 255, 255, 255, 126]
    );
    assert_eq!(owner.fs.access(b"n/m"), Err(sandbox::HostError::NotFound));
    // A listing with a name that is not UTF-8 has no Node form.
    owner
        .fs
        .write_file(b"n/\xff", b"", sandbox::files::Mode::Create)?;
    let refused = wait(owner.js.exec(
        "try { require('node:fs').readdirSync('n'); text('listed') } catch { text('refused') }",
    ))?;
    assert_eq!(refused.output, [Output::Text("refused".into())]);
    Ok(())
}

/// Guest file requests that each name the field or the volume check that refuses them.
const GUEST_ERRORS: &str = r"
        const { file } = await sandbox.fs.readText('f')
        const calls = [
          ['readText', { path: 'f', lineCount: 'x' }],
          ['writeText', { path: 5, text: 'x' }],
          ['writeText', { file: 5, text: 'x' }],
          ['edit', { file, oldText: 'x' }],
          ['edit', { file, oldText: 'x', newText: 'y', replaceAll: 'yes' }],
          ['edit', { file, oldText: 'x', newText: 'y', request: { sequence: 1 } }],
          ['writeFile', { path: 'g', data: 'x', mode: 5 }],
          ['writeFile', { path: 'g', data: 'x', flag: 5 }],
          ['appendFile', { path: 'd', data: 'x' }],
          ['writeFile', { path: 'm/x', data: 'x', flag: 'wx' }],
          ['mkdir', { path: 'n', recursive: 'yes' }],
          ['readFile', { path: 'f', encoding: 5 }],
          ['readFile', { path: 'f', range: { offset: 'x', length: 1 } }],
          ['readFile', { path: 'missing', encoding: 'utf8' }],
          ['readFile', { path: 'missing' }],
          ['stat', { path: 'missing' }],
          ['readdir', { path: 'f', withFileTypes: true }],
          ['readdir', { path: 'f' }],
          ['glob', { path: '/tmp/*' }],
          ['realpath', { path: 'missing' }],
          ['mkdtemp', { path: 'm/t-' }],
          ['mkdir', { path: 'd' }],
          ['rename', { path: 'f' }],
          ['rename', { path: 'missing', dest: 'g' }],
          ['copyFile', { path: 'f' }],
          ['copyFile', { path: 'f', dest: 'g', exclusive: 'yes' }],
          ['copyFile', { path: 'f', dest: 'g', mode: 'x' }],
          ['cp', { path: 'f' }],
          ['cp', { path: 'f', dest: 'g', force: 'yes' }],
          ['cp', { path: 'missing', dest: 'g' }],
          ['truncate', { path: 'f', length: 'x' }],
          ['rm', { path: 'f', force: 'yes' }],
        ]
        const seen = []
        for (const [name, input] of calls)
          seen.push(await tools['fs.' + name](input).then(() => 'ok', (e) => e.message))
        text(seen)
";

#[test]
fn guest_file_errors_keep_their_kind() -> Result<(), Box<dyn std::error::Error>> {
    let owner = Sandbox::create(sandbox::Create::default().files(vec![
        ("/work/f".into(), b"x".to_vec()),
        ("/work/d/e".into(), b"e".to_vec()),
    ]))?;
    let run = wait(owner.js.exec(GUEST_ERRORS))?;
    let u = "Unsupported";
    let expected = json!([
        u,
        u,
        u,
        u,
        u,
        u,
        u,
        u,
        "IsDirectory",
        "NotFound",
        u,
        u,
        u,
        "NotFound",
        "NotFound",
        "NotFound",
        "NotDirectory",
        "NotDirectory",
        "Denied",
        "NotFound",
        "NotFound",
        "Exists",
        u,
        "NotFound",
        u,
        u,
        u,
        u,
        u,
        "NotFound",
        u,
        u
    ]);
    assert_eq!(run.output, [Output::Text(expected.to_string())]);
    assert_eq!(owner.fs.read_file_utf8(b"f")?, "x");
    assert_eq!(owner.fs.readdir(b".")?, [b"d".to_vec(), b"f".to_vec()]);
    Ok(())
}

#[cfg(feature = "node")]
#[test]
fn node_requests_outside_the_protocol_are_denied() -> Result<(), Box<dyn std::error::Error>> {
    let owner =
        Sandbox::create(sandbox::Create::default().files(vec![("/work/f".into(), b"x".to_vec())]))?;
    // The bridge throws one message for every request the volume or the policy declines.
    let run = wait(owner.js.exec(
        r"
        const requests = [
          {}, { op: 5 }, { op: 'read' }, { op: 'write' }, { op: 'rename', from: '/work/f' },
          { op: 'read', path: '/tmp/x' }, { op: 'list', path: '/work/f' },
          { op: 'write', path: '/work/x', data: 5 }, { op: 'write', path: '/work/x', data: 'abc' },
          { op: 'write', path: '/work/x', data: 'ab!=' },
          { op: 'write', path: '/work/m/x', data: 'AA==' },
          { op: 'append', path: '/work/m/x', data: 'AA==' },
          { op: 'mkdir', path: '/work/f/x' }, { op: 'remove', path: '/work/f/x' },
          { op: 'rename', from: '/work/missing', to: '/work/y' }, { op: 'bogus', path: '/work/f' },
        ]
        text(requests.map((request) => {
          try { __zembedHost('fs', request); return 'answered' } catch (e) { return e.message }
        }))
    ",
    ))?;
    let denied = vec!["Host operation denied"; 16];
    assert_eq!(run.output, [Output::Text(json!(denied).to_string())]);
    assert_eq!(owner.fs.readdir(b".")?, [b"f".to_vec()]);
    Ok(())
}
