//! The only unsafe boundary. Inputs never outlive a call. Reports borrow the owning handle.
#![expect(
    unsafe_code,
    reason = "The private native bridge calls the Zig cell's C ABI."
)]
#[cfg(feature = "web")]
use crate::providers::Adapter;
use crate::sandbox::{
    HostError,
    files::{
        Access, Request,
        backend::{Backend, Failure, Kind},
    },
};
use crate::{Error, Language, Limits, Status};
use std::sync::Arc;
use std::{ffi::c_void, ptr, slice};

#[repr(C)]
struct RawReply {
    status: u32,
    revision: u32,
    start: u32,
    count: u32,
    whole: u32,
    len: u32,
    path_len: u32,
    data: *const u8,
    path: *const u8,
    mode: u32,
    nlink: u32,
    uid: u32,
    gid: u32,
    times: [i64; 4],
}

#[repr(C)]
struct Reserve {
    context: *mut c_void,
    allocate: unsafe extern "C" fn(*mut c_void, u32) -> *mut u8,
}

unsafe extern "C" fn reserve(context: *mut c_void, len: u32) -> *mut u8 {
    // SAFETY: Volume::call lends its empty result exclusively for the duration of zfs_call.
    let data = unsafe { &mut *context.cast::<Vec<u8>>() };
    if data.try_reserve_exact(len as usize).is_err() {
        return ptr::null_mut();
    }
    data.as_mut_ptr()
}

// SAFETY: Scalar arguments and the repr(C) reply match src/files/bridge.zig.
unsafe extern "C" {
    fn zfs_store(path: *const std::ffi::c_char, key: *const u8, out: *mut *mut c_void) -> u32;
    fn zfs_store_close(handle: *mut c_void);
    fn zfs_journal(
        store: *mut c_void,
        hop: *const JournalHop,
        reserve: *const Reserve,
        out_len: *mut u32,
    ) -> u32;
    fn zfs_attach(
        handle: *mut c_void,
        store: *mut c_void,
        id: *const u8,
        len: u32,
        cwd: *const u8,
        cwd_len: u32,
        read: *const u8,
        read_len: u32,
        write: *const u8,
        write_len: u32,
        restore: u32,
        machine: *mut u8,
    ) -> u32;
    fn zfs_open() -> *mut c_void;
    fn zfs_backend(
        handle: *mut c_void,
        root: *const u8,
        len: u32,
        context: *mut c_void,
        call: Serve,
    ) -> u32;
    fn zfs_sink_reserve(sink: *mut c_void, len: u32) -> *mut u8;
    fn zfs_close(handle: *mut c_void);
    fn zsh_exec(
        handle: *mut c_void,
        source: *const u8,
        source_len: u32,
        cwd: *const u8,
        cwd_len: u32,
        read: *const u8,
        read_len: u32,
        write: *const u8,
        write_len: u32,
        files: u32,
        fuel: u64,
        memory: u32,
    ) -> *const RawReply;
    fn zfs_call(
        handle: *mut c_void,
        op: u32,
        revision: u32,
        start: u32,
        end: u32,
        whole: u32,
        cwd: *const u8,
        cwd_len: u32,
        read: *const u8,
        read_len: u32,
        write: *const u8,
        write_len: u32,
        path: *const u8,
        path_len: u32,
        a: *const u8,
        a_len: u32,
        b: *const u8,
        b_len: u32,
        output: *const Reserve,
        stream: *const u8,
        stream_len: u32,
        sequence: u32,
        now: f64,
    ) -> *const RawReply;
}

type Serve =
    unsafe extern "C" fn(*mut c_void, u32, *const u8, u32, *const u8, u32, *mut c_void) -> u32;

/// Borrow `len` bytes at `ptr`. Zig may pass a dangling pointer for an empty slice.
unsafe fn borrow<'a>(ptr: *const u8, len: u32) -> &'a [u8] {
    if len == 0 {
        return &[];
    }
    // SAFETY: The caller guarantees `len` readable bytes for the duration of the call.
    unsafe { slice::from_raw_parts(ptr, len as usize) }
}

fn put(sink: *mut c_void, bytes: &[u8]) -> Result<(), Failure> {
    let len = u32::try_from(bytes.len()).map_err(|_overflow| Failure::Storage)?;
    if len == 0 {
        return Ok(());
    }
    // SAFETY: The sink lives for the current backend call and returns `len` writable bytes.
    let out = unsafe { zfs_sink_reserve(sink, len) };
    if out.is_null() {
        return Err(Failure::Storage);
    }
    // SAFETY: The reservation holds `len` bytes and cannot overlap a Rust buffer.
    unsafe { ptr::copy_nonoverlapping(bytes.as_ptr(), out, bytes.len()) };
    Ok(())
}

// Operation codes and statuses match `Call` in src/files/bridge.zig.
fn dispatch(
    backend: &dyn Backend,
    op: u32,
    path: &str,
    arg: &[u8],
    sink: *mut c_void,
) -> Result<(), Failure> {
    let byte = |kind: Kind| match kind {
        Kind::File => 0u8,
        Kind::Directory => 1,
    };
    match op {
        0 => put(sink, &backend.read(path)?),
        1 => backend.write(path, arg),
        2 => {
            let mut bytes = Vec::new();
            for entry in backend.list(path)? {
                if entry.name.is_empty() || entry.name.contains(['/', '\0']) {
                    return Err(Failure::Storage);
                }
                bytes.push(byte(entry.kind));
                bytes.extend_from_slice(entry.name.as_bytes());
                bytes.push(0);
            }
            put(sink, &bytes)
        }
        3 => {
            let stat = backend.stat(path)?;
            let mut bytes = [0; 9];
            bytes[0] = byte(stat.kind);
            bytes[1..].copy_from_slice(&stat.size.to_le_bytes());
            put(sink, &bytes)
        }
        4 => backend.mkdir(path),
        5 => backend.remove(path),
        6 => backend.rename(
            path,
            std::str::from_utf8(arg).map_err(|_text| Failure::Storage)?,
        ),
        _ => Err(Failure::Storage),
    }
}

