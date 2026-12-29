#include "CSQLiteSupport.h"

int fugue_sqlite_disable_checkpoint_on_close(sqlite3 *db) {
    if (!db) {
        return SQLITE_MISUSE;
    }
    int disabled = 0;
    int rc = sqlite3_db_config(db, SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, 1, &disabled);
    if (rc != SQLITE_OK) {
        return rc;
    }
    return disabled == 1 ? SQLITE_OK : SQLITE_ERROR;
}

int fugue_sqlite_is_wal_readonly_fallback_error(int primary_rc, int extended_rc) {
    if (primary_rc == SQLITE_CANTOPEN || primary_rc == SQLITE_READONLY) {
        return 1;
    }
    return extended_rc == SQLITE_IOERR_SHMOPEN
        || extended_rc == SQLITE_IOERR_SHMSIZE
        || extended_rc == SQLITE_IOERR_SHMMAP;
}
