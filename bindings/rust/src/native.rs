//! The only unsafe boundary: the runtime core's C ABI in `include/zembed.h`. Each call lends
//! its inputs for the call alone, and each core buffer moves into a `Vec` before it is freed.
#![expect(
    unsafe_code,
    reason = "The Rust SDK drives the runtime core through its C ABI."
)]
use crate::abi::{backend as reply, backend_op, bounds, cell_error, host_error, status};
use crate::runtime::{
    HostError, SyncHandler,
    files::backend::{Answer, Backend, Failure, Kind, Reply, Request, Stat},
    files::live,
};
use crate::{Clock, Error, Random, Value};
use std::{
    collections::BTreeMap,
    ffi::{CString, c_char, c_void},
    future::Future,
    pin::Pin,
    ptr::{self, NonNull},
    slice,
    sync::{
        Arc, Mutex, MutexGuard, PoisonError,
        atomic::{AtomicU64, Ordering},
    },
    task::{Context, Poll, Wake, Waker},
    time::UNIX_EPOCH,
};

#[repr(C)]
#[derive(Clone, Copy)]
struct Str {
    ptr: *const u8,
    len: usize,
}

impl Str {
    fn of(bytes: &[u8]) -> Self {
        Self {
            ptr: bytes.as_ptr(),
            len: bytes.len(),
        }
    }
}

#[repr(C)]
struct Buf {
    ptr: *mut u8,
    len: usize,
}

impl Buf {
    const fn empty() -> Self {
        Self {
            ptr: ptr::null_mut(),
            len: 0,
        }
    }

    // Copies the core's bytes into Rust memory and frees them.
    fn take(self) -> Vec<u8> {
        if self.ptr.is_null() {
            return Vec::new();
        }
        // SAFETY: The core allocated `len` bytes at `ptr` for this caller, and nothing else
        // reads or frees them until `zembed_free` below.
        let bytes = unsafe { slice::from_raw_parts(self.ptr, self.len) }.to_vec();
        // SAFETY: The buffer came from the core and is freed exactly once.
        unsafe { zembed_free(self) };
        bytes
    }
}

type Serve = extern "C" fn(*mut c_void, u32, *const u8, u32, *const u8, u32, *mut c_void) -> u32;

// Matches `zembed_host` field for field.
#[repr(C)]
struct RawHost {
    size: u32,
    context: *mut c_void,
    wall: Option<extern "C" fn(*mut c_void) -> f64>,
    monotonic: Option<extern "C" fn(*mut c_void) -> f64>,
    number: Option<extern "C" fn(*mut c_void) -> f64>,
    bytes: Option<extern "C" fn(*mut c_void, *mut u8, usize) -> bool>,
    sync_tool: Option<extern "C" fn(*mut c_void, Str, Str, *mut Str) -> i32>,
    backend: Option<Serve>,
    files: *const Str,
    files_len: u32,
}

// SAFETY: Every declaration matches include/zembed.h, which `zig build abi` checks against the
// exports. Handles are opaque pointers the core owns until their release call.
unsafe extern "C" {
    fn zembed_runtime_open(
        options: Str,
        host: *const RawHost,
        store: *mut c_void,
        out: *mut *mut c_void,
    ) -> i32;
    fn zembed_store_open(path: *const c_char, key: *const u8, out: *mut *mut c_void) -> i32;
    fn zembed_store_release(store: *mut c_void);
    fn zembed_sink_reserve(sink: *mut c_void, len: u32) -> *mut u8;
    fn zembed_runtime_capabilities(view: *mut c_void, out: *mut Buf) -> i32;
    fn zembed_runtime_scope(view: *mut c_void, options: Str, out: *mut *mut c_void) -> i32;
    fn zembed_runtime_revoke(view: *mut c_void);
    fn zembed_runtime_close(runtime: *mut c_void);
    fn zembed_runtime_release(view: *mut c_void);
    fn zembed_runtime_declarations(view: *mut c_void, out: *mut Buf) -> i32;
    fn zembed_runtime_fs(view: *mut c_void, action: Str, input: Str, out: *mut Buf) -> i32;
    fn zembed_runtime_net(runtime: *mut c_void, action: Str, input: Str, out: *mut Buf) -> i32;
    fn zembed_runtime_fs_read(
        view: *mut c_void,
        path: Str,
        offset: u64,
        length: u32,
        reserve: *const Reserve,
        out: *mut Str,
    ) -> i32;
    fn zembed_runtime_fs_write(
        view: *mut c_void,
        mode: u32,
        path: Str,
        data: Str,
        out: *mut Commit,
    ) -> i32;
    fn zembed_runtime_fs_stat(view: *mut c_void, path: Str, follow: u32, out: *mut FileStat)
    -> i32;
    fn zembed_runtime_fs_readdir(
        view: *mut c_void,
        path: Str,
        reserve: *const Reserve,
        out: *mut Str,
    ) -> i32;
    fn zembed_runtime_sh(view: *mut c_void, source: Str, out: *mut *mut c_void) -> i32;
    fn zembed_runtime_sh_inspect(
        view: *mut c_void,
        source: Str,
        options: Str,
        out: *mut Buf,
    ) -> i32;
    fn zembed_runtime_py(
        view: *mut c_void,
        source: Str,
        options: Str,
        out: *mut *mut c_void,
    ) -> i32;
    fn zembed_runtime_exec(
        view: *mut c_void,
        source: Str,
        options: Str,
        out: *mut *mut c_void,
    ) -> i32;
    fn zembed_runtime_invoke(
        view: *mut c_void,
        name: Str,
        input: Str,
        out: *mut *mut c_void,
    ) -> i32;
    fn zembed_runtime_spawn_reusing(
        runtime: *mut c_void,
        source: Str,
        options: Str,
        previous: *mut c_void,
        out: *mut *mut c_void,
    ) -> i32;
    fn zembed_runtime_restore(
        runtime: *mut c_void,
        snapshot: Str,
        options: Str,
        out: *mut *mut c_void,
    ) -> i32;
    fn zembed_runtime_restore_checkpoint(
        runtime: *mut c_void,
        language: Str,
        checkpoint: Str,
        replies: Str,
        out: *mut *mut c_void,
    ) -> i32;
    fn zembed_session_create(runtime: *mut c_void, options: Str, out: *mut *mut c_void) -> i32;
    fn zembed_session_restore(
        runtime: *mut c_void,
        snapshot: Str,
        options: Str,
        out: *mut *mut c_void,
    ) -> i32;
    fn zembed_session_exec(
        session: *mut c_void,
        source: Str,
        options: Str,
        out: *mut *mut c_void,
    ) -> i32;
    fn zembed_session_spawn(
        session: *mut c_void,
        source: Str,
        options: Str,
        out: *mut *mut c_void,
    ) -> i32;
    fn zembed_session_snapshot(session: *mut c_void, out: *mut Buf) -> i32;
    fn zembed_session_current(session: *mut c_void, out: *mut *mut c_void) -> i32;
    fn zembed_session_release(session: *mut c_void);
    fn zembed_job_step(job: *mut c_void, out: *mut Buf) -> i32;
    fn zembed_job_settle(job: *mut c_void, token: u64, reply: Str) -> i32;
    fn zembed_job_delta(job: *mut c_void, out: *mut Buf) -> i32;
    fn zembed_job_result(job: *mut c_void, out: *mut Buf) -> i32;
    fn zembed_job_cancel(job: *mut c_void) -> i32;
    fn zembed_job_resolve(job: *mut c_void, id: u32, value: Str, now: f64) -> i32;
    fn zembed_job_reject(job: *mut c_void, id: u32, message: Str, now: f64) -> i32;
    fn zembed_job_proceed(job: *mut c_void) -> i32;
    fn zembed_job_checkpoint(job: *mut c_void, out: *mut Buf) -> i32;
    fn zembed_job_snapshot(job: *mut c_void, out: *mut Buf) -> i32;
    fn zembed_job_answers(job: *mut c_void, out: *mut Buf) -> i32;
    fn zembed_job_release(job: *mut c_void);
    fn zembed_images_build(scripts: Str, out: *mut Buf) -> i32;
    fn zembed_images_check(image: Str) -> i32;
    fn zembed_runtime_refusal(view: *mut c_void, out: *mut Buf) -> i32;
    fn zembed_libraries(out: *mut Buf) -> i32;
    fn zembed_backend_answer(
        runtime: *mut c_void,
        op: u32,
        path: Str,
        arg: Str,
        code: u32,
        reply: Str,
    ) -> i32;
    fn zembed_runtime_id(view: *mut c_void, out: *mut Buf) -> i32;
    fn zembed_live_claim(view: *mut c_void, mount: Str, out: *mut *mut c_void) -> i32;
    fn zembed_live_execute(live: *mut c_void, requests: Str, out: *mut Buf) -> i32;
    fn zembed_live_release(live: *mut c_void);
    fn zembed_live_decide(flags: u32, record: u32) -> i32;
    fn zembed_free(buf: Buf);
}