unsafe extern "C" fn serve(
    context: *mut c_void,
    op: u32,
    path: *const u8,
    path_len: u32,
    arg: *const u8,
    arg_len: u32,
    sink: *mut c_void,
) -> u32 {
    // SAFETY: The volume owns this box until after zfs_close.
    let backend = unsafe { &*context.cast::<Arc<dyn Backend>>() };
    // SAFETY: Zig lends both slices for the duration of this call.
    let (path, arg) = unsafe { (borrow(path, path_len), borrow(arg, arg_len)) };
    let Ok(path) = std::str::from_utf8(path) else {
        return 7;
    };
    // A panic must not unwind into Zig.
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        dispatch(backend.as_ref(), op, path, arg, sink)
    }));
    match result {
        Ok(Ok(())) => 0,
        Ok(Err(Failure::NotFound)) => 1,
        Ok(Err(Failure::Exists)) => 2,
        Ok(Err(Failure::NotDirectory)) => 3,
        Ok(Err(Failure::IsDirectory)) => 4,
        Ok(Err(Failure::NotEmpty)) => 5,
        Ok(Err(Failure::Denied)) => 6,
        Ok(Err(Failure::Storage)) | Err(_) => 7,
    }
}

fn check(status: u32) -> Result<(), HostError> {
    Err(match status {
        0..=3 => return Ok(()),
        4 => HostError::Denied,
        5 => HostError::Limit,
        6 => HostError::InvalidPath,
        7 => HostError::InvalidRange,
        8 => HostError::InvalidText,
        10 => HostError::NotFound,
        11 => HostError::NotDirectory,
        12 => HostError::IsDirectory,
        13 => HostError::NotEmpty,
        14 => HostError::Exists,
        15 => HostError::Syntax,
        16 => HostError::Loop,
        32 => HostError::AlreadyExists,
        33 => HostError::Corrupt,
        34 => HostError::Gap,
        35 => HostError::Mismatch,
        36 => HostError::OwnershipLost,
        37 => HostError::Retired,
        38 => HostError::Storage,
        39 => HostError::Uncertain,
        _ => HostError::Unsupported,
    })
}

struct Storage(*mut c_void);
// SAFETY: The native store owns its data and retains no thread-local state.
unsafe impl Send for Storage {}
// SAFETY: The native store locks every access to shared state. Its key is immutable.
unsafe impl Sync for Storage {}

impl Drop for Storage {
    fn drop(&mut self) {
        // SAFETY: The last Arc releases the handle after every attached volume drops.
        unsafe { zfs_store_close(self.0) }
    }
}

/// A clone shares the same private machine namespace and store lifetime.
#[derive(Clone)]
pub struct Store(Arc<Storage>);

impl Store {
    /// Keep private volumes until the last store handle drops.
    /// # Errors
    /// Reports allocation or entropy failure.
    pub fn memory() -> Result<Self, HostError> {
        #[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
        if HOST.get().is_none() {
            return Err(HostError::Storage);
        }
        let mut out = ptr::null_mut();
        // SAFETY: Null inputs select memory. On success out owns a fresh store.
        check(unsafe { zfs_store(ptr::null(), ptr::null(), &raw mut out) })?;
        Ok(Self(Arc::new(Storage(out))))
    }

    /// Use one local database per tenant. Retain its authentication key outside the file.
    /// # Errors
    /// Refuses invalid paths and databases without WAL support.
    #[cfg(feature = "sqlite")]
    pub fn sqlite(path: &str, key: &[u8; 32]) -> Result<Self, HostError> {
        let path = std::ffi::CString::new(path).map_err(|_nul| HostError::InvalidPath)?;
        let mut out = ptr::null_mut();
        // SAFETY: Zig copies the 32 bytes and opens the NUL-terminated path within this call.
        check(unsafe { zfs_store(path.as_ptr(), key.as_ptr(), &raw mut out) })?;
        Ok(Self(Arc::new(Storage(out))))
    }
}

// Matches `Hop` in src/files/bridge.zig.
#[repr(C)]
struct JournalHop {
    sequence: u32,
    hop: u32,
    finish: u32,
    status: u32,
    has_location: u32,
    machine_len: u32,
    run_len: u32,
    url_len: u32,
    location_len: u32,
    body_len: u32,
    machine: *const u8,
    run: *const u8,
    url: *const u8,
    location: *const u8,
    body: *const u8,
}

/// One hop of a named run, as `src/sdk/journal.zig` keys it.
pub(crate) struct Effect<'a> {
    pub(crate) machine: &'a str,
    pub(crate) run: &'a str,
    pub(crate) sequence: u32,
    pub(crate) hop: u8,
    pub(crate) url: &'a str,
}

/// One hop's reply as the journal saves it.
pub(crate) struct Outcome {
    pub(crate) status: u16,
    pub(crate) location: Option<String>,
    pub(crate) body: Vec<u8>,
}

