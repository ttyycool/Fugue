#include "fugue_vt_shim.h"
#include <ghostty/vt.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

struct FugueVtTerminal {
    GhosttyTerminal terminal;
    void *ctx;
    FugueVtEventFn event_fn;
    FugueVtStatusFn status_fn;
    FugueVtNotificationFn notification_fn;
    bool title_changed;
    bool pwd_changed;
    uint16_t cols;
    uint16_t rows;
    uint32_t cell_w;
    uint32_t cell_h;
};

static bool on_size(GhosttyTerminal terminal, void *context, GhosttySizeReportSize *out) {
    (void)terminal;
    FugueVtTerminal *t = (FugueVtTerminal *)context;
    if (!t || !out || !t->cols || !t->rows || !t->cell_w || !t->cell_h) return false;
    *out = (GhosttySizeReportSize){
        .rows = t->rows,
        .columns = t->cols,
        .cell_width = t->cell_w,
        .cell_height = t->cell_h,
    };
    return true;
}

static void on_write(GhosttyTerminal terminal, void *context, const uint8_t *data, size_t len) {
    (void)terminal;
    FugueVtTerminal *t = (FugueVtTerminal *)context;
    if (t && t->event_fn && data && len > 0) {
        t->event_fn(t->ctx, 1, data, len);
    }
}

static void on_title(GhosttyTerminal terminal, void *context) {
    (void)terminal;
    FugueVtTerminal *t = (FugueVtTerminal *)context;
    if (t) t->title_changed = true;
}

static void on_pwd(GhosttyTerminal terminal, void *context) {
    (void)terminal;
    FugueVtTerminal *t = (FugueVtTerminal *)context;
    if (t) t->pwd_changed = true;
}

static void on_status(GhosttyTerminal terminal, void *context, const GhosttyTerminalProgramStatus *r) {
    (void)terminal;
    FugueVtTerminal *t = (FugueVtTerminal *)context;
    if (!t || !t->status_fn || !r) return;
    t->status_fn(
        t->ctx,
        (int)r->state,
        (int)r->kind,
        (int)r->progress,
        (const char *)r->id.ptr,
        r->id.len,
        (const char *)r->app.ptr,
        r->app.len,
        (const char *)r->message.ptr,
        r->message.len,
        (const char *)r->title.ptr,
        r->title.len);
}

static void on_clipboard_write(GhosttyTerminal terminal, void *context, const GhosttyClipboardWrite *write) {
    (void)terminal;
    FugueVtTerminal *t = (FugueVtTerminal *)context;
    if (!write || !write->reply) return;
    GhosttyClipboardWriteReply reply = {
        .size = sizeof(reply),
        .result = GHOSTTY_CLIPBOARD_WRITE_RESULT_DENIED,
    };
    if (t && t->event_fn && write->location == GHOSTTY_CLIPBOARD_LOCATION_STANDARD && write->contents_len > 0) {
        for (size_t i = 0; i < write->contents_len; i++) {
            const GhosttyClipboardContent *content = &write->contents[i];
            const char *mime = (const char *)content->mime.ptr;
            bool is_text = content->mime.len == 0 ||
                (content->mime.len >= 10 && strncmp(mime, "text/plain", 10) == 0);
            if (!is_text) continue;
            t->event_fn(t->ctx, 6, content->data.ptr, content->data.len);
            reply.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS;
            break;
        }
    }
    write->reply(write, &reply);
}

static void on_progress(GhosttyTerminal terminal, void *context, const GhosttyTerminalProgressReport *report) {
    (void)terminal;
    FugueVtTerminal *t = (FugueVtTerminal *)context;
    if (!t || !t->event_fn || !report) return;
    uint8_t bytes[2] = {(uint8_t)report->state, (uint8_t)report->progress};
    t->event_fn(t->ctx, 8, bytes, 2);
}

static void on_bell(GhosttyTerminal terminal, void *context) {
    (void)terminal;
    FugueVtTerminal *t = (FugueVtTerminal *)context;
    if (t && t->event_fn) t->event_fn(t->ctx, 7, NULL, 0);
}

