/* Минимальный SQLite ABI + dynamic runtime loader.
 *
 * Не включает <sqlite3.h>: core/sqlite вызывает эти символы, а cvnrt_sqlite.c
 * загружает системный SQLite (Windows winsqlite3.dll, POSIX libsqlite3.so.0).
 */
#ifndef CVNRT_SQLITE_H
#define CVNRT_SQLITE_H

#include "cvnrt.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct sqlite3 sqlite3;
typedef struct sqlite3_stmt sqlite3_stmt;
typedef void (*cvn_sqlite_destructor)(void *);

/* 1 — системный SQLite runtime загружен, 0 — недоступен. */
int32_t cvn_sqlite_init(void);

int64_t sqlite3_open(void *filename, sqlite3 **db);
int64_t sqlite3_close(sqlite3 *db);
int64_t sqlite3_prepare_v2(sqlite3 *db, void *sql, int64_t n,
                           sqlite3_stmt **stmt, void *tail);
int64_t sqlite3_step(sqlite3_stmt *stmt);
int64_t sqlite3_finalize(sqlite3_stmt *stmt);
int64_t sqlite3_reset(sqlite3_stmt *stmt);
int64_t sqlite3_clear_bindings(sqlite3_stmt *stmt);
int64_t sqlite3_bind_int64(sqlite3_stmt *stmt, int64_t i, int64_t v);
int64_t sqlite3_bind_null(sqlite3_stmt *stmt, int64_t i);
int64_t sqlite3_bind_text(sqlite3_stmt *stmt, int64_t i, void *v,
                          int64_t n, cvn_sqlite_destructor d);
int64_t sqlite3_column_int64(sqlite3_stmt *stmt, int64_t i);
void   *sqlite3_column_text(sqlite3_stmt *stmt, int64_t i);
int64_t sqlite3_column_bytes(sqlite3_stmt *stmt, int64_t i);
int64_t sqlite3_column_type(sqlite3_stmt *stmt, int64_t i);
int64_t sqlite3_column_count(sqlite3_stmt *stmt);
void   *sqlite3_errmsg(sqlite3 *db);
int64_t sqlite3_changes(sqlite3 *db);
int64_t sqlite3_last_insert_rowid(sqlite3 *db);
int64_t sqlite3_busy_timeout(sqlite3 *db, int64_t ms);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_SQLITE_H */
