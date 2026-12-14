//! Scoped HTTPS. Zig admits each hop. The host owns transport and journal durability.
use super::{Create, Grants, HostError, Registration, Shared};
use crate::{ToolError, ToolFuture, Value, native};
use serde::{Deserialize, Serialize};
use std::{
    fmt::{self, Write},
    future::{Future, poll_fn},
    pin::{Pin, pin},
    sync::{Arc, atomic::Ordering},
    task::Poll,
    time::Duration,
};

#[cfg(feature = "sqlite")]
mod sqlite;
#[cfg(feature = "sqlite")]
pub use sqlite::SqliteJournal;

/// Monotonic job deadline on native targets.
#[cfg(not(all(target_arch = "wasm32", target_os = "unknown")))]
pub type Deadline = std::time::Instant;

/// Time since the installed `WasmHost` monotonic origin on bare Wasm.
#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
pub type Deadline = Duration;

pub(super) fn valid_id(id: &str) -> bool {
    (1..=240).contains(&id.len())
        && id
            .bytes()
            .all(|b| matches!(b, b' '..=b'~') && !matches!(b, b'"' | b'\\'))
}

pub(super) fn after(duration: Duration) -> Result<Deadline, Error> {
    #[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
    let start = native::monotonic().ok_or(Error::Unsupported)?;
    #[cfg(not(all(target_arch = "wasm32", target_os = "unknown")))]
    let start = Deadline::now();
    start.checked_add(duration).ok_or(Error::Limit)
}

fn expired(deadline: Deadline) -> bool {
    #[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
    return native::monotonic().is_none_or(|time| time >= deadline);
    #[cfg(not(all(target_arch = "wasm32", target_os = "unknown")))]
    {
        Deadline::now() >= deadline
    }
}

/// Transport verbs. Only GET reaches fresh JavaScript runs.
#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "UPPERCASE")]
pub enum Method {
    /// Read a resource.
    Get,
    /// Read metadata.
    Head,
    /// Submit bytes.
    Post,
    /// Replace a resource.
    Put,
}

/// Network grants for this view.
#[derive(Clone, Default, Debug, PartialEq, Eq, Serialize)]
pub struct Capabilities {
    /// Exact hostnames.
    pub hosts: Vec<String>,
    /// Empty without both a grant and a transport.
    pub methods: Vec<Method>,
}

impl Capabilities {
    pub(super) fn install(options: &Create) -> Result<Self, HostError> {
        let hosts = options
            .permissions
            .as_ref()
            .map(|p| p.net.clone())
            .unwrap_or_default();
        check_hosts(&hosts)?;
        let mut methods = vec![];
        if let Some(host) = &options.net {
            if host.binding().is_empty() {
                return Err(HostError::Unsupported);
            }
            if !hosts.is_empty() {
                for method in host.methods() {
                    if !methods.contains(method) {
                        methods.push(*method);
                    }
                }
            }
        }
        Ok(Self { hosts, methods })
    }

    pub(super) fn narrow(&mut self, hosts: Vec<String>) -> Result<(), HostError> {
        check_hosts(&hosts)?;
        if hosts.iter().any(|name| !self.hosts.contains(name)) {
            return Err(HostError::Denied);
        }
        if hosts.is_empty() {
            self.methods.clear();
        }
        self.hosts = hosts;
        Ok(())
    }
}

// Reject invalid grants at installation, even without a transport. Zig checks each actual URL.
fn check_hosts(hosts: &[String]) -> Result<(), HostError> {
    if hosts.len() > 256 {
        return Err(HostError::Limit);
    }
    for (i, host) in hosts.iter().enumerate() {
        if host.len() > 253
            || hosts.iter().take(i).any(|name| name == host)
            || !host
                .rsplit('.')
                .next()
                .and_then(|label| label.as_bytes().first())
                .is_some_and(u8::is_ascii_lowercase)
            || host.split('.').any(|label| {
                label.is_empty()
                    || label.len() > 63
                    || label.starts_with('-')
                    || label.ends_with('-')
                    || label
                        .bytes()
                        .any(|c| !c.is_ascii_lowercase() && !c.is_ascii_digit() && c != b'-')
            })
        {
            return Err(HostError::Unsupported);
        }
    }
    Ok(())
}