/// A claim lets a hop go out once, returns its saved reply or refuses it.
pub(crate) enum Claim {
    Fresh,
    Saved(Outcome),
    Conflict,
    Limit,
    Uncertain,
}

impl Store {
    fn hop(&self, effect: &Effect<'_>, finish: Option<&Outcome>, out: &mut Vec<u8>) -> u32 {
        let len = |bytes: &[u8]| u32::try_from(bytes.len()).unwrap_or(u32::MAX);
        let location = finish
            .and_then(|o| o.location.as_deref())
            .unwrap_or_default();
        let body = finish.map_or(&[][..], |o| o.body.as_slice());
        let hop = JournalHop {
            sequence: effect.sequence,
            hop: u32::from(effect.hop),
            finish: u32::from(finish.is_some()),
            status: finish.map_or(0, |o| u32::from(o.status)),
            has_location: u32::from(finish.is_some_and(|o| o.location.is_some())),
            machine_len: len(effect.machine.as_bytes()),
            run_len: len(effect.run.as_bytes()),
            url_len: len(effect.url.as_bytes()),
            location_len: len(location.as_bytes()),
            body_len: len(body),
            machine: effect.machine.as_ptr(),
            run: effect.run.as_ptr(),
            url: effect.url.as_ptr(),
            location: location.as_ptr(),
            body: body.as_ptr(),
        };
        let reserve = Reserve {
            context: ptr::from_mut(out).cast(),
            allocate: reserve,
        };
        let mut size = 0;
        // SAFETY: Every slice outlives the call, and the store handle lives while self does.
        // Zig reserves into `out` at most once and reports the length it wrote.
        let status =
            unsafe { zfs_journal(self.0.0, &raw const hop, &raw const reserve, &raw mut size) };
        if status == 1 && (size as usize) <= out.capacity() {
            // SAFETY: Zig wrote exactly `size` initialized bytes into the reservation.
            unsafe { out.set_len(size as usize) };
        }
        status
    }

    /// Claim a hop before it goes out. Store failures read as uncertain.
    pub(crate) fn claim(&self, effect: &Effect<'_>) -> Claim {
        let mut out = Vec::new();
        match self.hop(effect, None, &mut out) {
            0 => Claim::Fresh,
            1 => saved(&out).map_or(Claim::Uncertain, Claim::Saved),
            2 => Claim::Conflict,
            3 => Claim::Limit,
            _ => Claim::Uncertain,
        }
    }

    /// Save a hop's reply. False means the receipt may be lost.
    pub(crate) fn finish(&self, effect: &Effect<'_>, outcome: &Outcome) -> bool {
        self.hop(effect, Some(outcome), &mut Vec::new()) == 0
    }
}

// The status (u16), a location flag (u8), the location length (u32), the location, the body.
fn saved(bytes: &[u8]) -> Option<Outcome> {
    let status = u16::from_le_bytes(bytes.get(..2)?.try_into().ok()?);
    let flag = *bytes.get(2)?;
    let len = u32::from_le_bytes(bytes.get(3..7)?.try_into().ok()?) as usize;
    let location = std::str::from_utf8(bytes.get(7..7 + len)?).ok()?;
    let body = bytes.get(7 + len..)?.to_vec();
    Some(Outcome {
        status,
        location: (flag != 0).then(|| location.to_owned()),
        body,
    })
}

pub(crate) struct Volume(*mut c_void, Option<Store>, Option<Box<Arc<dyn Backend>>>);

// SAFETY: Ownership moves exclusively. The only callback context is a Send + Sync backend.
unsafe impl Send for Volume {}

impl Drop for Volume {
    fn drop(&mut self) {
        // SAFETY: Open returned a unique non-null handle. No borrow survives drop.
        unsafe { zfs_close(self.0) }
    }
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Reply {
    pub status: u32,
    pub revision: u32,
    pub start: u32,
    pub count: u32,
    pub whole: bool,
    pub data: Vec<u8>,
    pub path: Vec<u8>,
    pub mode: u32,
    pub nlink: u32,
    pub uid: u32,
    pub gid: u32,
    /// Access, modification, change and birth, in nanoseconds since the Unix epoch.
    pub times: [i64; 4],
}

impl Volume {
    pub(crate) fn open() -> Result<Self, HostError> {
        // SAFETY: Open takes no inputs and transfers ownership on success.
        let handle = unsafe { zfs_open() };
        if handle.is_null() {
            return Err(HostError::Limit);
        }
        Ok(Self(handle, None, None))
    }

    /// Route every file call to the backend at `root`. Call before the first file operation.
    pub(crate) fn serve(&mut self, backend: Arc<dyn Backend>, root: &str) -> Result<(), HostError> {
        let len = u32::try_from(root.len()).map_err(|_overflow| HostError::Limit)?;
        let context = Box::new(backend);
        let pointer = ptr::from_ref::<Arc<dyn Backend>>(&context)
            .cast_mut()
            .cast();
        // SAFETY: Zig copies the root. The box keeps the context at a stable address until
        // the volume drops, and Drop closes the handle before the field drops.
        check(unsafe { zfs_backend(self.0, root.as_ptr(), len, pointer, serve) })?;
        self.2 = Some(context);
        Ok(())
    }

