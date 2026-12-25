//! Drive the private volume through the Rust API, guest `tools.fs`, Node `fs` and backends.
#[path = "../support.test.rs"]
mod support;

use std::{sync::Arc, thread};
use support::{Block, wait};
use zembed::{Error, Output, Runtime, json, runtime};

#[test]
fn private_namespace_entry_types() -> Result<(), runtime::HostError> {
    use runtime::{
        HostError,
        files::{Dirent, FileType, Mode},
    };
    let owner = Runtime::new()?;
    let fs = &owner.fs;
    fs.mkdir(b"src/docs", true).block()?;
    assert_eq!(fs.mkdir(b"src", false).block(), Err(HostError::Exists));
    fs.write_file(b"src/a", b"a\na", Mode::Upsert).block()?;
    assert_eq!(fs.readdir(b"src/a").block(), Err(HostError::NotDirectory));
    assert_eq!(fs.rmdir(b"src", false).block(), Err(HostError::NotEmpty));
    assert_eq!(fs.unlink(b"src").block(), Err(HostError::IsDirectory));
    assert_eq!(
        fs.readdir_with_file_types(b"src").block()?,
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
    let dir = fs.mkdtemp(b"build-").block()?;
    assert!(dir.starts_with(b"/work/build-"));
    assert_eq!(fs.realpath(&dir).block()?, dir);
    fs.rmdir(&dir, false).block()?;
    Ok(())
}

#[test]
fn private_namespace_and_guest_edits() -> Result<(), Box<dyn std::error::Error>> {
    use runtime::HostError;
    let owner = Runtime::new()?;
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
        const s = await fs.stat('copy/b');
        text([first.status,stale.status,whole.text,reset.status,await fs.readFile('copy/b','utf8'),
            names,Array.from(await fs.readFile('binary')),[s.mode,s.nlink,s.size,s.type,s.uid]]);
    ",
    ))?;
    let expected = json!(["committed","conflict","a\nB","committed","ok",
        [{"name":"b","type":"file"},{"name":"docs","type":"directory"}],
        [111,107,0,255],[0o100_644,1,2,"file",0]]);
    assert_eq!(result.output, vec![Output::Text(expected.to_string())]);
    assert_eq!(
        fs.glob(b"copy/*").block()?,
        [b"copy/b".to_vec(), b"copy/docs".to_vec()]
    );
    assert_eq!(fs.read_file_utf8(b"binary").block()?, "ok\0\u{fffd}");
    assert_eq!(
        fs.copy_file(b"src/a", b"binary", true).block(),
        Err(HostError::Exists)
    );
    fs.rm(b"copy", true, false).block()?;
    fs.rm(b"copy", false, true).block()?;
    assert_eq!(fs.access(b"copy/b").block(), Err(HostError::NotFound));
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

impl runtime::files::backend::Backend for Memory {
    fn read(&self, path: &str) -> Result<Vec<u8>, runtime::files::backend::Failure> {
        use runtime::files::backend::Failure;
        match self.map().get(path) {
            Some(Some(data)) => Ok(data.clone()),
            Some(None) => Err(Failure::IsDirectory),
            None => Err(Failure::NotFound),
        }
    }

    fn write(&self, path: &str, data: &[u8]) -> Result<(), runtime::files::backend::Failure> {
        self.map().insert(path.into(), Some(data.to_vec()));
        Ok(())
    }

