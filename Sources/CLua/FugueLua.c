#include "FugueLua.h"
#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"
#include <errno.h>
#include <math.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

// The host passes UTF-8 paths, including for Lua modules beside init.lua.
static FILE *open_config(const char *path, const char *mode) {
    int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, NULL, 0);
    if (count <= 0) { errno = EINVAL; return NULL; }
    wchar_t *wide = malloc((size_t)count * sizeof(wchar_t));
    if (!wide) { errno = ENOMEM; return NULL; }
    FILE *file = NULL;
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, wide, count))
        file = _wfopen(wide, strcmp(mode, "rb") == 0 ? L"rb" : L"r");
    free(wide);
    return file;
}
#else
#define open_config fopen
#endif
#if defined(__APPLE__)
#include <xlocale.h>
#endif

#define FUGUE_CONFIG_INSTRUCTION_LIMIT 5000000u
#define FUGUE_MAX_LUA_FILE_BYTES (16u * 1024u * 1024u)

struct FugueLua {
    lua_State *lua;
    FugueLuaKeyParser parse;
    size_t bytes;
    size_t limit;
    unsigned instructions;
    char error[2048];
    FugueLuaHostFn host;
    void *host_context;
    int is_config;
    int stopping;
    int stop_code;
};

static FugueLua *state_from_lua(lua_State *lua) {
    void *context = NULL;
    lua_getallocf(lua, &context);
    return (FugueLua *)context;
}

static void *allocate(void *context, void *pointer, size_t old_size, size_t size) {
    FugueLua *state = context;
    if (!pointer) old_size = 0;
    if (!size) {
        free(pointer);
        state->bytes -= old_size;
        return NULL;
    }
    size_t cap = state->limit ? state->limit : 32u * 1024u * 1024u;
    if (size > old_size && (state->bytes > cap || size - old_size > cap - state->bytes)) return NULL;
    void *result = realloc(pointer, size);
    if (result) state->bytes = state->bytes - old_size + size;
    return result;
}

static void arm_hook_both(lua_State *lua, FugueLua *state, lua_Hook hook) {
    lua_sethook(lua, hook, LUA_MASKCOUNT, 1);
    if (state->lua != lua) {
        lua_sethook(state->lua, hook, LUA_MASKCOUNT, 1);
    }
}

static void limit(lua_State *lua, lua_Debug *debug) {
    (void)debug;
    FugueLua *state = state_from_lua(lua);
    if (state->instructions <= FUGUE_CONFIG_INSTRUCTION_LIMIT) {
        state->instructions += 1000u;
    }
    if (state->instructions > FUGUE_CONFIG_INSTRUCTION_LIMIT) {
        /* Mirror stop_hook: fire on every instruction so pcall cannot loop past the limit. */
        arm_hook_both(lua, state, limit);
        luaL_error(lua, "Fugue configuration instruction limit exceeded");
    }
}

/* fugue.stop: once stopping, every instruction raises again, so a pcall in the
   script can't keep it running. */
static void stop_hook(lua_State *lua, lua_Debug *debug) {
    (void)debug;
    FugueLua *state = state_from_lua(lua);
    if (state->stopping) luaL_error(lua, "__fugue_stop__");
}

static int unavailable(lua_State *lua) {
    return luaL_error(lua, "This function is unavailable in Fugue configuration");
}

static int unavailable_script(lua_State *lua) {
    return luaL_error(lua, "io.popen and os.execute are unavailable; use fugue.exec");
}

static int unavailable_script_exit(lua_State *lua) {
    return luaL_error(lua, "os.exit is unavailable; use fugue.stop");
}

static void block_with(lua_State *lua, const char *table, const char *field, lua_CFunction fn) {
    lua_getglobal(lua, table);
    if (lua_istable(lua, -1)) {
        lua_pushcfunction(lua, fn);
        lua_setfield(lua, -2, field);
    }
    lua_pop(lua, 1);
}

static void block(lua_State *lua, const char *table, const char *field) {
    block_with(lua, table, field, unavailable);
}

static int is_binary_chunk(const char *data, size_t length) {
    return length > 0 && (unsigned char)data[0] == (unsigned char)LUA_SIGNATURE[0];
}

/* Loads a Lua source file from disk into memory, stripping an optional leading
   `#!` shebang line while preserving line numbers, and rejecting binary Lua
   bytecode (`\033Lua`). Avoids TOCTOU between signature inspection and loading. */
