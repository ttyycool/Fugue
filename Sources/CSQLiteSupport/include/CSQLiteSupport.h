#ifndef FUGUE_SQLITE_SUPPORT_H
#define FUGUE_SQLITE_SUPPORT_H

#include <sqlite3.h>

/* Disables SQLite's automatic WAL checkpoint on sqlite3_close() for db.
   Swift cannot safely call variadic sqlite3_db_config(sqlite3 *, int, ...),
   especially on arm64 where variadic arguments use stack calling conventions. */
int fugue_sqlite_disable_checkpoint_on_close(sqlite3 *db);

/* Returns non-zero when a read-only prepare probe error indicates a WAL sidecar
   initialization/recovery failure that justifies a NO_CKPT_ON_CLOSE READWRITE
   fallback (rather than BUSY, CORRUPT, NOTADB, etc.). */
int fugue_sqlite_is_wal_readonly_fallback_error(int primary_rc, int extended_rc);

#endif