static void on_prompt(GhosttyTerminal terminal, void *context, const GhosttyTerminalSemanticPrompt *prompt) {
    (void)terminal;
    FugueVtTerminal *t = (FugueVtTerminal *)context;
    if (!t || !t->event_fn || !prompt) return;
    if (prompt->kind == GHOSTTY_SEMANTIC_PROMPT_PROMPT_START) {
        t->event_fn(t->ctx, 4, NULL, 0);
    } else if (prompt->kind == GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START) {
        t->event_fn(t->ctx, 9, NULL, 0);
    } else if (prompt->kind == GHOSTTY_SEMANTIC_PROMPT_COMMAND_END) {
        t->event_fn(t->ctx, 10, NULL, 0);
    }
}

static void on_notification(GhosttyTerminal terminal, void *context, const GhosttyTerminalDesktopNotification *notice) {
    (void)terminal;
    FugueVtTerminal *t = (FugueVtTerminal *)context;
    if (!t || !t->notification_fn || !notice) return;
    t->notification_fn(t->ctx, notice->title.ptr, notice->title.len, notice->body.ptr, notice->body.len);
}

// Keep libghostty's allocator and output struct on the C side. The
// decoder provides straight RGBA pixels only for the duration of this call.
bool fugue_vt_png_pixels(const GhosttyAllocator *allocator, GhosttySysImage *out,
                         const uint8_t *rgba, uint32_t width, uint32_t height) {
    if (!allocator || !out || !rgba || !width || !height || width > SIZE_MAX / 4 / height)
        return false;
    const size_t len = (size_t)width * height * 4;
    uint8_t *data = ghostty_alloc(allocator, len);
    if (!data) return false;
    memcpy(data, rgba, len);
    out->width = width;
    out->height = height;
    out->data = data;
    out->data_len = len;
    return true;
}

void fugue_vt_install_png(GhosttySysDecodePngFn callback) {
    ghostty_sys_set(GHOSTTY_SYS_OPT_DECODE_PNG, (const void *)callback);
}

static const uint64_t image_limit = 64 * 1024 * 1024;

static void install_hooks(FugueVtTerminal *t) {
    // Direct PTY bytes only. File and shared memory transports stay disabled.
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &image_limit);
    size_t continuation_max = 64 * 1024;
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_CONTINUATION_MAX_BYTES, &continuation_max);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_USERDATA, t);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY, (void *)on_write);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_SIZE, (void *)on_size);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, (void *)on_title);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_PWD_CHANGED, (void *)on_pwd);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS, (void *)on_status);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_DESKTOP_NOTIFICATION, (void *)on_notification);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT, (void *)on_prompt);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE, (void *)on_clipboard_write);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_BELL, (void *)on_bell);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_PROGRESS_REPORT, (void *)on_progress);
}

FugueVtTerminal *fugue_vt_new(uint16_t cols, uint16_t rows, size_t scrollback_max_bytes) {
    FugueVtTerminal *t = (FugueVtTerminal *)calloc(1, sizeof(*t));
    if (!t) return NULL;
    if (cols == 0) cols = 80;
    if (rows == 0) rows = 24;
    if (ghostty_terminal_new(NULL, &t->terminal, cols, rows) != GHOSTTY_SUCCESS) {
        free(t);
        return NULL;
    }
    t->cols = cols;
    t->rows = rows;
    t->cell_w = 9;
    t->cell_h = 20;
    size_t scrollback = scrollback_max_bytes ? scrollback_max_bytes : (32 * 1024 * 1024);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &scrollback);
    install_hooks(t);
    return t;
}

void fugue_vt_free(FugueVtTerminal *t) {
    if (!t) return;
    if (t->terminal) ghostty_terminal_free(t->terminal);
    free(t);
}

void fugue_vt_set_callbacks(
    FugueVtTerminal *t,
    void *ctx,
    FugueVtEventFn event_fn,
    FugueVtStatusFn status_fn,
    FugueVtNotificationFn notification_fn) {
    if (!t) return;
    t->ctx = ctx;
    t->event_fn = event_fn;
    t->status_fn = status_fn;
    t->notification_fn = notification_fn;
}