static int safe_load_file(lua_State *lua, const char *filename) {
    FILE *file = open_config(filename, "rb");
    if (!file) {
        lua_pushfstring(lua, "cannot open %s: %s", filename, strerror(errno));
        return LUA_ERRFILE;
    }

    size_t capacity = 4096;
    size_t length = 0;
    char *buffer = malloc(capacity);
    if (!buffer) {
        fclose(file);
        lua_pushliteral(lua, "cannot allocate Lua file buffer");
        return LUA_ERRMEM;
    }

    for (;;) {
        if (length == capacity) {
            if (capacity >= FUGUE_MAX_LUA_FILE_BYTES) {
                free(buffer);
                fclose(file);
                lua_pushfstring(lua, "cannot load %s: file exceeds size limit", filename);
                return LUA_ERRFILE;
            }
            size_t next_cap = capacity * 2;
            if (next_cap > FUGUE_MAX_LUA_FILE_BYTES) next_cap = FUGUE_MAX_LUA_FILE_BYTES;
            char *grown = realloc(buffer, next_cap);
            if (!grown) {
                free(buffer);
                fclose(file);
                lua_pushliteral(lua, "cannot allocate Lua file buffer");
                return LUA_ERRMEM;
            }
            buffer = grown;
            capacity = next_cap;
        }
        size_t got = fread(buffer + length, 1, capacity - length, file);
        length += got;
        if (got == 0) {
            if (ferror(file)) {
                free(buffer);
                fclose(file);
                lua_pushfstring(lua, "cannot read %s: %s", filename, strerror(errno));
                return LUA_ERRFILE;
            }
            break;
        }
    }
    fclose(file);

    /* Match luaL_loadfile shebang handling while keeping line 1 intact. */
    const char *source = buffer;
    size_t source_len = length;
    if (source_len > 0 && source[0] == '#') {
        const char *newline = memchr(source, '\n', source_len);
        if (newline) {
            source_len -= (size_t)(newline - source);
            source = newline;
        } else {
            source_len = 0;
        }
    }

    if (is_binary_chunk(source, source_len)) {
        free(buffer);
        lua_pushliteral(lua, "attempt to load binary Lua bytecode");
        return LUA_ERRSYNTAX;
    }

    size_t name_len = strlen(filename) + 2;
    char *chunk_name = malloc(name_len);
    if (!chunk_name) {
        free(buffer);
        lua_pushliteral(lua, "cannot allocate Lua chunk name");
        return LUA_ERRMEM;
    }
    snprintf(chunk_name, name_len, "@%s", filename);
    int status = luaL_loadbuffer(lua, source, source_len, chunk_name);
    free(chunk_name);
    free(buffer);
    return status;
}

static int load_aux_result(lua_State *lua, int status) {
    if (status == 0) return 1;
    lua_pushnil(lua);
    lua_insert(lua, -2);
    return 2;
}

static int safe_loadstring(lua_State *lua) {
    size_t length = 0;
    const char *source = luaL_checklstring(lua, 1, &length);
    const char *chunk_name = luaL_optstring(lua, 2, source);
    if (is_binary_chunk(source, length)) {
        lua_pushnil(lua);
        lua_pushliteral(lua, "attempt to load binary Lua bytecode");
        return 2;
    }
    return load_aux_result(lua, luaL_loadbuffer(lua, source, length, chunk_name));
}

static int safe_loadfile(lua_State *lua) {
    if (lua_isnoneornil(lua, 1)) {
        lua_pushnil(lua);
        lua_pushliteral(lua, "loadfile requires a filename");
        return 2;
    }
    const char *filename = luaL_checkstring(lua, 1);
    return load_aux_result(lua, safe_load_file(lua, filename));
}

static int safe_dofile(lua_State *lua) {
    const char *filename = luaL_checkstring(lua, 1);
    int base = lua_gettop(lua);
    if (safe_load_file(lua, filename) != 0) return lua_error(lua);
    lua_call(lua, 0, LUA_MULTRET);
    return lua_gettop(lua) - base;
}

typedef struct {
    int seen_first_byte;
    int rejected_binary;
} SafeLoadContext;

