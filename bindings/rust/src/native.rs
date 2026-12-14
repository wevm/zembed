//! The only unsafe boundary. Inputs never outlive a call. Reports borrow the owning handle.
#![expect(
    unsafe_code,
    reason = "The private native bridge calls the Zig cell's C ABI."
)]
#[cfg(feature = "web")]
use crate::Sandbox;
use crate::os::{
    HostError, View,
    files::{Access, Request},
    mount, python,
    shell::AdvanceError,
};
use crate::{Error, Language, Limits, Status};
use std::sync::Arc;
use std::{ffi::c_void, ptr, slice};

// SAFETY: These signatures mirror the kernel bridge. No callback crosses the ABI.
unsafe extern "C" {
    fn jobs_new(fuel: f64, memory_bytes: u32) -> *mut c_void;
    fn jobs_limits(
        handle: *mut c_void,
        pipe: u32,
        output: u32,
        io: f64,
        read: u32,
        write: u32,
    ) -> u32;
    fn jobs_buffer(handle: *mut c_void) -> *mut u8;
    fn jobs_utilities(handle: *mut c_void);
    fn jobs_clock(handle: *mut c_void, granted: u32, timer_ms: u32) -> u32;
    fn jobs_start(handle: *mut c_void, len: u32) -> u32;
    fn jobs_next(handle: *mut c_void) -> u32;
    fn jobs_wake(handle: *mut c_void);
    fn jobs_state(handle: *mut c_void) -> *mut u8;
    fn jobs_reply(handle: *mut c_void, len: u32);
    fn jobs_complete(handle: *mut c_void, slot: u32, id: u32, tag: u32, len: u32) -> u32;
    fn jobs_cancel(handle: *mut c_void);
    fn jobs_free(handle: *mut c_void);
}

pub(crate) struct Job(*mut c_void);

// SAFETY: The job owns its buffers and has no thread-local state. Only exclusive borrows
// can advance or release it. The native bridge uses the thread-safe SMP allocator.
unsafe impl Send for Job {}

