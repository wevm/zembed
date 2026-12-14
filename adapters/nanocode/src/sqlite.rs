//! Private SQLite gate log for serialized mount jobs on a blocking host thread.
//! Nanocode 3bd6e6f9, core/gatelog/src/sqlite.rs and integrations/store-sqlite/src/lib.rs.
//! A separate reader runs the standalone tip query without a trip through the writer queue.
//! All owners must share the journal lock and finish each operation before the next one.

use nanocode_durability_core::{
    Settle, Sql, SqlAccess, SqlParam, SqlQuery, SqlRow, SqlSink, SqlStatement, StoreError,
    StoreFuture,
};
use nanocode_gatelog::{GateStore, SqlGates};
use nanocode_store_sqlite::{GATES, Sqlite, Synchronous};
use nanocode_sync::block_on;
use rusqlite::{Connection, OpenFlags, types::ValueRef};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// One dedicated mount log. Drop all workspace handles before closing or reopening it.
pub struct Home {
    gates: Arc<dyn GateStore>,
    host: Arc<Host>,
}

impl Home {
    /// Open Nanocode's sole-writer layout in an existing private directory.
    ///
    /// # Errors
    /// Return a store error if either connection or schema setup fails.
    pub fn open(dir: &Path) -> Result<Self, StoreError> {
        let path = dir.join(GATES);
        let wait = Duration::from_secs(10);
        let writer = Arc::new(Sqlite::waiting(&path, Synchronous::Full, wait)?);
        Self::attach(&path, wait, &writer).inspect_err(|_| {
            // The next open must not race the writer thread's WAL teardown.
            let _ = block_on(writer.close());
        })
    }

    fn attach(path: &Path, wait: Duration, writer: &Arc<Sqlite>) -> Result<Self, StoreError> {
        let reader = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)
            .map_err(|e| backend(&e))?;
        reader.busy_timeout(wait).map_err(|e| backend(&e))?;
        reader
            .execute_batch("PRAGMA cache_size=-256; PRAGMA mmap_size=0; PRAGMA query_only=ON;")
            .map_err(|e| backend(&e))?;
        let host = Arc::new(Host {
            writer: writer.clone(),
            reader: Mutex::new(Some(reader)),
        });
        let gates = Arc::new(block_on(SqlGates::sole(host.clone()))?);
        Ok(Self { gates, host })
    }

    /// Pass this store only to `Workspace::with_gates` for the same binding.
    pub fn store(&self) -> Arc<dyn GateStore> {
        self.gates.clone()
    }

    /// Release the reader and wait for the writer to close before another open.
    ///
    /// # Errors
    /// Refuse active owners and propagate writer shutdown errors.
    pub fn close(&mut self) -> Result<(), StoreError> {
        if Arc::get_mut(&mut self.gates).is_none() {
            return Err(backend("mount gate store still in use"));
        }
        self.host.reader.lock().map_err(|e| backend(&e))?.take();
        block_on(self.host.writer.close())
    }
}

struct Host {
    writer: Arc<Sqlite>,
    reader: Mutex<Option<Connection>>,
}

fn backend(error: &(impl ToString + ?Sized)) -> StoreError {
    StoreError::Backend(error.to_string())
}

impl Host {
    // Cache the statement only. Exhaust it on each call to release the WAL snapshot.
    fn tip(&self, sql: &str, params: [i64; 3], sink: &mut dyn SqlSink) -> Result<(), StoreError> {
        let reader = self.reader.lock().map_err(|e| backend(&e))?;
        let reader = reader
            .as_ref()
            .ok_or_else(|| backend("closed gate store"))?;
        let mut query = reader.prepare_cached(sql).map_err(|e| backend(&e))?;
        if !query.readonly() || query.column_count() != 5 {
            return Err(backend("unexpected gate tip query"));
        }
        let mut rows = query.query(params).map_err(|e| backend(&e))?;
        while let Some(row) = rows.next().map_err(|e| backend(&e))? {
            let mut columns = [None; 5];
            for (i, column) in columns.iter_mut().enumerate() {
                *column = match row.get_ref(i).map_err(|e| backend(&e))? {
                    ValueRef::Null => None,
                    ValueRef::Text(bytes) | ValueRef::Blob(bytes) => Some(bytes),
                    _ => return Err(backend("unexpected gate tip column")),
                };
            }
            sink.row(0, &columns)?;
        }
        Ok(())
    }
}

impl Sql for Host {
    fn stream<'a>(
        &'a self,
        access: SqlAccess,
        settle: Settle,
        operation: &'static str,
        statements: &'a [SqlQuery<'a>],
        sink: &'a mut dyn SqlSink,
    ) -> StoreFuture<'a, Result<(), StoreError>> {
        if let (SqlAccess::Read, Settle::Durable, "mws_tip", [query]) =
            (access, settle, operation, statements)
            && let [SqlParam::Int(key), SqlParam::Int(span), SqlParam::Int(tail)] = query.params[..]
        {
            return Box::pin(async move { self.tip(query.sql, [key, span, tail], sink) });
        }
        self.writer
            .stream(access, settle, operation, statements, sink)
    }

    fn transaction<'a>(
        &'a self,
        operation: &'static str,
        statements: &'a [SqlStatement<'a>],
    ) -> StoreFuture<'a, Result<Vec<Vec<SqlRow>>, StoreError>> {
        self.writer.transaction(operation, statements)
    }

    fn run<'a>(
        &'a self,
        access: SqlAccess,
        operation: &'static str,
        statements: &'a [SqlStatement<'a>],
    ) -> StoreFuture<'a, Result<Vec<Vec<SqlRow>>, StoreError>> {
        self.writer.run(access, operation, statements)
    }

    fn write<'a>(
        &'a self,
        settle: Settle,
        operation: &'static str,
        statements: &'a [SqlStatement<'a>],
    ) -> StoreFuture<'a, Result<Vec<Vec<SqlRow>>, StoreError>> {
        self.writer.write(settle, operation, statements)
    }

    fn binary_rows(&self) -> bool {
        self.writer.binary_rows()
    }

    fn row_bytes_max(&self) -> Option<u64> {
        self.writer.row_bytes_max()
    }

    fn call_bound(&self) -> Option<Duration> {
        self.writer.call_bound()
    }
}
