//! Check that guest `fetch` reaches the transport only for granted hops.
#[path = "support.test.rs"]
mod support;

use std::sync::{Arc, Mutex, PoisonError};
use support::wait;
use zembed::{
    Output, RunError, Sandbox,
    net::{Request, Response},
    sandbox::{self, HostError, JavaScriptOptions, Library, Scope, files::Permissions},
};

fn net(hosts: &[&str]) -> Permissions {
    Permissions {
        net: Some(hosts.iter().map(|&host| host.into()).collect()),
        ..Permissions::default()
    }
}

// A real transport over a fixed site map. Redirect targets are hand-picked per path.
fn site(request: &Request) -> Response {
    let path = request.url.trim_start_matches("https://api.example.org");
    let moved = |status, location: &str| Response {
        status,
        location: Some(location.into()),
        body: Vec::new(),
    };
    match path {
        "/away" => moved(302, "https://evil.example.org/steal"),
        "/big" => Response {
            status: 200,
            location: None,
            body: vec![b'x'; (1 << 20) + 1],
        },
        "/hop" => moved(307, "/price"),
        "/redirect" => moved(302, "https://api.example.org/price"),
        "/loop" => moved(301, "/loop"),
        _ => Response {
            status: 200,
            location: None,
            body: b"21".to_vec(),
        },
    }
}

#[test]
fn every_hop_passes_the_grant_before_the_transport() -> Result<(), Box<dyn std::error::Error>> {
    let sent = Arc::new(Mutex::new(Vec::new()));
    let log = Arc::clone(&sent);
    let sandbox = Sandbox::create(sandbox::Create {
        permissions: Some(net(&["api.example.org"])),
        tools: vec![
            JavaScriptOptions {
                lib: vec![Library::Web],
                ..JavaScriptOptions::default()
            }
            .into(),
            sandbox::network(move |request: Request| {
                let response = site(&request);
                log.lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .push(request.url);
                std::future::ready(Ok(response))
            }),
        ],
        ..Default::default()
    })?;
    assert_eq!(sandbox.capabilities().tools, ["net"]);
    let get = |view: &sandbox::View, path: &str| {
        let source = format!(
            "text(await fetch('https://api.example.org{path}').then(
            async (r) => r.status + ':' + (await r.text()).length, (e) => e.cause.message))"
        );
        wait(view.js.exec(&source)).map(|result| result.output)
    };
    let text = |value: &str| vec![Output::Text(value.into())];
    // A relative redirect on the granted host is followed. A redirect off it never leaves.
    assert_eq!(get(&sandbox, "/hop")?, text("200:2"));
    assert_eq!(get(&sandbox, "/away")?, text("Denied"));
    assert_eq!(get(&sandbox, "/big")?, text("Limit"));
    assert_eq!(get(&sandbox, "/loop")?, text("Denied"));
    let at = |path: &str| format!("https://api.example.org{path}");
    let mut expected = vec![at("/hop"), at("/price"), at("/away"), at("/big")];
    expected.extend(std::iter::repeat_n(at("/loop"), 6));
    let take = || std::mem::take(&mut *sent.lock().unwrap_or_else(PoisonError::into_inner));
    assert_eq!(take(), expected);
    // The guest fetch checks its own URL, so call the action directly as a guest can.
    let direct = wait(sandbox.js.exec(
        "for (const input of [null, { url: 1 }, { url: 'http://api.example.org/price' },
            { url: 'https://api.example.org:8443/price' },
            { url: 'https://user:secret@api.example.org/price' },
            { url: 'https://sub.api.example.org/price' }])
          text(await tools.net.fetch(input).then(() => 'fetched', (error) => error.message))",
    ))?;
    assert_eq!(direct.output, vec![Output::Text("Denied".into()); 6]);
    // A narrower view loses the host or the whole tool. Neither reaches the transport.
    let offline = sandbox.scope(Scope {
        permissions: Some(net(&[])),
        ..Scope::default()
    })?;
    assert_eq!(get(&offline, "/price")?, text("Denied"));
    let plain = sandbox.scope(Scope {
        tools: Some(vec!["js".into()]),
        ..Scope::default()
    })?;
    assert_eq!(plain.capabilities().tools, Vec::<String>::new());
    let refused = wait(
        plain
            .js
            .exec("await fetch('https://api.example.org/price')"),
    );
    assert!(matches!(refused, Err(RunError::Denied { tool, .. }) if tool == "net.fetch"));
    assert_eq!(take(), Vec::<String>::new());
    Ok(())
}

#[test]
fn a_host_grant_requires_a_transport() {
    let created = Sandbox::create(sandbox::Create {
        permissions: Some(net(&["api.example.org"])),
        ..Default::default()
    });
    assert!(matches!(created, Err(HostError::Unsupported)));
}