fn check(code: i32) -> Result<(), HostError> {
    host_error(code).map_or(Ok(()), Err)
}

fn checked(code: i32) -> Result<(), Error> {
    if code == status::OK {
        Ok(())
    } else {
        Err(cell_error(code))
    }
}

// Runs a call that fills a buffer and returns the buffer's bytes with the status.
/// `zembed_reserve`: the core asks once for the exact length and copies the bytes in.
#[repr(C)]
struct Reserve {
    context: *mut c_void,
    allocate: extern "C" fn(*mut c_void, u32) -> *mut u8,
}

extern "C" fn reserve(context: *mut c_void, len: u32) -> *mut u8 {
    // SAFETY: `context` is the empty vector that `reserved` lends for one call, and the core
    // calls this at most once during it.
    let data = unsafe { &mut *context.cast::<Vec<u8>>() };
    let Ok(len) = usize::try_from(len) else {
        return ptr::null_mut();
    };
    if data.try_reserve_exact(len).is_err() {
        return ptr::null_mut();
    }
    data.as_mut_ptr()
}

// Runs a binary read or listing whose bytes the core copies into one fresh vector.
fn reserved(call: impl FnOnce(*const Reserve, *mut Str) -> i32) -> Result<Vec<u8>, HostError> {
    let mut data = Vec::new();
    let lent = Reserve {
        context: (&raw mut data).cast(),
        allocate: reserve,
    };
    let mut out = Str::of(&[]);
    check(call(&raw const lent, &raw mut out))?;
    if out.len == 0 {
        return Ok(Vec::new());
    }
    if out.ptr != data.as_ptr() || out.len > data.capacity() {
        return Err(HostError::Invalid);
    }
    // SAFETY: The core wrote `out.len` bytes at the start of the vector's allocation, which
    // the check above confirms it reserved.
    unsafe { data.set_len(out.len) };
    Ok(data)
}

const _: () = assert!(crate::abi::bounds::MAX_PATH == 4096);

/// `zembed_commit`: a binary write's outcome.
#[repr(C)]
pub(crate) struct Commit {
    status: u32,
    revision: u32,
    incarnation: [u8; 16],
    path_len: u32,
    path: [u8; 4096],
}

/// A committed binary write: its path and version, or `None` for a conflict.
pub(crate) type Wrote = Option<(Vec<u8>, [u8; 16], u32)>;

/// `zembed_stat`: a binary stat. `kind` is 0 for a file, 1 for a directory, 2 for a link.
#[repr(C)]
#[derive(Default)]
pub(crate) struct FileStat {
    pub(crate) atime_ms: f64,
    pub(crate) mtime_ms: f64,
    pub(crate) ctime_ms: f64,
    pub(crate) birthtime_ms: f64,
    pub(crate) size: u32,
    pub(crate) kind: u32,
    pub(crate) mode: u32,
    pub(crate) nlink: u32,
    pub(crate) uid: u32,
    pub(crate) gid: u32,
}

fn filled(call: impl FnOnce(*mut Buf) -> i32) -> (i32, Vec<u8>) {
    let mut out = Buf::empty();
    let code = call(&raw mut out);
    (code, out.take())
}

pub(crate) fn json(bytes: &[u8]) -> Value {
    serde_json::from_slice(bytes).unwrap_or(Value::Null)
}

/// The callbacks one runtime lends the core. The owner keeps it at a fixed address.
pub(crate) struct Host {
    pub(crate) clock: Option<Clock>,
    pub(crate) random: Option<Random>,
    /// Synchronous actions by qualified `tool.action` name.
    pub(crate) sync: BTreeMap<String, SyncHandler>,
    /// The fs tool's `backend`, or its mounts in order.
    pub(crate) backends: Vec<Arc<dyn Backend>>,
    /// The backend requests that answer later.
    loads: Loads,
    /// The last synchronous reply, which the core reads before the next call.
    reply: Mutex<Vec<u8>>,
}

impl Host {
    pub(crate) fn new(
        clock: Option<Clock>,
        random: Option<Random>,
        sync: BTreeMap<String, SyncHandler>,
        backends: Vec<Arc<dyn Backend>>,
    ) -> Self {
        Self {
            clock,
            random,
            sync,
            backends,
            loads: Loads::default(),
            reply: Mutex::new(Vec::new()),
        }
    }

    fn of<'a>(context: *mut c_void) -> &'a Self {
        // SAFETY: The core passes back the context the owner lent, which lives in the
        // owner's `Box<Host>` until every handle on the runtime is released.
        unsafe { &*context.cast::<Self>() }
    }
}

/// Runs a host callback and returns `fallback` if it panics, since a panic must not unwind
/// into the core.
fn guard<T>(fallback: T, call: impl FnOnce() -> T) -> T {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(call)).unwrap_or(fallback)
}

extern "C" fn wall(context: *mut c_void) -> f64 {
    let clock = Host::of(context).clock.as_ref();
    guard(f64::NAN, || {
        clock.map_or_else(wasm_wall, |clock| (clock.wall)())
    })
}

extern "C" fn monotonic(context: *mut c_void) -> f64 {
    let clock = Host::of(context).clock.as_ref();
    guard(f64::NAN, || {
        clock.map_or_else(wasm_monotonic, |clock| (clock.monotonic)())
    })
}

extern "C" fn number(context: *mut c_void) -> f64 {
    let random = Host::of(context).random.as_ref();
    guard(f64::NAN, || random.map_or(f64::NAN, Random::draw))
}

extern "C" fn bytes(context: *mut c_void, out: *mut u8, len: usize) -> bool {
    // SAFETY: The core lends `len` writable bytes at `out` for this call alone.
    let buf = unsafe { slice::from_raw_parts_mut(out, len) };
    let random = Host::of(context).random.as_ref();
    guard(false, || match random {
        Some(random) => (random.bytes)(buf),
        None => wasm_bytes(buf),
    })
}

extern "C" fn sync_tool(context: *mut c_void, name: Str, input: Str, out: *mut Str) -> i32 {
    let host = Host::of(context);
    // SAFETY: The core lends both strings for this call alone.
    let (name, input) = unsafe {
        (
            slice::from_raw_parts(name.ptr, name.len),
            slice::from_raw_parts(input.ptr, input.len),
        )
    };
    let handler = std::str::from_utf8(name)
        .ok()
        .and_then(|name| host.sync.get(name));
    let input: Value = serde_json::from_slice(input).unwrap_or(Value::Null);
    let (code, text) = match guard(None, || handler.map(|run| run(input))) {
        Some(Ok(value)) => (0, value.to_string()),
        Some(Err(error)) => (1, error.0),
        // The core writes the text of a failure without a message.
        None => (2, String::new()),
    };
    let mut reply = host.reply.lock().unwrap_or_else(PoisonError::into_inner);
    *reply = text.into_bytes();
    // SAFETY: The core reads the reply before the next call on this context, and the Host
    // keeps the bytes until then.
    unsafe { out.write(Str::of(&reply)) };
    code
}

fn fill(sink: *mut c_void, data: &[u8]) -> bool {
    let Ok(len) = u32::try_from(data.len()) else {
        return false;
    };
    // SAFETY: The core lent `sink` for this backend call, and a non-null result holds `len`
    // writable bytes until the call returns.
    let out = unsafe { zembed_sink_reserve(sink, len) };
    if out.is_null() {
        return false;
    }
    // SAFETY: `out` holds `len` bytes, which never overlap Rust's `data`.
    unsafe { ptr::copy_nonoverlapping(data.as_ptr(), out, data.len()) };
    true
}

const fn failure(failure: Failure) -> u32 {
    match failure {
        Failure::NotFound => reply::NOT_FOUND,
        Failure::Exists => reply::EXISTS,
        Failure::NotDirectory => reply::NOT_DIRECTORY,
        Failure::IsDirectory => reply::IS_DIRECTORY,
        Failure::NotEmpty => reply::NOT_EMPTY,
        Failure::Denied => reply::DENIED,
        Failure::Storage => reply::STORAGE,
        Failure::CrossDevice => reply::CROSS_DEVICE,
        Failure::Busy => reply::BUSY,
        Failure::InvalidPath => reply::INVALID_PATH,
    }
}