/// HTTP input. Header order and duplicate names matter.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
pub struct Request {
    /// Absolute HTTPS URL.
    pub url: String,
    /// Explicit verb.
    pub method: Method,
    /// Ordered pairs without credentials.
    pub headers: Vec<(String, String)>,
    /// Binary payload.
    #[serde(with = "hex")]
    pub body: Vec<u8>,
    /// Ask the driver, never the transport, to follow redirects.
    pub follow: bool,
}

impl Request {
    /// Construct a GET without automatic redirects.
    pub fn get(url: impl Into<String>) -> Self {
        Self {
            url: url.into(),
            method: Method::Get,
            headers: vec![],
            body: vec![],
            follow: false,
        }
    }
}

/// An admitted hop. Never follow redirects or retry inside the transport.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Hop {
    /// Approved destination.
    pub url: String,
    /// Approved method.
    pub method: Method,
    /// Ordered request headers.
    pub headers: Vec<(String, String)>,
    /// Raw request bytes.
    #[serde(with = "hex")]
    pub body: Vec<u8>,
    /// Stop reading once the response exceeds this many body bytes.
    pub max_response_bytes: u32,
}

/// A single transport answer. Omit credentials and private host diagnostics.
/// Protocol, reason and up to 64 header pairs together occupy at most 16384 UTF-8 bytes.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Reply {
    /// Negotiated protocol.
    pub protocol: String,
    /// HTTP status, including non-success codes.
    pub status: u16,
    /// Reason phrase, or the empty string if absent.
    pub reason: String,
    /// Ordered header pairs.
    pub headers: Vec<(String, String)>,
    /// Raw response bytes.
    pub body: Vec<u8>,
}

/// Final result of a bounded exchange.
#[derive(Debug, PartialEq, Eq, Serialize)]
pub struct Response {
    /// Last hop's answer.
    #[serde(flatten)]
    pub reply: Reply,
    /// Final URL.
    pub url: String,
    /// Number of redirects followed.
    pub redirects: u32,
}

/// No HTTP response. Errors contain no transport details.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Error {
    /// No grant for this hop.
    Denied,
    /// Unsupported transport, method or command.
    Unsupported,
    /// Request or response exceeded its budget.
    Limit,
    /// Invalid or excessive redirect.
    Redirect,
    /// Malformed request.
    Invalid,
    /// Request or job deadline elapsed.
    Timeout,
    /// Caller cancelled or closed the owner.
    Cancelled,
    /// Host failed to deliver an HTTP answer.
    Transport,
    /// The journal cannot establish the outcome.
    Uncertain,
    /// The same caller and hop refer to a different plan or binding.
    Conflict,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{self:?}")
    }
}

impl std::error::Error for Error {}

/// The journal indexes by caller and hop and compares both binding and plan before replay.
#[derive(Clone, Eq)]
pub struct Effect {
    /// Unique exchange identity from the host.
    pub id: String,
    /// Zero-based hop index.
    pub hop: u32,
    /// Non-secret transport identity.
    pub binding: String,
    /// Exact bytes from the Zig planner.
    pub plan: Vec<u8>,
    /// Absolute fresh-hop ceiling of this view. Not part of the replay identity.
    pub ceiling: u32,
}

impl PartialEq for Effect {
    fn eq(&self, other: &Self) -> bool {
        self.id == other.id
            && self.hop == other.hop
            && self.binding == other.binding
            && self.plan == other.plan
    }
}

/// Only the first durable claim authorizes a dispatch.
pub enum Claim {
    /// This claim inserted the record.
    Fresh,
    /// Deliver a previously recorded outcome.
    Saved(Result<Reply, Error>),
    /// The record has no known outcome.
    Uncertain,
    /// This key has another binding or plan.
    Conflict,
}

/// Nonblocking host calls. Dropping the future must interrupt any outstanding transport.
pub type Fetch<'a> = Pin<Box<dyn Future<Output = Result<Reply, Error>> + Send + 'a>>;