    pub(crate) fn attach(
        &mut self,
        store: Store,
        id: &str,
        access: &Access,
        restore: bool,
    ) -> Result<[u8; 16], HostError> {
        let mut machine = [0; 16];
        let len = |s: &str| u32::try_from(s.len()).map_err(|_overflow| HostError::Limit);
        let handle = store.0.0;
        self.1 = Some(store);
        // SAFETY: The volume keeps the store alive through close. Zig copies the inputs
        // and writes the incarnation into this exclusive 16-byte buffer on success.
        check(unsafe {
            zfs_attach(
                self.0,
                handle,
                id.as_ptr(),
                len(id)?,
                access.cwd.as_ptr(),
                len(&access.cwd)?,
                access.read.as_ptr(),
                len(&access.read)?,
                access.write.as_ptr(),
                len(&access.write)?,
                u32::from(restore),
                machine.as_mut_ptr(),
            )
        })?;
        Ok(machine)
    }

    pub(crate) fn call(&mut self, access: &Access, r: Request<'_>) -> Result<Reply, HostError> {
        let len = |s: &[u8]| u32::try_from(s.len()).map_err(|_overflow| HostError::Limit);
        let mut data = Vec::new();
        // SAFETY: All six slices live across the call. The exclusive handle owns the reply
        // through the copies below. The allocator and its context never escape this call.
        let raw = unsafe {
            &*zfs_call(
                self.0,
                r.op,
                r.revision,
                r.start,
                r.end,
                u32::from(r.whole),
                access.cwd.as_ptr(),
                len(access.cwd.as_bytes())?,
                access.read.as_ptr(),
                len(access.read.as_bytes())?,
                access.write.as_ptr(),
                len(access.write.as_bytes())?,
                r.path.as_ptr(),
                len(r.path)?,
                r.a.as_ptr(),
                len(r.a)?,
                r.b.as_ptr(),
                len(r.b)?,
                &Reserve {
                    context: ptr::from_mut(&mut data).cast(),
                    allocate: reserve,
                },
                r.retry.map_or(ptr::null(), |x| x.stream.as_ptr()),
                len(r.retry.map_or(&[], |x| x.stream.as_bytes()))?,
                r.retry.map_or(0, |x| x.sequence),
                r.time.unwrap_or(f64::NAN),
            )
        };
        check(raw.status)?;
        if data.capacity() > 0 {
            debug_assert_eq!(data.as_ptr(), raw.data);
            debug_assert!(raw.len as usize <= data.capacity());
            // SAFETY: A split read fills exactly the reserved range before reporting success.
            unsafe { data.set_len(raw.len as usize) };
        } else if raw.len != 0 {
            // SAFETY: A single contiguous span borrows initialized bytes from the locked volume.
            data = unsafe { slice::from_raw_parts(raw.data, raw.len as usize) }.to_vec();
        }
        let path = if raw.path_len == 0 {
            Vec::new()
        } else {
            // SAFETY: The volume owns the canonical name through the end of this call.
            unsafe { slice::from_raw_parts(raw.path, raw.path_len as usize) }.to_vec()
        };
        Ok(Reply {
            status: raw.status,
            revision: raw.revision,
            start: raw.start,
            count: raw.count,
            whole: raw.whole != 0,
            data,
            path,
            mode: raw.mode,
            nlink: raw.nlink,
            uid: raw.uid,
            gid: raw.gid,
            times: raw.times,
        })
    }
}

/// A finished script: its exit code, stdout and stderr.
#[derive(Default)]
pub(crate) struct Script {
    pub exit_code: u8,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
}

impl Volume {
    /// Run a script. Without `access` it names no file.
    pub(crate) fn script(
        &mut self,
        access: Option<&Access>,
        source: &str,
        fuel: u64,
        memory: u32,
    ) -> Result<Script, HostError> {
        let len = |s: &str| u32::try_from(s.len()).map_err(|_overflow| HostError::Limit);
        let (cwd, read, write) = access.map_or(("", "", ""), |a| {
            (a.cwd.as_str(), a.read.as_str(), a.write.as_str())
        });
        // SAFETY: All four slices live across the call. The exclusive handle owns both
        // streams until its next script or close, and both are copied below.
        let raw = unsafe {
            &*zsh_exec(
                self.0,
                source.as_ptr(),
                len(source)?,
                cwd.as_ptr(),
                len(cwd)?,
                read.as_ptr(),
                len(read)?,
                write.as_ptr(),
                len(write)?,
                u32::from(access.is_some()),
                fuel,
                memory,
            )
        };
        if raw.status != 0 {
            check(raw.status)?;
            return Err(HostError::Unsupported);
        }
        let copy = |ptr: *const u8, len: u32| {
            if len == 0 {
                return Vec::new();
            }
            // SAFETY: The handle owns `len` initialized bytes at `ptr` until its next script.
            unsafe { slice::from_raw_parts(ptr, len as usize) }.to_vec()
        };
        Ok(Script {
            exit_code: u8::try_from(raw.count).map_err(|_overflow| HostError::Unsupported)?,
            stdout: copy(raw.data, raw.len),
            stderr: copy(raw.path, raw.path_len),
        })
    }
}

/// Clock and entropy sources for a single-threaded bare Wasm instance.
#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
pub struct WasmHost {
    /// Milliseconds since the Unix epoch.
    pub wall_ms: fn() -> f64,
    /// Milliseconds since a stable origin.
    pub monotonic_ms: fn() -> f64,
    /// Fresh seed for each cell.
    pub seed: fn() -> u64,
}

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
static HOST: std::sync::OnceLock<WasmHost> = std::sync::OnceLock::new();

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
impl WasmHost {
    /// Set the instance's sources. Repeated calls preserve the first host.
    pub fn install(self) {
        HOST.get_or_init(|| self);
    }
}

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
// SAFETY: The private Zig bridge declares this unique symbol with the same scalar ABI.
#[unsafe(no_mangle)]
extern "C" fn zembed_wall_ms() -> f64 {
    wall_ms()
}

/// The installed host's wall clock in milliseconds, or 0 before `WasmHost::install`.
#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
pub(crate) fn wall_ms() -> f64 {
    HOST.get().map_or(0.0, |host| (host.wall_ms)())
}

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
// SAFETY: The private Zig bridge declares this unique symbol with the same scalar ABI.
#[unsafe(no_mangle)]
extern "C" fn zembed_monotonic_ms() -> f64 {
    HOST.get().map_or(0.0, |host| (host.monotonic_ms)())
}

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
// SAFETY: The private Zig bridge declares this unique symbol with the same scalar ABI.
#[unsafe(no_mangle)]
extern "C" fn zembed_seed() -> u64 {
    HOST.get().map_or(1, |host| (host.seed)().max(1))
}

#[repr(C)]
struct Bytes {
    ptr: *const u8,
    len: u64,
}

impl From<&[u8]> for Bytes {
    fn from(input: &[u8]) -> Self {
        Self {
            ptr: input.as_ptr(),
            len: input.len() as u64,
        }
    }
}

// SAFETY: The fixed-width layouts and signatures match bridge.zig.
unsafe extern "C" {
    fn zembed_open(out: *mut *mut c_void, limits: Limits, image: Bytes) -> i32;
    fn zembed_isolated(memory: u32, fuel: u64, image: Bytes) -> *mut c_void;
    fn zembed_share(cell: *mut c_void) -> *mut c_void;
    fn zembed_tree(memory: u32, fuel: u64, image: Bytes) -> *mut c_void;
    fn zembed_image_check(image: Bytes) -> i32;
    fn zembed_image_build(memory: u64, scripts: Bytes, out: *mut Bytes) -> i32;
    fn zembed_image_free(bytes: Bytes);
    fn zembed_declarations(document: Bytes, out: *mut Bytes) -> i32;
    fn zembed_release(tree: *mut c_void);
    fn zembed_child(out: *mut *mut c_void, tree: *mut c_void, memory: u32, fuel: u64) -> i32;
    fn zembed_limit(cell: *const c_void) -> u32;
    fn zembed_deterministic(cell: *mut c_void, seed: u64, started_at: f64) -> i32;
    fn zembed_advance(cell: *mut c_void, now: f64);
    fn zembed_journal(
        cell: *mut c_void,
        context: *const c_void,
        wall: Option<Reader>,
        monotonic: Option<Reader>,
        number: Option<Reader>,
    );
    #[cfg(feature = "web")]
    fn zembed_entropy(bytes: Bytes) -> bool;
    #[cfg(feature = "web")]
    fn zcc_set_host(
        cell: *mut c_void,
        ctx: *mut c_void,
        callback: unsafe extern "C" fn(*mut c_void, *const u8, u32, *mut u8, u32) -> u32,
    );
    fn zembed_spawn(
        cell: *mut c_void,
        state: *mut i32,
        language: u32,
        context: Bytes,
        source: Bytes,
    ) -> i32;
    fn zembed_session(cell: *mut c_void, context: Bytes) -> i32;
    fn zembed_turn(
        cell: *mut c_void,
        state: *mut i32,
        language: u32,
        source: Bytes,
        max_checks: u64,
        slice: u64,
        grants: Bytes,
    ) -> i32;
    fn zembed_idle(cell: *const c_void) -> i32;
    fn zembed_restore(
        out: *mut *mut c_void,
        state: *mut i32,
        limits: Limits,
        image: Bytes,
        snapshot: Bytes,
        session: u32,
    ) -> i32;
    fn zembed_settle(cell: *mut c_void, state: *mut i32, id: u32, value: Bytes, failed: u32)
    -> i32;
    fn zembed_proceed(cell: *mut c_void, state: *mut i32) -> i32;
    fn zembed_report(cell: *mut c_void, waiting: u32, out: *mut Bytes) -> i32;
    fn zembed_snapshot(cell: *mut c_void, ptr: *mut u8, len: *mut u32) -> i32;
    fn zembed_close(cell: *mut c_void) -> i32;
}

fn status(code: i32) -> Result<Status, Error> {
    match code {
        0 => Ok(Status::Waiting),
        1 => Ok(Status::Ok),
        2 => Ok(Status::Failed),
        3 => Ok(Status::Paused),
        _ => Err(Error::InvalidReport),
    }
}

#[cfg(feature = "web")]
unsafe extern "C" fn answer(
    ctx: *mut c_void,
    request: *const u8,
    len: u32,
    out: *mut u8,
    capacity: u32,
) -> u32 {
    // Never unwind from a host provider into the native engine.
    std::panic::catch_unwind(|| {
        // SAFETY: The handle owns the shared providers for the entire synchronous call.
        // Zig supplies exactly len initialized bytes. The borrow ends before writing output.
        let bytes = unsafe {
            let host = &*ctx.cast::<Adapter>();
            host.answer(slice::from_raw_parts(request, len as usize), capacity)?
        };
        let count = u32::try_from(bytes.len()).ok()?;
        if count > capacity {
            return None;
        }
        // SAFETY: Zig lends capacity writable bytes, distinct from the owned JSON buffer.
        unsafe { ptr::copy_nonoverlapping(bytes.as_ptr(), out, bytes.len()) };
        Some(count)
    })
    .ok()
    .flatten()
    .unwrap_or(0)
}

pub(crate) struct Tree(*mut c_void, Image);

// SAFETY: The engine synchronizes shared limits and reference counts across cells.
unsafe impl Send for Tree {}

impl Drop for Tree {
    fn drop(&mut self) {
        // SAFETY: Each constructor transfers one reference. Children own separate references.
        unsafe { zembed_release(self.0) };
    }
}

impl Tree {
    pub(crate) fn new(memory: u32, fuel: u64, image: Image) -> Result<Self, Error> {
        // SAFETY: The bridge returns null or a new owned reference. The tree and each child
        // borrow the image, which this tree and every child handle keep alive.
        let tree = unsafe { zembed_tree(memory, fuel, image_bytes(image.as_ref())) };
        if tree.is_null() {
            return Err(Error::Open);
        }
        Ok(Self(tree, image))
    }

