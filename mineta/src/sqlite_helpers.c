/* SQLITE_TRANSIENT is defined as -1 cast to a function pointer; Zig rejects
 * that address as misaligned on aarch64, so the value is made here in C. */
#include "sqlite3.h"

sqlite3_destructor_type mineta_sqlite_transient(void)
{
    return SQLITE_TRANSIENT;
}
