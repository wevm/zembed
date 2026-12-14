//! Own the SQLite connection and scope each statement to its borrowed parameters.
#![expect(unsafe_code, reason = "This private boundary calls SQLite's C ABI.")]
use super::Error;
use std::{
    ffi::{CStr, c_char, c_void},
    ptr, slice,
};

type Handle = *mut c_void;

// SAFETY: These signatures follow sqlite3.h. SQLite owns both opaque handle types.
unsafe extern "C" {
    fn sqlite3_open_v2(path: *const c_char, db: *mut Handle, flags: i32, vfs: *const c_char)
    -> i32;
    fn sqlite3_close(db: Handle) -> i32;
    fn sqlite3_busy_timeout(db: Handle, ms: i32) -> i32;
    fn sqlite3_changes(db: Handle) -> i32;
    fn sqlite3_get_autocommit(db: Handle) -> i32;
    fn sqlite3_prepare_v2(
        db: Handle,
        sql: *const c_char,
        len: i32,
        statement: *mut Handle,
        tail: *mut *const c_char,
    ) -> i32;
    fn sqlite3_bind_blob(
        statement: Handle,
        index: i32,
        data: *const c_void,
        len: i32,
        destructor: Option<unsafe extern "C" fn(Handle)>,
    ) -> i32;
    fn sqlite3_bind_int64(statement: Handle, index: i32, value: i64) -> i32;
    fn sqlite3_step(statement: Handle) -> i32;
    fn sqlite3_column_count(statement: Handle) -> i32;
    fn sqlite3_column_type(statement: Handle, column: i32) -> i32;
    fn sqlite3_column_blob(statement: Handle, column: i32) -> *const u8;
    fn sqlite3_column_bytes(statement: Handle, column: i32) -> i32;
    fn sqlite3_finalize(statement: Handle) -> i32;
}

pub(super) struct Db(Handle);

// SAFETY: SQLite opens in serialized mode. One mutex guards all use after construction.
unsafe impl Send for Db {}

impl Drop for Db {
    fn drop(&mut self) {
        // SAFETY: No statement escapes query. SQLite also accepts null after an open failure.
        unsafe { sqlite3_close(self.0) };
    }
}

pub(super) enum Param<'a> {
    Blob(&'a [u8]),
    Int(u32),
}

fn check(code: i32) -> Result<(), Error> {
    match code {
        0 => Ok(()),
        19 => Err(Error::Conflict),
        _ => Err(Error::Uncertain),
    }
}

impl Db {
    pub(super) fn open(path: &CStr, create: bool) -> Result<Self, Error> {
        let mut db = Self(ptr::null_mut());
        // READWRITE and FULLMUTEX, with CREATE only at explicit provisioning.
        let flags = 0x0001_0002 | if create { 4 } else { 0 };
        // SAFETY: The terminated path and unique output slot live through open.
        check(unsafe { sqlite3_open_v2(path.as_ptr(), &raw mut db.0, flags, ptr::null()) })?;
        // SAFETY: Open succeeded and db retains sole ownership.
        check(unsafe { sqlite3_busy_timeout(db.0, 5000) })?;
        db.query(c"PRAGMA journal_mode=WAL", &[], |row| {
            // SAFETY: The pragma returns one text column. Compare its bytes before the next step.
            let wal = unsafe {
                let mode = sqlite3_column_blob(row.0, 0);
                !mode.is_null()
                    && sqlite3_column_bytes(row.0, 0) == 3
                    && slice::from_raw_parts(mode, 3) == b"wal"
            };
            wal.then_some(()).ok_or(Error::Uncertain)
        })?
        .ok_or(Error::Uncertain)?;
        db.execute(c"PRAGMA synchronous=FULL", &[])?;
        Ok(db)
    }

    pub(super) fn autocommit(&self) -> bool {
        // SAFETY: The journal mutex excludes concurrent operations on the open handle.
        unsafe { sqlite3_get_autocommit(self.0) != 0 }
    }

    pub(super) fn transaction<T>(
        &mut self,
        work: impl FnOnce(&mut Self) -> Result<T, Error>,
    ) -> Result<T, Error> {
        self.execute(c"BEGIN IMMEDIATE", &[])?;
        let result = work(self).and_then(|value| {
            self.execute(c"COMMIT", &[])?;
            Ok(value)
        });
        if result.is_err() {
            let _ = self.execute(c"ROLLBACK", &[]);
        }
        result
    }

    pub(super) fn execute(&mut self, sql: &CStr, args: &[Param<'_>]) -> Result<bool, Error> {
        self.query(sql, args, |_| Err::<(), _>(Error::Uncertain))?;
        // SAFETY: The exclusive borrow covers the write and its change count.
        Ok(unsafe { sqlite3_changes(self.0) } == 1)
    }

    pub(super) fn query<T>(
        &mut self,
        sql: &CStr,
        args: &[Param<'_>],
        read: impl FnOnce(&Row) -> Result<T, Error>,
    ) -> Result<Option<T>, Error> {
        let mut row = Row(ptr::null_mut());
        // SAFETY: SQLite copies the terminated SQL. The output slot belongs to row.
        check(unsafe {
            sqlite3_prepare_v2(self.0, sql.as_ptr(), -1, &raw mut row.0, ptr::null_mut())
        })?;
        if row.0.is_null() {
            return Err(Error::Uncertain);
        }
        for (index, arg) in (1..=i32::MAX).zip(args) {
            // SAFETY: With a null destructor SQLite borrows the bytes. Row finalizes before
            // args expire on all paths. Each length fits the signed SQLite argument.
            check(unsafe {
                match arg {
                    Param::Int(n) => sqlite3_bind_int64(row.0, index, i64::from(*n)),
                    Param::Blob(bytes) => sqlite3_bind_blob(
                        row.0,
                        index,
                        bytes.as_ptr().cast(),
                        i32::try_from(bytes.len()).map_err(|_| Error::Limit)?,
                        None,
                    ),
                }
            })?;
        }
        // SAFETY: The statement and all bindings are live until row drops.
        match unsafe { sqlite3_step(row.0) } {
            100 => {
                let value = read(&row)?;
                // SAFETY: The callback has released its borrow. Each query returns at most one row.
                if unsafe { sqlite3_step(row.0) } != 101 {
                    return Err(Error::Uncertain);
                }
                Ok(Some(value))
            }
            101 => Ok(None),
            code => check(code).and(Err(Error::Uncertain)),
        }
    }
}

pub(super) struct Row(Handle);

impl Drop for Row {
    fn drop(&mut self) {
        // SAFETY: This is the unique owner. Finalize accepts null on prepare failure.
        unsafe { sqlite3_finalize(self.0) };
    }
}

impl Row {
    pub(super) fn blob(&self, column: i32) -> Result<Option<&[u8]>, Error> {
        // SAFETY: The callback only runs on SQLITE_ROW. No step or conversion can invalidate
        // a nonempty BLOB until the callback returns. SQLite bounds the length by i32::MAX.
        unsafe {
            if !(0..sqlite3_column_count(self.0)).contains(&column) {
                return Err(Error::Uncertain);
            }
            match sqlite3_column_type(self.0, column) {
                5 => Ok(None),
                4 => {
                    let data = sqlite3_column_blob(self.0, column);
                    let len = sqlite3_column_bytes(self.0, column);
                    if data.is_null() || len <= 0 {
                        return Err(Error::Uncertain);
                    }
                    let len = usize::try_from(len).map_err(|_| Error::Uncertain)?;
                    Ok(Some(slice::from_raw_parts(data, len)))
                }
                _ => Err(Error::Uncertain),
            }
        }
    }
}