const fn refusal(refusal: live::Refusal) -> u32 {
    match refusal {
        live::Refusal::Denied => reply::DENIED,
        live::Refusal::NotFound => reply::NOT_FOUND,
        live::Refusal::Conflict => reply::CONFLICT,
        live::Refusal::Fenced => reply::FENCED,
        live::Refusal::Uncertain => reply::UNCERTAIN,
        live::Refusal::Limit => reply::LIMIT,
        live::Refusal::Unavailable => reply::UNAVAILABLE,
        live::Refusal::Invalid => reply::INVALID,
        live::Refusal::Unsupported => reply::UNSUPPORTED,
    }
}

/// An encoded answer: its reply code and the bytes the core reads.
type Encoded = (u32, Vec<u8>);

/// A future that settles one request, encoded for the core.
type Pending = Pin<Box<dyn Future<Output = Encoded> + Send>>;

/// The encoded answer to a worker call, now or later.
fn worker<T: Send + 'static>(
    answer: live::Answer<T>,
    write: fn(T) -> Vec<u8>,
) -> Result<Encoded, Pending> {
    let settle = move |result: Result<T, live::Refusal>| match result {
        Ok(value) => (reply::OK, write(value)),
        Err(refused) => (refusal(refused), Vec::new()),
    };
    match answer {
        live::Answer::Now(result) => Ok(settle(result)),
        live::Answer::Later(future) => Err(Box::pin(async move { settle(future.await) })),
    }
}

/// The answer of a live mount's worker to one call the core sent.
fn work(live: &live::Live, op: u32, path: &str, arg: &[u8]) -> Result<Encoded, Pending> {
    let worker_ = live.worker.as_ref();
    match op {
        backend_op::BINDING => worker(worker_.binding(), |binding| {
            let mut out = Vec::new();
            let parts = [
                binding.tenant,
                binding.provider,
                binding.workspace,
                binding.incarnation,
            ];
            for part in parts {
                out.extend_from_slice(part.as_bytes());
                out.push(0);
            }
            out
        }),
        backend_op::CLAIM => match claim_of(arg) {
            // An epoch and a revision cross as little-endian u32s.
            Some((binding, grants)) => worker(worker_.claim(binding.as_ref(), grants), |epoch| {
                epoch.to_le_bytes().to_vec()
            }),
            None => Ok((reply::INVALID, Vec::new())),
        },
        // A reply's bytes follow its revision.
        backend_op::EXECUTE => match effect_of(path, arg) {
            Some((epoch, effect)) => worker(worker_.execute(epoch, &effect), |effect| {
                let mut out = effect.revision.to_le_bytes().to_vec();
                out.extend_from_slice(&effect.bytes);
                out
            }),
            None => Ok((reply::INVALID, Vec::new())),
        },
        _ => Ok((reply::DENIED, Vec::new())),
    }
}

extern "C" fn serve(
    context: *mut c_void,
    op: u32,
    path: *const u8,
    path_len: u32,
    arg: *const u8,
    arg_len: u32,
    sink: *mut c_void,
) -> u32 {
    // Bits 8 and up of the operation name the backend: `backend`, or a mount in order.
    let Some(backend) = usize::try_from(op >> 8)
        .ok()
        .and_then(|index| Host::of(context).backends.get(index))
    else {
        return reply::STORAGE;
    };
    let tagged = op;
    let op = op & 0xff;
    // SAFETY: The core lends both byte ranges for this call alone.
    let (path, arg) = unsafe {
        (
            slice::from_raw_parts(path, path_len as usize),
            slice::from_raw_parts(arg, arg_len as usize),
        )
    };
    let Ok(path) = std::str::from_utf8(path) else {
        return reply::STORAGE;
    };
    let answer = match backend.live() {
        Some(found) => guard(Ok((reply::UNAVAILABLE, Vec::new())), || {
            work(found, op, path, arg)
        }),
        None => match call(backend.as_ref(), op, path, arg) {
            Some(answer) => answer,
            None => return reply::STORAGE,
        },
    };
    let (code, data) = match answer {
        Ok(encoded) => encoded,
        Err(future) => {
            Host::of(context).loads.push(Load {
                op: tagged,
                path: path.to_owned(),
                arg: arg.to_vec(),
                future,
            });
            return reply::PENDING;
        }
    };
    if code == reply::OK && !data.is_empty() && !fill(sink, &data) {
        return reply::STORAGE;
    }
    code
}

/// A plain backend's answer to one request, or `None` for a request it cannot read.
fn call(
    backend: &dyn Backend,
    op: u32,
    path: &str,
    arg: &[u8],
) -> Option<Result<Encoded, Pending>> {
    // A change's path ends with a zero byte and the change's operation ID.
    let (path, operation) = path.split_once('\0').unwrap_or((path, ""));
    let request = match op {
        backend_op::READ => Request::Read(path.to_owned()),
        backend_op::WRITE => Request::Write(path.to_owned(), arg.to_vec()),
        backend_op::LIST => Request::List(path.to_owned()),
        backend_op::STAT => Request::Stat(path.to_owned()),
        backend_op::MKDIR => Request::Mkdir(path.to_owned()),
        backend_op::REMOVE => Request::Remove(path.to_owned()),
        backend_op::RENAME => match std::str::from_utf8(arg) {
            Ok(target) => Request::Rename(path.to_owned(), target.to_owned()),
            Err(_) => return None,
        },
        backend_op::VERSION => Request::Version,
        // The argument holds one `Name: value` header per line.
        backend_op::FETCH => match std::str::from_utf8(arg) {
            Ok(text) => Request::Fetch(
                path.to_owned(),
                text.lines()
                    .filter_map(|line| line.split_once(':'))
                    .map(|(name, value)| (name.to_owned(), value.trim().to_owned()))
                    .collect(),
            ),
            Err(_) => return None,
        },
        _ => return None,
    };
    let answer = guard(Answer::Now(Err(Failure::Storage)), || match request {
        Request::Write(..) | Request::Mkdir(_) | Request::Remove(_) | Request::Rename(..) => {
            backend.change(&request, operation)
        }
        _ => backend.call(&request),
    });
    Some(match answer {
        Answer::Now(result) => Ok(encode(op, result)),
        Answer::Later(future) => Err(Box::pin(async move { encode(op, future.await) })),
    })
}

// A binding crosses as its four parts in order, each ending in a zero byte.
fn binding_of(bytes: &[u8]) -> Option<live::Binding> {
    let text = std::str::from_utf8(bytes).ok()?;
    let mut parts = text.split_terminator('\0').map(str::to_owned);
    let binding = live::Binding {
        tenant: parts.next()?,
        provider: parts.next()?,
        workspace: parts.next()?,
        incarnation: parts.next()?,
    };
    parts.next().is_none().then_some(binding)
}

fn word(bytes: &[u8], at: usize) -> Option<u32> {
    let four: [u8; 4] = bytes.get(at..at + 4)?.try_into().ok()?;
    Some(u32::from_le_bytes(four))
}

// A claim's argument: read and write as one byte each, the cap as a u32, then the binding.
// A claim without binding parts belongs to a mount without a binding.
fn claim_of(arg: &[u8]) -> Option<(Option<live::Binding>, live::Grants)> {
    let grants = live::Grants {
        read: *arg.first()? != 0,
        write: *arg.get(1)? != 0,
        max_bytes: word(arg, 2)?,
    };
    let parts = arg.get(6..)?;
    let binding = if parts.is_empty() {
        None
    } else {
        Some(binding_of(parts)?)
    };
    Some((binding, grants))
}

// An effect's argument: the epoch, op, expected revision and ID length as u32s, the ID, then
// the bytes.
fn effect_of(path: &str, arg: &[u8]) -> Option<(u32, live::Request)> {
    let size = usize::try_from(word(arg, 12)?).ok()?;
    let op = match word(arg, 4)? {
        0 => live::Op::Read,
        1 => live::Op::Append,
        _ => live::Op::Replace,
    };
    let effect = live::Request {
        id: std::str::from_utf8(arg.get(16..16 + size)?)
            .ok()?
            .to_owned(),
        path: path.to_owned(),
        op,
        bytes: arg.get(16 + size..)?.to_vec(),
        expected_revision: Some(word(arg, 8)?).filter(|&revision| revision != 0),
    };
    Some((word(arg, 0)?, effect))
}

/// The worker decision the core computes for `flags` and `record`.
pub(crate) fn live_decide(flags: u32, record: u32) -> i32 {
    // SAFETY: The call reads two integers and touches no memory.
    unsafe { zembed_live_decide(flags, record) }
}

/// The kind byte of a list entry or a stat: 0 file, 1 directory, 2 symbolic link.
const fn kind_byte(kind: Kind) -> u8 {
    match kind {
        Kind::File => 0,
        Kind::Directory => 1,
        Kind::Symlink => 2,
    }
}