static const char *safe_generic_reader(lua_State *lua, void *ud, size_t *size) {
    SafeLoadContext *ctx = (SafeLoadContext *)ud;
    luaL_checkstack(lua, 2, "too many nested functions");
    lua_pushvalue(lua, 1);
    lua_call(lua, 0, 1);
    if (lua_isnil(lua, -1)) {
        *size = 0;
        return NULL;
    }
    if (!lua_isstring(lua, -1)) {
        luaL_error(lua, "reader function must return a string");
        return NULL;
    }
    lua_replace(lua, 3);
    const char *chunk = lua_tolstring(lua, 3, size);
    if (!ctx->seen_first_byte && *size > 0) {
        ctx->seen_first_byte = 1;
        if (is_binary_chunk(chunk, *size)) {
            ctx->rejected_binary = 1;
            *size = 0;
            return NULL;
        }
    }
    return chunk;
}

static int safe_load(lua_State *lua) {
    const char *chunk_name = luaL_optstring(lua, 2, "=(load)");
    luaL_checktype(lua, 1, LUA_TFUNCTION);
    lua_settop(lua, 3);
    SafeLoadContext ctx = {0, 0};
    int status = lua_load(lua, safe_generic_reader, &ctx, chunk_name);
    if (ctx.rejected_binary) {
        lua_pop(lua, 1);
        lua_pushnil(lua);
        lua_pushliteral(lua, "attempt to load binary Lua bytecode");
        return 2;
    }
    return load_aux_result(lua, status);
}

/* Replacement for package.loaders[2] (loader_Lua) that rejects binary bytecode. */
static int safe_loader_lua(lua_State *lua) {
    const char *name = luaL_checkstring(lua, 1);
    lua_getglobal(lua, "package");
    lua_getfield(lua, -1, "path");
    const char *path = lua_tostring(lua, -1);
    if (!path) {
        lua_pushliteral(lua, "\n\t'package.path' must be a string");
        return 1;
    }

    luaL_gsub(lua, name, ".", LUA_DIRSEP);
    const char *rel_name = lua_tostring(lua, -1);

    lua_pushliteral(lua, "");
    int errmsg_idx = lua_gettop(lua);

    const char *cursor = path;
    while (*cursor) {
        const char *sep = strchr(cursor, ';');
        size_t tpl_len = sep ? (size_t)(sep - cursor) : strlen(cursor);
        if (tpl_len > 0) {
            lua_pushlstring(lua, cursor, tpl_len);
            luaL_gsub(lua, lua_tostring(lua, -1), LUA_PATH_MARK, rel_name);
            const char *candidate = lua_tostring(lua, -1);
            FILE *probe = open_config(candidate, "r");
            if (probe) {
                fclose(probe);
                if (safe_load_file(lua, candidate) != 0) {
                    return luaL_error(lua, "error loading module '%s' from file '%s':\n\t%s",
                                      name, candidate, lua_tostring(lua, -1));
                }
                return 1;
            }
            lua_pushvalue(lua, errmsg_idx);
            lua_pushfstring(lua, "\n\tno file '%s'", candidate);
            lua_concat(lua, 2);
            lua_replace(lua, errmsg_idx);
            lua_pop(lua, 2); /* pop candidate and tpl */
        }
        if (!sep) break;
        cursor = sep + 1;
    }

    lua_pushvalue(lua, errmsg_idx);
    return 1;
}

static void install_thread_hook(FugueLua *state, lua_State *thread) {
    if (state->stopping) {
        lua_sethook(thread, stop_hook, LUA_MASKCOUNT, 1);
    } else if (state->is_config) {
        int count = (state->instructions > FUGUE_CONFIG_INSTRUCTION_LIMIT) ? 1 : 1000;
        lua_sethook(thread, limit, LUA_MASKCOUNT, count);
    }
}

static void enforce_budget_or_stop(lua_State *lua, FugueLua *state, unsigned cost) {
    if (state->stopping) {
        arm_hook_both(lua, state, stop_hook);
        luaL_error(lua, "__fugue_stop__");
    }
    if (state->is_config) {
        if (cost > 0 && state->instructions <= FUGUE_CONFIG_INSTRUCTION_LIMIT) {
            state->instructions += cost;
        }
        if (state->instructions > FUGUE_CONFIG_INSTRUCTION_LIMIT) {
            arm_hook_both(lua, state, limit);
            luaL_error(lua, "Fugue configuration instruction limit exceeded");
        }
    }
}

