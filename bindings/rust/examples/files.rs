//! Edit one observed file without starting an interpreter, then read its metadata.
use std::{
    future::Future,
    pin::pin,
    sync::Arc,
    task::{Context, Poll, Wake},
    thread::{self, Thread},
};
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
    github().await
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
    let sandbox = Sandbox::create_lite_async(sandbox::Create::default().tools(vec![
        sandbox::FsOptions {
            mounts: vec![("/repo".into(), Arc::new(repo))],
            ..Default::default()
        }
        .into(),
    ]))
    .await?;
    assert_eq!(sandbox.fs.read_file_utf8(b"/repo/README.md").await?, "hi\n");
    sandbox
        .fs
        .write_file(b"/repo/README.md", b"edited", sandbox::files::Mode::Upsert)
        .await?;
    let changes = sandbox.fs.changes("/repo").await?;
    assert_eq!(changes.version.as_deref(), Some(commit));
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
