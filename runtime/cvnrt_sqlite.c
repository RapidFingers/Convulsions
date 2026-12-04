/* Dynamic SQLite runtime: winsqlite3.dll / libsqlite3.so.0 / dylib.
 *
 * Wrapper предоставляет символы sqlite3_*, которые уже вызывает core/sqlite.
 * Заголовок sqlite3.h и -lsqlite3 не нужны; при отсутствии runtime API
 * возвращает SQLITE_CANTOPEN, а errmsg — понятное сообщение.
 */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_sqlite.h"

#include <stdint.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <dlfcn.h>
#endif

#define CVN_SQLITE_CANTOPEN 14

typedef int (*fn_open)(const char *, void **);
typedef int (*fn_close)(void *);
typedef int (*fn_prepare)(void *, const char *, int, void **, const char **);
typedef int (*fn_step)(void *);
typedef int (*fn_finalize)(void *);
typedef int (*fn_reset)(void *);
typedef int (*fn_clear_bindings)(void *);
typedef int (*fn_bind_int64)(void *, int, int64_t);
typedef int (*fn_bind_null)(void *, int);
typedef int (*fn_bind_text)(void *, int, const char *, int,
                            void (*)(void *));
typedef int64_t (*fn_column_int64)(void *, int);
typedef const unsigned char *(*fn_column_text)(void *, int);
typedef int (*fn_column_bytes)(void *, int);
typedef int (*fn_column_type)(void *, int);
typedef int (*fn_column_count)(void *);
typedef const char *(*fn_errmsg)(void *);
typedef int (*fn_changes)(void *);
typedef int64_t (*fn_last_insert_rowid)(void *);
typedef int (*fn_busy_timeout)(void *, int);

typedef struct {
  fn_open open;
  fn_close close;
  fn_prepare prepare;
  fn_step step;
  fn_finalize finalize;
  fn_reset reset;
  fn_clear_bindings clear_bindings;
  fn_bind_int64 bind_int64;
  fn_bind_null bind_null;
  fn_bind_text bind_text;
  fn_column_int64 column_int64;
  fn_column_text column_text;
  fn_column_bytes column_bytes;
  fn_column_type column_type;
  fn_column_count column_count;
  fn_errmsg errmsg;
  fn_changes changes;
  fn_last_insert_rowid last_insert_rowid;
  fn_busy_timeout busy_timeout;
} cvn_sqlite_api;

static cvn_sqlite_api g_api;
static int g_state = 0; /* 0 — не загружали, 1 — ok, 2 — ошибка */

#ifdef _WIN32
static void *load_symbol(void *lib, const char *name) {
  return (void *)GetProcAddress((HMODULE)lib, name);
}
#else
static void *load_symbol(void *lib, const char *name) {
  return dlsym(lib, name);
}
#endif

static int load_api(void) {
  void *lib = NULL;
  int missing = 0;
  if (g_state != 0)
    return g_state == 1;
  g_state = 2;
#ifdef _WIN32
  lib = (void *)LoadLibraryW(L"winsqlite3.dll");
#else
  lib = dlopen("libsqlite3.so.0", RTLD_NOW);
  if (lib == NULL)
    lib = dlopen("libsqlite3.so", RTLD_NOW);
  if (lib == NULL)
    lib = dlopen("libsqlite3.dylib", RTLD_NOW);
#endif
  if (lib == NULL)
    return 0;
  *(void **)(&g_api.open) = load_symbol(lib, "sqlite3_open");
  *(void **)(&g_api.close) = load_symbol(lib, "sqlite3_close");
  *(void **)(&g_api.prepare) = load_symbol(lib, "sqlite3_prepare_v2");
  *(void **)(&g_api.step) = load_symbol(lib, "sqlite3_step");
  *(void **)(&g_api.finalize) = load_symbol(lib, "sqlite3_finalize");
  *(void **)(&g_api.reset) = load_symbol(lib, "sqlite3_reset");
  *(void **)(&g_api.clear_bindings) =
      load_symbol(lib, "sqlite3_clear_bindings");
  *(void **)(&g_api.bind_int64) = load_symbol(lib, "sqlite3_bind_int64");
  *(void **)(&g_api.bind_null) = load_symbol(lib, "sqlite3_bind_null");
  *(void **)(&g_api.bind_text) = load_symbol(lib, "sqlite3_bind_text");
  *(void **)(&g_api.column_int64) = load_symbol(lib, "sqlite3_column_int64");
  *(void **)(&g_api.column_text) = load_symbol(lib, "sqlite3_column_text");
  *(void **)(&g_api.column_bytes) = load_symbol(lib, "sqlite3_column_bytes");
  *(void **)(&g_api.column_type) = load_symbol(lib, "sqlite3_column_type");
  *(void **)(&g_api.column_count) = load_symbol(lib, "sqlite3_column_count");
  *(void **)(&g_api.errmsg) = load_symbol(lib, "sqlite3_errmsg");
  *(void **)(&g_api.changes) = load_symbol(lib, "sqlite3_changes");
  *(void **)(&g_api.last_insert_rowid) =
      load_symbol(lib, "sqlite3_last_insert_rowid");
  *(void **)(&g_api.busy_timeout) = load_symbol(lib, "sqlite3_busy_timeout");

  missing = (g_api.open == NULL || g_api.close == NULL ||
             g_api.prepare == NULL || g_api.step == NULL ||
             g_api.finalize == NULL || g_api.reset == NULL ||
             g_api.clear_bindings == NULL || g_api.bind_int64 == NULL ||
             g_api.bind_null == NULL || g_api.bind_text == NULL ||
             g_api.column_int64 == NULL || g_api.column_text == NULL ||
             g_api.column_bytes == NULL || g_api.column_type == NULL ||
             g_api.column_count == NULL || g_api.errmsg == NULL ||
             g_api.changes == NULL || g_api.last_insert_rowid == NULL ||
             g_api.busy_timeout == NULL);
  if (missing)
    return 0;
  g_state = 1;
  return 1;
}