/// A stat reply. The long form adds a flags byte (1 for the mode, 2 for the time), the
/// permission bits and the modification time in nanoseconds since the Unix epoch.
fn stat_bytes(stat: &Stat) -> Vec<u8> {
    let mut out = vec![kind_byte(stat.kind)];
    out.extend_from_slice(&stat.size.to_le_bytes());
    if stat.mode.is_none() && stat.modified.is_none() {
        return out;
    }
    let flags = u8::from(stat.mode.is_some()) | (u8::from(stat.modified.is_some()) << 1);
    out.push(flags);
    out.extend_from_slice(&stat.mode.unwrap_or(0).to_le_bytes());
    let nanos = stat
        .modified
        .map_or(0, |time| match time.duration_since(UNIX_EPOCH) {
            Ok(after) => i64::try_from(after.as_nanos()).unwrap_or(i64::MAX),
            Err(before) => i64::try_from(before.duration().as_nanos()).map_or(i64::MIN, |n| -n),
        });
    out.extend_from_slice(&nanos.to_le_bytes());
    debug_assert_eq!(
        u64::try_from(out.len()).ok(),
        Some(bounds::BACKEND_STAT_BYTES)
    );
    out
}

/// The reply code and bytes the core reads for one answer to `op`. An answer of another kind
/// than the request names reads as a storage failure.
fn encode(op: u32, result: Result<Reply, Failure>) -> Encoded {
    let reply = match result {
        Ok(reply) => reply,
        Err(refusal) => return (failure(refusal), Vec::new()),
    };
    match (op, reply) {
        (backend_op::READ, Reply::Data(data)) => (reply::OK, data),
        (backend_op::LIST, Reply::Entries(entries)) => {
            let mut out = Vec::new();
            for entry in entries {
                out.push(kind_byte(entry.kind));
                out.extend_from_slice(entry.name.as_bytes());
                out.push(0);
            }
            (reply::OK, out)
        }
        (backend_op::STAT, Reply::Stat(stat)) => (reply::OK, stat_bytes(&stat)),
        // A response is its status, two bytes little-endian, then its body.
        (backend_op::FETCH, Reply::Response(status, body)) => {
            let mut out = status.to_le_bytes().to_vec();
            out.extend_from_slice(&body);
            (reply::OK, out)
        }
        (backend_op::VERSION, Reply::Version(None)) => (reply::NOT_FOUND, Vec::new()),
        (backend_op::VERSION, Reply::Version(Some(version))) => (reply::OK, version.into_bytes()),
        (
            backend_op::WRITE | backend_op::MKDIR | backend_op::REMOVE | backend_op::RENAME,
            Reply::Done,
        ) => (reply::OK, Vec::new()),
        _ => (reply::STORAGE, Vec::new()),
    }
}

/// One backend request that answers later, with the operation as the core sent it.
struct Load {
    op: u32,
    path: String,
    arg: Vec<u8>,
    future: Pending,
}

/// The backend requests that answer later, and the drives that await them.
#[derive(Default)]
struct Loads {
    pending: Mutex<Vec<Load>>,
    wakers: Arc<Wakers>,
}

impl Loads {
    fn push(&self, load: Load) {
        let mut pending = self.pending.lock().unwrap_or_else(PoisonError::into_inner);
        // A request the core asks again while its answer is owed stays one call.
        let known = pending
            .iter()
            .any(|kept| kept.op == load.op && kept.path == load.path && kept.arg == load.arg);
        if !known {
            pending.push(load);
        }
        drop(pending);
        self.wakers.wake_by_ref();
    }
}

/// Every drive that awaits a backend answer. One answer wakes them all, since each polls
/// the whole set.
#[derive(Default)]
struct Wakers(Mutex<Vec<Waker>>);

impl Wakers {
    fn register(&self, waker: &Waker) {
        let mut wakers = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        if !wakers.iter().any(|known| known.will_wake(waker)) {
            wakers.push(waker.clone());
        }
    }

    fn wake_by_ref(&self) {
        let wakers = std::mem::take(&mut *self.0.lock().unwrap_or_else(PoisonError::into_inner));
        for waker in wakers {
            waker.wake();
        }
    }
}

impl Wake for Wakers {
    fn wake(self: Arc<Self>) {
        Self::wake_by_ref(&self);
    }

    fn wake_by_ref(self: &Arc<Self>) {
        Wakers::wake_by_ref(self);
    }
}

/// Serializes one owner's core calls. The thread that holds it may call again from a host
/// callback: the call then reaches the core, which refuses it as `Busy`, where a plain mutex
/// would wait on its own thread forever. A handle dropped inside a callback releases when the
/// outer call returns, since the core may still be stepping beside it.
struct Steps {
    mutex: Mutex<()>,
    /// The mark of the thread that holds `mutex`, or 0.
    holder: AtomicU64,
    /// Releases deferred from inside a callback, which the holder runs before it unlocks.
    deferred: Mutex<Vec<Deferred>>,
}

/// A core release that waits for the outer call to return.
struct Deferred {
    release: unsafe extern "C" fn(*mut c_void),
    raw: NonNull<c_void>,
}

// SAFETY: A deferred handle has no other owner, and only the thread holding `Steps` releases it.
unsafe impl Send for Deferred {}

/// A held step lock, or a reentrant call from the thread that holds it.
pub(crate) struct Step<'a> {
    steps: &'a Steps,
    held: Option<MutexGuard<'a, ()>>,
}

impl Step<'_> {
    /// Releases `raw` now, or after the outer call when this call came from a callback.
    fn release(&self, release: unsafe extern "C" fn(*mut c_void), raw: NonNull<c_void>) {
        if self.held.is_some() {
            // SAFETY: The caller passes the release of the handle it owns, and this thread holds
            // the step lock, so no core call uses the handle.
            unsafe { release(raw.as_ptr()) };
            return;
        }
        let mut deferred = self
            .steps
            .deferred
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        deferred.push(Deferred { release, raw });
    }
}

impl Drop for Step<'_> {
    fn drop(&mut self) {
        if self.held.is_none() {
            return;
        }
        let deferred = std::mem::take(
            &mut *self
                .steps
                .deferred
                .lock()
                .unwrap_or_else(PoisonError::into_inner),
        );
        for item in deferred {
            // SAFETY: Each deferred handle had one owner, which gave it up, and this thread
            // still holds the step lock outside every callback.
            unsafe { (item.release)(item.raw.as_ptr()) };
        }
        self.steps.holder.store(0, Ordering::Release);
    }
}

/// A mark for the current thread, never 0.
fn thread_mark() -> u64 {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    thread_local! {
        static MARK: u64 = NEXT.fetch_add(1, Ordering::Relaxed);
    }
    MARK.with(|mark| *mark)
}

/// One runtime: the core's owner handle, the host it borrows and a lock that serializes steps,
/// since the core routes a session's events through the job that steps.
pub(crate) struct Owner {
    raw: NonNull<c_void>,
    /// The core keeps a pointer to this host until the owner closes.
    host: Box<Host>,
    steps: Steps,
    /// Advances on close, revocation and each job's release, which wake every waiting drive.
    generation: AtomicU64,
    wakers: Mutex<Vec<Waker>>,
    /// The store outlives every runtime on it.
    _store: Option<Store>,
}

// SAFETY: The core guards each runtime with its own mutex, and `steps` serializes the calls
// that route events through the box. A reentrant call runs on the holding thread, inside a
// callback, where the core refuses it as `Busy`.
unsafe impl Send for Owner {}
// SAFETY: As above.
unsafe impl Sync for Owner {}

impl Owner {
    /// Creates or restores a runtime from its JSON options, whose files name their bytes by
    /// their index in `files`.
    pub(crate) fn open(
        options: &str,
        files: &[&[u8]],
        host: Host,
        store: Option<Store>,
    ) -> Result<Arc<Self>, HostError> {
        let host = Box::new(host);
        let context = ptr::from_ref::<Host>(&host).cast_mut().cast::<c_void>();
        let slots: Vec<Str> = files.iter().map(|data| Str::of(data)).collect();
        let raw_host = RawHost {
            size: u32::try_from(size_of::<RawHost>()).unwrap_or(u32::MAX),
            context,
            wall: (host.clock.is_some() || cfg!(target_arch = "wasm32")).then_some(wall as _),
            monotonic: (host.clock.is_some() || cfg!(target_arch = "wasm32"))
                .then_some(monotonic as _),
            number: host
                .random
                .as_ref()
                .and_then(|random| random.number.as_ref())
                .map(|_| number as _),
            bytes: (host.random.is_some() || cfg!(target_arch = "wasm32")).then_some(bytes as _),
            sync_tool: (!host.sync.is_empty()).then_some(sync_tool as _),
            backend: (!host.backends.is_empty()).then_some(serve as Serve),
            files: slots.as_ptr(),
            files_len: u32::try_from(slots.len()).map_err(|_| HostError::Limit)?,
        };
        let store_raw = store.as_ref().map_or(ptr::null_mut(), |s| s.0.0.as_ptr());
        let mut out = ptr::null_mut();
        // SAFETY: The options, the file slots and the host struct live for the call. The core
        // copies the struct, reads the slots only during the call and keeps `context`, which
        // the returned owner keeps alive in `host`.
        check(unsafe {
            zembed_runtime_open(
                Str::of(options.as_bytes()),
                &raw const raw_host,
                store_raw,
                &raw mut out,
            )
        })?;
        let raw = NonNull::new(out).ok_or(HostError::Unsupported)?;
        Ok(Arc::new(Self {
            raw,
            host,
            steps: Steps {
                mutex: Mutex::new(()),
                holder: AtomicU64::new(0),
                deferred: Mutex::new(Vec::new()),
            },
            generation: AtomicU64::new(0),
            wakers: Mutex::new(Vec::new()),
            _store: store,
        }))
    }