    pub(crate) fn child(
        &self,
        memory: u32,
        fuel: u64,
    ) -> Result<Result<Handle, crate::sandbox::Limit>, Error> {
        let mut ptr = ptr::null_mut();
        // SAFETY: The tree stays live during allocation. Only success initializes the output
        // with an exclusively owned cell, which retains its own reference to the tree.
        match unsafe { zembed_child(&raw mut ptr, self.0, memory, fuel) } {
            0 => Ok(Ok(Handle::bind(
                ptr,
                None,
                self.1.clone(),
                #[cfg(feature = "web")]
                Adapter::default(),
            ))),
            1 => Ok(Err(crate::sandbox::Limit::Fuel)),
            2 => Ok(Err(crate::sandbox::Limit::MemoryBytes)),
            _ => Err(Error::Open),
        }
    }
}

pub(crate) struct Handle(
    *mut c_void,
    Option<Arc<Journal>>,
    Image,
    #[cfg(feature = "web")] Arc<Adapter>,
);

/// A runtime image that cells borrow. `None` selects the linked image.
pub(crate) type Image = Option<Arc<[u8]>>;

fn image_bytes(image: Option<&Arc<[u8]>>) -> Bytes {
    image.map_or(&[][..], |bytes| &bytes[..]).into()
}

/// Report whether this build accepts the image.
pub(crate) fn check_image(image: &[u8]) -> Result<bool, Error> {
    // SAFETY: The bridge reads the borrowed bytes during the call only.
    match unsafe { zembed_image_check(image.into()) } {
        0 => Ok(true),
        1 => Ok(false),
        _ => Err(Error::Open),
    }
}

/// Run setup scripts on the linked realm. The inner error holds the setup error's name and
/// message.
pub(crate) fn build_image(memory: u64, scripts: &[&str]) -> Result<Result<Vec<u8>, String>, Error> {
    let mut input = Vec::new();
    for script in scripts {
        let len = u32::try_from(script.len()).map_err(|_| Error::Limit)?;
        input.extend_from_slice(&len.to_le_bytes());
        input.extend_from_slice(script.as_bytes());
    }
    let mut out = Bytes {
        ptr: ptr::null(),
        len: 0,
    };
    // SAFETY: The bridge reads the borrowed scripts during the call and writes `out` only on
    // a result of 0 or 1.
    let rc = unsafe { zembed_image_build(memory, input.as_slice().into(), &raw mut out) };
    if rc < 0 {
        return Err(Error::Open);
    }
    let len = usize::try_from(out.len).map_err(|_| Error::Open)?;
    // SAFETY: On success the bridge wrote a live allocation of `len` bytes that this call owns.
    let bytes = unsafe { std::slice::from_raw_parts(out.ptr, len) }.to_vec();
    // SAFETY: The bridge allocated `out`, and nothing borrows it after the copy.
    unsafe { zembed_image_free(out) };
    if rc == 0 {
        return Ok(Ok(bytes));
    }
    Ok(Err(String::from_utf8_lossy(&bytes).into_owned()))
}

/// The TypeScript declaration of a grants document, which the shared Zig renderer writes.
pub(crate) fn declarations(document: &[u8]) -> Result<String, HostError> {
    let mut out = Bytes {
        ptr: ptr::null(),
        len: 0,
    };
    // SAFETY: The bridge reads the borrowed document during the call and writes `out` only on
    // a result of 0.
    match unsafe { zembed_declarations(document.into(), &raw mut out) } {
        0 => {}
        1 => return Err(HostError::Unsupported),
        _ => return Err(HostError::Limit),
    }
    let len = usize::try_from(out.len).map_err(|_| HostError::Limit)?;
    // SAFETY: On success the bridge wrote a live allocation of `len` bytes that this call owns.
    let text = String::from_utf8_lossy(unsafe { slice::from_raw_parts(out.ptr, len) }).into_owned();
    // SAFETY: The bridge allocated `out`, and nothing borrows it after the copy.
    unsafe { zembed_image_free(out) };
    Ok(text)
}

type Reader = unsafe extern "C" fn(*const c_void) -> f64;

/// The sandbox's clock and random sources, which every cell reads instead of the host's.
#[derive(Default)]
pub(crate) struct Journal {
    pub(crate) clock: Option<crate::Clock>,
    pub(crate) random: Option<crate::Random>,
}

// A panicking source reads as zero in the engine instead of unwinding across the bridge.
fn read(context: *const c_void, pick: fn(&Journal) -> Option<f64>) -> f64 {
    // SAFETY: The handle keeps the Journal alive while its cell can call this reader.
    let journal = unsafe { &*context.cast::<Journal>() };
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| pick(journal)))
        .ok()
        .flatten()
        .unwrap_or(f64::NAN)
}

