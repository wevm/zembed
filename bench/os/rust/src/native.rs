//! Linux process counters and the in-process Python frame ABI.
use crate::Result;
use serde_json::{Value, json};
use std::{io, mem::MaybeUninit, ptr, slice, sync::Mutex};
use zembed::os::{
    HostError,
    files::{Commit, Files},
};

unsafe extern "C" {
    fn py_input() -> *mut u8;
    fn py_output() -> *const u8;
    fn py_start(len: u32) -> u32;
    fn py_resume(len: u32) -> u32;
}

pub(super) fn usage() -> io::Result<(i64, i64)> {
    let mut usage = MaybeUninit::uninit();
    // SAFETY: The kernel writes one rusage to exclusive storage on success.
    if unsafe { libc::getrusage(libc::RUSAGE_SELF, usage.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: The successful call initialized both counters and maxrss.
    let usage = unsafe { usage.assume_init() };
    let ns = |t: libc::timeval| t.tv_sec * 1_000_000_000 + t.tv_usec * 1000;
    Ok((
        ns(usage.ru_utime) + ns(usage.ru_stime),
        usage.ru_maxrss * 1024,
    ))
}

pub(super) fn python(fs: &Files, source: &str) -> Result<Value> {
    static MACHINE: Mutex<()> = Mutex::new(());
    let _guard = MACHINE.lock().map_err(|_| "Python bridge unavailable")?;
    let mut frame = json!({"argv": ["python", "-c", source]});
    // The guest reads numbers, appends empty bytes on open, appends the sum, then exits.
    for step in 0..4 {
        let input = serde_json::to_vec(&frame)?;
        let len = u32::try_from(input.len())?;
        assert!(len <= 256 << 10);
        // SAFETY: The lock owns both static buffers across the entire invocation.
        // Input never overlaps the Vec. Decode the bounded output before the next call.
        let reply: Value = unsafe {
            ptr::copy_nonoverlapping(input.as_ptr(), py_input(), input.len());
            let size = if step == 0 {
                py_start(len)
            } else {
                py_resume(len)
            };
            assert!((1..=1 << 20).contains(&size));
            serde_json::from_slice(slice::from_raw_parts(py_output(), size as usize))?
        };
        if reply["code"].is_u64() {
            return Ok(reply);
        }
        let path = reply["path"].as_str().ok_or("missing path")?.as_bytes();
        let result = match reply["kind"].as_str() {
            Some("read") => fs.read_file(path, None),
            Some("append") => {
                let data = reply["data"].as_str().ok_or("missing data")?;
                fs.append_file(path, data.as_bytes()).map(|commit| {
                    assert!(matches!(commit, Commit::Committed { .. }));
                    Vec::new()
                })
            }
            _ => return Err("unexpected Python request".into()),
        };
        let id = &reply["id"];
        frame = match result {
            Ok(bytes) => json!({"id": id, "status": "ok", "data": String::from_utf8(bytes)?}),
            Err(HostError::Denied) => json!({"id": id, "status": "denied"}),
            Err(error) => return Err(error.into()),
        };
    }
    Err("unexpected Python request count".into())
}