    pub(crate) fn generation(&self) -> u64 {
        self.generation.load(Ordering::Acquire)
    }

    /// Register a waiting drive's waker, then return the generation it saw.
    pub(crate) fn watch(&self, waker: &Waker) -> u64 {
        let mut wakers = self.wakers.lock().unwrap_or_else(PoisonError::into_inner);
        if !wakers.iter().any(|known| known.will_wake(waker)) {
            wakers.push(waker.clone());
        }
        self.generation()
    }

    /// Wake every waiting drive, so its next step sees a close or an expired view.
    pub(crate) fn wake(&self) {
        self.generation.fetch_add(1, Ordering::AcqRel);
        let wakers =
            std::mem::take(&mut *self.wakers.lock().unwrap_or_else(PoisonError::into_inner));
        for waker in wakers {
            waker.wake();
        }
    }

    /// Stops every run and refuses later calls.
    pub(crate) fn close(&self) {
        // SAFETY: The owner handle stays valid until drop.
        unsafe { zembed_runtime_close(self.raw.as_ptr()) };
    }

    /// Wait until every backend request that answers later has answered, and pass each
    /// answer to the core, which serves the retried request from it.
    pub(crate) async fn loaded(&self) {
        std::future::poll_fn(|cx| self.poll_loads(cx)).await;
    }

    fn poll_loads(&self, cx: &Context<'_>) -> Poll<()> {
        let loads = &self.host.loads;
        loads.wakers.register(cx.waker());
        let waker = Waker::from(Arc::clone(&loads.wakers));
        let mut inner = Context::from_waker(&waker);
        let mut pending = loads.pending.lock().unwrap_or_else(PoisonError::into_inner);
        let mut index = 0;
        while let Some(load) = pending.get_mut(index) {
            let polled = guard(Poll::Ready((reply::STORAGE, Vec::new())), || {
                load.future.as_mut().poll(&mut inner)
            });
            let Poll::Ready((code, data)) = polled else {
                index += 1;
                continue;
            };
            let load = pending.remove(index);
            // The answer lands under the lock, so a drive that sees an empty set retries
            // after every answer reached the core. A closed runtime drops it.
            // SAFETY: The owner handle stays valid until drop, and every slice outlives the
            // call.
            let _ = unsafe {
                zembed_backend_answer(
                    self.raw.as_ptr(),
                    load.op,
                    Str::of(load.path.as_bytes()),
                    Str::of(&load.arg),
                    code,
                    Str::of(&data),
                )
            };
        }
        if pending.is_empty() {
            Poll::Ready(())
        } else {
            Poll::Pending
        }
    }

    fn lock(&self) -> Step<'_> {
        let mark = thread_mark();
        // Only this thread writes its own mark, so a match means it holds the lock now.
        if self.steps.holder.load(Ordering::Acquire) == mark {
            return Step {
                steps: &self.steps,
                held: None,
            };
        }
        let held = self
            .steps
            .mutex
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        self.steps.holder.store(mark, Ordering::Release);
        Step {
            steps: &self.steps,
            held: Some(held),
        }
    }
}

impl Drop for Owner {
    fn drop(&mut self) {
        // SAFETY: Every view and job holds an `Arc<Owner>`, so none outlives this release.
        unsafe { zembed_runtime_release(self.raw.as_ptr()) };
    }
}

/// The owner or one scoped view.
pub(crate) struct Handle {
    raw: NonNull<c_void>,
    view: bool,
    pub(crate) owner: Arc<Owner>,
}

// SAFETY: See `Owner`.
unsafe impl Send for Handle {}
// SAFETY: See `Owner`.
unsafe impl Sync for Handle {}

impl Handle {
    pub(crate) fn owner(owner: &Arc<Owner>) -> Self {
        Self {
            raw: owner.raw,
            view: false,
            owner: Arc::clone(owner),
        }
    }

    // Adopts a view handle the core reported in a tool work item.
    pub(crate) fn adopt(owner: &Arc<Owner>, raw: u64) -> Option<Self> {
        let raw = NonNull::new(usize::try_from(raw).ok()? as *mut c_void)?;
        Some(Self {
            raw,
            view: true,
            owner: Arc::clone(owner),
        })
    }

    fn ptr(&self) -> *mut c_void {
        self.raw.as_ptr()
    }

    pub(crate) fn scope(&self, options: &str) -> Result<Self, HostError> {
        let mut out = ptr::null_mut();
        // SAFETY: The handle is live, and the options outlive the call.
        check(unsafe {
            zembed_runtime_scope(self.ptr(), Str::of(options.as_bytes()), &raw mut out)
        })?;
        Ok(Self {
            raw: NonNull::new(out).ok_or(HostError::Unsupported)?,
            view: true,
            owner: Arc::clone(&self.owner),
        })
    }

    pub(crate) fn revoke(&self) {
        // SAFETY: The handle is live.
        unsafe { zembed_runtime_revoke(self.ptr()) };
    }

    /// The runtime's store id, or `None` without a store.
    pub(crate) fn id(&self) -> Option<String> {
        // SAFETY: The handle is live, and the core fills `out`.
        let (code, out) = filled(|out| unsafe { zembed_runtime_id(self.ptr(), out) });
        if code != 0 {
            return None;
        }
        serde_json::from_slice(&out).ok().flatten()
    }

    pub(crate) fn capabilities(&self) -> Value {
        // SAFETY: The handle is live, and the core fills `out`.
        json(&filled(|out| unsafe { zembed_runtime_capabilities(self.ptr(), out) }).1)
    }

    pub(crate) fn declarations(&self) -> Result<String, HostError> {
        // SAFETY: The handle is live, and the core fills `out`.
        let (code, text) = filled(|out| unsafe { zembed_runtime_declarations(self.ptr(), out) });
        check(code)?;
        String::from_utf8(text).map_err(|_| HostError::Unsupported)
    }

    /// The JSON report of each command `source` can run, without running any.
    pub(crate) fn sh_inspect(&self, source: &str, options: &str) -> Result<Vec<u8>, HostError> {
        let _steps = self.owner.lock();
        // SAFETY: The handle is live, both texts outlive the call, and the core fills `out`.
        let (code, text) = filled(|out| unsafe {
            let options = Str::of(options.as_bytes());
            zembed_runtime_sh_inspect(self.ptr(), Str::of(source.as_bytes()), options, out)
        });
        check(code)?;
        Ok(text)
    }

    /// Run `call` again, up to the bound, while it waits on backend answers.
    async fn pended<T>(&self, call: impl Fn() -> Result<T, HostError>) -> Result<T, HostError> {
        let mut tries = 0;
        loop {
            match call() {
                Err(HostError::Pending) if tries < crate::abi::bounds::MAX_BACKEND_RETRIES => {
                    tries += 1;
                    self.owner.loaded().await;
                }
                other => return other,
            }
        }
    }

    /// Claims the live mount at `mount` for this view.
    pub(crate) async fn live_claim(&self, mount: &str) -> Result<LiveHandle, HostError> {
        self.pended(|| {
            let mut out = ptr::null_mut();
            // SAFETY: The handle is live, and the mount outlives the call.
            check(unsafe {
                zembed_live_claim(self.ptr(), Str::of(mount.as_bytes()), &raw mut out)
            })?;
            Ok(LiveHandle {
                raw: NonNull::new(out).ok_or(HostError::Invalid)?,
                owner: Arc::clone(&self.owner),
            })
        })
        .await
    }

    pub(crate) async fn fs(&self, action: &str, input: &str) -> Result<Value, HostError> {
        self.pended(|| self.fs_now(action, input)).await
    }