/// A host provides both the transport and its atomic journal, never a socket to the guest.
pub trait Host: Send + Sync {
    /// Stable identity of the provider and its authority, never credentials.
    fn binding(&self) -> &str;
    /// Supported methods for manual, single-hop dispatch.
    fn methods(&self) -> &[Method];
    /// Atomically reserve a new key, or compare the prior binding and exact plan.
    fn claim(&self, key: &Effect) -> Claim;
    /// Send one request without retries, redirects or ambient credentials.
    fn fetch(&self, plan: Hop, deadline: Deadline) -> Fetch<'_>;
    /// Bare Wasm has no timer thread. Wake the latest waker by the absolute deadline on
    /// `WasmHost::monotonic_ms`. Return false to refuse pending work without a timer.
    #[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
    fn wake_at(&self, _deadline: Deadline, _waker: &std::task::Waker) -> bool {
        false
    }
    /// Persist the outcome before delivery. Return false if persistence failed.
    fn finish(&self, key: &Effect, outcome: &Result<Reply, Error>) -> bool;
}

/// Per-exchange limits and cancellation.
pub struct Options<'a> {
    /// Stable identity of 1 to 256 bytes for journal recovery. Never take this from a guest.
    pub id: &'a str,
    /// Total outgoing body bytes. Defaults to 65536, at most 1 MiB.
    pub max_request_bytes: u32,
    /// Total incoming body bytes. Defaults to 65536, at most 1 MiB.
    pub max_response_bytes: u32,
    /// Defaults to five, at most ten.
    pub max_redirects: u32,
    /// Defaults to 10000 milliseconds, at most 60000.
    pub timeout_ms: u32,
    /// Earlier job deadline, if any.
    pub deadline: Option<Deadline>,
    /// Resolving this signal drops a pending fetch and leaves its claim uncertain.
    pub cancel: Option<Pin<Box<dyn Future<Output = ()> + Send + 'a>>>,
}

impl<'a> Options<'a> {
    /// Use the default limits with this caller identity.
    pub fn new(id: &'a str) -> Self {
        Self {
            id,
            max_request_bytes: 65536,
            max_response_bytes: 65536,
            max_redirects: 5,
            timeout_ms: 10000,
            deadline: None,
            cancel: None,
        }
    }
}

#[derive(Serialize)]
#[serde(untagged)]
enum Input<'a> {
    Http {
        request: Request,
    },
    Command {
        argv: &'a [String],
        #[serde(with = "hex")]
        stdin: &'a [u8],
    },
}

#[derive(Serialize)]
struct Previous {
    status: u16,
    location: String,
    bytes: u32,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Exchange<'a> {
    #[serde(flatten)]
    caps: &'a Capabilities,
    #[serde(flatten)]
    input: Input<'a>,
    max_request_bytes: u32,
    max_response_bytes: u32,
    max_redirects: u32,
    previous: Vec<Previous>,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Decision {
    Refuse {
        error: Error,
    },
    Allow {
        follow: bool,
        #[serde(flatten)]
        plan: Hop,
    },
}

/// Network view. The owner freezes the host and a scope may only remove grants.
#[derive(Clone)]
pub struct Net {
    shared: Arc<Shared>,
    caps: Arc<super::Capabilities>,
    io_bytes: u32,
    network_requests: u32,
}

impl Net {
    pub(super) fn new(shared: &Arc<Shared>, grants: &Grants) -> Self {
        Self {
            shared: Arc::clone(shared),
            caps: Arc::clone(&grants.capabilities),
            io_bytes: grants.jobs.io,
            network_requests: grants.network_requests,
        }
    }

    // Each failed comparison observes a larger count. The counter orders admissions only.
    fn charge(&self) -> bool {
        let count = &self.shared.network_requests;
        let mut used = count.load(Ordering::Relaxed);
        while used < self.network_requests {
            match count.compare_exchange(used, used + 1, Ordering::Relaxed, Ordering::Relaxed) {
                Ok(_) => return true,
                Err(current) => used = current,
            }
        }
        false
    }

    /// Send an explicit request through the scoped host.
    ///
    /// # Errors
    /// Returns policy, journal, deadline and transport errors separately from HTTP status.
    pub async fn request(&self, request: Request, options: Options<'_>) -> Result<Response, Error> {
        if request.body.len() > options.max_request_bytes.min(self.io_bytes) as usize
            || request.url.len() > 8192
            || request.headers.len() > 64
            || request
                .headers
                .iter()
                .any(|(k, v)| k.len() + v.len() > 16384)
        {
            return Err(Error::Limit);
        }
        self.run(Input::Http { request }, options).await
    }

