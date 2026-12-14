//! Compare the pinned git_remote judge with and without a journal on its in-memory wire.
use nanocode_shell::{Request, Response};
use std::{
    cell::RefCell,
    future::{Future, poll_fn},
    pin::pin,
    sync::{Arc, Mutex},
    task::{Context, Poll, Waker},
};
use zembed::{
    Os,
    os::{
        self,
        net::{
            Claim, Deadline, Effect, Error, Fetch, Hop, Host, Method, Options, Reply, SqliteJournal,
        },
    },
};

#[allow(dead_code)]
#[path = "../../../nano/bin/nanocode-sim/src/rng.rs"]
mod rng;

#[allow(dead_code)]
mod judge {
    include!(env!("GIT_REMOTE"));

    // Nanocode's cfo.sh assigns 200 seeds to each Git canary. Never print seeded auth data.
    pub fn canaries() {
        for mutation in &GitRemoteMutation::ALL[1..] {
            let caught = (0..200)
                .filter(|seed| run_seed(*seed, *mutation).wrong.is_some())
                .count();
            assert!(caught > 0, "{} survived", mutation.name());
            println!("{}: {caught}/200 caught", mutation.name());
        }
    }

    pub fn check(seed: u64) -> (u64, String) {
        let result = run_seed(seed, GitRemoteMutation::None);
        assert!(result.wrong.is_none(), "git_remote seed {seed} failed");
        (result.digest, format!("{:?}", result.stats))
    }
}

struct Driver {
    journal: SqliteJournal,
    request: Mutex<Option<Hop>>,
    reply: Mutex<Option<Reply>>,
}

impl Host for Driver {
    fn binding(&self) -> &str {
        "nano-sim"
    }
    fn methods(&self) -> &[Method] {
        &[Method::Get, Method::Post]
    }
    fn claim(&self, effect: &Effect) -> Claim {
        self.journal.claim(effect)
    }
    fn finish(&self, effect: &Effect, reply: &Result<Reply, Error>) -> bool {
        self.journal.finish(effect, reply)
    }
    fn fetch(&self, hop: Hop, _: Deadline) -> Fetch<'_> {
        assert!(self.request.lock().unwrap().replace(hop).is_none());
        Box::pin(poll_fn(|_| {
            self.reply
                .lock()
                .unwrap()
                .take()
                .map_or(Poll::Pending, |r| Poll::Ready(Ok(r)))
        }))
    }
}

// Nanocode's wire and its Rc server stay on the thread that polls the SDK.
thread_local! {
    static ACTIVE: RefCell<Option<(Os, Arc<Driver>, u32)>> = const { RefCell::new(None) };
}

fn exchange(request: &Request, send: impl FnOnce() -> Response) -> Response {
    ACTIVE.with_borrow_mut(|active| {
        let Some((os, driver, count)) = active else {
            return send();
        };
        // The simulator alone owns its synthetic auth challenge. Never journal its headers.
        let path = request
            .url
            .strip_prefix("http://sim.test/team/app.git/")
            .unwrap();
        let command = match path {
            "info/refs?service=git-upload-pack" => "ls-remote",
            "info/refs?service=git-receive-pack" => "ls-remote --receive-pack",
            "git-upload-pack" => "upload-pack",
            "git-receive-pack" => "receive-pack",
            _ => panic!("unknown Git service"),
        };
        let repo = "https://sim.test/team/app.git";
        let argv = format!("git {command} {repo}")
            .split_whitespace()
            .map(String::from)
            .collect::<Vec<_>>();
        let id = count.to_string();
        let call = || os.net.command(&argv, &request.body, Options::new(&id));
        let mut cx = Context::from_waker(Waker::noop());
        let mut work = pin!(call());
        assert!(work.as_mut().poll(&mut cx).is_pending());
        let hop = driver.request.lock().unwrap().take().unwrap();
        assert_eq!(hop.url, format!("{repo}/{path}"));
        let method = match request.method.as_str() {
            "GET" => Method::Get,
            "POST" => Method::Post,
            _ => panic!("unexpected method"),
        };
        assert_eq!(hop.method, method);
        assert!(hop.body.as_slice() == &request.body[..]);
        let answer = send();
        assert!(answer.body.len() <= hop.max_response_bytes as usize);
        let expected = Reply {
            body: answer.body.to_vec(),
            headers: answer.headers.clone(),
            protocol: answer.protocol.clone(),
            reason: answer.reason.clone(),
            status: answer.status,
        };
        *driver.reply.lock().unwrap() = Some(expected.clone());
        let Poll::Ready(Ok(saved)) = work.as_mut().poll(&mut cx) else {
            panic!("finish")
        };
        assert!(saved.reply == expected);
        // Reusing this ID must complete without polling the origin again.
        let Poll::Ready(Ok(replayed)) = pin!(call()).poll(&mut cx) else {
            panic!("replay")
        };
        assert!(replayed == saved);
        *count += 1;
        answer
    })
}

fn main() {
    let path = std::env::args().nth(1).unwrap();
    let mut total = 0;
    for seed in 0..200 {
        let direct = judge::check(seed);
        let driver = Arc::new(Driver {
            journal: SqliteJournal::create(&path, &seed.to_string(), 1024).unwrap(),
            request: Mutex::default(),
            reply: Mutex::default(),
        });
        let os = Os::create_lite(os::Create {
            net: Some(driver.clone()),
            permissions: Some(os::Permissions {
                net: vec!["sim.test".into()],
                ..Default::default()
            }),
            ..Default::default()
        })
        .unwrap();
        ACTIVE.set(Some((os, driver, 0)));
        assert_eq!(judge::check(seed), direct, "seed {seed}");
        let (_, _, count) = ACTIVE.take().unwrap();
        assert!(count > 0);
        total += count;
    }
    println!(
        "git_remote: 200 matching digests and stats, {total} SDK sends, {total} saved replays"
    );
    judge::canaries();
}