    fn fs_now(&self, action: &str, input: &str) -> Result<Value, HostError> {
        // SAFETY: The handle is live, and both strings outlive the call.
        let (code, out) = filled(|out| unsafe {
            zembed_runtime_fs(
                self.ptr(),
                Str::of(action.as_bytes()),
                Str::of(input.as_bytes()),
                out,
            )
        });
        check(code)?;
        Ok(json(&out))
    }

    /// Run one action on the owner's network receipts and return its raw JSON reply.
    pub(crate) fn net(&self, action: &str, input: &str) -> Result<Vec<u8>, HostError> {
        // SAFETY: The handle is live, and both strings outlive the call.
        let (code, out) = filled(|out| unsafe {
            zembed_runtime_net(
                self.ptr(),
                Str::of(action.as_bytes()),
                Str::of(input.as_bytes()),
                out,
            )
        });
        check(code)?;
        Ok(out)
    }

    /// Reads at most `length` bytes of `path` from `offset`, copied once into a new vector.
    pub(crate) async fn file_read(
        &self,
        path: &[u8],
        offset: u64,
        length: u32,
    ) -> Result<Vec<u8>, HostError> {
        self.pended(|| {
            // SAFETY: The handle is live, the path outlives the call, and `reserved` lends a
            // reservation and an output that outlive it.
            reserved(|lent, out| unsafe {
                zembed_runtime_fs_read(self.ptr(), Str::of(path), offset, length, lent, out)
            })
        })
        .await
    }

    /// Writes `data` to `path`. `mode` is 0 to create or replace, 1 to create, 2 to replace
    /// and 3 to append.
    pub(crate) async fn file_write(
        &self,
        mode: u32,
        path: &[u8],
        data: &[u8],
    ) -> Result<Wrote, HostError> {
        self.pended(|| {
            // The core writes the status and path length of every write, and the version and
            // path of a commit, so no byte of the 4 KiB path is cleared first.
            let mut out = std::mem::MaybeUninit::<Commit>::uninit();
            // SAFETY: The handle is live, both slices outlive the call, and the core writes
            // only within `out`.
            check(unsafe {
                zembed_runtime_fs_write(
                    self.ptr(),
                    mode,
                    Str::of(path),
                    Str::of(data),
                    out.as_mut_ptr(),
                )
            })?;
            let out = out.as_ptr();
            // SAFETY: A successful call wrote `status`.
            if unsafe { (*out).status } != 0 {
                return Ok(None);
            }
            // SAFETY: A commit wrote the revision, the incarnation, the path length and that
            // many path bytes.
            let (revision, incarnation, len) =
                unsafe { ((*out).revision, (*out).incarnation, (*out).path_len) };
            let len = usize::try_from(len).map_err(|_| HostError::Invalid)?;
            if len > 4096 {
                return Err(HostError::Invalid);
            }
            // SAFETY: The first `len` path bytes are initialized and within the array.
            let written =
                unsafe { std::slice::from_raw_parts((&raw const (*out).path).cast::<u8>(), len) };
            Ok(Some((written.to_vec(), incarnation, revision)))
        })
        .await
    }

    /// Describes `path`, following a final link when `follow` holds.
    pub(crate) async fn file_stat(&self, path: &[u8], follow: bool) -> Result<FileStat, HostError> {
        self.pended(|| {
            let mut out = FileStat::default();
            // SAFETY: The handle is live, the path outlives the call, and the core writes only
            // within `out`.
            check(unsafe {
                zembed_runtime_fs_stat(self.ptr(), Str::of(path), u32::from(follow), &raw mut out)
            })?;
            Ok(out)
        })
        .await
    }

    /// A directory's names in byte order, each after a zero byte but the first.
    pub(crate) async fn file_names(&self, path: &[u8]) -> Result<Vec<u8>, HostError> {
        self.pended(|| {
            // SAFETY: As in `file_read`.
            reserved(|lent, out| unsafe {
                zembed_runtime_fs_readdir(self.ptr(), Str::of(path), lent, out)
            })
        })
        .await
    }

    /// A job that `run::drive` runs to `{exitCode, stderr, stdout}`. It reports a load
    /// while a lazy file's answers are still owed.
    pub(crate) async fn sh(&self, source: &str) -> Result<Job, HostError> {
        self.pended(|| {
            let _steps = self.owner.lock();
            // SAFETY: The handle is live, and the source outlives the call.
            self.job(|out| unsafe {
                zembed_runtime_sh(self.ptr(), Str::of(source.as_bytes()), out)
            })
            .map_err(|code| host_error(code).unwrap_or(HostError::Unsupported))
        })
        .await
    }

    /// A Python job, as [`Handle::sh`] describes.
    pub(crate) async fn py(&self, source: &str, options: &str) -> Result<Job, HostError> {
        self.pended(|| {
            let _steps = self.owner.lock();
            // SAFETY: The handle is live, and the source and options outlive the call.
            self.job(|out| unsafe {
                zembed_runtime_py(
                    self.ptr(),
                    Str::of(source.as_bytes()),
                    Str::of(options.as_bytes()),
                    out,
                )
            })
            .map_err(|code| host_error(code).unwrap_or(HostError::Unsupported))
        })
        .await
    }

    fn job(&self, call: impl FnOnce(*mut *mut c_void) -> i32) -> Result<Job, i32> {
        let mut out = ptr::null_mut();
        let code = call(&raw mut out);
        match NonNull::new(out) {
            Some(raw) if code == status::OK => Ok(Job {
                raw,
                owner: Arc::clone(&self.owner),
            }),
            _ => Err(if code == status::OK {
                status::OTHER
            } else {
                code
            }),
        }
    }

    pub(crate) fn exec(&self, source: &str, options: &str) -> Result<Job, HostError> {
        // SAFETY: The handle is live, and both strings outlive the call.
        self.job(|out| unsafe {
            zembed_runtime_exec(
                self.ptr(),
                Str::of(source.as_bytes()),
                Str::of(options.as_bytes()),
                out,
            )
        })
        .map_err(|code| host_error(code).unwrap_or(HostError::Unsupported))
    }

    pub(crate) fn invoke(&self, name: &str, input: &str) -> Result<Job, HostError> {
        // SAFETY: The handle is live, and the core copies both strings.
        self.job(|out| unsafe {
            zembed_runtime_invoke(
                self.ptr(),
                Str::of(name.as_bytes()),
                Str::of(input.as_bytes()),
                out,
            )
        })
        .map_err(|code| host_error(code).unwrap_or(HostError::Unsupported))
    }

    pub(crate) fn spawn(&self, source: &str, options: &str) -> Result<Job, Error> {
        self.spawn_reusing(source, options, None)
    }

    /// Spawns as `spawn`. The core consumes `previous` and gives its memory to the new cell
    /// when the limits and image match.
    pub(crate) fn spawn_reusing(
        &self,
        source: &str,
        options: &str,
        previous: Option<Job>,
    ) -> Result<Job, Error> {
        let released = previous.is_some();
        let job = {
            let _steps = self.owner.lock();
            // The core releases the previous job on every path, so only its owner reference drops.
            let previous = previous.map_or(ptr::null_mut(), Job::into_raw);
            // SAFETY: The handle is live, both strings outlive the call, and `previous` is a job
            // this owner released to the core above, or null.
            self.job(|out| unsafe {
                zembed_runtime_spawn_reusing(
                    self.ptr(),
                    Str::of(source.as_bytes()),
                    Str::of(options.as_bytes()),
                    previous,
                    out,
                )
            })
        };
        // A released cell expires the views it lent, as `Job`'s drop does.
        if released {
            self.owner.wake();
        }
        job.map_err(cell_error)
    }

    pub(crate) fn restore(&self, snapshot: &[u8], options: &str) -> Result<Job, Error> {
        let _steps = self.owner.lock();
        // SAFETY: The handle is live, and the core copies the snapshot and options.
        self.job(|out| unsafe {
            zembed_runtime_restore(
                self.ptr(),
                Str::of(snapshot),
                Str::of(options.as_bytes()),
                out,
            )
        })
        .map_err(|code| self.restore_error(code))
    }

    /// A restore's error, whose `StaleSnapshot` carries the core's locale refusal.
    fn restore_error(&self, code: i32) -> Error {
        match cell_error(code) {
            Error::StaleSnapshot(_) => {
                // SAFETY: The handle is live, and `filled` frees the buffer the core wrote.
                let (_, text) = filled(|out| unsafe { zembed_runtime_refusal(self.ptr(), out) });
                Error::StaleSnapshot(crate::Refusal::of(&text))
            }
            other => other,
        }
    }