pub(crate) enum Frame<'a> {
    File(&'a [u8]),
    Network(&'a [u8]),
    Poll(&'a [u8], &'a mut [u8]),
    Terminal(&'a [u8]),
    Timer(&'a [u8]),
    Yield,
}

impl Drop for Job {
    fn drop(&mut self) {
        // SAFETY: The job uniquely owns this allocation and all frame borrows have ended.
        unsafe { jobs_free(self.0) }
    }
}

impl Job {
    const CAPACITY: u32 = 256 << 10;

    fn new(fuel: u64, memory: u32) -> Result<Self, HostError> {
        #[expect(
            clippy::cast_precision_loss,
            reason = "The machine caps fuel at ten billion."
        )]
        let fuel = fuel as f64;
        // SAFETY: The bridge accepts scalar limits and transfers ownership on success.
        let ptr = unsafe { jobs_new(fuel, memory) };
        if ptr.is_null() {
            return Err(HostError::Limit);
        }
        // SAFETY: The new job owns a writable 256 KiB buffer. Initialize even the unused tail.
        unsafe { jobs_buffer(ptr).write_bytes(0, Self::CAPACITY as usize) };
        Ok(Self(ptr))
    }

    pub(crate) fn utilities() -> Result<Self, HostError> {
        let job = Self::new(0, u32::MAX)?;
        // SAFETY: The fresh handle exclusively owns the buffer for the bounded registry frame.
        unsafe { jobs_utilities(job.0) };
        Ok(job)
    }

    pub(crate) fn start(
        fuel: u64,
        memory: u32,
        limits: crate::os::JobLimits,
        encode: impl FnOnce(&mut [u8]) -> Result<u32, HostError>,
    ) -> Result<Self, HostError> {
        let mut job = Self::new(fuel, memory)?;
        let ptr = job.0;
        // SAFETY: Only scalar limits reach the new handle before admission.
        let status = unsafe {
            jobs_limits(
                ptr,
                limits.pipe,
                limits.output,
                f64::from(limits.io),
                u32::from(limits.read),
                u32::from(limits.write),
            )
        };
        if status != 0 {
            return Err(HostError::Limit);
        }
        let granted = limits.clock && !cfg!(all(target_arch = "wasm32", target_os = "unknown"));
        // SAFETY: The fresh handle remains exclusive and the clock settings are scalars.
        if unsafe { jobs_clock(ptr, u32::from(granted), limits.timer_ms) } != 0 {
            return Err(HostError::Limit);
        }
        let len = encode(job.buffer())?;
        if len > Self::CAPACITY {
            return Err(HostError::Limit);
        }
        // SAFETY: The exclusive buffer borrow ended and len fits the allocation.
        match unsafe { jobs_start(ptr, len) } {
            0 => Ok(job),
            1 => Err(HostError::Unsupported),
            2 => Err(HostError::NotFound),
            3 => Err(HostError::Limit),
            4 => Err(HostError::Denied),
            _ => Err(HostError::Driver(Error::InvalidReport)),
        }
    }

    pub(crate) fn buffer(&mut self) -> &mut [u8] {
        // SAFETY: The initialized buffer belongs exclusively to this job until the next call.
        unsafe { slice::from_raw_parts_mut(jobs_buffer(self.0), Self::CAPACITY as usize) }
    }

    pub(crate) fn next(&mut self) -> Result<Frame<'_>, HostError> {
        // SAFETY: Exclusive access prevents a frame from surviving the next poll.
        match unsafe { jobs_next(self.0) } {
            0 => Ok(Frame::Terminal(self.buffer())),
            1 => {
                // SAFETY: The job has an active poll and no other borrowed frame.
                let ptr = unsafe { jobs_state(self.0) };
                if ptr.is_null() {
                    return Err(HostError::Driver(Error::InvalidReport));
                }
                // SAFETY: Each poll lends one initialized 64 KiB slot, disjoint from the buffer.
                // Both borrows end before another operation can change the current slot.
                let state = unsafe { slice::from_raw_parts_mut(ptr, 65536) };
                Ok(Frame::Poll(self.buffer(), state))
            }
            3 => Ok(Frame::File(self.buffer())),
            4 => Ok(Frame::Yield),
            5 => Ok(Frame::Network(self.buffer())),
            6 => Ok(Frame::Timer(self.buffer())),
            _ => Err(HostError::Driver(Error::InvalidReport)),
        }
    }

    pub(crate) fn wake(&mut self) {
        // SAFETY: The job remains live and exclusive after the timer frame borrow ends.
        unsafe { jobs_wake(self.0) };
    }

    pub(crate) fn reply(&mut self, len: u32) -> Result<(), HostError> {
        if len > Self::CAPACITY {
            return Err(HostError::Limit);
        }
        // SAFETY: The job owns len initialized bytes. No poll borrow remains.
        unsafe { jobs_reply(self.0, len) };
        Ok(())
    }

    pub(crate) fn complete(
        &mut self,
        slot: u32,
        id: u32,
        tag: u32,
        data: &[u8],
    ) -> Result<(), HostError> {
        let len = u32::try_from(data.len()).map_err(|_overflow| HostError::Limit)?;
        self.buffer()
            .get_mut(..data.len())
            .ok_or(HostError::Limit)?
            .copy_from_slice(data);
        // SAFETY: The buffer borrow ended. The bridge checks the pending slot, id and tag.
        if unsafe { jobs_complete(self.0, slot, id, tag, len) } != 0 {
            return Err(HostError::Driver(Error::InvalidReport));
        }
        Ok(())
    }

    pub(crate) fn cancel(&mut self) {
        // SAFETY: The exclusive job borrow outlives the cancellation request.
        unsafe { jobs_cancel(self.0) }
    }
}

pub(crate) const PY_INPUT: u32 = 256 << 10;

// SAFETY: The pointers and 32-bit frame lengths match src/python/bridge.zig.
unsafe extern "C" {
    fn py_input() -> *mut u8;
    fn py_start(len: u32) -> u32;
    fn py_resume(len: u32) -> u32;
    fn py_output() -> *const u8;
}

pub(crate) fn run_python(
    view: &View,
    input: &python::Command<'_>,
    script: Option<&mut mount::Script<'_>>,
) -> Result<python::Output, HostError> {
    // A synchronous worker can reenter Python on this thread while it owns the bridge.
    thread_local! { static ACTIVE: std::cell::RefCell<()> = const { std::cell::RefCell::new(()) }; }
    ACTIVE.with(|active| {
        let _run = active.try_borrow_mut().map_err(|_| HostError::Limit)?;
        drive_python(view, input, script)
    })
}

