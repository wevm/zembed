//! Edit one observed file without starting an interpreter, then read its metadata.
use std::{
    future::Future,
    pin::pin,
    sync::Arc,
    task::{Context, Poll, Wake},
    thread::{self, Thread},
};
use zembed::sandbox::files::live::{self, Op, Reply, Request, Worker};
use zembed::{Sandbox, sandbox};

fn main() -> Result<(), sandbox::HostError> {
    block_on(run())
}

async fn run() -> Result<(), sandbox::HostError> {
    let sandbox = Sandbox::create_lite(
        sandbox::Create::default()
            .tools(vec![sandbox::fs()])
            .files(vec![("/work/price.txt".into(), b"19".to_vec())]),
    )?;
    let price = sandbox.fs.read_text("price.txt", None).await?;
    let result = sandbox.fs.edit(&price.file, "19", "21", false).await?;
    assert!(matches!(result, sandbox::files::Commit::Committed { .. }));
    assert_eq!(sandbox.fs.read_file(b"price.txt", None).await?, b"21");
    sandbox.fs.mkdir(b"archive", false).await?;
    sandbox
        .fs
        .copy_file(b"price.txt", b"archive/price.txt", true)
        .await?;
    assert_eq!(sandbox.fs.readdir(b"archive").await?, [b"price.txt"]);
    assert_eq!(sandbox.fs.stat(b"archive/price.txt").await?.size, 2);
    sandbox.fs.rm(b"archive", true, false).await?;
    // The volume keeps modes, times and links, as `ls -l` and `test -x` read them.
    sandbox.fs.chmod(b"price.txt", 0o600).await?;
    sandbox.fs.utimes(b"price.txt", 0.0, 1000.0).await?;
    sandbox.fs.symlink(b"price.txt", b"latest").await?;
    sandbox.fs.link(b"price.txt", b"copy.txt").await?;
    let stat = sandbox.fs.stat(b"latest").await?;
    assert_eq!(
        (stat.mode, stat.mtime_ms, stat.nlink),
        (0o100_600, 1000.0, 2)
    );
    let link = sandbox.fs.lstat(b"latest").await?;
    assert_eq!(link.kind, sandbox::files::FileType::Symlink);
    github().await?;
    notes_log().await
}

// A GitHub mount pins its tree and preloads at an async create. A harness routes its requests,
// as this fetch does with a one-file repository whose blob SHA is from `git hash-object`.
async fn github() -> Result<(), sandbox::HostError> {
    use sandbox::files::backend::{Answer, Reply, Repository};
    let commit = "0123456789abcdef0123456789abcdef01234567";
    let repo = zembed::backends::github(
        Repository {
            owner: "wevm".into(),
            repo: "demo".into(),
            reference: commit.into(),
            preload: vec!["*.md".into()],
            ..Default::default()
        },
        |url, _| {
            let body: &[u8] = if url.ends_with("?recursive=1") {
                br#"{"truncated":false,"tree":[{"path":"README.md","type":"blob",
                    "sha":"45b983be36b73c0788dc9cbcb76cbb80fc7bb057","size":3}]}"#
            } else if url.ends_with("/README.md") {
                b"hi\n"
            } else {
                return Answer::Now(Ok(Reply::Response(404, Vec::new())));
            };
            Answer::Now(Ok(Reply::Response(200, body.to_vec())))
        },
    );
    let repo: Arc<dyn sandbox::files::backend::Backend> = Arc::new(repo);
    let mount = || -> sandbox::Tool {
        sandbox::FsOptions {
            mounts: vec![("/repo".into(), repo.clone())],
            ..Default::default()
        }
        .into()
    };
    let sandbox =
        Sandbox::create_lite_async(sandbox::Create::default().tools(vec![mount()])).await?;
    assert_eq!(sandbox.fs.read_file_utf8(b"/repo/README.md").await?, "hi\n");
    sandbox
        .fs
        .write_file(b"/repo/README.md", b"edited", sandbox::files::Mode::Upsert)
        .await?;
    let base = sandbox.fs.changes("/repo").await?;
    assert_eq!(base.version.as_deref(), Some(commit));
    // A Hand starts from the Brain's edits, and its reply lands against that base, all or none.
    let hand = Sandbox::create_lite_async(sandbox::Create::default().tools(vec![mount()])).await?;
    hand.fs
        .apply("/repo", &base, &hand.fs.changes("/repo").await?)
        .await?;
    hand.fs
        .write_file(b"/repo/NOTES.md", b"tested", sandbox::files::Mode::Upsert)
        .await?;
    let reply = hand.fs.changes("/repo").await?;
    let applied = sandbox.fs.apply("/repo", &reply, &base).await?;
    assert_eq!(
        applied,
        sandbox::files::Applied::Committed {
            paths: vec!["/NOTES.md".into()],
            version: Some(commit.into()),
        }
    );
    Ok(())
}

/// A notes journal that saves each effect's reply under its ID.
#[derive(Default)]
struct Notes(std::sync::Mutex<(Reply, Vec<(String, Reply)>)>);

impl Worker for Notes {
    fn execute(&self, _: u32, request: &Request) -> live::Answer<Reply> {
        let mut state = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let (log, saved) = &mut *state;
        if let Some((_, reply)) = saved.iter().find(|(id, _)| *id == request.id) {
            return live::Answer::Now(Ok(reply.clone()));
        }
        log.bytes.extend_from_slice(&request.bytes);
        log.revision += 1;
        saved.push((request.id.clone(), log.clone()));
        live::Answer::Now(Ok(log.clone()))
    }
}

// A live mount leaves a file to one outside worker. A claim fences older sessions, and a retry
// with the same ID returns the saved reply instead of appending twice.
async fn notes_log() -> Result<(), sandbox::HostError> {
    let worker = Notes::default();
    *worker
        .0
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner) = (
        Reply {
            bytes: b"started\n".to_vec(),
            revision: 1,
        },
        Vec::new(),
    );
    let sandbox = Sandbox::create_lite(sandbox::Create::default().tools(vec![
        sandbox::FsOptions {
            mounts: vec![(
                "/notes".into(),
                Arc::new(zembed::backends::live(1024, worker)),
            )],
            ..Default::default()
        }
        .into(),
    ]))?;
    let session = sandbox.fs.claim("/notes").await?;
    let note = Request {
        id: "note-1".into(),
        path: "/notes/log".into(),
        op: Op::Append,
        bytes: b"done\n".to_vec(),
        expected_revision: None,
    };
    session.execute(&note).await?;
    assert_eq!(session.execute(&note).await?.revision, 2);
    Ok(())
}

// Applications await file calls on their own executor. This one parks the thread between wakes.
fn block_on<F: Future>(future: F) -> F::Output {
    struct Unpark(Thread);
    impl Wake for Unpark {
        fn wake(self: Arc<Self>) {
            self.0.unpark();
        }
    }
    let waker = Arc::new(Unpark(thread::current())).into();
    let mut cx = Context::from_waker(&waker);
    let mut future = pin!(future);
    loop {
        if let Poll::Ready(output) = future.as_mut().poll(&mut cx) {
            return output;
        }
        thread::park();
    }
}