/* Wraps coroutine.create so every thread gets the active instruction/stop hook
   and creating many tiny coroutines cannot evade the instruction budget. */
static int safe_cocreate(lua_State *lua) {
    FugueLua *state = state_from_lua(lua);
    enforce_budget_or_stop(lua, state, 100u);
    luaL_checktype(lua, 1, LUA_TFUNCTION);
    lua_State *thread = lua_newthread(lua);
    luaL_argcheck(lua, lua_isfunction(lua, 1) && !lua_iscfunction(lua, 1), 1, "Lua function expected");
    install_thread_hook(state, thread);
    lua_pushvalue(lua, 1);
    lua_xmove(lua, thread, 1);
    return 1;
}

/* Wraps coroutine.resume (upvalue 1 = original coroutine.resume) so hooks are
   re-synchronized before resuming and coroutine.resume cannot swallow fugue.stop
   or instruction-limit errors. */
static int safe_coresume(lua_State *lua) {
    FugueLua *state = state_from_lua(lua);
    enforce_budget_or_stop(lua, state, 100u);
    lua_State *co = lua_tothread(lua, 1);
    luaL_argcheck(lua, co != NULL, 1, "coroutine expected");
    install_thread_hook(state, co);

    int nargs = lua_gettop(lua);
    luaL_checkstack(lua, 1, "too many arguments to resume");
    lua_pushvalue(lua, lua_upvalueindex(1));
    lua_insert(lua, 1);
    lua_call(lua, nargs, LUA_MULTRET);

    enforce_budget_or_stop(lua, state, 0u);
    return lua_gettop(lua);
}

static int safe_auxwrap(lua_State *lua) {
    FugueLua *state = state_from_lua(lua);
    enforce_budget_or_stop(lua, state, 100u);
    lua_State *co = lua_tothread(lua, lua_upvalueindex(1));
    install_thread_hook(state, co);

    int nargs = lua_gettop(lua);
    luaL_checkstack(lua, 2, "too many arguments to resume");
    lua_pushvalue(lua, lua_upvalueindex(2)); /* original coroutine.resume */
    lua_insert(lua, 1);
    lua_pushvalue(lua, lua_upvalueindex(1)); /* thread */
    lua_insert(lua, 2);
    lua_call(lua, nargs + 1, LUA_MULTRET);

    enforce_budget_or_stop(lua, state, 0u);

    int total = lua_gettop(lua);
    int nresults = total - 1;
    if (!lua_toboolean(lua, 1)) {
        if (nresults >= 1 && lua_isstring(lua, 2)) {
            luaL_checkstack(lua, 2, "coroutine error stack overflow");
            luaL_where(lua, 1);
            lua_pushvalue(lua, 2);
            lua_concat(lua, 2);
        } else if (nresults >= 1) {
            lua_pushvalue(lua, 2);
        } else {
            lua_pushliteral(lua, "coroutine error");
        }
        return lua_error(lua);
    }
    return nresults;
}

static int safe_cowrap(lua_State *lua) {
    safe_cocreate(lua); /* pushes thread at top */
    lua_pushvalue(lua, lua_upvalueindex(1)); /* original coroutine.resume */
    lua_pushcclosure(lua, safe_auxwrap, 2);
    return 1;
}