unsafe extern "C" fn wall(context: *const c_void) -> f64 {
    read(context, |j| j.clock.as_ref().map(|c| (c.wall)()))
}

unsafe extern "C" fn monotonic(context: *const c_void) -> f64 {
    read(context, |j| j.clock.as_ref().map(|c| (c.monotonic)()))
}

unsafe extern "C" fn number(context: *const c_void) -> f64 {
    read(context, |j| j.random.as_ref().map(crate::Random::draw))
}

/// Fill `bytes` from the system's entropy, as the engine seeds `Math.random`.
#[cfg(feature = "web")]
pub(crate) fn entropy(bytes: &mut [u8]) -> bool {
    // SAFETY: The bridge writes only within the borrowed slice during this call.
    unsafe { zembed_entropy((&*bytes).into()) }
}

// SAFETY: The engine owns its buffers and retains no thread-local references. Access stays exclusive.
unsafe impl Send for Handle {}

impl Drop for Handle {
    fn drop(&mut self) {
        // SAFETY: Only successful constructors create a handle, and it cannot be copied.
        unsafe { zembed_close(self.0) };
    }
}

impl Handle {
    #[cfg(feature = "web")]
    pub(crate) fn host(&self) -> Arc<Adapter> {
        Arc::clone(&self.3)
    }