    /// Plan a utility invocation without invoking a shell or reading host files.
    ///
    /// # Errors
    /// Returns the same errors as [`Self::request`], including unsupported command forms.
    pub async fn command(
        &self,
        argv: &[String],
        stdin: &[u8],
        options: Options<'_>,
    ) -> Result<Response, Error> {
        if argv.len() > 128
            || stdin.len() > 1 << 20
            || argv.iter().map(String::len).sum::<usize>() > 1 << 20
        {
            return Err(Error::Limit);
        }
        self.run(Input::Command { argv, stdin }, options).await
    }

    pub(crate) fn guest(
        &self,
        id: String,
        input: &Value,
        deadline: Deadline,
    ) -> ToolFuture<'static> {
        let net = self.clone();
        let url = input
            .as_str()
            .filter(|s| s.len() <= 8192)
            .map(str::to_owned);
        Box::pin(async move {
            let url = url.ok_or_else(|| ToolError::from("invalid"))?;
            let answer = net
                .request(
                    Request {
                        follow: true,
                        ..Request::get(url)
                    },
                    Options {
                        deadline: Some(deadline),
                        ..Options::new(&id)
                    },
                )
                .await
                .map_err(|error| ToolError::from(error.to_string().to_lowercase()))?;
            serde_json::to_value(answer).map_err(|_| ToolError::from("invalid"))
        })
    }

    async fn run(&self, input: Input<'_>, mut options: Options<'_>) -> Result<Response, Error> {
        if options.id.is_empty() || options.id.len() > 256 {
            return Err(Error::Invalid);
        }
        if self.caps.net.hosts.is_empty() {
            return Err(Error::Denied);
        }
        if self.network_requests == 0
            || self.io_bytes == 0
            || !(1..=60000).contains(&options.timeout_ms)
            || options.max_redirects > 10
            || options.max_request_bytes > 1 << 20
            || options.max_response_bytes > 1 << 20
        {
            return Err(Error::Limit);
        }
        let host = self.shared.net.as_deref().ok_or(Error::Unsupported)?;
        let mut registration = Registration::start(&self.shared).map_err(|_| Error::Cancelled)?;
        let until = after(Duration::from_millis(u64::from(options.timeout_ms)))?;
        let deadline = options.deadline.unwrap_or(until).min(until);
        let exchange = Exchange {
            caps: &self.caps.net,
            input,
            max_request_bytes: options.max_request_bytes.min(self.io_bytes),
            max_response_bytes: options.max_response_bytes.min(self.io_bytes),
            max_redirects: options.max_redirects,
            previous: vec![],
        };
        let mut work = pin!(exchange.drive(self, host, options.id, deadline));
        poll_fn(|cx| {
            if registration.closed(cx.waker())
                || options
                    .cancel
                    .as_mut()
                    .is_some_and(|c| c.as_mut().poll(cx).is_ready())
            {
                return Poll::Ready(Err(Error::Cancelled));
            }
            if expired(deadline) {
                return Poll::Ready(Err(Error::Timeout));
            }
            let result = work.as_mut().poll(cx);
            if expired(deadline) {
                return Poll::Ready(Err(Error::Timeout));
            }
            result
        })
        .await
    }
}

impl Exchange<'_> {
    async fn drive(
        mut self,
        net: &Net,
        host: &dyn Host,
        caller: &str,
        deadline: Deadline,
    ) -> Result<Response, Error> {
        for hop in 0..=self.max_redirects {
            let input = serde_json::to_vec(&self).map_err(|_| Error::Invalid)?;
            let bytes = native::plan(&input).ok_or(Error::Limit)?;
            let (plan, follow) = match serde_json::from_slice(&bytes).map_err(|_| Error::Invalid)? {
                Decision::Refuse { error } => return Err(error),
                Decision::Allow { plan, follow } => (plan, follow),
            };
            let url = plan.url.clone();
            let key = Effect {
                id: caller.into(),
                hop,
                binding: host.binding().into(),
                plan: bytes,
                ceiling: net.network_requests,
            };
            let reply = settle(net, host, &key, plan, deadline).await?;
            if follow && matches!(reply.status, 301 | 302 | 303 | 307 | 308) {
                if let Some((_, location)) = reply
                    .headers
                    .iter()
                    .find(|(k, _)| k.eq_ignore_ascii_case("location"))
                {
                    if location.len() > 8192 || hop >= self.max_redirects {
                        return Err(Error::Redirect);
                    }
                    self.previous.push(Previous {
                        status: reply.status,
                        location: location.clone(),
                        bytes: u32::try_from(reply.body.len()).map_err(|_| Error::Limit)?,
                    });
                    // Recheck owner close and the caller's signal before a new hop.
                    let mut yielded = false;
                    poll_fn(|cx| {
                        if yielded {
                            return Poll::Ready(());
                        }
                        yielded = true;
                        cx.waker().wake_by_ref();
                        Poll::Pending
                    })
                    .await;
                    continue;
                }
            }
            return Ok(Response {
                reply,
                url,
                redirects: hop,
            });
        }
        Err(Error::Redirect)
    }
}