static void harden_sandbox(FugueLua *state) {
    lua_State *lua = state->lua;
    if (state->is_config) {
        block(lua, "io", "popen");
        block(lua, "os", "execute");
        block(lua, "os", "exit");
        block(lua, "debug", "sethook");
        block(lua, "debug", "debug");
    } else {
        block_with(lua, "io", "popen", unavailable_script);
        block_with(lua, "os", "execute", unavailable_script);
        block_with(lua, "os", "exit", unavailable_script_exit);
        block(lua, "debug", "sethook");
        block(lua, "debug", "debug");
    }
    block(lua, "package", "loadlib");
    lua_pushnil(lua);
    lua_setglobal(lua, "loadlib");

    /* Remove C loaders (loaders[3] = loader_C, loaders[4] = loader_Croot) so
       modifying package.cpath can never dlopen native libraries, and replace
       loader_Lua (loaders[2]) with our bytecode-rejecting loader. */
    lua_getglobal(lua, "package");
    if (lua_istable(lua, -1)) {
        lua_pushliteral(lua, "");
        lua_setfield(lua, -2, "cpath");
        lua_getfield(lua, -1, "loaders");
        if (lua_istable(lua, -1)) {
            lua_pushcfunction(lua, safe_loader_lua);
            lua_rawseti(lua, -2, 2);
            int count = (int)lua_objlen(lua, -1);
            if (count < 4) count = 4;
            for (int i = 3; i <= count; i++) {
                lua_pushnil(lua);
                lua_rawseti(lua, -2, i);
            }
        }
        lua_pop(lua, 1); /* pop loaders */
    }
    lua_pop(lua, 1); /* pop package */

    /* Reject binary Lua bytecode across all dynamic loading entry points. */
    lua_pushcfunction(lua, safe_loadstring);
    lua_setglobal(lua, "loadstring");
    lua_pushcfunction(lua, safe_loadfile);
    lua_setglobal(lua, "loadfile");
    lua_pushcfunction(lua, safe_dofile);
    lua_setglobal(lua, "dofile");
    lua_pushcfunction(lua, safe_load);
    lua_setglobal(lua, "load");

    /* Wrap coroutine.create / wrap / resume so coroutines inherit and enforce
       instruction limits and fugue.stop hooks. */
    lua_getglobal(lua, "coroutine");
    if (lua_istable(lua, -1)) {
        lua_getfield(lua, -1, "resume"); /* original resume at -1 */
        if (lua_isfunction(lua, -1)) {
            lua_pushcfunction(lua, safe_cocreate);
            lua_setfield(lua, -3, "create");

            lua_pushvalue(lua, -1); /* upvalue: original resume */
            lua_pushcclosure(lua, safe_coresume, 1);
            lua_setfield(lua, -3, "resume");

            lua_pushvalue(lua, -1); /* upvalue: original resume */
            lua_pushcclosure(lua, safe_cowrap, 1);
            lua_setfield(lua, -3, "wrap");
        }
        lua_pop(lua, 1); /* pop original resume */
    }
    lua_pop(lua, 1); /* pop coroutine */
}

static int parse_key(lua_State *lua) {
    FugueLua *state = lua_touserdata(lua, lua_upvalueindex(1));
    char output[4096] = {0};
    if (lua_type(lua, 1) != LUA_TSTRING) {
        lua_pushnil(lua);
        lua_pushliteral(lua, "expected a string key");
        return 2;
    }
    size_t length = 0;
    const char *key = lua_tolstring(lua, 1, &length);
    if (memchr(key, 0, length)) {
        lua_pushnil(lua);
        lua_pushliteral(lua, "key contains a NUL byte");
        return 2;
    }
    int valid = state->parse && state->parse(key, output, sizeof output);
    if (valid) {
        lua_pushstring(lua, output);
        return 1;
    }
    lua_pushnil(lua);
    lua_pushstring(lua, output[0] ? output : "invalid key");
    return 2;
}

static const char *failed(FugueLua *state) {
    const char *message = lua_tostring(state->lua, -1);
    snprintf(state->error, sizeof state->error, "%s", message ? message : "Lua evaluation failed");
    lua_settop(state->lua, 0);
    return NULL;
}

static int prepend_package_path(FugueLua *state, const char *directory) {
    lua_State *lua = state->lua;
    lua_getglobal(lua, "package");
    lua_getfield(lua, -1, "path");
    const char *previous = lua_tostring(lua, -1);
    size_t length = 2 * strlen(directory) + strlen(previous ? previous : "") + 32;
    char *search = malloc(length);
    if (!search) {
        lua_settop(lua, 0);
        lua_pushliteral(lua, "Cannot allocate Lua module path");
        return 0;
    }
    snprintf(search, length, "%s/?.lua;%s/?/init.lua;%s", directory, directory, previous ? previous : "");
    lua_pushstring(lua, search);
    free(search);
    lua_setfield(lua, -3, "path");
    lua_settop(lua, 0);
    return 1;
}