#[test]
fn a_named_run_saves_each_hop_and_never_resends_a_lost_reply()
-> Result<(), Box<dyn std::error::Error>> {
    let store = sandbox::Store::memory()?;
    let sent = Arc::new(Mutex::new(Vec::new()));
    let options = || {
        let log = Arc::clone(&sent);
        sandbox::Create {
            store: Some(store.clone()),
            permissions: Some(net(&["api.example.org"])),
            tools: vec![sandbox::network(move |request: Request| {
                let lost = request.url.ends_with("/lost");
                let response = site(&request);
                log.lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .push(request.url);
                // The request left, then the connection dropped: the reply is lost.
                std::future::ready(if lost {
                    Err("Tool failed".into())
                } else {
                    Ok(response)
                })
            })],
            ..Default::default()
        }
    };
    let source = "const out = []
        for (const path of ['/redirect', '/lost'])
          out.push(await tools.net.fetch({ url: 'https://api.example.org' + path })
            .then((r) => r.body, (e) => e.message))
        text(out.join(','))";
    let run = |sandbox: &Sandbox, id: Option<&str>| {
        let options = id.map_or_else(sandbox::Exec::default, |id| sandbox::Exec::default().id(id));
        wait(sandbox.js.exec_with(source, options)).map(|result| result.output)
    };
    let text = |value: &str| vec![Output::Text(value.into())];
    let count = || sent.lock().unwrap_or_else(PoisonError::into_inner).len();
    let first = Sandbox::create(options())?;
    assert_eq!(run(&first, Some("job-1"))?, text("21,Tool failed"));
    assert_eq!(count(), 3);
    // A rerun replays both saved hops and refuses the one whose reply was lost.
    assert_eq!(run(&first, Some("job-1"))?, text("21,Uncertain"));
    assert_eq!(count(), 3);
    drop(first);
    // The receipts live in the store, so a new owner after takeover reads the same ones.
    let second = Sandbox::restore(options())?;
    assert_eq!(run(&second, Some("job-1"))?, text("21,Uncertain"));
    assert_eq!(count(), 3);
    // Another name sends again. An unnamed run journals nothing.
    assert_eq!(run(&second, Some("job-2"))?, text("21,Tool failed"));
    assert_eq!(run(&second, None)?, text("21,Tool failed"));
    assert_eq!(count(), 9);
    // The same call position with another URL is a conflict, never a saved reply.
    let other = wait(second.js.exec_with(
        "text(await tools.net.fetch({ url: 'https://api.example.org/price' }).catch((e) => e.message))",
        sandbox::Exec::default().id("job-1"),
    ))?;
    assert_eq!(other.output, text("Conflict"));
    assert_eq!(count(), 9);
    let refused = wait(
        second
            .js
            .exec_with("text(1)", sandbox::Exec::default().id("a\nb")),
    );
    assert!(matches!(
        refused,
        Err(RunError::Host(HostError::Unsupported))
    ));
    Ok(())
}

#[test]
fn a_takeover_fences_the_old_owner_and_evidence_settles_a_lost_reply()
-> Result<(), Box<dyn std::error::Error>> {
    let store = sandbox::Store::memory()?;
    let sent = Arc::new(Mutex::new(0));
    let options = || {
        let log = Arc::clone(&sent);
        sandbox::Create {
            store: Some(store.clone()),
            permissions: Some(net(&["api.example.org"])),
            tools: vec![sandbox::network(move |_: Request| {
                *log.lock().unwrap_or_else(PoisonError::into_inner) += 1;
                std::future::ready(Err("Tool failed".into()))
            })],
            ..Default::default()
        }
    };
    let run = |sandbox: &Sandbox, id: &str| {
        let source = "text(await tools.net.fetch({ url: 'https://api.example.org/lost' })
            .then((r) => r.body, (e) => e.message))";
        wait(
            sandbox
                .js
                .exec_with(source, sandbox::Exec::default().id(id)),
        )
        .map(|r| r.output)
    };
    let text = |value: &str| vec![Output::Text(value.into())];
    let first = Sandbox::create(options())?;
    assert_eq!(run(&first, "job-1")?, text("Tool failed"));
    assert_eq!(first.net().uncertain()?, Vec::new());
    let second = Sandbox::restore(options())?;
    // The takeover fences the first owner's receipts together with its files.
    assert_eq!(run(&first, "job-2")?, text("OwnershipLost"));
    let lost = second.net().uncertain()?;
    let [hop] = lost.as_slice() else {
        return Err(format!("expected one uncertain hop, found {lost:?}").into());
    };
    assert_eq!(
        *hop,
        sandbox::Uncertain {
            id: hop.id.clone(),
            run: Some("job-1".into()),
            sequence: Some(0),
            hop: Some(0),
            url: Some("https://api.example.org/lost".into()),
            generation: 1,
        }
    );
    let zero = "0".repeat(64);
    assert_eq!(
        second.net().reconcile(&zero, None),
        Err(HostError::NotFound)
    );
    let reply = sandbox::Reply {
        status: 200,
        body: b"34".to_vec(),
        location: None,
    };
    second.net().reconcile(&hop.id, Some(&reply))?;
    assert_eq!(
        second.net().reconcile(&hop.id, None),
        Err(HostError::AlreadyExists)
    );
    assert_eq!(run(&second, "job-1")?, text("34"));
    assert_eq!(*sent.lock().unwrap_or_else(PoisonError::into_inner), 1);
    Ok(())
}