int32_t cvn_sqlite_init(void) { return load_api() ? 1 : 0; }

int64_t sqlite3_open(void *filename, sqlite3 **db) {
  if (db != NULL)
    *db = NULL;
  if (!load_api())
    return CVN_SQLITE_CANTOPEN;
  return (int64_t)g_api.open((const char *)filename, (void **)db);
}

int64_t sqlite3_close(sqlite3 *db) {
  if (!load_api())
    return CVN_SQLITE_CANTOPEN;
  return (int64_t)g_api.close((void *)db);
}

int64_t sqlite3_prepare_v2(sqlite3 *db, void *sql, int64_t n,
                           sqlite3_stmt **stmt, void *tail) {
  if (stmt != NULL)
    *stmt = NULL;
  if (!load_api())
    return CVN_SQLITE_CANTOPEN;
  return (int64_t)g_api.prepare((void *)db, (const char *)sql, (int)n,
                                (void **)stmt, (const char **)tail);
}

int64_t sqlite3_step(sqlite3_stmt *stmt) {
  if (!load_api())
    return CVN_SQLITE_CANTOPEN;
  return (int64_t)g_api.step((void *)stmt);
}

int64_t sqlite3_finalize(sqlite3_stmt *stmt) {
  if (!load_api())
    return CVN_SQLITE_CANTOPEN;
  return (int64_t)g_api.finalize((void *)stmt);
}

int64_t sqlite3_reset(sqlite3_stmt *stmt) {
  if (!load_api())
    return CVN_SQLITE_CANTOPEN;
  return (int64_t)g_api.reset((void *)stmt);
}

int64_t sqlite3_clear_bindings(sqlite3_stmt *stmt) {
  if (!load_api())
    return CVN_SQLITE_CANTOPEN;
  return (int64_t)g_api.clear_bindings((void *)stmt);
}

int64_t sqlite3_bind_int64(sqlite3_stmt *stmt, int64_t i, int64_t v) {
  if (!load_api())
    return CVN_SQLITE_CANTOPEN;
  return (int64_t)g_api.bind_int64((void *)stmt, (int)i, v);
}

int64_t sqlite3_bind_null(sqlite3_stmt *stmt, int64_t i) {
  if (!load_api())
    return CVN_SQLITE_CANTOPEN;
  return (int64_t)g_api.bind_null((void *)stmt, (int)i);
}

int64_t sqlite3_bind_text(sqlite3_stmt *stmt, int64_t i, void *v,
                          int64_t n, cvn_sqlite_destructor d) {
  (void)d;
  if (!load_api())
    return CVN_SQLITE_CANTOPEN;
  return (int64_t)g_api.bind_text((void *)stmt, (int)i, (const char *)v,
                                  (int)n, (void (*)(void *))-1);
}

int64_t sqlite3_column_int64(sqlite3_stmt *stmt, int64_t i) {
  if (!load_api())
    return 0;
  return g_api.column_int64((void *)stmt, (int)i);
}

void *sqlite3_column_text(sqlite3_stmt *stmt, int64_t i) {
  if (!load_api())
    return NULL;
  return (void *)g_api.column_text((void *)stmt, (int)i);
}

int64_t sqlite3_column_bytes(sqlite3_stmt *stmt, int64_t i) {
  if (!load_api())
    return 0;
  return (int64_t)g_api.column_bytes((void *)stmt, (int)i);
}

int64_t sqlite3_column_type(sqlite3_stmt *stmt, int64_t i) {
  if (!load_api())
    return 0;
  return (int64_t)g_api.column_type((void *)stmt, (int)i);
}

int64_t sqlite3_column_count(sqlite3_stmt *stmt) {
  if (!load_api())
    return 0;
  return (int64_t)g_api.column_count((void *)stmt);
}

void *sqlite3_errmsg(sqlite3 *db) {
  static char missing_msg[] = "sqlite3 runtime not found";
  if (!load_api())
    return (void *)missing_msg;
  return (void *)g_api.errmsg((void *)db);
}

int64_t sqlite3_changes(sqlite3 *db) {
  if (!load_api())
    return 0;
  return (int64_t)g_api.changes((void *)db);
}

int64_t sqlite3_last_insert_rowid(sqlite3 *db) {
  if (!load_api())
    return 0;
  return g_api.last_insert_rowid((void *)db);
}

int64_t sqlite3_busy_timeout(sqlite3 *db, int64_t ms) {
  if (!load_api())
    return CVN_SQLITE_CANTOPEN;
  return (int64_t)g_api.busy_timeout((void *)db, (int)ms);
}
