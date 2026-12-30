// The calls of `sdk.Sqlite`, which `abi.c` includes. A library built with `-DZEMBED_SQLITE` links
// the host's sqlite3, as Zig's does with `-Dsqlite`. Any other opens no path, and these functions
// only satisfy the linker.
#ifdef ZEMBED_SQLITE
typedef struct sqlite3 sqlite3;
typedef struct sqlite3_stmt sqlite3_stmt;
int sqlite3_open_v2(const char *, sqlite3 **, int, const char *);
int sqlite3_close(sqlite3 *);
int sqlite3_exec(sqlite3 *, const char *, void *, void *, char **);
int sqlite3_prepare_v2(sqlite3 *, const char *, int, sqlite3_stmt **, const char **);
int sqlite3_finalize(sqlite3_stmt *);
int sqlite3_step(sqlite3_stmt *);
int sqlite3_reset(sqlite3_stmt *);
int sqlite3_changes(sqlite3 *);
int sqlite3_bind_blob(sqlite3_stmt *, int, const void *, int, void *);
int sqlite3_bind_int64(sqlite3_stmt *, int, int64_t);
int sqlite3_bind_parameter_count(sqlite3_stmt *);
int64_t sqlite3_column_int64(sqlite3_stmt *, int);
const void *sqlite3_column_blob(sqlite3_stmt *, int);
int sqlite3_column_bytes(sqlite3_stmt *, int);
int sqlite3_column_type(sqlite3_stmt *, int);

#define DB(address) ((sqlite3 *)(uintptr_t)(address))
#define STMT(address) ((sqlite3_stmt *)(uintptr_t)(address))

// Blood's strings end without a zero byte.
static char *sql_text(const uint8_t *text, size_t len) {
  char *copy = malloc(len + 1);
  if (copy == NULL) return NULL;
  if (len != 0) memcpy(copy, text, len);
  copy[len] = 0;
  return copy;
}

uint64_t zbs_sql_open(const uint8_t *path, size_t len) {
  char *name = sql_text(path, len);
  if (name == NULL) return 0;
  sqlite3 *db = NULL;
  // Read, write and create.
  int code = sqlite3_open_v2(name, &db, 6, NULL);
  free(name);
  if (code == 0) return address_of(db);
  if (db != NULL) sqlite3_close(db);
  return 0;
}

// A statement left open here would keep the connection and its locks.
void zbs_sql_close(uint64_t db) {
  if (sqlite3_close(DB(db)) != 0) abort();
}

uint32_t zbs_sql_exec(uint64_t db, const uint8_t *sql, size_t len) {
  char *text = sql_text(sql, len);
  if (text == NULL) return 0;
  int code = sqlite3_exec(DB(db), text, NULL, NULL, NULL);
  free(text);
  return code == 0;
}

uint64_t zbs_sql_prepare(uint64_t db, const uint8_t *sql, size_t len) {
  sqlite3_stmt *stmt = NULL;
  if (sqlite3_prepare_v2(DB(db), (const char *)sql, (int)len, &stmt, NULL) != 0) return 0;
  return address_of(stmt);
}

void zbs_sql_finalize(uint64_t stmt) { sqlite3_finalize(STMT(stmt)); }

static bool sql_bind(uint64_t stmt, int column, const uint8_t *bytes, size_t len) {
  // A null address binds NULL instead of no bytes. SQLite borrows the bytes for the step alone.
  return sqlite3_bind_blob(STMT(stmt), column, len ? bytes : (const uint8_t *)"", (int)len, NULL) == 0;
}

// Returns 0 at the end, 1 at a row and 2 for a failure.
uint32_t zbs_sql_step(uint64_t stmt, const uint8_t *id, size_t id_len, const uint8_t *digest, size_t digest_len, const uint8_t *data,
                      size_t data_len, uint64_t token) {
  if (id_len != 0 && !sql_bind(stmt, 1, id, id_len)) return 2;
  if (digest_len != 0 && !sql_bind(stmt, 2, digest, digest_len)) return 2;
  if (sqlite3_bind_parameter_count(STMT(stmt)) > 2 && !sql_bind(stmt, 3, data, data_len)) return 2;
  if (token != 0 && sqlite3_bind_int64(STMT(stmt), 4, (int64_t)token) != 0) return 2;
  int code = sqlite3_step(STMT(stmt));
  return code == 101 ? 0 : code == 100 ? 1 : 2;
}

uint32_t zbs_sql_reset(uint64_t stmt) { return sqlite3_reset(STMT(stmt)) == 0; }
uint32_t zbs_sql_changes(uint64_t db) { return (uint32_t)sqlite3_changes(DB(db)); }
uint32_t zbs_sql_kind(uint64_t stmt, uint32_t column) { return (uint32_t)sqlite3_column_type(STMT(stmt), (int)column); }
int32_t zbs_sql_size(uint64_t stmt, uint32_t column) { return sqlite3_column_bytes(STMT(stmt), (int)column); }
int64_t zbs_sql_integer(uint64_t stmt, uint32_t column) { return sqlite3_column_int64(STMT(stmt), (int)column); }

uint32_t zbs_sql_blob(uint64_t stmt, uint32_t column, uint8_t *out, size_t len) {
  const void *bytes = sqlite3_column_blob(STMT(stmt), (int)column);
  if (bytes == NULL) return 0;
  memcpy(out, bytes, len);
  return 1;
}
#else
uint64_t zbs_sql_open(const uint8_t *path, size_t len) { return (void)path, (void)len, 0; }
void zbs_sql_close(uint64_t db) { (void)db; }
uint32_t zbs_sql_exec(uint64_t db, const uint8_t *sql, size_t len) { return (void)db, (void)sql, (void)len, 0; }
uint64_t zbs_sql_prepare(uint64_t db, const uint8_t *sql, size_t len) { return (void)db, (void)sql, (void)len, 0; }
void zbs_sql_finalize(uint64_t stmt) { (void)stmt; }
uint32_t zbs_sql_step(uint64_t stmt, const uint8_t *id, size_t id_len, const uint8_t *digest, size_t digest_len, const uint8_t *data,
                      size_t data_len, uint64_t token) {
  return (void)stmt, (void)id, (void)id_len, (void)digest, (void)digest_len, (void)data, (void)data_len, (void)token, 2;
}
uint32_t zbs_sql_reset(uint64_t stmt) { return (void)stmt, 0; }
uint32_t zbs_sql_changes(uint64_t db) { return (void)db, 0; }
uint32_t zbs_sql_kind(uint64_t stmt, uint32_t column) { return (void)stmt, (void)column, 0; }
int32_t zbs_sql_size(uint64_t stmt, uint32_t column) { return (void)stmt, (void)column, 0; }
int64_t zbs_sql_integer(uint64_t stmt, uint32_t column) { return (void)stmt, (void)column, 0; }
uint32_t zbs_sql_blob(uint64_t stmt, uint32_t column, uint8_t *out, size_t len) {
  return (void)stmt, (void)column, (void)out, (void)len, 0;
}
#endif