void fugue_vt_write(FugueVtTerminal *t, const uint8_t *data, size_t len) {
    if (!t || !data || len == 0) return;
    ghostty_terminal_vt_write(t->terminal, data, len);
    if (t->event_fn && t->title_changed) {
        GhosttyString title = {0};
        if (ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_TITLE, &title) == GHOSTTY_SUCCESS) {
            t->event_fn(t->ctx, 2, title.ptr, title.len);
        }
    }
    if (t->event_fn && t->pwd_changed) {
        GhosttyString pwd = {0};
        if (ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_PWD, &pwd) == GHOSTTY_SUCCESS) {
            t->event_fn(t->ctx, 3, pwd.ptr, pwd.len);
        }
    }
    t->title_changed = false;
    t->pwd_changed = false;
}

bool fugue_vt_resize(FugueVtTerminal *t, uint16_t cols, uint16_t rows, uint32_t cell_w, uint32_t cell_h) {
    if (!t || cols == 0 || rows == 0) return false;
    if (cell_w == 0) cell_w = t->cell_w ? t->cell_w : 9;
    if (cell_h == 0) cell_h = t->cell_h ? t->cell_h : 20;
    if (ghostty_terminal_resize(t->terminal, cols, rows, cell_w, cell_h) != GHOSTTY_SUCCESS) {
        return false;
    }
    t->cols = cols;
    t->rows = rows;
    t->cell_w = cell_w;
    t->cell_h = cell_h;
    return true;
}

void fugue_vt_reset(FugueVtTerminal *t) {
    if (!t) return;
    ghostty_terminal_reset(t->terminal);
    t->title_changed = false;
    t->pwd_changed = false;
}

bool fugue_vt_dimensions(FugueVtTerminal *t, uint16_t *cols_out, uint16_t *rows_out) {
    if (!t) return false;
    uint16_t c = 0, r = 0;
    if (ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_COLS, &c) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_ROWS, &r) != GHOSTTY_SUCCESS) {
        return false;
    }
    if (cols_out) *cols_out = c;
    if (rows_out) *rows_out = r;
    return true;
}

bool fugue_vt_is_alt_screen(FugueVtTerminal *t) {
    if (!t) return false;
    GhosttyTerminalScreen screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY;
    if (ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen) != GHOSTTY_SUCCESS) {
        return false;
    }
    return screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE;
}

// Generation zero means the active screen has never held graphics.
// This avoids serializing scrollback twice for ordinary VT subscriptions.
bool fugue_vt_has_graphics(FugueVtTerminal *t) {
    GhosttyKittyGraphics graphics = NULL;
    uint64_t generation = 0;
    return t && ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS,
                                     &graphics) == GHOSTTY_SUCCESS &&
           graphics && ghostty_kitty_graphics_get(graphics, GHOSTTY_KITTY_GRAPHICS_DATA_GENERATION,
                                                   &generation) == GHOSTTY_SUCCESS &&
           generation != 0;
}

bool fugue_vt_bracketed_paste(FugueVtTerminal *t) {
    if (!t || !t->terminal) return false;
    GhosttyTerminalModeConfig mode = { .mode = GHOSTTY_MODE_BRACKETED_PASTE, .value = false };
    if (ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_MODE, &mode) != GHOSTTY_SUCCESS) {
        return false;
    }
    return mode.value;
}

int fugue_vt_encode_paste(
    FugueVtTerminal *t,
    const uint8_t *data,
    size_t len,
    uint8_t *out,
    size_t capacity,
    size_t *out_len) {
    if (!t || !t->terminal || !out_len || (len > 0 && !data)) return -1;
    *out_len = 0;
    if (len == 0) return 0;
    bool bracketed = fugue_vt_bracketed_paste(t);
    char *mutable_buf = (char *)malloc(len);
    if (!mutable_buf) return -1;
    memcpy(mutable_buf, data, len);
    size_t written = 0;
    GhosttyResult res = ghostty_paste_encode(
        mutable_buf,
        len,
        bracketed,
        (char *)out,
        capacity,
        &written);
    free(mutable_buf);
    *out_len = written;
    if (res == GHOSTTY_SUCCESS) return 0;
    if (res == GHOSTTY_OUT_OF_SPACE) return 1;
    return -1;
}