fn drive_python(
    view: &View,
    input: &python::Command<'_>,
    mut script: Option<&mut mount::Script<'_>>,
) -> Result<python::Output, HostError> {
    // The interpreter and both frames belong to one run, including every file suspension.
    static LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _guard = LOCK
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    view.js
        .shared
        .check()
        .map_err(|_closed| HostError::Closed)?;

    // SAFETY: The lock grants exclusive access to the static input until the run ends.
    // Initialize the whole frame before exposing its bytes to Rust.
    let buffer = unsafe {
        let bytes = py_input();
        bytes.write_bytes(0, PY_INPUT as usize);
        bytes
    };
    let exchange = |send: unsafe extern "C" fn(u32) -> u32, len: u32| {
        // SAFETY: The writer ended its borrow and filled exactly len bytes within the frame.
        let size = unsafe { send(len) };
        if size == 0 || size > 1 << 20 {
            return Err(HostError::Limit);
        }
        // SAFETY: The bridge promises size initialized bytes until the next call. Decode
        // into owned strings while the lock excludes all other calls.
        let bytes = unsafe { slice::from_raw_parts(py_output(), size as usize) };
        serde_json::from_slice(bytes).map_err(|_json| HostError::Driver(Error::InvalidReport))
    };
    let frame = || {
        // SAFETY: Each writer borrows the full initialized input only until encoding ends.
        unsafe { slice::from_raw_parts_mut(buffer, PY_INPUT as usize) }
    };
    let mut step = exchange(py_start, encode(frame(), input)?)?;
    // Each file call consumes guest fuel in the interpreter.
    for _ in 0..=input.fuel.ok_or(HostError::Limit)? {
        match step {
            python::Step::Done(output) => return Ok(output),
            python::Step::File(request) => {
                let reply = request.answer(&view.fs, script.as_deref_mut())?;
                step = exchange(py_resume, encode(frame(), &reply)?)?;
            }
        }
    }
    Err(HostError::Limit)
}

fn encode(buffer: &mut [u8], value: &impl serde::Serialize) -> Result<u32, HostError> {
    let mut writer = std::io::Cursor::new(buffer);
    serde_json::to_writer(&mut writer, value).map_err(|_full| HostError::Limit)?;
    u32::try_from(writer.position()).map_err(|_overflow| HostError::Limit)
}

// SAFETY: The fixed-width arguments match src/recovery/bridge.zig.
unsafe extern "C" {
    fn recovery_run(
        buffer: *mut u8,
        op: u32,
        head_len: u32,
        input_len: u32,
        fuel: u32,
        grants: u32,
    ) -> u32;
}

pub(crate) fn recover<'a>(
    buffer: &'a mut [u8],
    op: crate::recovery::Op,
    head_len: u32,
    input_len: u32,
    options: crate::recovery::Options<'_>,
) -> Result<&'a [u8], crate::recovery::Error> {
    use crate::recovery::{CAPACITY, Error, MAX_HEAD};
    if buffer.len() != CAPACITY as usize || head_len.saturating_add(input_len) > MAX_HEAD {
        return Err(Error::Storage);
    }
    // SAFETY: The bridge borrows this exclusive CAPACITY-byte buffer until return. It validates
    // both lengths before indexing. The checked output slice cannot outlive the borrow.
    let status = unsafe {
        recovery_run(
            buffer.as_mut_ptr(),
            op as u32,
            head_len,
            input_len,
            options.fuel,
            options.grants,
        )
    };
    match status {
        0 => {
            let Some((size, bytes)) = buffer.split_first_chunk::<4>() else {
                return Err(Error::Storage);
            };
            let len = u32::from_le_bytes(*size);
            if len > MAX_HEAD || (len == 0 && op != crate::recovery::Op::GetPythonFile) {
                return Err(Error::Storage);
            }
            bytes.get(..len as usize).ok_or(Error::Storage)
        }
        1 => Err(Error::Invalid),
        2 => Err(Error::NotFound),
        3 => Err(Error::Busy),
        4 => Err(Error::OwnershipLost),
        5 => Err(Error::NotCheckpointable),
        6 => Err(Error::PermissionDenied),
        8 => Err(Error::Limited),
        _ => Err(Error::Storage),
    }
}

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
}

#[repr(C)]
struct Reserve {
    context: *mut c_void,
    allocate: unsafe extern "C" fn(*mut c_void, u32) -> *mut u8,
}