    #[cfg(feature = "web")]
    pub(crate) fn set_host(&mut self, host: Arc<Adapter>) {
        if Arc::ptr_eq(&host, &self.3) {
            return;
        }
        // SAFETY: No callback runs while this handle has exclusive access between turns.
        // The new Arc owns the stable context until the next rebind or close.
        unsafe { zcc_set_host(self.0, Arc::as_ptr(&host).cast_mut().cast(), answer) };
        self.3 = host;
    }

    /// Bind the sandbox's sources. The handle keeps them alive until the next bind or close.
    pub(crate) fn journal(&mut self, journal: Option<&Arc<Journal>>) {
        let Some(journal) = journal else { return };
        let (clock, random) = (journal.clock.is_some(), journal.random.is_some());
        // SAFETY: The handle owns the cell exclusively and retains the Journal it points to.
        unsafe {
            zembed_journal(
                self.0,
                Arc::as_ptr(journal).cast(),
                clock.then_some(wall as Reader),
                clock.then_some(monotonic as Reader),
                random.then_some(number as Reader),
            );
        }
        self.1 = Some(Arc::clone(journal));
    }

    pub(crate) fn share(&mut self) -> Result<Tree, Error> {
        // SAFETY: Exclusive access keeps the cell live. The bridge retains the tree before
        // returning, so neither closing this cell nor a later turn invalidates it.
        let tree = unsafe { zembed_share(self.0) };
        if tree.is_null() {
            return Err(Error::Open);
        }
        Ok(Tree(tree, self.2.clone()))
    }

    fn bind(
        ptr: *mut c_void,
        spare: Option<Self>,
        image: Image,
        #[cfg(feature = "web")] host: Adapter,
    ) -> Self {
        #[cfg(feature = "web")]
        let host = Arc::new(host);
        #[cfg(feature = "web")]
        // SAFETY: The Arc keeps the callback context stable until after zembed_close.
        // The callback only borrows its context and the handle owns this cell exclusively.
        unsafe {
            zcc_set_host(ptr, Arc::as_ptr(&host).cast_mut().cast(), answer);
        }
        match spare {
            Some(old) if old.0 == ptr => {
                #[cfg(feature = "web")]
                let old = {
                    let mut reused = old;
                    reused.3 = host;
                    reused
                };
                old
            }
            _ => Self(
                ptr,
                None,
                image,
                #[cfg(feature = "web")]
                host,
            ),
        }
    }

    pub(crate) fn open(
        spare: Option<Self>,
        limits: Limits,
        image: Image,
        #[cfg(feature = "web")] host: Adapter,
    ) -> Result<Self, Error> {
        #[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
        HOST.get().ok_or(Error::Open)?;
        let mut ptr = spare.as_ref().map_or(ptr::null_mut(), |s| s.0);
        // SAFETY: The optional cell remains exclusively owned until reuse or replacement. The
        // cell borrows the image, which the returned handle keeps alive.
        if unsafe { zembed_open(&raw mut ptr, limits, image_bytes(image.as_ref())) } != 0 {
            return Err(Error::Open);
        }
        Ok(Self::bind(
            ptr,
            spare,
            image,
            #[cfg(feature = "web")]
            host,
        ))
    }

    pub(crate) fn isolated(memory: u32, fuel: u64, image: Image) -> Result<Self, Error> {
        // SAFETY: A non-null return transfers one fresh cell to this handle until Drop. The
        // cell borrows the image, which the handle keeps alive.
        let ptr = unsafe { zembed_isolated(memory, fuel, image_bytes(image.as_ref())) };
        if ptr.is_null() {
            return Err(Error::Open);
        }
        Ok(Self::bind(
            ptr,
            None,
            image,
            #[cfg(feature = "web")]
            Adapter::default(),
        ))
    }

    pub(crate) fn limit(&self) -> Result<Option<crate::sandbox::Limit>, Error> {
        // SAFETY: The live handle remains borrowed throughout this read-only call.
        match unsafe { zembed_limit(self.0) } {
            0 => Ok(None),
            1 => Ok(Some(crate::sandbox::Limit::Fuel)),
            2 => Ok(Some(crate::sandbox::Limit::MemoryBytes)),
            _ => Err(Error::InvalidReport),
        }
    }