int fugue_vt_snapshot_encode(FugueVtTerminal *t, uint8_t **out_ptr, size_t *out_len) {
    if (!t || !out_ptr || !out_len) return -1;
    *out_ptr = NULL;
    *out_len = 0;
    GhosttyResult res = ghostty_snapshot_encode_alloc(t->terminal, NULL, out_ptr, out_len);
    return res == GHOSTTY_SUCCESS ? 0 : (int)res;
}

FugueVtTerminal *fugue_vt_snapshot_decode(const uint8_t *data, size_t len) {
    if (!data || len == 0) return NULL;
    GhosttySnapshotDecoder decoder = NULL;
    if (ghostty_snapshot_decoder_new_buf(NULL, &decoder, data, len) != GHOSTTY_SUCCESS) {
        return NULL;
    }
    bool retain = true;
    ghostty_snapshot_decoder_set(decoder, GHOSTTY_SNAPSHOT_DECODER_OPT_KITTY_IMAGE_STORAGE_LIMIT, &image_limit);
    ghostty_snapshot_decoder_set(decoder, GHOSTTY_SNAPSHOT_DECODER_OPT_RETAIN_CONTINUATION, &retain);
    GhosttyTerminal terminal = NULL;
    GhosttyResult res = ghostty_snapshot_decoder_decode(decoder, &terminal);
    ghostty_snapshot_decoder_free(decoder);
    if (res != GHOSTTY_SUCCESS || !terminal) {
        return NULL;
    }
    FugueVtTerminal *t = (FugueVtTerminal *)calloc(1, sizeof(*t));
    if (!t) {
        ghostty_terminal_free(terminal);
        return NULL;
    }
    t->terminal = terminal;
    t->cell_w = 9;
    t->cell_h = 20;
    ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_COLS, &t->cols);
    ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_ROWS, &t->rows);
    install_hooks(t);
    return t;
}

int fugue_vt_format(FugueVtTerminal *t, int format_kind, bool trim, bool unwrap, uint8_t **out_ptr, size_t *out_len) {
    if (!t || !out_ptr || !out_len) return -1;
    *out_ptr = NULL;
    *out_len = 0;
    GhosttyFormatterTerminalOptions opts = GHOSTTY_INIT_SIZED(GhosttyFormatterTerminalOptions);
    opts.emit = (format_kind == 1) ? GHOSTTY_FORMATTER_FORMAT_VT : GHOSTTY_FORMATTER_FORMAT_PLAIN;
    opts.trim = trim;
    opts.unwrap = unwrap;
    opts.extra.size = sizeof(opts.extra);
    opts.extra.screen.size = sizeof(opts.extra.screen);
    if (format_kind == 1) {
        /* Not libghostty's palette dump: it writes all 256 entries, so a client painting with its
         * own theme would get libghostty's built-in defaults over it. The Rust side emits only the
         * entries a program changed (fugue_vt_palettes). */
        opts.extra.palette = false;
        opts.extra.modes = true;
        opts.extra.scrolling_region = true;
        opts.extra.tabstops = true;
        opts.extra.pwd = true;
        opts.extra.keyboard = true;
        opts.extra.screen.cursor = true;
        opts.extra.screen.style = true;
        opts.extra.screen.hyperlink = true;
        opts.extra.screen.kitty_keyboard = true;
    }
    GhosttyFormatter formatter = NULL;
    GhosttyResult res = ghostty_formatter_terminal_new(NULL, &formatter, t->terminal, opts);
    if (res != GHOSTTY_SUCCESS || !formatter) return (int)res;
    res = ghostty_formatter_format_alloc(formatter, NULL, out_ptr, out_len);
    ghostty_formatter_free(formatter);
    return res == GHOSTTY_SUCCESS ? 0 : (int)res;
}

int fugue_vt_palettes(FugueVtTerminal *t, uint8_t current_out[768], uint8_t defaults_out[768]) {
    if (!t || !current_out || !defaults_out) return -1;
    GhosttyColorRgb current[256];
    GhosttyColorRgb defaults[256];
    if (ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_COLOR_PALETTE, &current) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT, &defaults) != GHOSTTY_SUCCESS) {
        return -1;
    }
    for (size_t i = 0; i < 256; i++) {
        current_out[i * 3] = current[i].r;
        current_out[i * 3 + 1] = current[i].g;
        current_out[i * 3 + 2] = current[i].b;
        defaults_out[i * 3] = defaults[i].r;
        defaults_out[i * 3 + 1] = defaults[i].g;
        defaults_out[i * 3 + 2] = defaults[i].b;
    }
    return 0;
}

