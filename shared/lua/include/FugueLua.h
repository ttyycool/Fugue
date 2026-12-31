#ifndef FUGUE_LUA_H
#define FUGUE_LUA_H
#include <stddef.h>
#include <stdint.h>
typedef struct FugueLua FugueLua;
/* Writes a canonical key or an error into the caller-owned buffer. No Lua calls. */
typedef int (*FugueLuaKeyParser)(const char *, char *, size_t);
FugueLua *fugue_lua_create(FugueLuaKeyParser parser);
void fugue_lua_destroy(FugueLua *state);
const char *fugue_lua_load(FugueLua *state, const char *prelude, const char *path, const char *directory);
/* Expressions are generated exclusively by the typed Swift value encoder. */
const char *fugue_lua_call(FugueLua *state, int callback, const char *context, const char *arguments, const char *event, int is_action);
const char *fugue_lua_error(FugueLua *state);

/* Scripts (`fugue do script.lua`) run in the CLI process with the full standard
   library except io.popen, os.execute and C modules, and no instruction limit.
   Lua calls the host as `_fugue_host(op, json[, data])`; the host returns 0 and
   malloc'd JSON (and optional raw bytes), or nonzero with an error message in
   *out_json that is raised in Lua. Each buffer the host returns is freed here. */
typedef int (*FugueLuaHostFn)(void *context, const char *op, const char *json, size_t json_length,
                             const char *data, size_t data_length,
                             char **out_json, size_t *out_json_length, char **out_data, size_t *out_data_length);
FugueLua *fugue_lua_script_create(FugueLuaHostFn host, void *context);
/* Gives a configuration state the same _fugue_host bridge scripts use, so bound
   functions and actions can call the app (fugue.call, fugue.session.*, fugue.exec). */
void fugue_lua_set_host(FugueLua *state, FugueLuaHostFn host, void *context);
/* Runs `prelude`, then `_fugue_main(chunk, setup_json)` for `code`. Returns the
   JSON text _fugue_main returns, or NULL with fugue_lua_error() set. After
   `fugue.stop` the result is {"status":"stopped","code":N}. */
const char *fugue_lua_script_run(FugueLua *state, const char *prelude, const char *code, size_t code_length,
                                const char *chunk_name, const char *directory, const char *setup_json);
#endif