    pub(crate) fn restore_checkpoint(
        &self,
        language: &str,
        bytes: &[u8],
        replies: &[crate::Reply],
    ) -> Result<Job, Error> {
        let json = crate::json!(replies).to_string();
        let _steps = self.owner.lock();
        // SAFETY: The live handle borrows the bytes only until the core returns.
        self.job(|out| unsafe {
            zembed_runtime_restore_checkpoint(
                self.ptr(),
                Str::of(language.as_bytes()),
                Str::of(bytes),
                Str::of(json.as_bytes()),
                out,
            )
        })
        .map_err(|code| self.restore_error(code))
    }

    pub(crate) fn session(&self, options: &str) -> Result<Session, Error> {
        let mut out = ptr::null_mut();
        // SAFETY: The handle is live, and the options outlive the call.
        checked(unsafe {
            zembed_session_create(self.ptr(), Str::of(options.as_bytes()), &raw mut out)
        })?;
        Session::adopt(out, &self.owner)
    }

    pub(crate) fn restore_session(&self, snapshot: &[u8], options: &str) -> Result<Session, Error> {
        let mut out = ptr::null_mut();
        let _steps = self.owner.lock();
        // SAFETY: The handle is live, and the core copies the snapshot and options.
        let code = unsafe {
            zembed_session_restore(
                self.ptr(),
                Str::of(snapshot),
                Str::of(options.as_bytes()),
                &raw mut out,
            )
        };
        if code != status::OK {
            return Err(self.restore_error(code));
        }
        Session::adopt(out, &self.owner)
    }
}

impl Drop for Handle {
    fn drop(&mut self) {
        if self.view {
            // SAFETY: A view handle has one owner, this one.
            unsafe { zembed_runtime_release(self.ptr()) };
        }
    }
}

/// One session's realm.
pub(crate) struct Session {
    raw: NonNull<c_void>,
    owner: Arc<Owner>,
}

// SAFETY: A session has one owner, and the owner lock serializes its steps.
unsafe impl Send for Session {}
// SAFETY: As above.
unsafe impl Sync for Session {}

impl Session {
    fn adopt(raw: *mut c_void, owner: &Arc<Owner>) -> Result<Self, Error> {
        Ok(Self {
            raw: NonNull::new(raw).ok_or(Error::Open)?,
            owner: Arc::clone(owner),
        })
    }

    fn job(&self, call: impl FnOnce(*mut *mut c_void) -> i32) -> Result<Job, Error> {
        let _steps = self.owner.lock();
        let mut out = ptr::null_mut();
        checked(call(&raw mut out))?;
        Ok(Job {
            raw: NonNull::new(out).ok_or(Error::Open)?,
            owner: Arc::clone(&self.owner),
        })
    }

    pub(crate) fn exec(&self, source: &str, options: &str) -> Result<Job, Error> {
        // SAFETY: The session is live, and both strings outlive the call.
        self.job(|out| unsafe {
            zembed_session_exec(
                self.raw.as_ptr(),
                Str::of(source.as_bytes()),
                Str::of(options.as_bytes()),
                out,
            )
        })
    }

    pub(crate) fn spawn(&self, source: &str, options: &str) -> Result<Job, Error> {
        // SAFETY: The session is live, and both strings outlive the call.
        self.job(|out| unsafe {
            zembed_session_spawn(
                self.raw.as_ptr(),
                Str::of(source.as_bytes()),
                Str::of(options.as_bytes()),
                out,
            )
        })
    }

    /// The restored manual turn, or `None` when there is none to claim.
    pub(crate) fn current(&self) -> Option<Job> {
        // SAFETY: The session is live.
        self.job(|out| unsafe { zembed_session_current(self.raw.as_ptr(), out) })
            .ok()
    }

    pub(crate) fn snapshot(&self) -> Result<Vec<u8>, Error> {
        let _steps = self.owner.lock();
        // SAFETY: The session is live, and the core fills `out`.
        let (code, bytes) =
            filled(|out| unsafe { zembed_session_snapshot(self.raw.as_ptr(), out) });
        checked(code)?;
        Ok(bytes)
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        // The session has one owner, this one.
        self.owner.lock().release(zembed_session_release, self.raw);
    }
}

/// One claim of a live mount. It holds its runtime's core until dropped.
pub(crate) struct LiveHandle {
    raw: NonNull<c_void>,
    owner: Arc<Owner>,
}

// SAFETY: A claim has one owner, and the owner lock serializes its calls.
unsafe impl Send for LiveHandle {}
// SAFETY: As above.
unsafe impl Sync for LiveHandle {}

impl LiveHandle {
    /// Runs the encoded effects and returns the encoded replies.
    pub(crate) async fn execute(&self, requests: &[u8]) -> Result<Vec<u8>, HostError> {
        let handle = Handle::owner(&self.owner);
        handle
            .pended(|| {
                // SAFETY: The claim is live, and the requests outlive the call.
                let (code, out) = filled(|out| unsafe {
                    zembed_live_execute(self.raw.as_ptr(), Str::of(requests), out)
                });
                check(code)?;
                Ok(out)
            })
            .await
    }
}

impl Drop for LiveHandle {
    fn drop(&mut self) {
        let _steps = self.owner.lock();
        // SAFETY: The claim has one owner, this one.
        unsafe { zembed_live_release(self.raw.as_ptr()) };
    }
}

/// A run, turn, cell or invoke the host drives by step and settle.
pub(crate) struct Job {
    raw: NonNull<c_void>,
    pub(crate) owner: Arc<Owner>,
}

// SAFETY: A job has one owner, and the owner lock serializes its steps.
unsafe impl Send for Job {}
// SAFETY: As above.
unsafe impl Sync for Job {}

impl Job {
    /// Gives the native job to the core, which releases it. The owner reference drops here.
    fn into_raw(self) -> *mut c_void {
        let job = std::mem::ManuallyDrop::new(self);
        let raw = job.ptr();
        // SAFETY: `job` never drops, so this reads its owner exactly once.
        drop(unsafe { ptr::read(&raw const job.owner) });
        raw
    }

    fn ptr(&self) -> *mut c_void {
        self.raw.as_ptr()
    }

    /// Runs what the core can do itself and returns the step's JSON.
    pub(crate) fn step(&self) -> Result<Value, HostError> {
        let _steps = self.owner.lock();
        // SAFETY: The job is live, and the core fills `out`.
        let (code, out) = filled(|out| unsafe { zembed_job_step(self.ptr(), out) });
        check(code)?;
        Ok(json(&out))
    }

    /// Settles one work token. An unknown token changes nothing.
    pub(crate) fn settle(&self, token: u64, reply: &str) -> Result<(), HostError> {
        let _steps = self.owner.lock();
        // SAFETY: The job is live, and the reply outlives the call.
        checked(unsafe { zembed_job_settle(self.ptr(), token, Str::of(reply.as_bytes())) })
            .map_err(HostError::Driver)
    }

    pub(crate) fn delta(&self) -> Result<Vec<u8>, Error> {
        let _steps = self.owner.lock();
        // SAFETY: The cell owns the job's only cursor, and the core fills `out` under the lock.
        let (code, out) = filled(|out| unsafe { zembed_job_delta(self.ptr(), out) });
        checked(code)?;
        Ok(out)
    }

    /// The result the done step reported, or `None` before it.
    pub(crate) fn result(&self) -> Option<Value> {
        // SAFETY: The job is live, and the core fills `out`.
        let (code, out) = filled(|out| unsafe { zembed_job_result(self.ptr(), out) });
        (code == 0).then(|| json(&out))
    }

    pub(crate) fn resolve(&self, id: u32, value: &str, now: Option<f64>) -> Result<(), Error> {
        let _steps = self.owner.lock();
        // SAFETY: The job is live, and the value outlives the call.
        checked(unsafe {
            zembed_job_resolve(
                self.ptr(),
                id,
                Str::of(value.as_bytes()),
                now.unwrap_or(f64::NAN),
            )
        })
    }

    pub(crate) fn reject(&self, id: u32, message: &str, now: Option<f64>) -> Result<(), Error> {
        let _steps = self.owner.lock();
        // SAFETY: The job is live, and the message outlives the call.
        checked(unsafe {
            zembed_job_reject(
                self.ptr(),
                id,
                Str::of(message.as_bytes()),
                now.unwrap_or(f64::NAN),
            )
        })
    }

    /// Cancel an exec run, whose next step reports the core's cancelled result. Another job
    /// returns `Error::Unsupported`.
    pub(crate) fn cancel(&self) -> Result<(), Error> {
        let _steps = self.owner.lock();
        // SAFETY: The job is live.
        checked(unsafe { zembed_job_cancel(self.ptr()) })
    }

    pub(crate) fn proceed(&self) -> Result<(), Error> {
        let _steps = self.owner.lock();
        // SAFETY: The job is live.
        checked(unsafe { zembed_job_proceed(self.ptr()) })
    }