    pub(crate) fn init_session(&mut self, context: &str) -> Result<(), Error> {
        // SAFETY: The fresh handle exclusively consumes the borrowed context during this call.
        if unsafe { zembed_session(self.0, context.as_bytes().into()) } != 0 {
            return Err(Error::SessionUnavailable);
        }
        Ok(())
    }

    pub(crate) fn idle(&self) -> bool {
        // SAFETY: The handle remains live and the shared borrow excludes writes.
        unsafe { zembed_idle(self.0) == 1 }
    }

    pub(crate) fn turn(
        &mut self,
        source: &str,
        language: Language,
        limits: Limits,
        grants: &str,
    ) -> Result<Status, Error> {
        let mut code = -1;
        // SAFETY: The exclusive cell compiles the borrowed source and writes one status on success.
        let rc = unsafe {
            zembed_turn(
                self.0,
                &raw mut code,
                u32::from(language == Language::Ts),
                source.as_bytes().into(),
                limits.max_checks,
                limits.slice,
                grants.as_bytes().into(),
            )
        };
        if rc != 0 {
            return Err(Error::SessionUnavailable);
        }
        status(code)
    }

    pub(crate) fn spawn(
        &mut self,
        source: &str,
        language: Language,
        context: &str,
    ) -> Result<Status, Error> {
        let mut code = -1;
        // SAFETY: The cell copies the source and consumes the context before returning.
        let rc = unsafe {
            zembed_spawn(
                self.0,
                &raw mut code,
                u32::from(language == Language::Ts),
                context.as_bytes().into(),
                source.as_bytes().into(),
            )
        };
        if rc != 0 {
            return Err(Error::Open);
        }
        status(code)
    }

    pub(crate) fn restore(
        snapshot: &[u8],
        limits: Limits,
        image: Image,
        session: bool,
        #[cfg(feature = "web")] host: Adapter,
    ) -> Result<(Self, Status), Error> {
        #[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
        HOST.get().ok_or(Error::Restore)?;
        let mut ptr = ptr::null_mut();
        let mut code = -1;
        // SAFETY: Cell.thaw copies source and engine data into its own buffers. The cell
        // borrows the image, which the returned handle keeps alive.
        let rc = unsafe {
            zembed_restore(
                &raw mut ptr,
                &raw mut code,
                limits,
                image_bytes(image.as_ref()),
                snapshot.into(),
                session.into(),
            )
        };
        match rc {
            0 => {}
            -2 => return Err(Error::StaleSnapshot),
            _ => return Err(Error::Restore),
        }
        Ok((
            Self::bind(
                ptr,
                None,
                image,
                #[cfg(feature = "web")]
                host,
            ),
            status(code)?,
        ))
    }

    pub(crate) fn deterministic(&mut self, seed: u64, started_at: f64) -> Result<(), Error> {
        // SAFETY: The call has exclusive access to a cell that has not started.
        let rc = unsafe { zembed_deterministic(self.0, seed, started_at) };
        if rc != 0 {
            return Err(Error::Limit);
        }
        Ok(())
    }

    pub(crate) fn advance(&mut self, now: f64) {
        // SAFETY: The call has exclusive access to the cell.
        unsafe { zembed_advance(self.0, now) }
    }

    pub(crate) fn settle(&mut self, id: u32, json: &str, failed: bool) -> Result<Status, Error> {
        let mut code = -1;
        // SAFETY: The call has exclusive access to the cell and borrows JSON for this call.
        let rc = unsafe {
            zembed_settle(
                self.0,
                &raw mut code,
                id,
                json.as_bytes().into(),
                failed.into(),
            )
        };
        if rc != 0 {
            return Err(Error::UnknownCall);
        }
        status(code)
    }

    pub(crate) fn proceed(&mut self) -> Result<Status, Error> {
        let mut code = -1;
        // SAFETY: The mutable handle excludes other operations until this step returns.
        if unsafe { zembed_proceed(self.0, &raw mut code) } != 0 {
            return Err(Error::NotPaused);
        }
        status(code)
    }

    pub(crate) fn report(&mut self, waiting: bool) -> Result<&[u8], Error> {
        let mut bytes = Bytes {
            ptr: ptr::null(),
            len: 0,
        };
        // SAFETY: The caller cannot step or drop this cell until the borrow ends.
        unsafe {
            if zembed_report(self.0, waiting.into(), &raw mut bytes) != 0 || bytes.len == 0 {
                return Err(Error::InvalidReport);
            }
            if bytes.len > 16 << 20 {
                return Err(Error::ReportLimit);
            }
            let Ok(len) = usize::try_from(bytes.len) else {
                return Err(Error::InvalidReport);
            };
            Ok(slice::from_raw_parts(bytes.ptr, len))
        }
    }

    pub(crate) fn snapshot(&mut self) -> Result<Vec<u8>, Error> {
        let mut len = 8 << 20;
        let mut bytes = Vec::with_capacity(len as usize);
        // SAFETY: The fixed writer initializes exactly the returned prefix, at most capacity.
        unsafe {
            if zembed_snapshot(self.0, bytes.as_mut_ptr(), &raw mut len) != 0 {
                return Err(Error::Snapshot);
            }
            bytes.set_len(len as usize);
        }
        bytes.shrink_to_fit();
        Ok(bytes)
    }
}