FugueLua *fugue_lua_create(FugueLuaKeyParser parser) {
    FugueLua *state = calloc(1, sizeof *state);
    if (!state) return NULL;
    state->parse = parser;
    state->is_config = 1;
    state->lua = lua_newstate(allocate, state);
    if (!state->lua) {
        free(state);
        return NULL;
    }
    lua_State *lua = state->lua;
    luaL_openlibs(lua);
    harden_sandbox(state);
    lua_pushlightuserdata(lua, state);
    lua_pushcclosure(lua, parse_key, 1);
    lua_setglobal(lua, "_fugue_key");
    lua_sethook(lua, limit, LUA_MASKCOUNT, 1000);
    return state;
}

void fugue_lua_destroy(FugueLua *state) {
    if (state) {
        lua_close(state->lua);
        free(state);
    }
}

const char *fugue_lua_load(FugueLua *state, const char *prelude, const char *path, const char *directory) {
    lua_State *lua = state->lua;
    lua_settop(lua, 0);
    state->instructions = 0;
    state->error[0] = 0;
    lua_sethook(lua, limit, LUA_MASKCOUNT, 1000);
    if (luaL_loadbuffer(lua, prelude, strlen(prelude), "@Fugue keymap support") || lua_pcall(lua, 0, 0, 0)) {
        return failed(state);
    }
    if (!prepend_package_path(state, directory)) return failed(state);
    if (safe_load_file(lua, path) || lua_pcall(lua, 0, 0, 0)) return failed(state);
    lua_getglobal(lua, "_fugue_finish");
    if (lua_pcall(lua, 0, 1, 0)) return failed(state);
    if (!lua_isstring(lua, -1)) {
        lua_pushliteral(lua, "Invalid Lua configuration result");
        return failed(state);
    }
    return lua_tostring(lua, -1);
}

#define FUGUE_MAX_LITERAL_DEPTH 64

static void skip_lua_ws(const char **cursor) {
    const char *p = *cursor;
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
    *cursor = p;
}

static int is_ident_char(unsigned char c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
}

static int push_lua_string_literal(lua_State *lua, const char **cursor) {
    const char *p = *cursor;
    if (*p != '"') return 0;
    if (!lua_checkstack(lua, LUA_MINSTACK)) return 0;
    p++;
    luaL_Buffer buf;
    luaL_buffinit(lua, &buf);
    while (*p && *p != '"') {
        if (*p == '\\') {
            p++;
            if (!*p) return 0;
            if (*p >= '0' && *p <= '9') {
                int val = 0;
                for (int d = 0; d < 3 && *p >= '0' && *p <= '9'; d++, p++) {
                    val = val * 10 + (*p - '0');
                }
                if (val > 255) return 0;
                luaL_addchar(&buf, (char)(unsigned char)val);
            } else {
                char ch = *p++;
                switch (ch) {
                case 'n': ch = '\n'; break;
                case 'r': ch = '\r'; break;
                case 't': ch = '\t'; break;
                case '\\': case '"': case '\'': break;
                default: break;
                }
                luaL_addchar(&buf, ch);
            }
        } else {
            luaL_addchar(&buf, *p++);
        }
    }
    if (*p != '"') return 0;
    *cursor = p + 1;
    luaL_pushresult(&buf);
    return 1;
}