int fugue_vt_viewport_plain(FugueVtTerminal *t, bool trim, uint8_t **out_ptr, size_t *out_len) {
    if (!t || !out_ptr || !out_len) return -1;
    *out_ptr = NULL;
    *out_len = 0;
    uint16_t cols = 0, rows = 0;
    if (!fugue_vt_dimensions(t, &cols, &rows) || cols == 0 || rows == 0) return -1;

    GhosttyGridRef start = GHOSTTY_INIT_SIZED(GhosttyGridRef);
    GhosttyGridRef end = GHOSTTY_INIT_SIZED(GhosttyGridRef);
    GhosttyPoint p_start = {
        .tag = GHOSTTY_POINT_TAG_VIEWPORT,
        .value = { .coordinate = { .x = 0, .y = 0 } },
    };
    GhosttyPoint p_end = {
        .tag = GHOSTTY_POINT_TAG_VIEWPORT,
        .value = { .coordinate = { .x = (uint16_t)(cols - 1), .y = (uint32_t)(rows - 1) } },
    };
    if (ghostty_terminal_grid_ref(t->terminal, p_start, &start) != GHOSTTY_SUCCESS ||
        ghostty_terminal_grid_ref(t->terminal, p_end, &end) != GHOSTTY_SUCCESS) {
        return fugue_vt_format(t, 0, trim, false, out_ptr, out_len);
    }

    GhosttySelection sel = GHOSTTY_INIT_SIZED(GhosttySelection);
    sel.start = start;
    sel.end = end;
    sel.rectangle = false;

    GhosttyFormatterTerminalOptions opts = GHOSTTY_INIT_SIZED(GhosttyFormatterTerminalOptions);
    opts.emit = GHOSTTY_FORMATTER_FORMAT_PLAIN;
    opts.trim = trim;
    opts.unwrap = false;
    opts.selection = &sel;
    opts.extra.size = sizeof(opts.extra);
    opts.extra.screen.size = sizeof(opts.extra.screen);

    GhosttyFormatter formatter = NULL;
    GhosttyResult res = ghostty_formatter_terminal_new(NULL, &formatter, t->terminal, opts);
    if (res != GHOSTTY_SUCCESS || !formatter) return (int)res;
    res = ghostty_formatter_format_alloc(formatter, NULL, out_ptr, out_len);
    ghostty_formatter_free(formatter);
    return res == GHOSTTY_SUCCESS ? 0 : (int)res;
}

int fugue_vt_prompt_rows(FugueVtTerminal *t, uint32_t *out, size_t cap, size_t *out_len, size_t *total_out) {
    if (!t || !out_len) return -1;
    *out_len = 0;
    size_t total = 0;
    if (ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, &total) != GHOSTTY_SUCCESS) return -1;
    if (total_out) *total_out = total;
    size_t found = 0;
    for (size_t y = 0; y < total; y++) {
        GhosttyGridRef ref = GHOSTTY_INIT_SIZED(GhosttyGridRef);
        GhosttyPoint point = { .tag = GHOSTTY_POINT_TAG_SCREEN, .value = { .coordinate = { .x = 0, .y = (uint32_t)y } } };
        if (ghostty_terminal_grid_ref(t->terminal, point, &ref) != GHOSTTY_SUCCESS) continue;
        GhosttyRow row;
        if (ghostty_grid_ref_row(&ref, &row) != GHOSTTY_SUCCESS) continue;
        GhosttyRowSemanticPrompt semantic = GHOSTTY_ROW_SEMANTIC_NONE;
        if (ghostty_row_get(row, GHOSTTY_ROW_DATA_SEMANTIC_PROMPT, &semantic) != GHOSTTY_SUCCESS) continue;
        if (semantic == GHOSTTY_ROW_SEMANTIC_PROMPT) {
            if (out && found < cap) out[found] = (uint32_t)y;
            found++;
        }
    }
    *out_len = found;
    return 0;
}

void fugue_vt_free_buf(uint8_t *ptr, size_t len) {
    if (ptr) ghostty_free(NULL, ptr, len);
}
