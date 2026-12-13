//! The only unsafe boundary. Inputs never outlive a call. Reports borrow the owning handle.
#![expect(
    unsafe_code,
    reason = "The private native bridge calls the Zig cell's C ABI."
)]
use crate::{Error, Language, Limits, Status};
use std::{ffi::c_void, ptr, slice};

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
    fn zembed_start(
        out: *mut *mut c_void,
        state: *mut i32,
        limits: Limits,
        language: u32,
        context: Bytes,
        source: Bytes,
    ) -> i32;
    fn zembed_restore(
        out: *mut *mut c_void,
        state: *mut i32,
        limits: Limits,
        snapshot: Bytes,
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

pub(crate) struct Handle(*mut c_void);

// SAFETY: The engine owns its buffers and retains no thread-local references. Access stays exclusive.
unsafe impl Send for Handle {}

impl Drop for Handle {
    fn drop(&mut self) {
        // SAFETY: Only successful constructors create a handle, and it cannot be copied.
        unsafe { zembed_close(self.0) };
    }
}

impl Handle {
    pub(crate) fn start(
        spare: Option<Self>,
        source: &str,
        language: Language,
        limits: Limits,
        context: &str,
    ) -> Result<(Self, Status), Error> {
        #[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
        HOST.get().ok_or(Error::Open)?;
        let mut ptr = spare.as_ref().map_or(ptr::null_mut(), |s| s.0);
        let mut code = -1;
        // SAFETY: The cell copies the source and consumes the context before returning.
        let rc = unsafe {
            zembed_start(
                &raw mut ptr,
                &raw mut code,
                limits,
                u32::from(language == Language::Ts),
                context.as_bytes().into(),
                source.as_bytes().into(),
            )
        };
        if rc != 0 {
            return Err(Error::Open);
        }
        let handle = match spare {
            Some(old) if old.0 == ptr => old,
            _ => Self(ptr),
        };
        Ok((handle, status(code)?))
    }

    pub(crate) fn restore(snapshot: &[u8], limits: Limits) -> Result<(Self, Status), Error> {
        #[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
        HOST.get().ok_or(Error::Restore)?;
        let mut ptr = ptr::null_mut();
        let mut code = -1;
        // SAFETY: Cell.thaw copies source and engine data into its own buffers.
        if unsafe { zembed_restore(&raw mut ptr, &raw mut code, limits, snapshot.into()) } != 0 {
            return Err(Error::Restore);
        }
        Ok((Self(ptr), status(code)?))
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
            let len = usize::try_from(bytes.len).map_err(|_| Error::InvalidReport)?;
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
