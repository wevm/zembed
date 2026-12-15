//! Send guest `fetch` requests through one host transport. Each hop, including every
//! redirect, passes the grant check before the transport sees it, as in the TypeScript and
//! Zig hosts.
use crate::{ActionError, Value, json, sandbox::HostError};
use std::{future::Future, pin::Pin, sync::Arc};

/// One HTTPS GET. The transport sends it as is and never follows a redirect.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Request {
    /// An absolute `https` URL on a granted host.
    pub url: String,
}

/// The transport's answer to one hop.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Response {
    /// HTTP status code.
    pub status: u16,
    /// The `Location` header. The sandbox follows it only after a 301, 302, 303, 307 or 308.
    pub location: Option<String>,
    /// Response bytes. A body over 1 MiB rejects the request with `Limit`.
    pub body: Vec<u8>,
}

/// A transport's pending answer. Dropping it cancels the request.
pub type Sending = Pin<Box<dyn Future<Output = Result<Response, ActionError>> + Send>>;
pub(crate) type Transport = Arc<dyn Fn(Request) -> Sending + Send + Sync>;

const MAX_BODY: usize = 1 << 20;
const MAX_HOPS: u8 = 6;

// WHATWG drops the default port, so `:443` and an empty port name the same origin.
fn authority(url: &str) -> Option<(&str, &str)> {
    let scheme = url.get(..8)?;
    if !scheme.eq_ignore_ascii_case("https://") {
        return None;
    }
    let rest = url.get(8..)?;
    let end = rest.find(['/', '\\', '?', '#']).unwrap_or(rest.len());
    let (authority, tail) = rest.split_at(end);
    if authority.contains('@') {
        return None;
    }
    let host = match authority.split_once(':') {
        Some((host, "" | "443")) => host,
        Some(_) => return None,
        None => authority,
    };
    Some((host, tail))
}

fn granted(url: &str, allow: &[String]) -> bool {
    authority(url).is_some_and(|(host, _)| {
        allow
            .iter()
            .any(|name| name.eq_ignore_ascii_case(host) && !host.is_empty())
    })
}

// Only the authority decides the grant, so a path stays unnormalized.
fn resolve(base: &str, location: &str) -> String {
    let has_scheme = location.split_once(':').is_some_and(|(scheme, _)| {
        scheme.starts_with(|c: char| c.is_ascii_alphabetic())
            && scheme
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'+' | b'-' | b'.'))
    });
    if has_scheme {
        return location.to_owned();
    }
    if location.starts_with("//") || location.starts_with("\\\\") {
        return format!("https:{location}");
    }
    let Some((host, tail)) = authority(base) else {
        return location.to_owned();
    };
    let origin = base.get(..base.len() - tail.len()).unwrap_or_default();
    debug_assert!(origin.len() >= 8 + host.len());
    let path = tail.split(['?', '#']).next().unwrap_or_default();
    match location.chars().next() {
        Some('/' | '\\') => format!("{origin}{location}"),
        Some('?') => format!("{origin}{path}{location}"),
        Some('#') | None => format!("{origin}{path}"),
        Some(_) => {
            let dir = path
                .rfind('/')
                .and_then(|end| path.get(..=end))
                .unwrap_or("/");
            format!("{origin}{dir}{location}")
        }
    }
}

/// A named run on a stored sandbox, which saves each hop of this fetch call.
pub(crate) struct Receipts {
    pub(crate) store: crate::native::Store,
    pub(crate) machine: String,
    pub(crate) run: String,
    pub(crate) sequence: u32,
}

fn refuse(reason: &str) -> HostError {
    HostError::Action(ActionError(reason.into()))
}

// A claimed hop goes out once. Its reply is saved before the guest sees it.
async fn hop(
    transport: &Transport,
    url: &str,
    index: u8,
    record: Option<&Receipts>,
) -> Result<Response, HostError> {
    use crate::native::{Claim, Effect, Outcome};
    let effect = record.map(|r| Effect {
        machine: &r.machine,
        run: &r.run,
        sequence: r.sequence,
        hop: index,
        url,
    });
    if let (Some(record), Some(effect)) = (record, &effect) {
        match record.store.claim(effect) {
            Claim::Fresh => {}
            Claim::Saved(saved) => {
                return Ok(Response {
                    status: saved.status,
                    location: saved.location,
                    body: saved.body,
                });
            }
            Claim::Conflict => return Err(refuse("Conflict")),
            Claim::Limit => return Err(refuse("Limit")),
            Claim::Uncertain => return Err(refuse("Uncertain")),
        }
    }
    let response = transport(Request {
        url: url.to_owned(),
    })
    .await
    .map_err(HostError::Action)?;
    let moved = matches!(response.status, 301 | 302 | 303 | 307 | 308)
        && response.location.as_ref().is_some_and(|l| !l.is_empty());
    if !moved && response.body.len() > MAX_BODY {
        return Err(refuse("Limit"));
    }
    let outcome = Outcome {
        status: response.status,
        location: if moved { response.location } else { None },
        body: if moved { Vec::new() } else { response.body },
    };
    if let (Some(record), Some(effect)) = (record, &effect)
        && !record.store.finish(effect, &outcome)
    {
        return Err(refuse("Uncertain"));
    }
    Ok(Response {
        status: outcome.status,
        location: outcome.location,
        body: outcome.body,
    })
}

/// Follow at most five redirects. A refused hop never reaches the transport.
pub(crate) async fn fetch(
    transport: Transport,
    allow: Vec<String>,
    input: Value,
    record: Option<Receipts>,
) -> Result<Value, HostError> {
    let mut url = input
        .get("url")
        .and_then(Value::as_str)
        .ok_or(HostError::Denied)?
        .to_owned();
    for index in 0..MAX_HOPS {
        if !granted(&url, &allow) {
            return Err(HostError::Denied);
        }
        let response = hop(&transport, &url, index, record.as_ref()).await?;
        if let Some(location) = response.location {
            url = resolve(&url, &location);
            continue;
        }
        let body = String::from_utf8_lossy(&response.body);
        return Ok(json!({ "body": body, "status": response.status }));
    }
    Err(HostError::Denied)
}