enum Output<'a> {
    Owned(&'a mut Vec<u8>),
    Borrowed(&'a mut [u8]),
}

unsafe extern "C" fn reserve(context: *mut c_void, len: u32) -> *mut u8 {
    // SAFETY: Volume::invoke lends its output exclusively until zfs_call returns.
    let output = unsafe { &mut *context.cast::<Output<'_>>() };
    match output {
        Output::Owned(data) => {
            if data.try_reserve_exact(len as usize).is_err() {
                return ptr::null_mut();
            }
            data.as_mut_ptr()
        }
        Output::Borrowed(buffer) if len as usize <= buffer.len() => buffer.as_mut_ptr(),
        Output::Borrowed(_) => ptr::null_mut(),
    }
}

// SAFETY: The pointer and length pairs match src/net/bridge.zig.
unsafe extern "C" {
    fn znet_plan(input: *const u8, len: u32, out: *mut u8, cap: u32) -> u32;
}

pub(crate) fn plan(input: &[u8]) -> Option<Vec<u8>> {
    let len = u32::try_from(input.len()).ok()?;
    if len > 4 << 20 {
        return None;
    }
    // A relative location can expand the original URL. Reserve space for the plan fields too.
    let cap = (len * 2 + 65536).min(4 << 20);
    let mut out = vec![0; cap as usize];
    // SAFETY: Both slices stay live and disjoint. Zig writes at most cap bytes and retains none.
    let used = unsafe { znet_plan(input.as_ptr(), len, out.as_mut_ptr(), cap) };
    if !(1..=cap).contains(&used) {
        return None;
    }
    out.truncate(used as usize);
    Some(out)
}

// SAFETY: Signatures match src/mount/bridge.zig and src/files/bridge.zig.
unsafe extern "C" {
    fn zfs_mount_reply(op: u32, ptr: *const u8, len: u32) -> u32;
    fn zfs_mount_check(
        path: *const u8,
        len: u32,
        op: u32,
        rights: u32,
        size: u32,
        limit: u32,
        revision: u32,
    ) -> u32;
    fn zfs_store(path: *const std::ffi::c_char, key: *const u8, out: *mut *mut c_void) -> u32;
    fn zfs_store_close(handle: *mut c_void);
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
    fn zfs_close(handle: *mut c_void);
    fn zsh_registered(ptr: *const u8, len: u32) -> u32;
    fn zsh_call(handle: *mut c_void, ptr: *const u8, len: u32) -> *const RawReply;
    fn zsh_step(input: *const u8, len: u32, out: *mut u8, cap: u32) -> i32;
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
    ) -> *const RawReply;
}

pub(crate) fn shell_registered(name: &str) -> bool {
    let Ok(len) = u32::try_from(name.len()) else {
        return false;
    };
    // SAFETY: The registry only reads the borrowed UTF-8 bytes during this call.
    unsafe { zsh_registered(name.as_ptr(), len) == 1 }
}

pub(crate) fn shell_step(input: &[u8]) -> Result<Vec<u8>, AdvanceError> {
    const CAP: u32 = 5 << 20;
    let len = u32::try_from(input.len()).map_err(|_| AdvanceError::Host(HostError::Limit))?;
    let mut out = vec![0; CAP as usize];
    // SAFETY: Input and output stay live and disjoint. Zig retains neither and writes at most CAP.
    let status = unsafe { zsh_step(input.as_ptr(), len, out.as_mut_ptr(), CAP) };
    let used = match status {
        -2 => return Err(AdvanceError::Host(HostError::Denied)),
        -3 => return Err(AdvanceError::Host(HostError::Limit)),
        -4 => return Err(AdvanceError::Host(HostError::Unsupported)),
        -5 => return Err(AdvanceError::Host(HostError::Syntax)),
        1.. => usize::try_from(status).map_err(|_| AdvanceError::Invalid)?,
        _ => return Err(AdvanceError::Invalid),
    };
    if used > out.len() {
        return Err(AdvanceError::Invalid);
    }
    out.truncate(used);
    Ok(out)
}

pub(crate) fn mount_check(
    path: &str,
    op: mount::Op,
    bytes: &[u8],
    revision: Option<u32>,
    grants: mount::Grants,
) -> Result<(), mount::Error> {
    use mount::Error;
    let len = u32::try_from(path.len()).map_err(|_| Error::Limit)?;
    let size = u32::try_from(bytes.len()).map_err(|_| Error::Limit)?;
    // SAFETY: The guard only reads len bytes of this live immutable string and retains no pointer.
    let status = unsafe {
        zfs_mount_check(
            path.as_ptr(),
            len,
            op as u32,
            u32::from(grants.rights()),
            size,
            grants.max_bytes,
            revision.unwrap_or(0),
        )
    };
    mount_status(status)
}

pub(crate) fn mount_reply(op: mount::Op, bytes: &[u8]) -> Result<(), mount::Error> {
    let len = u32::try_from(bytes.len()).map_err(|_| mount::Error::Limit)?;
    // SAFETY: The guard borrows only these len immutable bytes for this call.
    mount_status(unsafe { zfs_mount_reply(op as u32, bytes.as_ptr(), len) })
}

fn mount_status(status: u32) -> Result<(), mount::Error> {
    use mount::Error;
    match status {
        0 => Ok(()),
        1 => Err(Error::Denied),
        2 => Err(Error::Invalid),
        3 => Err(Error::Limit),
        _ => Err(Error::Unsupported),
    }
}

fn check(status: u32) -> Result<(), HostError> {
    Err(match status {
        0 => return Ok(()),
        4 => HostError::Denied,
        5 => HostError::Limit,
        6 => HostError::InvalidPath,
        7 => HostError::InvalidRange,
        8 => HostError::InvalidText,
        10 => HostError::NotFound,
        11 => HostError::Syntax,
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

pub(crate) struct Volume(*mut c_void, Option<Store>);

// SAFETY: Ownership moves exclusively. The volume retains no caller buffers or callbacks.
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
}

impl Volume {
    pub(crate) fn open() -> Result<Self, HostError> {
        // SAFETY: Open takes no inputs and transfers ownership on success.
        let handle = unsafe { zfs_open() };
        if handle.is_null() {
            return Err(HostError::Limit);
        }
        Ok(Self(handle, None))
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

    pub(crate) fn shell(&mut self, request: &[u8]) -> Result<&[u8], HostError> {
        if self.1.is_some() {
            return Err(HostError::Unsupported);
        }
        let len = u32::try_from(request.len()).map_err(|_overflow| HostError::Limit)?;
        // SAFETY: The exclusive handle owns the reply. The input lives through the call.
        let raw = unsafe { &*zsh_call(self.0, request.as_ptr(), len) };
        check(raw.status)?;
        if raw.len == 0 || raw.data.is_null() || raw.len as usize > isize::MAX as usize {
            return Err(HostError::Driver(Error::InvalidReport));
        }
        // SAFETY: The volume owns len initialized bytes until the next exclusive call.
        Ok(unsafe { slice::from_raw_parts(raw.data, raw.len as usize) })
    }

    fn invoke(
        &mut self,
        access: &Access,
        r: Request<'_>,
        mut output: Output<'_>,
    ) -> Result<&RawReply, HostError> {
        // Stored owners snapshot and publish. Only private branches import and diff.
        if self.1.is_some() && !matches!(r.op, 0 | 2..=10 | 16..=24 | 40 | 43 | 44) {
            return Err(HostError::Unsupported);
        }
        let len = |s: &[u8]| u32::try_from(s.len()).map_err(|_overflow| HostError::Limit);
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
                    context: ptr::from_mut(&mut output).cast(),
                    allocate: reserve,
                },
                r.retry.map_or(ptr::null(), |x| x.stream.as_ptr()),
                len(r.retry.map_or(&[], |x| x.stream.as_bytes()))?,
                r.retry.map_or(0, |x| x.sequence),
            )
        };
        if raw.status > 3 && raw.status != 16 {
            check(raw.status)?;
        }
        Ok(raw)
    }

    pub(crate) fn read_into(
        &mut self,
        access: &Access,
        r: Request<'_>,
        buffer: &mut [u8],
    ) -> Result<u32, HostError> {
        let raw = self.invoke(access, r, Output::Borrowed(buffer))?;
        let dest = buffer
            .get_mut(..raw.len as usize)
            .ok_or(HostError::Driver(Error::InvalidReport))?;
        if !dest.is_empty() && raw.data != dest.as_ptr() {
            if raw.data.is_null() {
                return Err(HostError::Driver(Error::InvalidReport));
            }
            // SAFETY: Split reads already filled dest. A contiguous span borrows dest.len()
            // initialized bytes from the locked volume, disjoint from the caller's slice.
            dest.copy_from_slice(unsafe { slice::from_raw_parts(raw.data, dest.len()) });
        }
        Ok(raw.len)
    }

    pub(crate) fn call(&mut self, access: &Access, r: Request<'_>) -> Result<Reply, HostError> {
        let mut data = Vec::new();
        let raw = self.invoke(access, r, Output::Owned(&mut data))?;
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
pub(crate) fn monotonic() -> Option<std::time::Duration> {
    std::time::Duration::try_from_secs_f64((HOST.get()?.monotonic_ms)() / 1000.0).ok()
}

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
    fn zembed_open(out: *mut *mut c_void, limits: Limits) -> i32;
    fn zembed_isolated(memory: u32, fuel: u64) -> *mut c_void;
    fn zembed_limit(cell: *const c_void) -> u32;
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
    ) -> i32;
    fn zembed_idle(cell: *const c_void) -> i32;
    fn zembed_restore(
        out: *mut *mut c_void,
        state: *mut i32,
        limits: Limits,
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
        1 => Ok(Status::Done),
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
        // SAFETY: The handle owns the shared sandbox for the entire synchronous call.
        // Zig supplies exactly len initialized bytes. The borrow ends before writing output.
        let bytes = unsafe {
            let host = &*ctx.cast::<Sandbox>();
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

pub(crate) struct Handle(*mut c_void, #[cfg(feature = "web")] Arc<Sandbox>);

// SAFETY: The engine owns its buffers and retains no thread-local references. Access stays exclusive.
unsafe impl Send for Handle {}

impl Drop for Handle {
    fn drop(&mut self) {
        // SAFETY: Only successful constructors create a handle, and it cannot be copied.
        unsafe { zembed_close(self.0) };
    }
}

impl Handle {
    fn bind(ptr: *mut c_void, spare: Option<Self>, #[cfg(feature = "web")] host: Sandbox) -> Self {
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
                    reused.1 = host;
                    reused
                };
                old
            }
            _ => Self(
                ptr,
                #[cfg(feature = "web")]
                host,
            ),
        }
    }

    pub(crate) fn open(
        spare: Option<Self>,
        limits: Limits,
        #[cfg(feature = "web")] host: Sandbox,
    ) -> Result<Self, Error> {
        #[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
        HOST.get().ok_or(Error::Open)?;
        let mut ptr = spare.as_ref().map_or(ptr::null_mut(), |s| s.0);
        // SAFETY: The optional cell remains exclusively owned until reuse or replacement.
        if unsafe { zembed_open(&raw mut ptr, limits) } != 0 {
            return Err(Error::Open);
        }
        Ok(Self::bind(
            ptr,
            spare,
            #[cfg(feature = "web")]
            host,
        ))
    }

    pub(crate) fn isolated(memory: u32, fuel: u64) -> Result<Self, Error> {
        // SAFETY: A non-null return transfers one fresh cell to this handle until Drop.
        let ptr = unsafe { zembed_isolated(memory, fuel) };
        if ptr.is_null() {
            return Err(Error::Open);
        }
        Ok(Self::bind(
            ptr,
            None,
            #[cfg(feature = "web")]
            Sandbox::default(),
        ))
    }

    pub(crate) fn limit(&self) -> Result<Option<crate::os::Limit>, Error> {
        // SAFETY: The live handle remains borrowed throughout this read-only call.
        match unsafe { zembed_limit(self.0) } {
            0 => Ok(None),
            1 => Ok(Some(crate::os::Limit::Fuel)),
            2 => Ok(Some(crate::os::Limit::MemoryBytes)),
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
        session: bool,
        #[cfg(feature = "web")] host: Sandbox,
    ) -> Result<(Self, Status), Error> {
        #[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
        HOST.get().ok_or(Error::Restore)?;
        let mut ptr = ptr::null_mut();
        let mut code = -1;
        // SAFETY: Cell.thaw copies source and engine data into its own buffers.
        if unsafe {
            zembed_restore(
                &raw mut ptr,
                &raw mut code,
                limits,
                snapshot.into(),
                session.into(),
            )
        } != 0
        {
            return Err(Error::Restore);
        }
        Ok((
            Self::bind(
                ptr,
                None,
                #[cfg(feature = "web")]
                host,
            ),
            status(code)?,
        ))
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