async fn settle(
    net: &Net,
    host: &dyn Host,
    key: &Effect,
    plan: Hop,
    deadline: Deadline,
) -> Result<Reply, Error> {
    let check = || {
        net.shared.check().map_err(|_| Error::Cancelled)?;
        if expired(deadline) {
            return Err(Error::Timeout);
        }
        Ok(())
    };
    check()?;
    let claim = host.claim(key);
    check()?;
    let cap = plan.max_response_bytes;
    match claim {
        Claim::Uncertain => Err(Error::Uncertain),
        Claim::Conflict => Err(Error::Conflict),
        Claim::Saved(answer) => validate(answer?, cap),
        Claim::Fresh => {
            let outcome = if net.charge() {
                fetch(host, plan, deadline)
                    .await
                    .and_then(|reply| validate(reply, cap))
            } else {
                Err(Error::Limit)
            };
            check()?;
            if !host.finish(key, &outcome) {
                return Err(Error::Uncertain);
            }
            check()?;
            outcome
        }
    }
}

// A self-waking yield between hops needs no timer. Arm only for pending transport work.
async fn fetch(host: &dyn Host, plan: Hop, deadline: Deadline) -> Result<Reply, Error> {
    let mut work = host.fetch(plan, deadline);
    #[cfg(not(all(target_arch = "wasm32", target_os = "unknown")))]
    let mut alarm = None;
    poll_fn(|cx| {
        if let Poll::Ready(result) = work.as_mut().poll(cx) {
            return Poll::Ready(result);
        }
        #[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
        if !host.wake_at(deadline, cx.waker()) {
            return Poll::Ready(Err(Error::Unsupported));
        }
        #[cfg(not(all(target_arch = "wasm32", target_os = "unknown")))]
        {
            use std::sync::mpsc::TrySendError;
            if alarm.is_none() {
                alarm = Some(crate::run::alarm().map_err(|_| Error::Transport)?);
            }
            let tx = alarm.as_ref().ok_or(Error::Transport)?;
            match tx.try_send((deadline, cx.waker().clone())) {
                Err(TrySendError::Full(_)) => cx.waker().wake_by_ref(),
                Err(TrySendError::Disconnected(_)) => return Poll::Ready(Err(Error::Transport)),
                Ok(()) => (),
            }
        }
        Poll::Pending
    })
    .await
}

fn validate(reply: Reply, cap: u32) -> Result<Reply, Error> {
    if reply.body.len() > cap as usize || reply.headers.len() > 64 {
        return Err(Error::Limit);
    }
    let mut bytes = reply.protocol.len().saturating_add(reply.reason.len());
    for (name, value) in &reply.headers {
        bytes = bytes.saturating_add(name.len()).saturating_add(value.len());
    }
    if bytes > 16384 {
        return Err(Error::Limit);
    }
    if !(100..=599).contains(&reply.status) {
        return Err(Error::Transport);
    }
    Ok(reply)
}

mod hex {
    use super::Write;
    use serde::{Deserialize, Deserializer, Serializer, de::Error};

    pub(super) fn serialize<S: Serializer>(input: &[u8], s: S) -> Result<S::Ok, S::Error> {
        let mut text = String::with_capacity(input.len() * 2);
        for byte in input {
            write!(text, "{byte:02x}").map_err(serde::ser::Error::custom)?;
        }
        s.serialize_str(&text)
    }

    pub(super) fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<u8>, D::Error> {
        let text = String::deserialize(d)?;
        if text.len() % 2 != 0 {
            return Err(D::Error::custom("odd hex length"));
        }
        text.as_bytes()
            .chunks_exact(2)
            .map(|pair| {
                let digits = std::str::from_utf8(pair).map_err(D::Error::custom)?;
                u8::from_str_radix(digits, 16).map_err(D::Error::custom)
            })
            .collect()
    }
}
