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