    pub(crate) fn snapshot(&self) -> Result<Vec<u8>, Error> {
        let _steps = self.owner.lock();
        // SAFETY: The job is live, and the core fills `out`.
        let (code, bytes) = filled(|out| unsafe { zembed_job_snapshot(self.ptr(), out) });
        checked(code)?;
        Ok(bytes)
    }

    pub(crate) fn checkpoint(&self) -> Result<Vec<u8>, Error> {
        let _steps = self.owner.lock();
        // SAFETY: The job is live, and the core fills the owned buffer.
        let (code, bytes) = filled(|out| unsafe { zembed_job_checkpoint(self.ptr(), out) });
        checked(code)?;
        Ok(bytes)
    }

    pub(crate) fn answers(&self) -> Value {
        // SAFETY: The job is live, and the core fills `out`.
        json(&filled(|out| unsafe { zembed_job_answers(self.ptr(), out) }).1)
    }
}

impl Drop for Job {
    fn drop(&mut self) {
        // The job has one owner, this one.
        self.owner.lock().release(zembed_job_release, self.raw);
        // A released invoke or run expires the views it lent.
        self.owner.wake();
    }
}

struct Storage(NonNull<c_void>);

// SAFETY: The core's stores guard their own state.
unsafe impl Send for Storage {}
// SAFETY: As above.
unsafe impl Sync for Storage {}

impl Drop for Storage {
    fn drop(&mut self) {
        // SAFETY: Each runtime on the store holds a clone, so the last clone releases it.
        unsafe { zembed_store_release(self.0.as_ptr()) };
    }
}

/// Private files that outlive a runtime. Clones share one store.
#[derive(Clone)]
pub struct Store(Arc<Storage>);

impl Store {
    fn open(path: Option<&CString>, key: Option<&[u8; 32]>) -> Result<Self, HostError> {
        let mut out = ptr::null_mut();
        let mut drawn = [0_u8; 32];
        // Bare Wasm has no entropy of its own, so the installed host supplies the key.
        let key = match key {
            Some(key) => key.as_ptr(),
            None if cfg!(target_arch = "wasm32") => {
                if !wasm_bytes(&mut drawn) {
                    return Err(HostError::Storage);
                }
                drawn.as_ptr()
            }
            None => ptr::null(),
        };
        let path = path.map_or(ptr::null(), |p| p.as_ptr());
        // SAFETY: The core copies the key and opens the NUL-terminated path within the call.
        check(unsafe { zembed_store_open(path, key, &raw mut out) })?;
        Ok(Self(Arc::new(Storage(
            NonNull::new(out).ok_or(HostError::Storage)?,
        ))))
    }

    /// Keep private files in this process until the last clone drops. Each store starts empty.
    ///
    /// # Errors
    /// Reports allocation or entropy failure.
    pub fn memory() -> Result<Self, HostError> {
        Self::open(None, None)
    }

    /// Use one local database per tenant. Keep its authentication key outside the file.
    ///
    /// # Errors
    /// Refuses invalid paths and databases without WAL support.
    #[cfg(feature = "sqlite")]
    pub fn sqlite(path: &str, key: &[u8; 32]) -> Result<Self, HostError> {
        let path = CString::new(path).map_err(|_| HostError::InvalidPath)?;
        Self::open(Some(&path), Some(key))
    }
}

/// Runs trusted setup scripts once and returns the image, or the setup error's text.
pub(crate) fn build_image(
    memory_bytes: Option<u64>,
    scripts: &[&str],
) -> Result<Result<Vec<u8>, String>, HostError> {
    let mut options = serde_json::json!({ "scripts": scripts });
    if let Some(bytes) = memory_bytes {
        crate::set(&mut options, "memoryBytes", bytes);
    }
    let options = options.to_string();
    // SAFETY: The options outlive the call, and the core fills `out`.
    let (code, out) =
        filled(|out| unsafe { zembed_images_build(Str::of(options.as_bytes()), out) });
    match code {
        status::OK => Ok(Ok(out)),
        status::FAILED => Ok(Err(String::from_utf8_lossy(&out).into_owned())),
        other => Err(host_error(other).unwrap_or(HostError::Unsupported)),
    }
}

/// Accepts an image this build's realm and library wrote.
pub(crate) fn check_image(image: &[u8]) -> Result<(), HostError> {
    // SAFETY: The image outlives the call.
    check(unsafe { zembed_images_check(Str::of(image)) })
}

/// Bare Wasm's clock and entropy. Install it before the first runtime on bare Wasm.
#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
pub struct WasmHost {
    /// Milliseconds since the Unix epoch.
    pub wall_ms: fn() -> f64,
    /// Milliseconds since a stable origin.
    pub monotonic_ms: fn() -> f64,
    /// Fresh entropy, at least 64 bits per call.
    pub seed: fn() -> u64,
}

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
static HOST: std::sync::OnceLock<WasmHost> = std::sync::OnceLock::new();

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
impl WasmHost {
    /// Set the instance's sources. Repeated calls keep the first host.
    pub fn install(self) {
        HOST.get_or_init(|| self);
    }
}

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
fn wasm_wall() -> f64 {
    HOST.get().map_or(0.0, |host| (host.wall_ms)())
}

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
fn wasm_monotonic() -> f64 {
    HOST.get().map_or(0.0, |host| (host.monotonic_ms)())
}

// The core's freestanding `Io` imports these three symbols for its own clock and entropy.
#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
// SAFETY: The core declares this unique symbol with the same scalar ABI.
#[unsafe(no_mangle)]
extern "C" fn zembed_wall_ms() -> f64 {
    wasm_wall()
}

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
// SAFETY: The core declares this unique symbol with the same scalar ABI.
#[unsafe(no_mangle)]
extern "C" fn zembed_monotonic_ms() -> f64 {
    wasm_monotonic()
}

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
// SAFETY: The core declares this unique symbol with the same scalar ABI.
#[unsafe(no_mangle)]
extern "C" fn zembed_seed() -> u64 {
    HOST.get().map_or(1, |host| (host.seed)().max(1))
}

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
// SAFETY: The core declares this unique symbol with the same scalar ABI.
#[unsafe(no_mangle)]
extern "C" fn zembed_block_alloc(len: usize) -> *mut u8 {
    let Ok(layout) = std::alloc::Layout::from_size_align(len, 16) else {
        return ptr::null_mut();
    };
    if len == 0 {
        return ptr::null_mut();
    }
    // SAFETY: The layout is nonempty. The core owns the block until it returns the pointer
    // and its length to `zembed_block_free`.
    unsafe { std::alloc::alloc(layout) }
}

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
// SAFETY: The core declares this unique symbol with the same scalar ABI.
#[unsafe(no_mangle)]
unsafe extern "C" fn zembed_block_free(block: *mut u8, len: usize) {
    // SAFETY: The core returns a live block from `zembed_block_alloc` once, with its length,
    // and the alignment is always 16.
    unsafe {
        std::alloc::dealloc(
            block,
            std::alloc::Layout::from_size_align_unchecked(len, 16),
        )
    }
}

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
// SAFETY: The core declares this unique symbol with the same scalar ABI.
#[unsafe(no_mangle)]
unsafe extern "C" fn zembed_block_realloc(block: *mut u8, len: usize, new_len: usize) -> *mut u8 {
    if new_len == 0 || std::alloc::Layout::from_size_align(new_len, 16).is_err() {
        return ptr::null_mut();
    }
    // SAFETY: The core passes a live block from `zembed_block_alloc` or this function with its
    // length, and the alignment is always 16. A null result leaves the block live.
    unsafe {
        std::alloc::realloc(
            block,
            std::alloc::Layout::from_size_align_unchecked(len, 16),
            new_len,
        )
    }
}

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
fn wasm_bytes(out: &mut [u8]) -> bool {
    let Some(host) = HOST.get() else {
        return false;
    };
    for chunk in out.chunks_mut(8) {
        let word = (host.seed)().to_le_bytes();
        chunk.copy_from_slice(word.get(..chunk.len()).unwrap_or_default());
    }
    true
}

#[cfg(not(all(target_arch = "wasm32", target_os = "unknown")))]
const fn wasm_wall() -> f64 {
    0.0
}

#[cfg(not(all(target_arch = "wasm32", target_os = "unknown")))]
const fn wasm_monotonic() -> f64 {
    0.0
}

#[cfg(not(all(target_arch = "wasm32", target_os = "unknown")))]
const fn wasm_bytes(_: &mut [u8]) -> bool {
    false
}

/// The libraries this build's image links, by their `lib` names.
pub(crate) fn libraries() -> Vec<String> {
    // SAFETY: The core fills `out`.
    let (code, out) = filled(|out| unsafe { zembed_libraries(out) });
    if code != 0 {
        return Vec::new();
    }
    serde_json::from_slice(&out).unwrap_or_default()
}