static int push_lua_literal(lua_State *lua, const char **cursor, int depth) {
    if (depth > FUGUE_MAX_LITERAL_DEPTH) return 0;
    if (!lua_checkstack(lua, 4)) return 0;
    skip_lua_ws(cursor);
    const char *p = *cursor;
    if (!*p) return 0;
    if (*p == '"') {
        return push_lua_string_literal(lua, cursor);
    }
    if (*p == '{') {
        p++;
        *cursor = p;
        lua_newtable(lua);
        int array_index = 1;
        skip_lua_ws(cursor);
        if (**cursor == '}') {
            (*cursor)++;
            return 1;
        }
        for (;;) {
            skip_lua_ws(cursor);
            if (**cursor == '}') {
                (*cursor)++;
                return 1;
            }
            if (**cursor == '[') {
                (*cursor)++;
                if (!push_lua_literal(lua, cursor, depth + 1)) return 0;
                if (lua_isnil(lua, -1)) return 0;
                if (lua_type(lua, -1) == LUA_TNUMBER && !isfinite(lua_tonumber(lua, -1))) return 0;
                skip_lua_ws(cursor);
                if (**cursor != ']') return 0;
                (*cursor)++;
                skip_lua_ws(cursor);
                if (**cursor != '=') return 0;
                (*cursor)++;
                if (!push_lua_literal(lua, cursor, depth + 1)) return 0;
                lua_rawset(lua, -3);
            } else {
                if (!push_lua_literal(lua, cursor, depth + 1)) return 0;
                lua_rawseti(lua, -2, array_index++);
            }
            skip_lua_ws(cursor);
            if (**cursor == ',') {
                (*cursor)++;
            } else if (**cursor == '}') {
                (*cursor)++;
                return 1;
            } else {
                return 0;
            }
        }
    }
    if (strncmp(p, "nil", 3) == 0 && !is_ident_char((unsigned char)p[3])) {
        lua_pushnil(lua);
        *cursor = p + 3;
        return 1;
    }
    if (strncmp(p, "true", 4) == 0 && !is_ident_char((unsigned char)p[4])) {
        lua_pushboolean(lua, 1);
        *cursor = p + 4;
        return 1;
    }
    if (strncmp(p, "false", 5) == 0 && !is_ident_char((unsigned char)p[5])) {
        lua_pushboolean(lua, 0);
        *cursor = p + 5;
        return 1;
    }
    if ((*p >= '0' && *p <= '9') || (*p == '-' && p[1] >= '0' && p[1] <= '9')) {
        if (p[0] == '0' && (p[1] == 'x' || p[1] == 'X')) return 0;
        if (p[0] == '-' && p[1] == '0' && (p[2] == 'x' || p[2] == 'X')) return 0;
        char *end = NULL;
#if defined(__APPLE__)
        double number = strtod_l(p, &end, NULL);
#else
        double number = strtod(p, &end);
#endif
        if (end > p && isfinite(number) && !is_ident_char((unsigned char)*end)) {
            lua_pushnumber(lua, (lua_Number)number);
            *cursor = end;
            return 1;
        }
    }
    return 0;
}

static int push_lua_expression_value(lua_State *lua, const char *expr) {
    if (!expr) {
        lua_pushnil(lua);
        return 1;
    }
    const char *cursor = expr;
    if (!push_lua_literal(lua, &cursor, 0)) return 0;
    skip_lua_ws(&cursor);
    return *cursor == '\0';
}

typedef struct {
    int callback;
    const char *context;
    const char *arguments;
    const char *event;
    int action;
    const char *result;
} FugueCallArgs;

static const char FUGUE_CALL_RESULT_KEY = 'r';

static int protected_fugue_call(lua_State *lua) {
    FugueCallArgs *args = (FugueCallArgs *)lua_touserdata(lua, 1);
    if (!lua_checkstack(lua, 8)) {
        return luaL_error(lua, "Lua stack overflow");
    }
    lua_getglobal(lua, "_fugue_call");
    lua_pushinteger(lua, args->callback);
    if (!push_lua_expression_value(lua, args->context) ||
        !push_lua_expression_value(lua, args->arguments) ||
        !push_lua_expression_value(lua, args->event)) {
        return luaL_error(lua, "Invalid Lua invocation payload");
    }
    lua_pushboolean(lua, args->action);
    lua_call(lua, 5, 1);
    if (!lua_isstring(lua, -1)) {
        return luaL_error(lua, "Invalid Lua action result");
    }
    /* Anchor the returned string in the registry so GC cannot collect it after lua_cpcall pops the stack. */
    lua_pushlightuserdata(lua, (void *)&FUGUE_CALL_RESULT_KEY);
    lua_pushvalue(lua, -2);
    lua_rawset(lua, LUA_REGISTRYINDEX);
    args->result = lua_tostring(lua, -1);
    return 0;
}

const char *fugue_lua_call(FugueLua *state, int callback, const char *context, const char *arguments, const char *event, int action) {
    lua_State *lua = state->lua;
    lua_settop(lua, 0);
    state->instructions = 0;
    state->error[0] = 0;
    lua_sethook(lua, limit, LUA_MASKCOUNT, 1000);
    FugueCallArgs args = { callback, context, arguments, event, action != 0, NULL };
    if (lua_cpcall(lua, protected_fugue_call, &args) != 0) {
        return failed(state);
    }
    return args.result;
}

const char *fugue_lua_error(FugueLua *state) {
    return state ? state->error : "Cannot create Lua state";
}