    fn list(
        &self,
        path: &str,
    ) -> Result<Vec<runtime::files::backend::Entry>, runtime::files::backend::Failure> {
        use runtime::files::backend::{Entry, Kind};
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
    ) -> Result<runtime::files::backend::Stat, runtime::files::backend::Failure> {
        use runtime::files::backend::{Failure, Kind, Stat};
        if path == "/" {
            return Ok(Stat {
                kind: Kind::Directory,
                ..Stat::default()
            });
        }
        match self.map().get(path) {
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

    fn mkdir(&self, path: &str) -> Result<(), runtime::files::backend::Failure> {
        self.map().insert(path.into(), None);
        Ok(())
    }

    fn remove(&self, path: &str) -> Result<(), runtime::files::backend::Failure> {
        self.map().remove(path);
        Ok(())
    }

    fn rename(&self, source: &str, target: &str) -> Result<(), runtime::files::backend::Failure> {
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
    use runtime::HostError;
    // A backend can appear at the host's own path. A private tree cannot move.
    let moved = Arc::new(Memory::default());
    let repo = Runtime::create(runtime::Create {
        files: vec![("/project/seed".into(), b"21".to_vec())],
        tools: vec![runtime::Tool::from(runtime::FsOptions {
            backend: Some(moved.clone()),
            root: Some("/project".into()),
            ..Default::default()
        })],
        ..Default::default()
    })?;
    assert_eq!(repo.capabilities().cwd.as_deref(), Some("/project"));
    let out = wait(repo.js.exec(
        r"
        const seed = await tools.fs.readFile('/project/seed', 'utf8')
        await tools.fs.writeFile('out', String(2 * Number(seed)))
        text(await tools.fs.realpath('out'))
    ",
    ))?;
    assert_eq!(out.output, vec![Output::Text("/project/out".into())]);
    assert_eq!(moved.get("/out"), Some(Some(b"42".to_vec())));
    assert_eq!(
        repo.fs.read_file(b"/work/out", None).block(),
        Err(HostError::Denied)
    );
    let private = Runtime::create(runtime::Create {
        tools: vec![runtime::Tool::from(runtime::FsOptions {
            root: Some("/project".into()),
            ..Default::default()
        })],
        ..Default::default()
    });
    assert!(matches!(private, Err(HostError::Unsupported)));
    Ok(())
}

/// A repository that serves reads only, with its commit.
struct Repository(Memory);

impl runtime::files::backend::Backend for Repository {
    fn read(&self, path: &str) -> Result<Vec<u8>, runtime::files::backend::Failure> {
        self.0.read(path)
    }

    fn list(
        &self,
        path: &str,
    ) -> Result<Vec<runtime::files::backend::Entry>, runtime::files::backend::Failure> {
        self.0.list(path)
    }

    fn stat(
        &self,
        path: &str,
    ) -> Result<runtime::files::backend::Stat, runtime::files::backend::Failure> {
        self.0.stat(path)
    }

    fn read_only(&self) -> bool {
        true
    }

    fn version(&self) -> Option<String> {
        Some("c0ffee".into())
    }
}

#[test]
fn read_only_mounts_keep_edits_in_the_private_tree() -> Result<(), Box<dyn std::error::Error>> {
    use runtime::{HostError, files::Mode};
    let repo = Arc::new(Repository(Memory::default()));
    for (path, value) in [
        ("/a.ts", Some(b"A".to_vec())),
        ("/old.ts", Some(b"O".to_vec())),
        ("/docs", None),
        ("/docs/guide.md", Some(b"G".to_vec())),
    ] {
        repo.0.map().insert(path.into(), value);
    }
    let mount = |repo: &Arc<Repository>| -> runtime::Tool {
        let repo: Arc<dyn runtime::files::backend::Backend> = repo.clone();
        runtime::FsOptions {
            mounts: vec![("/repo".into(), repo)],
            ..Default::default()
        }
        .into()
    };
    let owner = Runtime::create(runtime::Create {
        cwd: Some("/repo".into()),
        tools: vec![mount(&repo)],
        ..Default::default()
    })?;
    let fs = &owner.fs;
    fs.write_file(b"a.ts", b"B", Mode::Upsert).block()?;
    fs.rm(b"old.ts", false, false).block()?;
    fs.mkdir(b"new", false).block()?;
    fs.rename(b"docs/guide.md", b"new/guide.md").block()?;
    // A directory the backend holds moves by redirect, so none of its files load.
    fs.rename(b"docs", b"manual").block()?;
    assert_eq!(repo.0.get("/a.ts"), Some(Some(b"A".to_vec())));
    assert_eq!(fs.read_file_utf8(b"a.ts").block()?, "B");
    assert_eq!(
        fs.readdir(b".").block()?,
        [b"a.ts".to_vec(), b"manual".to_vec(), b"new".to_vec()]
    );
    let changes = fs.changes("/repo").block()?;
    assert_eq!(
        changes,
        runtime::files::Changes {
            deleted: ["/docs", "/manual/guide.md", "/old.ts"]
                .map(str::to_owned)
                .into(),
            directories: vec!["/new".into()],
            files: [
                ("/a.ts".to_owned(), b"B".to_vec()),
                ("/new/guide.md".to_owned(), b"G".to_vec()),
            ]
            .into(),
            moved: [("/manual".to_owned(), "/docs".to_owned())].into(),
            version: Some("c0ffee".into()),
            ..Default::default()
        }
    );
    assert_eq!(fs.changes("/work").block(), Err(HostError::NotFound));
    // Another runtime over the same backend reaches the same view by applying the edits.
    let copy = Runtime::create(runtime::Create {
        tools: vec![mount(&repo)],
        ..Default::default()
    })?;
    // The base is the record the edits started from: here the copy's own empty one.
    let base = copy.fs.changes("/repo").block()?;
    let version = Some("c0ffee".to_owned());
    assert_eq!(
        copy.fs.apply("/repo", &changes, &base).block()?,
        runtime::files::Applied::Committed {
            paths: [
                "/a.ts",
                "/docs",
                "/manual",
                "/manual/guide.md",
                "/new",
                "/new/guide.md",
                "/old.ts"
            ]
            .map(str::to_owned)
            .into(),
            version: version.clone(),
        }
    );
    assert_eq!(
        copy.fs.readdir(b"/repo/manual").block()?,
        Vec::<Vec<u8>>::new()
    );
    assert_eq!(copy.fs.read_file_utf8(b"/repo/new/guide.md").block()?, "G");
    // A Hand that changed a file this runtime changed since the base gets a conflict.
    copy.fs
        .write_file(b"/repo/a.ts", b"C", Mode::Upsert)
        .block()?;
    let mut hand = changes.clone();
    hand.files.insert("/a.ts".into(), b"D".to_vec());
    hand.files.insert("/b.ts".into(), b"E".to_vec());
    assert_eq!(
        copy.fs.apply("/repo", &hand, &changes).block()?,
        runtime::files::Applied::Conflict {
            paths: vec!["/a.ts".into()],
            version,
        }
    );
    assert_eq!(copy.fs.read_file_utf8(b"/repo/a.ts").block()?, "C");
    assert_eq!(
        copy.fs.read_file_utf8(b"/repo/b.ts").block(),
        Err(HostError::NotFound)
    );
    Ok(())
}

/// A read-only tree whose stat reports modes and times: `/q.sql` at 0o755, the link `/alias` to
/// `q.sql`, and `/deep/c.sql`. Every entry is stamped at 1,700,000,000,000 ms except `/deep`,
/// stamped one second before the epoch.
struct Stamped;

impl runtime::files::backend::Backend for Stamped {
    fn read(&self, path: &str) -> Result<Vec<u8>, runtime::files::backend::Failure> {
        match path {
            "/q.sql" => Ok(b"select 1;".to_vec()),
            "/alias" => Ok(b"q.sql".to_vec()),
            "/deep/c.sql" => Ok(b"select 2;".to_vec()),
            _ => Err(runtime::files::backend::Failure::NotFound),
        }
    }

    fn list(
        &self,
        path: &str,
    ) -> Result<Vec<runtime::files::backend::Entry>, runtime::files::backend::Failure> {
        use runtime::files::backend::{Entry, Kind};
        let entry = |name: &str, kind| Entry {
            name: name.into(),
            kind,
        };
        match path {
            "/" => Ok(vec![
                entry("alias", Kind::Symlink),
                entry("deep", Kind::Directory),
                entry("q.sql", Kind::File),
            ]),
            "/deep" => Ok(vec![entry("c.sql", Kind::File)]),
            _ => Err(runtime::files::backend::Failure::NotFound),
        }
    }

    fn stat(
        &self,
        path: &str,
    ) -> Result<runtime::files::backend::Stat, runtime::files::backend::Failure> {
        use runtime::files::backend::{Kind, Stat};
        use std::time::{Duration, UNIX_EPOCH};
        let kind = match path {
            "/" | "/deep" => Kind::Directory,
            "/alias" => Kind::Symlink,
            "/q.sql" | "/deep/c.sql" => Kind::File,
            _ => return Err(runtime::files::backend::Failure::NotFound),
        };
        let modified = if path == "/deep" {
            UNIX_EPOCH.checked_sub(Duration::from_secs(1))
        } else {
            UNIX_EPOCH.checked_add(Duration::from_secs(1_700_000_000))
        };
        Ok(Stat {
            kind,
            size: self.read(path).map_or(0, |data| data.len() as u64),
            mode: (path == "/q.sql").then_some(0o755),
            modified,
        })
    }

    fn read_only(&self) -> bool {
        true
    }
}

#[test]
fn read_only_mounts_keep_backend_metadata_links_and_moves() -> Result<(), Box<dyn std::error::Error>>
{
    let mount = || -> runtime::Tool {
        let tree: Arc<dyn runtime::files::backend::Backend> = Arc::new(Stamped);
        runtime::FsOptions {
            mounts: vec![("/repo".into(), tree)],
            ..Default::default()
        }
        .into()
    };
    let owner = Runtime::create(runtime::Create {
        cwd: Some("/repo".into()),
        tools: vec![mount()],
        ..Default::default()
    })?;
    let fs = &owner.fs;
    let q = fs.stat(b"q.sql").block()?;
    assert_eq!(q.mode, 0o100_755);
    assert_eq!(q.mtime_ms, 1_700_000_000_000.0);
    // A time before the epoch keeps its sign.
    assert_eq!(fs.stat(b"deep").block()?.mtime_ms, -1000.0);
    assert_eq!(fs.lstat(b"alias").block()?.mode, 0o120_777);
    assert_eq!(fs.readlink(b"alias").block()?, b"q.sql");
    assert_eq!(fs.read_file_utf8(b"alias").block()?, "select 1;");
    fs.chmod(b"q.sql", 0o600).block()?;
    fs.symlink(b"deep/c.sql", b"latest").block()?;
    fs.rename(b"deep", b"inner").block()?;
    assert_eq!(
        fs.read_file_utf8(b"latest").block(),
        Err(runtime::HostError::NotFound)
    );
    let changes = fs.changes("/repo").block()?;
    assert_eq!(
        changes,
        runtime::files::Changes {
            deleted: vec!["/deep".into()],
            files: [("/q.sql".to_owned(), b"select 1;".to_vec())].into(),
            links: [("/latest".to_owned(), "deep/c.sql".to_owned())].into(),
            modes: [("/q.sql".to_owned(), 0o600)].into(),
            moved: [("/inner".to_owned(), "/deep".to_owned())].into(),
            ..Default::default()
        }
    );
    // A Hand over the same backend reaches the same view, modes and links included.
    let hand = Runtime::create(runtime::Create {
        cwd: Some("/repo".into()),
        tools: vec![mount()],
        ..Default::default()
    })?;
    let base = hand.fs.changes("/repo").block()?;
    hand.fs.apply("/repo", &changes, &base).block()?;
    assert_eq!(hand.fs.stat(b"q.sql").block()?.mode, 0o100_600);
    assert_eq!(hand.fs.readlink(b"latest").block()?, b"deep/c.sql");
    assert_eq!(hand.fs.read_file_utf8(b"inner/c.sql").block()?, "select 2;");
    Ok(())
}

/// A backend that answers every request on a later poll and logs each request it receives.
#[derive(Default)]
struct Remote {
    files: Memory,
    calls: std::sync::Mutex<Vec<String>>,
}

impl Remote {
    fn calls(&self) -> std::sync::MutexGuard<'_, Vec<String>> {
        self.calls
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }
}

impl runtime::files::backend::Backend for Remote {
    fn call(&self, request: &runtime::files::backend::Request) -> runtime::files::backend::Answer {
        use runtime::files::backend::{Answer, Failure, Request};
        let call = match request {
            Request::Read(path) => format!("read {path}"),
            Request::Write(path, _) => format!("write {path}"),
            Request::List(path) => format!("list {path}"),
            Request::Stat(path) => format!("stat {path}"),
            Request::Mkdir(path) => format!("mkdir {path}"),
            Request::Remove(path) => format!("remove {path}"),
            Request::Rename(source, _) => format!("rename {source}"),
            Request::Version => "version".into(),
            Request::Fetch(url, _) => format!("fetch {url}"),
        };
        self.calls().push(call);
        let result = match (request, self.files.call(request)) {
            (Request::Stat(path), _) if path == "/locked" => Err(Failure::Busy),
            (_, Answer::Now(result)) => result,
            (_, Answer::Later(_)) => Err(Failure::Storage),
        };
        // The answer lands on the next poll, as a network reply would.
        let mut polled = false;
        Answer::Later(Box::pin(std::future::poll_fn(move |cx| {
            if polled {
                return std::task::Poll::Ready(result.clone());
            }
            polled = true;
            cx.waker().wake_by_ref();
            std::task::Poll::Pending
        })))
    }
}

#[test]
fn backends_that_answer_later_run_each_call_once() -> Result<(), Box<dyn std::error::Error>> {
    use runtime::HostError;
    let remote = Arc::new(Remote::default());
    for (path, data) in [("/a.ts", "A"), ("/c.ts", "C"), ("/d.ts", "D")] {
        remote
            .files
            .map()
            .insert(path.into(), Some(data.as_bytes().to_vec()));
    }
    let backend: Arc<dyn runtime::files::backend::Backend> = remote.clone();
    let owner = Runtime::create(runtime::Create {
        cwd: Some("/repo".into()),
        tools: vec![
            runtime::FsOptions {
                mounts: vec![("/repo".into(), backend)],
                ..Default::default()
            }
            .into(),
            runtime::javascript(),
        ],
        ..Default::default()
    })?;
    assert_eq!(owner.fs.read_file_utf8(b"a.ts").block()?, "A");
    remote.calls().clear();
    owner
        .fs
        .write_file(b"b.ts", b"B", runtime::files::Mode::Upsert)
        .block()?;
    let calls = remote.calls().clone();
    assert_eq!(
        calls.iter().filter(|call| *call == "write /b.ts").count(),
        1
    );
    let unique: std::collections::BTreeSet<_> = calls.iter().collect();
    assert_eq!(unique.len(), calls.len());
    assert_eq!(remote.files.get("/b.ts"), Some(Some(b"B".to_vec())));
    // A guest's async call waits for the answer.
    let read = wait(
        owner
            .js
            .exec("text(await tools.fs.readFile('c.ts', 'utf8'))"),
    )?;
    assert_eq!(read.output, vec![Output::Text("C".into())]);
    #[cfg(feature = "node")]
    {
        // A loaded answer serves sync calls until the next change. A sync call on an unloaded
        // path waits inside the call, and its effect lands once.
        let run = wait(owner.js.exec(
            r"
            const node = require('node:fs')
            const out = [node.readFileSync('c.ts', 'utf8'), node.readFileSync('d.ts', 'utf8')]
            node.mkdirSync('e')
            out.push(node.statSync('e').isDirectory())
            text(out.join())
        ",
        ))?;
        assert_eq!(run.output, vec![Output::Text("C,D,true".into())]);
        let made = remote
            .calls()
            .iter()
            .filter(|call| *call == "mkdir /e")
            .count();
        assert_eq!(made, 1);
    }
    let reads = remote.calls().clone();
    assert_eq!(reads.iter().filter(|call| *call == "read /c.ts").count(), 1);
    // A refusal that lands later reports its code, as one at once does.
    assert_eq!(owner.fs.stat(b"locked").block(), Err(HostError::Busy));
    Ok(())
}

#[test]
fn github_repositories_pin_and_preload_at_an_async_create() -> Result<(), Box<dyn std::error::Error>>
{
    use runtime::{
        HostError,
        files::{
            Mode,
            backend::{Answer, Reply, Repository},
        },
    };
    use std::{
        collections::BTreeMap,
        sync::{Mutex, PoisonError},
    };
    type Asked = Arc<Mutex<Vec<(String, Option<String>)>>>;
    // Replies written by hand from GitHub's REST and raw APIs. Each blob SHA is
    // `printf <bytes> | git hash-object --stdin`.
    let commit = "0123456789abcdef0123456789abcdef01234567";
    let api = "https://api.github.com/repos/wevm/demo";
    let raw = format!("https://raw.githubusercontent.com/wevm/demo/{commit}");
    let blob = |path: &str, sha: &str, size: u32| json!({ "mode": "100644", "path": path, "sha": sha, "size": size, "type": "blob" });
    let tree = json!({
        "sha": "2".repeat(40),
        "tree": [
            blob("README.md", "45b983be36b73c0788dc9cbcb76cbb80fc7bb057", 3),
            { "mode": "040000", "path": "src", "sha": "1".repeat(40), "type": "tree" },
            blob("src/a.ts", "41715495f45f651e6cf7d38f58a3d512abcfa440", 19),
        ],
        "truncated": false,
    });
    let replies: Arc<BTreeMap<String, Vec<u8>>> = Arc::new(
        [
            (format!("{api}/commits/main"), commit.as_bytes().to_vec()),
            (
                format!("{api}/git/trees/{commit}?recursive=1"),
                tree.to_string().into_bytes(),
            ),
            (format!("{raw}/README.md"), b"hi\n".to_vec()),
            (format!("{raw}/src/a.ts"), b"export const a = 1\n".to_vec()),
        ]
        .into(),
    );
    let asked: Asked = Arc::default();
    let fetcher = |asked: &Asked| {
        let (asked, replies) = (Arc::clone(asked), Arc::clone(&replies));
        move |url: &str, headers: &[(String, String)]| {
            let auth = headers
                .iter()
                .find(|(name, _)| name.eq_ignore_ascii_case("authorization"))
                .map(|(_, value)| value.clone());
            let mut log = asked.lock().unwrap_or_else(PoisonError::into_inner);
            log.push((url.to_owned(), auth));
            let reply = replies.get(url).map_or_else(
                || Reply::Response(404, b"Not Found".to_vec()),
                |body| Reply::Response(200, body.clone()),
            );
            // Every answer lands later, as an async HTTP client's would.
            Answer::Later(Box::pin(async move { Ok(reply) }))
        }
    };
    let urls = |asked: &Asked| -> Vec<String> {
        let log = asked.lock().unwrap_or_else(PoisonError::into_inner);
        log.iter().map(|(url, _)| url.clone()).collect()
    };
    let repo = zembed::backends::github(
        Repository {
            owner: "wevm".into(),
            repo: "demo".into(),
            reference: "main".into(),
            preload: vec!["*.md".into()],
            ..Default::default()
        },
        fetcher(&asked),
    );
    let owner = wait(Runtime::create_async(runtime::Create {
        cwd: Some("/repo".into()),
        tools: vec![
            runtime::FsOptions {
                mounts: vec![("/repo".into(), Arc::new(repo))],
                ..Default::default()
            }
            .into(),
        ],
        ..Default::default()
    }))?;
    // Create pinned the commit, loaded the tree, and preloaded the README.
    let pinned = vec![
        format!("{api}/commits/main"),
        format!("{api}/git/trees/{commit}?recursive=1"),
        format!("{raw}/README.md"),
    ];
    assert_eq!(urls(&asked), pinned);
    let fs = &owner.fs;
    assert_eq!(
        fs.readdir(b".").block()?,
        [b"README.md".to_vec(), b"src".to_vec()]
    );
    assert_eq!(fs.read_file_utf8(b"README.md").block()?, "hi\n");
    assert_eq!(
        fs.read_file_utf8(b"src/a.ts").block()?,
        "export const a = 1\n"
    );
    assert_eq!(
        fs.read_file_utf8(b"src/a.ts").block()?,
        "export const a = 1\n"
    );
    assert_eq!(urls(&asked).len(), 4);
    fs.write_file(b"README.md", b"edited", Mode::Upsert)
        .block()?;
    let changes = fs.changes("/repo").block()?;
    assert_eq!(changes.version.as_deref(), Some(commit));
    assert_eq!(changes.files.get("/README.md"), Some(&b"edited".to_vec()));
    // A missing repository fails create, and a token travels as a bearer header.
    let missing: Asked = Arc::default();
    let gone = zembed::backends::github(
        Repository {
            owner: "wevm".into(),
            repo: "gone".into(),
            token: Some("t0k".into()),
            ..Default::default()
        },
        fetcher(&missing),
    );
    let refused = wait(Runtime::create_async(runtime::Create {
        tools: vec![
            runtime::FsOptions {
                mounts: vec![("/gone".into(), Arc::new(gone))],
                ..Default::default()
            }
            .into(),
        ],
        ..Default::default()
    }));
    assert_eq!(refused.err(), Some(HostError::NotFound));
    let log = missing
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .clone();
    assert_eq!(
        log,
        [(
            "https://api.github.com/repos/wevm/gone/commits/HEAD".to_owned(),
            Some("Bearer t0k".to_owned())
        )]
    );
    // A store keeps the edits, and a restore pins again and shows them over the same commit.
    let store = runtime::Store::memory()?;
    let stored = |asked: &Asked| -> runtime::Create {
        let repository = Repository {
            owner: "wevm".into(),
            repo: "demo".into(),
            reference: "main".into(),
            ..Default::default()
        };
        let repo = zembed::backends::github(repository, fetcher(asked));
        runtime::Create {
            store: Some(store.clone()),
            tools: vec![
                runtime::FsOptions {
                    mounts: vec![("/repo".into(), Arc::new(repo))],
                    ..Default::default()
                }
                .into(),
            ],
            ..Default::default()
        }
    };
    let kept: Asked = Arc::default();
    let empty = wait(Runtime::restore_async(stored(&kept)));
    assert_eq!(empty.err(), Some(HostError::NotFound));
    let first = wait(Runtime::create_lite_async(stored(&kept)))?;
    first
        .fs
        .write_file(b"/repo/README.md", b"kept", Mode::Upsert)
        .block()?;
    drop(first);
    let again = wait(Runtime::restore_lite_async(stored(&kept)))?;
    assert_eq!(again.fs.read_file_utf8(b"/repo/README.md").block()?, "kept");
    let pins = urls(&kept);
    let trees = pins
        .iter()
        .filter(|url| url.contains("/git/trees/"))
        .count();
    assert_eq!(trees, 2);
    Ok(())
}

#[test]
fn mounts_route_each_path_to_its_longest_match() -> Result<(), Box<dyn std::error::Error>> {
    use runtime::HostError;
    let app = Arc::new(Memory::default());
    let docs = Arc::new(Memory::default());
    app.map().insert("/a.ts".into(), Some(b"A".to_vec()));
    let mounts = |app: &Arc<Memory>, docs: &Arc<Memory>| -> runtime::Tool {
        let app: Arc<dyn runtime::files::backend::Backend> = app.clone();
        let docs: Arc<dyn runtime::files::backend::Backend> = docs.clone();
        runtime::FsOptions {
            mounts: vec![("/repos/app".into(), app), ("/repos/app/docs".into(), docs)],
            ..Default::default()
        }
        .into()
    };
    let refused = Runtime::create(runtime::Create {
        store: Some(runtime::Store::memory()?),
        tools: vec![mounts(&app, &docs)],
        ..Default::default()
    });
    assert!(matches!(refused, Err(HostError::Unsupported)));
    let owner = Runtime::create(runtime::Create {
        cwd: Some("/repos/app".into()),
        files: vec![("/work/seed".into(), b"S".to_vec())],
        tools: vec![mounts(&app, &docs)],
        ..Default::default()
    })?;
    let fs = &owner.fs;
    assert_eq!(fs.read_file_utf8(b"a.ts").block()?, "A");
    fs.write_file(b"docs/guide.md", b"D", runtime::files::Mode::Upsert)
        .block()?;
    assert_eq!(docs.get("/guide.md"), Some(Some(b"D".to_vec())));
    assert_eq!(
        fs.readdir(b"/repos/app").block()?,
        [b"a.ts".to_vec(), b"docs".to_vec()]
    );
    assert_eq!(
        fs.readdir(b"/").block()?,
        [b"repos".to_vec(), b"work".to_vec()]
    );
    // A rename across mounts fails before either side changes. A copy reads and writes.
    assert_eq!(
        fs.rename(b"a.ts", b"/work/a.ts").block(),
        Err(HostError::CrossDevice)
    );
    fs.copy_file(b"docs/guide.md", b"/work/guide.md", false)
        .block()?;
    assert_eq!(fs.read_file_utf8(b"/work/guide.md").block()?, "D");
    assert_eq!(fs.rm(b"docs", true, false).block(), Err(HostError::Busy));
    assert_eq!(
        fs.rename(b"/repos/app", b"/repos/old").block(),
        Err(HostError::Busy)
    );
    // `/repos/app` never serves `/repos/application`, and no path falls through.
    assert_eq!(
        fs.write_file(b"/repos/application", b"x", runtime::files::Mode::Upsert)
            .block(),
        Err(HostError::Denied)
    );
    assert_eq!(app.map().len(), 1);
    let codes = wait(owner.js.exec(
        r"
        const codes = []
        for (const call of [() => tools.fs.rename('a.ts', '/work/a.ts'),
          () => tools.fs.rm('docs', { recursive: true })])
          try { await call() } catch (e) { codes.push(e.code) }
        text(codes.join())
    ",
    ))?;
    assert_eq!(codes.output, vec![Output::Text("EXDEV,EBUSY".into())]);
    Ok(())
}

/// A backend that records each change's operation ID before it lands in the memory.
#[cfg(feature = "node")]
#[derive(Default)]
struct Noted {
    memory: Memory,
    seen: std::sync::Mutex<Vec<String>>,
}

#[cfg(feature = "node")]
impl runtime::files::backend::Backend for Noted {
    fn read(&self, path: &str) -> Result<Vec<u8>, runtime::files::backend::Failure> {
        self.memory.read(path)
    }

    fn list(
        &self,
        path: &str,
    ) -> Result<Vec<runtime::files::backend::Entry>, runtime::files::backend::Failure> {
        self.memory.list(path)
    }

    fn stat(
        &self,
        path: &str,
    ) -> Result<runtime::files::backend::Stat, runtime::files::backend::Failure> {
        self.memory.stat(path)
    }

    fn change(
        &self,
        request: &runtime::files::backend::Request,
        operation: &str,
    ) -> runtime::files::backend::Answer {
        use runtime::files::backend::Request;
        let noted = match request {
            Request::Write(path, _) => format!("{operation} write {path}"),
            Request::Mkdir(path) => format!("{operation} mkdir {path}"),
            other => format!("{operation} {other:?}"),
        };
        self.seen
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(noted);
        self.memory.call(request)
    }
}

#[cfg(feature = "node")]
#[test]
fn backend_change_carries_the_operation_id() -> Result<(), Box<dyn std::error::Error>> {
    use runtime::files::backend::Backend;
    let noted = Arc::new(Noted::default());
    let backend: Arc<dyn Backend> = noted.clone();
    let owner = Runtime::create(runtime::Create {
        tools: vec![
            runtime::Tool::from(runtime::FsOptions {
                backend: Some(backend),
                ..Default::default()
            }),
            runtime::javascript(),
        ],
        ..Default::default()
    })?;
    // Node changes number on in the cell, and `tools.fs` takes its call's ID.
    let mut cell = owner.js.spawn_with(
        r"
        const node = require('node:fs')
        node.writeFileSync('a', '1')
        await tools.fs.writeFile({ path: 'b', data: '2' })
        node.mkdirSync('d')
        ",
        zembed::SpawnOptions {
            id: Some("turn-r".into()),
            ..Default::default()
        },
    )?;
    assert!(wait(cell.next())?.is_none());
    // A host's own call is outside any journaled call.
    owner
        .fs
        .write_file(b"e", b"5", runtime::files::Mode::Upsert)
        .block()?;
    let seen = noted
        .seen
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .clone();
    assert_eq!(
        seen,
        [
            "turn-r#1 write /a",
            "turn-r/1 write /b",
            "turn-r#2 mkdir /d",
            " write /e"
        ]
    );
    Ok(())
}

#[test]
fn backend_replaces_the_private_tree() -> Result<(), Box<dyn std::error::Error>> {
    use runtime::{HostError, files::backend::Backend};
    let memory = Arc::new(Memory::default());
    let backend: Arc<dyn Backend> = memory.clone();
    let tool = |backend: &Arc<dyn Backend>| {
        runtime::Tool::from(runtime::FsOptions {
            backend: Some(Arc::clone(backend)),
            ..Default::default()
        })
    };
    let refused = Runtime::create(runtime::Create {
        store: Some(runtime::Store::memory()?),
        tools: vec![tool(&backend)],
        ..Default::default()
    });
    assert!(matches!(refused, Err(HostError::Unsupported)));
    let owner = Runtime::create(runtime::Create {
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
        const s = await fs.stat('copy/b');
        text([first.status,stale.status,whole.text,reset.status,await fs.readFile('copy/b','utf8'),
            names,Array.from(await fs.readFile('binary')),[s.mode,s.nlink,s.size,s.type,s.uid]]);
    ",
    ))?;
    let expected = json!(["committed","conflict","a\nB","committed","ok",
        [{"name":"b","type":"file"},{"name":"docs","type":"directory"}],
        [111,107,0,255],[0o100_644,1,2,"file",0]]);
    assert_eq!(result.output, vec![Output::Text(expected.to_string())]);
    // The guest's writes live in the backend under paths relative to /work.
    assert_eq!(memory.get("/src/a"), Some(Some(b"ok".to_vec())));
    assert_eq!(memory.get("/copy/docs"), Some(None));
    assert_eq!(memory.get("/binary"), Some(Some(vec![111, 107, 0, 255])));
    assert!(memory.map().keys().all(|key| !key.starts_with("/work")));
    // A write the storage makes outside the runtime reaches the next read.
    memory
        .map()
        .insert("/seed".into(), Some(b"outside".to_vec()));
    assert_eq!(owner.fs.read_file_utf8(b"seed").block()?, "outside");
    owner.fs.rm(b"copy", true, false).block()?;
    assert_eq!(owner.fs.access(b"copy/b").block(), Err(HostError::NotFound));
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
    let owner = Runtime::new()?;
    owner.fs.mkdir(b"dir", false).block()?;
    owner.fs.append_file(b"other", b"hidden").block()?;
    let view = owner.scope(runtime::Scope {
        cwd: Some("/work/dir".into()),
        permissions: Some(runtime::files::Permissions {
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
        const child = await tools.js.exec(`const fs=require('node:fs');
            fs.renameSync('a','b'); text([fs.existsSync('/work/other'),fs.readdirSync('.')]);`);
        text(child.output[0].text);
    ",
    ))?;
    assert_eq!(result.output, vec![Output::Text(r#"[false,["b"]]"#.into())]);
    assert_eq!(
        owner.fs.read_file(b"dir/b", None).block()?,
        [0, 1, 255, 128]
    );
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
    assert_eq!(owner.fs.read_file_utf8(b"other").block()?, "hidden!");
    Ok(())
}

#[test]
fn private_volume_transcript() -> Result<(), runtime::HostError> {
    use runtime::files::{Commit, Permissions, Target};
    let runtime = Runtime::create_lite(runtime::Create {
        files: vec![("/work/log".into(), b"A".to_vec())],
        tools: vec![runtime::fs()],
        ..Default::default()
    })?;
    assert_eq!(runtime.capabilities().languages, Vec::<String>::new());
    assert!(matches!(runtime.js.spawn("text(1)"), Err(Error::Denied)));
    let reader = runtime.scope(runtime::Scope {
        permissions: Some(Permissions {
            read: Some(vec!["/work".into()]),
            ..Default::default()
        }),
        ..Default::default()
    })?;
    let first = reader
        .scope(runtime::Scope::default())?
        .fs
        .read_text("log", None)
        .block()?;
    assert_eq!(first.text, "A");
    assert_eq!(
        reader.fs.edit(&first.file, "A", "X", false).block(),
        Err(runtime::HostError::Denied)
    );
    assert_eq!(
        reader.fs.append_file(b"log", b"B").block(),
        Err(runtime::HostError::Denied)
    );
    let bare = reader.scope(runtime::Scope {
        permissions: Some(Permissions {
            read: Some(vec![]),
            write: Some(vec![]),
            ..Default::default()
        }),
        ..Default::default()
    })?;
    assert_eq!(
        bare.fs.read_text("log", None).block(),
        Err(runtime::HostError::Denied)
    );
    assert!(matches!(
        reader.scope(runtime::Scope {
            permissions: Some(Permissions {
                write: Some(vec!["/work".into()]),
                ..Default::default()
            }),
            ..Default::default()
        }),
        Err(runtime::HostError::Denied)
    ));
    assert_eq!(reader.fs.read_text("log", None).block()?, first);
    let peer = runtime.scope(runtime::Scope::default())?;
    assert!(matches!(
        peer.fs.append_file(b"/work/log", b"B").block()?,
        Commit::Committed { .. }
    ));
    assert_eq!(
        runtime.fs.edit(&first.file, "A", "X", false).block()?,
        Commit::Conflict
    );
    let second = reader.fs.read_text("log", None).block()?;
    assert_eq!(second.text, "AB");
    assert_ne!(first.file.version, second.file.version);
    let fresh = runtime.fs.edit(&second.file, "A", "X", false).block()?;
    assert_eq!(reader.fs.read_file(b"log", None).block()?, b"XB");
    let current = reader.fs.read_text("log", None).block()?;
    assert!(current.file.whole);
    assert_eq!(
        fresh,
        Commit::Committed {
            paths: [b"/work/log".to_vec()],
            version: current.file.version
        }
    );
    let reset = runtime
        .fs
        .write_text(Target::File(&current.file), "A")
        .block()?;
    assert_eq!(
        runtime.fs.edit(&first.file, "A", "X", false).block()?,
        Commit::Conflict
    );
    let reverted = reader.fs.read_text("log", None).block()?;
    assert_eq!(reverted.text, "A");
    assert_eq!(
        reset,
        Commit::Committed {
            paths: [b"/work/log".to_vec()],
            version: reverted.file.version
        }
    );
    assert!(matches!(
        runtime
            .fs
            .write_text(Target::Path("lines"), "A\nA")
            .block()?,
        Commit::Committed { .. }
    ));
    assert_eq!(
        runtime.fs.write_text(Target::Path("lines"), "B").block()?,
        Commit::Conflict
    );
    let line = reader.fs.read_text("lines", Some((2, 1))).block()?;
    assert!(!line.file.whole);
    assert!(!line.truncated);
    assert!(matches!(
        runtime.fs.edit(&line.file, "A", "X", false).block()?,
        Commit::Committed { .. }
    ));
    assert_eq!(reader.fs.read_text("lines", None).block()?.text, "A\nX");
    runtime.close();
    assert_eq!(
        reader.fs.read_text("log", None).block(),
        Err(runtime::HostError::Closed)
    );
    Ok(())
}

#[test]
fn private_reads_own_split_ranges_through_eof() -> Result<(), runtime::HostError> {
    use runtime::files::Mode;
    // Split one scalar across two 192 KiB slabs. The last read requests more than remains.
    let prefix = "x".repeat((192 << 10) - 2);
    let contents = format!("{prefix}🦀\nlast");
    let runtime = Runtime::create_lite(runtime::Create {
        files: vec![("/work/data".into(), contents.as_bytes().to_vec())],
        tools: vec![runtime::fs()],
        ..Default::default()
    })?;
    let text = runtime.fs.read_text("data", Some((1, 1))).block()?;
    let bytes = runtime
        .fs
        .read_file(b"data", Some((prefix.len() as u64, u32::MAX)))
        .block()?;
    runtime
        .fs
        .write_file(b"data", b"short", Mode::Replace)
        .block()?;
    runtime.close();
    assert_eq!(bytes, "🦀\nlast".as_bytes());
    assert_eq!(text.text, format!("{prefix}🦀\n"));
    assert_eq!(text.file.end_byte, (192 << 10) + 3);
    Ok(())
}

#[test]
fn private_writers_share_one_version() -> Result<(), runtime::HostError> {
    use runtime::files::{Commit, Mode};
    let runtime = Runtime::create(runtime::Create {
        tools: vec![runtime::fs(), runtime::javascript()],
        ..Default::default()
    })?;
    runtime
        .fs
        .write_file(b"log", b"start", Mode::Create)
        .block()?;
    let before = runtime.fs.read_text("log", None).block()?;
    let a = runtime.scope(runtime::Scope::default())?;
    let b = runtime.scope(runtime::Scope::default())?;
    let (one, two) = thread::scope(|s| {
        let first = s.spawn(|| a.fs.edit(&before.file, "start", "left", false).block());
        let other = b.fs.edit(&before.file, "start", "right", false).block();
        (first.join(), other)
    });
    let one = one.map_err(|_| runtime::HostError::Unsupported)??;
    let two = two?;
    let text = match (one, two) {
        (Commit::Committed { .. }, Commit::Conflict) => "left",
        (Commit::Conflict, Commit::Committed { .. }) => "right",
        _ => return Err(runtime::HostError::Unsupported),
    };
    assert_eq!(runtime.fs.read_text("log", None).block()?.text, text);
    Ok(())
}

#[test]
fn guest_file_requests_are_validated_before_the_volume() -> Result<(), Box<dyn std::error::Error>> {
    // The sequence and its results follow the TypeScript suite's guest request table.
    let owner = Runtime::create(
        runtime::Create::default().files(vec![("/work/a".into(), b"hello".to_vec())]),
    )?;
    let run = wait(owner.js.exec(
        r"
        const fs = tools.fs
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
        await r(() => fs.stat('b').then((stat) => [stat.mode, stat.size, stat.type]))
        const { file } = await fs.readText('c')
        await r(() => fs.writeText(file, 'bye').then((commit) => commit.status))
        text(JSON.stringify(seen))
    ",
    ))?;
    // A denial and each file system error keep their names. Malformed input reads alike.
    let failed = "E:Tool failed";
    let expected = json!([
        failed,
        failed,
        failed,
        failed,
        failed,
        "ell",
        [111],
        failed,
        failed,
        null,
        failed,
        failed,
        "E:EEXIST",
        "E:ENOENT",
        null,
        null,
        failed,
        null,
        null,
        null,
        "y",
        null,
        ["a", "b", "c", "d", "e"],
        null,
        [0o100_644, 3, "file"],
        "committed"
    ]);
    assert_eq!(run.output, [Output::Text(expected.to_string())]);
    assert_eq!(owner.fs.read_file_utf8(b"b").block()?, "yo!");
    assert_eq!(owner.fs.read_file_utf8(b"c").block()?, "bye");
    assert_eq!(
        owner.fs.readdir(b".").block()?,
        [b"a".to_vec(), b"b".to_vec(), b"c".to_vec(), b"d".to_vec()]
    );
    Ok(())
}

/// Guest file calls in the object and positional forms, one result per call.
const GUEST_ACTIONS: &str = r"
        const fs = tools.fs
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
    let owner = Runtime::new()?;
    let run = wait(owner.js.exec(GUEST_ACTIONS))?;
    let failed = "E:Tool failed";
    let expected = json!([
        ["d/x"],
        ["x"],
        "/work/d/x",
        null,
        "E:ENOENT",
        true,
        null,
        "E:EEXIST",
        null,
        "E:EEXIST",
        "E:EISDIR",
        "E:EEXIST",
        null,
        null,
        null,
        "zz!",
        "E:EISDIR",
        "E:ENOTEMPTY",
        "E:ENOENT",
        null,
        null,
        null,
        null,
        "E:Limit",
        failed,
        failed,
        ["xx", 2, 1, false, 3, 5],
        failed,
        failed,
        "conflict",
        failed,
        "ambiguous",
        "no-match",
        failed,
        failed,
        failed,
        failed,
        failed,
        "committed",
        "y\ny"
    ]);
    assert_eq!(run.output, [Output::Text(expected.to_string())]);
    // A name that is not UTF-8 has no guest form, so listings refuse it.
    owner
        .fs
        .write_file(b"\xff", b"", runtime::files::Mode::Create)
        .block()?;
    let names = wait(owner.js.exec(
        "for (const f of [() => tools.fs.readdir('.'), () => tools.fs.glob('*'),
            () => tools.fs.readdir('.', { withFileTypes: true })])
          text(await f().catch((e) => e.message))",
    ))?;
    assert_eq!(names.output, vec![Output::Text("Tool failed".into()); 3]);
    Ok(())
}

#[test]
fn observations_check_machine_freshness_range_and_coverage() -> Result<(), runtime::HostError> {
    use runtime::{
        HostError,
        files::{Commit, File, Target},
    };
    // The cases follow the TypeScript suite's observation checks.
    let create = || {
        Runtime::create(
            runtime::Create::default()
                .files(vec![("/work/a".into(), b"aaa\naaa".to_vec())])
                .tools(vec![runtime::fs()]),
        )
    };
    let (os, other) = (create()?, create()?);
    let file = os.fs.read_text("a", None).block()?.file;
    assert!(file.whole);
    assert_eq!(
        other.fs.edit(&file, "aa", "bb", false).block()?,
        Commit::Conflict
    );
    assert_eq!(
        os.fs.edit(&file, "aa", "bb", false).block()?,
        Commit::Ambiguous
    );
    assert_eq!(
        os.fs.edit(&file, "z", "bb", false).block()?,
        Commit::NoMatch
    );
    let partial = os.fs.read_text("a", Some((1, 1))).block()?.file;
    assert!(!partial.whole);
    let forged = File {
        whole: true,
        ..partial
    };
    assert_eq!(
        os.fs.write_text(Target::File(&forged), "lost").block(),
        Err(HostError::InvalidRange)
    );
    assert_eq!(
        os.fs.edit(&forged, "aa", "bb", true).block(),
        Err(HostError::InvalidRange)
    );
    assert_eq!(
        os.fs.edit(&file, "", "bb", false).block(),
        Err(HostError::InvalidText)
    );
    assert!(matches!(
        os.fs.edit(&file, "aa", "bb", true).block()?,
        Commit::Committed { .. }
    ));
    let after = os.fs.read_text("a", None).block()?;
    assert_eq!(after.text, "bba\nbba");
    assert!(matches!(
        os.fs.write_text(Target::Path("b"), "peer").block()?,
        Commit::Committed { .. }
    ));
    // A write to another file leaves this observation current.
    assert!(matches!(
        os.fs.edit(&after.file, "bba\n", "y", false).block()?,
        Commit::Committed { .. }
    ));
    assert_eq!(os.fs.read_file_utf8(b"a").block()?, "ybba");
    assert_eq!(
        os.fs.write_text(Target::Path("a"), "x").block()?,
        Commit::Conflict
    );
    // Every observation names the volume's incarnation, so it has a stored form even without a
    // store.
    assert!(after.file.version.stored().is_some());
    Ok(())
}

#[test]
fn binary_ranges_are_owned_and_text_is_strict() -> Result<(), runtime::HostError> {
    use runtime::{
        HostError,
        files::{Commit, Mode},
    };
    // The cases follow the TypeScript suite's readFile checks.
    let os = Runtime::create(runtime::Create::default().tools(vec![runtime::fs()]))?;
    let path = [255];
    let Commit::Committed { paths, .. } = os
        .fs
        .write_file(&path, &[0, 255, 254], Mode::Create)
        .block()?
    else {
        return Err(HostError::Unsupported);
    };
    assert_eq!(paths, [vec![47, 119, 111, 114, 107, 47, 255]]);
    assert_eq!(
        os.fs.write_file(&path, b"", Mode::Create).block()?,
        Commit::Conflict
    );
    let copy = os.fs.read_file(&path, Some((1, 9))).block()?;
    assert_eq!(copy, [255, 254]);
    assert_eq!(os.fs.read_file(&path, Some((1 << 54, 1))).block()?, b"");
    os.fs.write_file(&path, b"", Mode::Replace).block()?;
    assert_eq!(copy, [255, 254]);
    assert_eq!(os.fs.read_file(&path, None).block()?, b"");
    os.fs.append_file(b"x", &[0xc3]).block()?;
    assert_eq!(
        os.fs.read_text("x", None).block(),
        Err(HostError::InvalidText)
    );
    let appended = os.fs.append_file(b"x", &[0xa9]).block()?;
    let text = os.fs.read_text("x", None).block()?;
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
    os.fs.write_file(b"x", &invalid, Mode::Replace).block()?;
    assert_eq!(
        os.fs.read_text("x", Some((1, 1))).block(),
        Err(HostError::InvalidText)
    );
    assert_eq!(
        os.fs.read_text("x", Some((0, 1))).block(),
        Err(HostError::InvalidRange)
    );
    Ok(())
}

#[test]
fn malformed_paths_seeds_and_roots_fail_before_changes() -> Result<(), runtime::HostError> {
    use runtime::{
        HostError,
        files::{Permissions, Target},
    };
    let seeded = |files: Vec<(String, Vec<u8>)>| {
        Runtime::create(
            runtime::Create::default()
                .files(files)
                .tools(vec![runtime::fs()]),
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
    for path in ["", "a\0b", "x//y", "x/./y"] {
        assert_eq!(
            os.fs.write_text(Target::Path(path), "x").block(),
            Err(HostError::InvalidPath),
            "{path:?}"
        );
    }
    // A private name may hold a backslash, as a POSIX file name may.
    os.fs.write_text(Target::Path("x\\y"), "x").block()?;
    assert_eq!(os.fs.read_text("x\\y", None).block()?.text, "x");
    assert_eq!(
        os.fs.append_file(b"missing/log", b"x").block(),
        Err(HostError::NotFound)
    );
    let read = |roots: Vec<String>| {
        os.scope(runtime::Scope {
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
        Some(runtime::files::Roots {
            read: vec!["/work/a".into(), "/work/b".into()],
            write: vec![],
        })
    );
    Ok(())
}

#[test]
fn write_past_the_file_limit_keeps_the_old_observation() -> Result<(), runtime::HostError> {
    use runtime::{HostError, files::Commit};
    // A file holds at most 16 MiB, as in the TypeScript suite.
    let os = Runtime::create(runtime::Create::default().tools(vec![runtime::fs()]))?;
    os.fs
        .append_file(b"limit", "a\n".repeat(8 << 20).as_bytes())
        .block()?;
    let last = os.fs.read_text("limit", Some((8 << 20, 1))).block()?;
    assert_eq!(last.text, "a\n");
    assert_eq!(
        os.fs.append_file(b"limit", b"b").block(),
        Err(HostError::Limit)
    );
    assert_eq!(
        os.fs.edit(&last.file, "a", "bb", false).block(),
        Err(HostError::Limit)
    );
    assert!(matches!(
        os.fs.edit(&last.file, "a", "c", false).block()?,
        Commit::Committed { .. }
    ));
    assert_eq!(
        os.fs.read_file(b"limit", Some((16_777_213, 8))).block()?,
        [10, 99, 10]
    );
    assert_eq!(
        os.fs.truncate(b"limit", (16 << 20) + 1).block(),
        Err(HostError::Limit)
    );
    Ok(())
}

#[test]
fn an_absolute_observation_survives_a_change_of_directory() -> Result<(), runtime::HostError> {
    use runtime::{HostError, files::Commit};
    let os = Runtime::create(
        runtime::Create::default()
            .files(vec![
                ("/work/a/log".into(), b"A".to_vec()),
                ("/work/b/log".into(), b"B".to_vec()),
            ])
            .tools(vec![runtime::fs()]),
    )?;
    let cwd = |path: &str| {
        os.scope(runtime::Scope {
            cwd: Some(path.into()),
            ..Default::default()
        })
    };
    let (a, b) = (cwd("/work/a")?, cwd("/work/b")?);
    let file = a.fs.read_text("log", None).block()?.file;
    assert!(matches!(
        b.fs.edit(&file, "A", "Y", false).block()?,
        Commit::Committed { .. }
    ));
    assert_eq!(b.fs.edit(&file, "A", "Z", false).block()?, Commit::Conflict);
    assert_eq!(a.fs.read_text("log", None).block()?.text, "Y");
    assert_eq!(b.fs.read_text("log", None).block()?.text, "B");
    os.close();
    assert_eq!(a.fs.read_file(b"log", None).block(), Err(HostError::Closed));
    Ok(())
}

/// Reports one stat below the root, lists an invalid name and refuses every other call.
struct Refusing {
    stat: Result<runtime::files::backend::Stat, runtime::files::backend::Failure>,
    failure: runtime::files::backend::Failure,
}

impl runtime::files::backend::Backend for Refusing {
    fn read(&self, path: &str) -> Result<Vec<u8>, runtime::files::backend::Failure> {
        // The bridge must contain a backend that panics.
        assert_ne!(path, "/panic", "backend panic");
        Err(self.failure)
    }

    fn write(&self, _: &str, _: &[u8]) -> Result<(), runtime::files::backend::Failure> {
        Err(self.failure)
    }

    fn list(
        &self,
        _: &str,
    ) -> Result<Vec<runtime::files::backend::Entry>, runtime::files::backend::Failure> {
        Ok(vec![runtime::files::backend::Entry {
            name: "a/b".into(),
            kind: runtime::files::backend::Kind::File,
        }])
    }

    fn stat(
        &self,
        _: &str,
    ) -> Result<runtime::files::backend::Stat, runtime::files::backend::Failure> {
        self.stat
    }

    fn mkdir(&self, _: &str) -> Result<(), runtime::files::backend::Failure> {
        Err(self.failure)
    }

    fn remove(&self, _: &str) -> Result<(), runtime::files::backend::Failure> {
        Err(self.failure)
    }

    fn rename(&self, _: &str, _: &str) -> Result<(), runtime::files::backend::Failure> {
        Err(self.failure)
    }
}

#[test]
fn backend_refusals_keep_their_kind() -> Result<(), runtime::HostError> {
    use runtime::{
        HostError,
        files::{
            Mode,
            backend::{Failure, Kind, Stat},
        },
    };
    let serve = |stat, failure| {
        let backend: Arc<dyn runtime::files::backend::Backend> =
            Arc::new(Refusing { stat, failure });
        Runtime::create_lite(runtime::Create::default().tools(vec![
            runtime::FsOptions {
                backend: Some(backend),
                ..Default::default()
            }
            .into(),
        ]))
    };
    let file = Ok(Stat {
        kind: Kind::File,
        size: 3,
        ..Stat::default()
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
        Failure::CrossDevice => HostError::CrossDevice,
        Failure::Busy => HostError::Busy,
        Failure::InvalidPath => HostError::InvalidPath,
    };
    for failure in [
        Failure::NotFound,
        Failure::Exists,
        Failure::NotDirectory,
        Failure::IsDirectory,
        Failure::NotEmpty,
        Failure::Denied,
        Failure::Storage,
        Failure::CrossDevice,
        Failure::Busy,
        Failure::InvalidPath,
    ] {
        let present = serve(file, failure)?;
        assert_eq!(present.fs.read_file(b"x", None).block(), Err(kind(failure)));
        assert_eq!(
            present.fs.rm(b"x", false, false).block(),
            Err(kind(failure))
        );
        assert_eq!(present.fs.rename(b"x", b"y").block(), Err(kind(failure)));
        let missing = serve(Err(Failure::NotFound), failure)?;
        let upsert = missing
            .fs
            .write_file(b"x", b"x", Mode::Upsert)
            .block()
            .err();
        assert_eq!(upsert, Some(kind(failure)));
        assert_eq!(missing.fs.mkdir(b"d", false).block(), Err(kind(failure)));
        if failure != Failure::NotFound {
            let refused = serve(Err(failure), Failure::Storage)?;
            assert_eq!(refused.fs.read_file(b"x", None).block(), Err(kind(failure)));
        }
    }
    let owner = serve(file, Failure::Storage)?;
    // A listed name with a slash, a name that is not UTF-8 and a panic all read as storage.
    assert_eq!(owner.fs.readdir(b".").block(), Err(HostError::Storage));
    assert_eq!(
        owner.fs.read_file(b"\xff", None).block(),
        Err(HostError::Storage)
    );
    assert_eq!(
        owner.fs.read_file(b"panic", None).block(),
        Err(HostError::Storage)
    );
    let large = Ok(Stat {
        kind: Kind::File,
        size: (16 << 20) + 1,
        ..Stat::default()
    });
    assert_eq!(
        serve(large, Failure::Storage)?
            .fs
            .read_file(b"x", None)
            .block(),
        Err(HostError::Limit)
    );
    Ok(())
}

// Describes `/`, the directory `/d` and the one-byte file `/f`, and leaves every other method
// to the trait's defaults.
struct StatOnly {
    read_only: bool,
}

impl runtime::files::backend::Backend for StatOnly {
    fn stat(
        &self,
        path: &str,
    ) -> Result<runtime::files::backend::Stat, runtime::files::backend::Failure> {
        use runtime::files::backend::{Failure, Kind, Stat};
        match path {
            "/" | "/d" => Ok(Stat {
                kind: Kind::Directory,
                ..Stat::default()
            }),
            "/f" => Ok(Stat {
                kind: Kind::File,
                size: 1,
                ..Stat::default()
            }),
            _ => Err(Failure::NotFound),
        }
    }

    fn read_only(&self) -> bool {
        self.read_only
    }
}

#[test]
fn backend_defaults_refuse_what_a_backend_leaves_out() -> Result<(), runtime::HostError> {
    use runtime::{HostError, files::Mode};
    let mount = |read_only| -> Result<Runtime, runtime::HostError> {
        let backend: Arc<dyn runtime::files::backend::Backend> = Arc::new(StatOnly { read_only });
        Runtime::create_lite(runtime::Create::default().tools(vec![
            runtime::FsOptions {
                mounts: vec![("/repo".into(), backend)],
                ..Default::default()
            }
            .into(),
        ]))
    };
    // A writable backend without reads fails reads as storage and refuses each change.
    let owner = mount(false)?;
    let fs = &owner.fs;
    assert_eq!(
        fs.read_file(b"/repo/f", None).block(),
        Err(HostError::Storage)
    );
    assert_eq!(fs.readdir(b"/repo/d").block(), Err(HostError::Storage));
    let write = fs.write_file(b"/repo/new", b"n", Mode::Upsert).block();
    assert_eq!(write.err(), Some(HostError::Denied));
    assert_eq!(fs.mkdir(b"/repo/m", false).block(), Err(HostError::Denied));
    assert_eq!(
        fs.rm(b"/repo/f", false, false).block(),
        Err(HostError::Denied)
    );
    assert_eq!(
        fs.rename(b"/repo/f", b"/repo/g").block(),
        Err(HostError::Denied)
    );
    // A read-only backend keeps the edit, and its default revision is none.
    let copy = mount(true)?;
    copy.fs.mkdir(b"/repo/m", false).block()?;
    let changes = copy.fs.changes("/repo").block()?;
    assert_eq!(changes.directories, ["/m"]);
    assert_eq!(changes.version, None);
    // A backend without `stat` fails every lookup under its mount as storage.
    let blank: Arc<dyn runtime::files::backend::Backend> = Arc::new(Blank);
    let empty = Runtime::create_lite(runtime::Create::default().tools(vec![
        runtime::FsOptions {
            mounts: vec![("/repo".into(), blank)],
            ..Default::default()
        }
        .into(),
    ]))?;
    assert_eq!(
        empty.fs.read_file(b"/repo/f", None).block(),
        Err(HostError::Storage)
    );
    Ok(())
}

// Leaves every method to the trait's defaults.
struct Blank;

impl runtime::files::backend::Backend for Blank {}

#[cfg(feature = "node")]
#[test]
fn node_fs_maps_each_request_to_the_private_volume() -> Result<(), Box<dyn std::error::Error>> {
    let owner = Runtime::new()?;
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
        owner.fs.read_file(b"n/moved", None).block()?,
        [251, 239, 190, 211, 77, 52, 255, 255, 255, 126]
    );
    assert_eq!(
        owner.fs.access(b"n/m").block(),
        Err(runtime::HostError::NotFound)
    );
    // A listing with a name that is not UTF-8 has no Node form.
    owner
        .fs
        .write_file(b"n/\xff", b"", runtime::files::Mode::Create)
        .block()?;
    let refused = wait(owner.js.exec(
        "try { require('node:fs').readdirSync('n'); text('listed') } catch { text('refused') }",
    ))?;
    assert_eq!(refused.output, [Output::Text("refused".into())]);
    Ok(())
}

/// Guest file requests that each name the field or the volume check that refuses them.
const GUEST_ERRORS: &str = r"
        const { file } = await tools.fs.readText('f')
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
fn guest_file_errors_name_their_code() -> Result<(), Box<dyn std::error::Error>> {
    let owner = Runtime::create(runtime::Create::default().files(vec![
        ("/work/f".into(), b"x".to_vec()),
        ("/work/d/e".into(), b"e".to_vec()),
    ]))?;
    let run = wait(owner.js.exec(GUEST_ERRORS))?;
    // The guest reads a denial and each file system error by name, as in the TypeScript host.
    // Malformed input reads alike.
    let u = "Tool failed";
    let (dir, missing, file) = ("EISDIR", "ENOENT", "ENOTDIR");
    let expected = json!([
        u, u, u, u, u, u, u, u, dir, missing, u, u, u, missing, missing, missing, file, file,
        "Denied", missing, missing, "EEXIST", u, missing, u, u, u, u, u, missing, u, u
    ]);
    assert_eq!(run.output, [Output::Text(expected.to_string())]);
    assert_eq!(owner.fs.read_file_utf8(b"f").block()?, "x");
    assert_eq!(
        owner.fs.readdir(b".").block()?,
        [b"d".to_vec(), b"f".to_vec()]
    );
    Ok(())
}

#[cfg(feature = "node")]
#[test]
fn node_requests_outside_the_protocol_are_denied() -> Result<(), Box<dyn std::error::Error>> {
    let owner =
        Runtime::create(runtime::Create::default().files(vec![("/work/f".into(), b"x".to_vec())]))?;
    // The bridge throws one message for every malformed request and every one the policy
    // declines. A volume failure answers its Node code, and a read outside the grants answers
    // that nothing is there, so `existsSync` returns false.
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
          try { return __zembedHost('fs', request)?.error ?? 'answered' } catch (e) { return e.message }
        }))
    ",
    ))?;
    let denied = "Host operation denied";
    let expected = [
        denied, denied, denied, denied, denied, "answered", "ENOTDIR", denied, denied, denied,
        "ENOENT", "ENOENT", "ENOTDIR", "ENOTDIR", "ENOENT", denied,
    ];
    assert_eq!(run.output, [Output::Text(json!(expected).to_string())]);
    assert_eq!(owner.fs.readdir(b".").block()?, [b"f".to_vec()]);
    Ok(())
}

/// A fixed runtime clock: 2023-11-14T22:13:20Z.
const NOW: f64 = 1_700_000_000_000.0;

fn fixed_clock() -> zembed::Clock {
    zembed::Clock {
        wall: Arc::new(|| NOW),
        monotonic: Arc::new(|| 5.0),
    }
}

#[test]
fn metadata_stamps_the_clock_and_links_stay_inside_grants() -> Result<(), runtime::HostError> {
    use runtime::{
        HostError,
        files::{Dirent, FileType, Mode, Permissions, Stat},
    };
    let owner = Runtime::create(runtime::Create {
        clock: Some(fixed_clock()),
        files: vec![("/work/secret/key".into(), b"k".to_vec())],
        ..Default::default()
    })?;
    let fs = &owner.fs;
    fs.write_file(b"a", b"hi", Mode::Upsert).block()?;
    let fresh = Stat {
        path: b"/work/a".to_vec(),
        size: 2,
        kind: FileType::File,
        mode: 0o100_644,
        nlink: 1,
        uid: 0,
        gid: 0,
        atime_ms: NOW,
        mtime_ms: NOW,
        ctime_ms: NOW,
        birthtime_ms: NOW,
    };
    assert_eq!(fs.stat(b"a").block()?, fresh);
    fs.chmod(b"a", 0o755).block()?;
    fs.chown(b"a", 1000, 100).block()?;
    fs.utimes(b"a", 1000.0, 1_234_567_890_123.0).block()?;
    let changed = Stat {
        mode: 0o100_755,
        uid: 1000,
        gid: 100,
        atime_ms: 1000.0,
        mtime_ms: 1_234_567_890_123.0,
        ..fresh
    };
    assert_eq!(fs.stat(b"a").block()?, changed);
    // A read follows the link, and lstat describes the link itself.
    fs.symlink(b"a", b"l").block()?;
    assert_eq!(fs.read_file_utf8(b"l").block()?, "hi");
    assert_eq!(fs.stat(b"l").block()?.mode, 0o100_755);
    let link = fs.lstat(b"l").block()?;
    assert_eq!(
        (link.kind, link.mode, link.size),
        (FileType::Symlink, 0o120_777, 1)
    );
    assert_eq!(fs.readlink(b"l").block()?, b"a");
    // lutimes sets the link's times and leaves its target's alone.
    fs.lutimes(b"l", 2000.0, 3000.0).block()?;
    assert_eq!(fs.lstat(b"l").block()?.mtime_ms, 3000.0);
    assert_eq!(fs.stat(b"l").block()?.mtime_ms, 1_234_567_890_123.0);
    assert_eq!(fs.readlink(b"a").block(), Err(HostError::InvalidPath));
    fs.symlink(b"y", b"x").block()?;
    fs.symlink(b"/work/x", b"y").block()?;
    assert_eq!(fs.read_file(b"x", None).block(), Err(HostError::Loop));
    // Both names share the bytes and count two links until one goes.
    fs.link(b"a", b"b").block()?;
    fs.append_file(b"b", b"!").block()?;
    assert_eq!(fs.read_file_utf8(b"a").block()?, "hi!");
    assert_eq!(fs.stat(b"a").block()?.nlink, 2);
    fs.unlink(b"b").block()?;
    assert_eq!(fs.stat(b"a").block()?.nlink, 1);
    fs.mkdir(b"pub/sub", true).block()?;
    fs.symlink(b"/work/secret/key", b"pub/key").block()?;
    fs.symlink(b"../../etc/passwd", b"pub/etc").block()?;
    fs.symlink(b"sub", b"pub/dir").block()?;
    // A link never reaches past the view's grant or the volume's root.
    let view = owner.scope(runtime::Scope {
        permissions: Some(Permissions {
            read: Some(vec!["/work/pub".into()]),
            write: Some(vec!["/work/pub".into()]),
            ..Default::default()
        }),
        ..Default::default()
    })?;
    assert_eq!(
        view.fs.read_file(b"/work/pub/key", None).block(),
        Err(HostError::Denied)
    );
    assert_eq!(
        view.fs
            .write_file(b"/work/pub/key", b"x", Mode::Upsert)
            .block()
            .err(),
        Some(HostError::Denied)
    );
    assert_eq!(
        view.fs.stat(b"/work/pub/etc").block().err(),
        Some(HostError::Denied)
    );
    assert_eq!(
        view.fs.lstat(b"/work/pub/key").block()?.kind,
        FileType::Symlink
    );
    view.fs
        .write_file(b"/work/pub/dir/n", b"N", Mode::Upsert)
        .block()?;
    assert_eq!(fs.read_file_utf8(b"pub/sub/n").block()?, "N");
    let entry = |name: &[u8], kind| Dirent {
        name: name.to_vec(),
        kind,
    };
    assert_eq!(
        view.fs.readdir_with_file_types(b"/work/pub").block()?,
        [
            entry(b"dir", FileType::Symlink),
            entry(b"etc", FileType::Symlink),
            entry(b"key", FileType::Symlink),
            entry(b"sub", FileType::Directory),
        ]
    );
    Ok(())
}

#[test]
fn metadata_survives_a_store() -> Result<(), Box<dyn std::error::Error>> {
    use runtime::files::{Commit, FileType, Mode, Target};
    let store = runtime::Store::memory()?;
    let options = || runtime::Create {
        clock: Some(fixed_clock()),
        store: Some(store.clone()),
        ..Default::default()
    };
    {
        let owner = Runtime::create(options())?;
        let fs = &owner.fs;
        fs.write_file(b"run.sh", b"echo one\n", Mode::Upsert)
            .block()?;
        fs.chmod(b"run.sh", 0o700).block()?;
        fs.utimes(b"run.sh", 5.0, 6.0).block()?;
        fs.mkdir(b"bin", false).block()?;
        fs.chmod(b"bin", 0o750).block()?;
        fs.symlink(b"../run.sh", b"bin/run").block()?;
        fs.link(b"run.sh", b"bin/hard").block()?;
        fs.chown(b"bin/hard", 7, 8).block()?;
    }
    let next = Runtime::restore(options())?;
    let fs = &next.fs;
    let stat = fs.stat(b"bin/run").block()?;
    assert_eq!(
        (
            stat.mode,
            stat.nlink,
            stat.uid,
            stat.gid,
            stat.atime_ms,
            stat.mtime_ms,
            stat.size
        ),
        (0o100_700, 2, 7, 8, 5.0, 6.0, 9)
    );
    assert_eq!(stat.birthtime_ms, NOW);
    assert_eq!(fs.stat(b"bin").block()?.mode, 0o040_750);
    assert_eq!(fs.lstat(b"bin/run").block()?.kind, FileType::Symlink);
    assert_eq!(fs.readlink(b"bin/run").block()?, b"../run.sh");
    // An observation through the link names the target, which a guarded edit then changes.
    let text = fs.read_text("bin/run", None).block()?;
    assert_eq!(text.file.path, "/work/run.sh");
    let commit = fs
        .write_text(Target::File(&text.file), "echo two\n")
        .block()?;
    assert!(matches!(commit, Commit::Committed { .. }));
    assert_eq!(fs.read_file_utf8(b"bin/hard").block()?, "echo two\n");
    assert_eq!(fs.stat(b"run.sh").block()?.mtime_ms, NOW);
    Ok(())
}

#[cfg(feature = "node")]
#[test]
fn node_fs_sees_the_metadata_and_stamps_the_cell_clock() -> Result<(), Box<dyn std::error::Error>> {
    let owner = Runtime::create(runtime::Create {
        clock: Some(fixed_clock()),
        files: vec![("/work/a".into(), b"hi".to_vec())],
        ..Default::default()
    })?;
    owner.fs.chmod(b"a", 0o755).block()?;
    owner.fs.symlink(b"a", b"l").block()?;
    owner.fs.link(b"a", b"b").block()?;
    let run = wait(owner.js.exec(
        r"
        const fs = require('node:fs');
        const s = fs.statSync('l'), l = fs.lstatSync('l');
        fs.symlinkSync('b', 'm'); fs.chmodSync('b', 0o600); fs.utimesSync('a', 1, 2);
        fs.chownSync('a', 5, 6); fs.writeFileSync('c', 'x'); fs.linkSync('c', 'd');
        fs.symlinkSync('p', 'q'); fs.symlinkSync('q', 'p');
        const loop = (() => { try { fs.readFileSync('p') } catch (e) { return e.code } })();
        text([s.mode, s.nlink, s.mtimeMs, s.isSymbolicLink(), l.mode, l.isSymbolicLink(),
            fs.readlinkSync('l'), fs.readFileSync('m', 'utf8'), loop, fs.statSync('d').nlink]);
    ",
    ))?;
    let expected = json!([
        0o100_755,
        2,
        1_700_000_000_000_u64,
        false,
        0o120_777,
        true,
        "a",
        "hi",
        "ELOOP",
        2
    ]);
    assert_eq!(run.output, [Output::Text(expected.to_string())]);
    assert_eq!(owner.fs.readlink(b"m").block()?, b"b");
    let stat = owner.fs.stat(b"b").block()?;
    assert_eq!(
        (stat.mode, stat.uid, stat.gid, stat.atime_ms, stat.mtime_ms),
        (0o100_600, 5, 6, 1000.0, 2000.0)
    );
    // A deterministic cell stamps its own clock, which a replay repeats. The clock never reads
    // earlier than `started_at`, which is past the runtime clock.
    let cell = owner.js.spawn_with(
        "require('fs').writeFileSync('e', 'x')",
        zembed::SpawnOptions {
            deterministic: Some(zembed::Deterministic {
                seed: 1,
                started_at: 1_800_000_000_000.0,
            }),
            ..Default::default()
        },
    )?;
    drop(cell);
    assert_eq!(owner.fs.stat(b"e").block()?.mtime_ms, 1_800_000_000_000.0);
    Ok(())
}

#[cfg(feature = "node")]
#[test]
fn guest_metadata_actions_and_node_refusals() -> Result<(), Box<dyn std::error::Error>> {
    let owner = Runtime::new()?;
    // The guest's utimes reads seconds, and 0o100755 and 0o120777 are 33261 and 41471.
    let run = wait(owner.js.exec(
        r"
        await tools.fs.writeFile('meta', 'hi')
        await tools.fs.chmod('meta', 0o755)
        await tools.fs.chown('meta', 5, 6)
        await tools.fs.utimes('meta', 1, 2)
        await tools.fs.symlink('meta', 'meta-link')
        await tools.fs.link('meta', 'meta-hard')
        const s = await tools.fs.stat('meta-link')
        const l = await tools.fs.lstat('meta-link')
        const fs = require('node:fs')
        const refused = (f) => { try { f(); return 'ok' } catch { return 'refused' } }
        text([s.mode, s.nlink, s.uid, s.gid, s.atimeMs, s.mtimeMs, l.mode, l.type,
            await tools.fs.readlink('meta-link'),
            fs.readdirSync('.', { withFileTypes: true }).map((d) => d.isSymbolicLink()),
            refused(() => fs.utimesSync('missing', 1, 2)),
            refused(() => fs.symlinkSync('meta', 'meta-link')),
            refused(() => fs.chmodSync('missing', 0o600)),
            refused(() => fs.chownSync('missing', 1, 1)),
            refused(() => fs.linkSync('missing', 'hard')),
            refused(() => fs.renameSync('missing', 'moved')),
            refused(() => fs.appendFileSync('.', 'x')),
            refused(() => fs.writeFileSync('meta-link/x', 'x'))])
    ",
    ))?;
    let expected = json!([
        33261,
        2,
        5,
        6,
        1000,
        2000,
        41471,
        "symlink",
        "meta",
        [false, false, true],
        "refused",
        "refused",
        "refused",
        "refused",
        "refused",
        "refused",
        "refused",
        "refused"
    ]);
    assert_eq!(run.output, [Output::Text(expected.to_string())]);
    Ok(())
}