static int script_stop(lua_State *lua) {
    FugueLua *state = lua_touserdata(lua, lua_upvalueindex(1));
    if (!state->stopping) {
        state->stopping = 1;
        state->stop_code = (int)luaL_optinteger(lua, 1, 0);
    }
    arm_hook_both(lua, state, stop_hook);
    return luaL_error(lua, "__fugue_stop__");
}

static int script_host(lua_State *lua) {
    FugueLua *state = lua_touserdata(lua, lua_upvalueindex(1));
    size_t op_length = 0, json_length = 0, data_length = 0;
    const char *op = luaL_checklstring(lua, 1, &op_length);
    const char *json = luaL_optlstring(lua, 2, "{}", &json_length);
    const char *data = lua_isnoneornil(lua, 3) ? NULL : luaL_checklstring(lua, 3, &data_length);
    char *out_json = NULL, *out_data = NULL;
    size_t out_json_length = 0, out_data_length = 0;
    int status = state->host(state->host_context, op, json, json_length, data, data_length,
                             &out_json, &out_json_length, &out_data, &out_data_length);
    if (status) {
        lua_pushlstring(lua, out_json ? out_json : "host call failed", out_json ? out_json_length : 16);
        free(out_json);
        free(out_data);
        return lua_error(lua);
    }
    if (out_json) lua_pushlstring(lua, out_json, out_json_length); else lua_pushnil(lua);
    if (out_data) lua_pushlstring(lua, out_data, out_data_length); else lua_pushnil(lua);
    free(out_json);
    free(out_data);
    return 2;
}

void fugue_lua_set_host(FugueLua *state, FugueLuaHostFn host, void *context) {
    if (!state) return;
    state->host = host;
    state->host_context = context;
    lua_pushlightuserdata(state->lua, state);
    lua_pushcclosure(state->lua, script_host, 1);
    lua_setglobal(state->lua, "_fugue_host");
}

FugueLua *fugue_lua_script_create(FugueLuaHostFn host, void *context) {
    FugueLua *state = calloc(1, sizeof *state);
    if (!state) return NULL;
    state->limit = 1024u * 1024u * 1024u;
    state->is_config = 0;
    state->host = host;
    state->host_context = context;
    state->lua = lua_newstate(allocate, state);
    if (!state->lua) {
        free(state);
        return NULL;
    }
    lua_State *lua = state->lua;
    luaL_openlibs(lua);
    harden_sandbox(state);
    lua_pushlightuserdata(lua, state);
    lua_pushcclosure(lua, script_host, 1);
    lua_setglobal(lua, "_fugue_host");
    lua_pushlightuserdata(lua, state);
    lua_pushcclosure(lua, script_stop, 1);
    lua_setglobal(lua, "_fugue_stop");
    return state;
}

const char *fugue_lua_script_run(FugueLua *state, const char *prelude, const char *code, size_t code_length,
                                const char *chunk_name, const char *directory, const char *setup_json) {
    lua_State *lua = state->lua;
    lua_settop(lua, 0);
    state->error[0] = 0;
    if (luaL_loadbuffer(lua, prelude, strlen(prelude), "@Fugue script support") || lua_pcall(lua, 0, 0, 0)) {
        return failed(state);
    }
    if (!prepend_package_path(state, directory)) return failed(state);
    if (code && is_binary_chunk(code, code_length)) {
        snprintf(state->error, sizeof state->error, "attempt to load binary Lua bytecode");
        lua_settop(lua, 0);
        return NULL;
    }
    lua_getglobal(lua, "_fugue_main");
    const char *safe_code = code ? code : "";
    if (luaL_loadbuffer(lua, safe_code, code ? code_length : 0, chunk_name)) {
        const char *message = lua_tostring(lua, -1);
        snprintf(state->error, sizeof state->error, "%s", message ? message : "Lua syntax error");
        lua_settop(lua, 0);
        return NULL;
    }
    lua_pushstring(lua, setup_json);
    int status = lua_pcall(lua, 2, 1, 0);
    if (state->stopping) {
        lua_sethook(lua, NULL, 0, 0);
        lua_settop(lua, 0);
        lua_pushfstring(lua, "{\"status\":\"stopped\",\"code\":%d}", state->stop_code);
        return lua_tostring(lua, -1);
    }
    if (status) return failed(state);
    if (!lua_isstring(lua, -1)) {
        lua_pushliteral(lua, "Invalid Lua script result");
        return failed(state);
    }
    return lua_tostring(lua, -1);
}
