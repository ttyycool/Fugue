#include "CTerminal.h"
#include "theme_data.h"
#include "inline_media.h"
#include <ghostty/vt.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <unistd.h>
#include <fcntl.h>
#include <util.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <libproc.h>
#include <sys/proc_info.h>
#include <time.h>
#include <errno.h>
#include <spawn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <limits.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>

struct TCTerminal {
    pthread_mutex_t lock;
    bool lock_initialized;
    atomic_uint ui_waiters;
    GhosttyTerminal terminal;
    GhosttyRenderState render;
    GhosttyRenderStateRowIterator iterator;
    GhosttyRenderStateRowCells cells;
    GhosttyRenderStateImageIterator images;
    uint64_t image_list_token;
    uint64_t image_seen_generation;
    bool image_state_fresh;
    bool images_disabled;
    bool inline_images_use_shm;
    double pixels_per_point;
    /* iTerm2 inline images: the content of OSC 1337 File= strings, teed off the stream. */
    uint8_t osc_state;
    TCBytes osc_content;
    bool multipart_active;
    TCBytes multipart_arguments;
    TCBytes multipart_payload;
    /* Kitty commands for a finished iTerm2 image, written once the stream is at ground. */
    TCBytes pending_commands;
    TCBytes pending_shm;
    uint32_t next_inline_image_id;
    GhosttyKeyEncoder encoder;
    GhosttyMouseEncoder mouse_encoder;
    GhosttyMouseEncoderSize mouse_size;
    bool mouse_options_dirty;
    GhosttySelectionGesture selection_gesture;
    GhosttySearch search;
    void *context;
    TCEventFn event;
    TCStatusFn status;
    TCNotificationFn notification;
    bool title_changed, pwd_changed;
    bool render_held;
    bool held_viewport_computed;
    bool hold_had_unrendered_dirty;
    double hold_started;
    uint8_t *held_highlights;
    uint16_t held_search_columns, held_search_rows;
    char *held_viewport;
    size_t held_viewport_length;
    TCScrollbar held_scrollbar;
    bool held_scrollbar_valid;
    _Atomic uint64_t generation;
    uint16_t render_overscan_below;
    uint16_t render_frame_extra_rows;
    bool render_dirty_force_full;
    bool render_released;
    uint64_t search_generation;
    TCCell *row_cell_buf;
    size_t row_cell_cap;
    uint32_t *row_cp_buf;
    size_t row_cp_cap;
    size_t *row_cp_offsets;
    size_t row_cp_offsets_cap;
    /* Server-backed terminals: the server answers VT queries, not this copy. */
    bool reply_disabled;
    /* The configured theme, applied again after a snapshot replaces the terminal. */
    bool has_theme;
    TCVTThemeColors cached_theme;
    uint32_t cached_palette[256];
};

static inline void tc_lock_ui(TCTerminal *t) {
    atomic_fetch_add_explicit(&t->ui_waiters, 1, memory_order_acq_rel);
    pthread_mutex_lock(&t->lock);
    atomic_fetch_sub_explicit(&t->ui_waiters, 1, memory_order_acq_rel);
}
static inline void tc_unlock_scoped(TCTerminal **tp) {
    if (tp && *tp) pthread_mutex_unlock(&(*tp)->lock);
}
#define TC_SCOPED_UI_LOCK(t) \
    tc_lock_ui(t); \
    TCTerminal *tc_scoped_lock_guard_ __attribute__((cleanup(tc_unlock_scoped), unused)) = (t)

void tc_terminal_lock(TCTerminal *t) {
    if (!t) return;
    tc_lock_ui(t);
}
void tc_terminal_unlock(TCTerminal *t) {
    if (!t) return;
    pthread_mutex_unlock(&t->lock);
}
bool tc_terminal_has_ui_waiters(TCTerminal *t) {
    return t && atomic_load_explicit(&t->ui_waiters, memory_order_acquire) > 0;
}

static uint8_t *search_highlights(TCTerminal *, uint16_t *, uint16_t *);
static void discard_pending_images(TCTerminal *);
static void iterm_reset(TCTerminal *);
static bool on_size(GhosttyTerminal terminal, void *context, GhosttySizeReportSize *out) {
    (void)context;
    uint16_t columns = 0, rows = 0;
    uint32_t width = 0, height = 0;
    if (!out || ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_COLS, &columns) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_ROWS, &rows) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_WIDTH_PX, &width) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_HEIGHT_PX, &height) != GHOSTTY_SUCCESS ||
        !columns || !rows || !width || !height) return false;
    *out = (GhosttySizeReportSize){.rows = rows, .columns = columns,
        .cell_width = width / columns, .cell_height = height / rows};
    return true;
}
static double monotonic_time(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (double)now.tv_sec + (double)now.tv_nsec / 1000000000.0;
}
static void clear_held_frame(TCTerminal *t) {
    free(t->held_highlights); t->held_highlights = NULL;
    tc_buffer_free(t->held_viewport, t->held_viewport_length); t->held_viewport = NULL;
    t->held_viewport_length = 0;
    t->held_viewport_computed = false;
    t->hold_had_unrendered_dirty = false;
    t->held_search_columns = 0; t->held_search_rows = 0;
    t->held_scrollbar_valid = false;
}
static bool ensure_render_state(TCTerminal *t) {
    if (!t || !t->terminal) return false;
    if (!t->render) {
        if (ghostty_render_state_new(NULL, &t->render) != GHOSTTY_SUCCESS) return false;
        t->image_state_fresh = true;
        t->render_overscan_below = 0;
        t->render_frame_extra_rows = 0;
        t->render_dirty_force_full = true;
    }
    if (!t->iterator && ghostty_render_state_row_iterator_new(NULL, &t->iterator) != GHOSTTY_SUCCESS) {
        return false;
    }
    if (!t->cells && ghostty_render_state_row_cells_new(NULL, &t->cells) != GHOSTTY_SUCCESS) {
        return false;
    }
    return true;
}
static void release_render_state_locked(TCTerminal *t) {
    free(t->row_cell_buf); t->row_cell_buf = NULL; t->row_cell_cap = 0;
    free(t->row_cp_buf); t->row_cp_buf = NULL; t->row_cp_cap = 0;
    free(t->row_cp_offsets); t->row_cp_offsets = NULL; t->row_cp_offsets_cap = 0;
    if (t->cells) { ghostty_render_state_row_cells_free(t->cells); t->cells = NULL; }
    if (t->iterator) { ghostty_render_state_row_iterator_free(t->iterator); t->iterator = NULL; }
    if (t->images) { ghostty_render_state_image_iterator_free(t->images); t->images = NULL; }
    if (t->render) { ghostty_render_state_free(t->render); t->render = NULL; }
    t->image_state_fresh = true;
    t->render_overscan_below = 0;
    t->render_frame_extra_rows = 0;
    t->render_dirty_force_full = true;
}
static void on_render_hold(GhosttyTerminal terminal, void *context, bool held) {
    TCTerminal *t = context;
    if (held == t->render_held) return;
    if (held) {
        // Capture here: bytes after the begin marker have not been parsed yet.
        if (!ensure_render_state(t) || ghostty_render_state_update(t->render, terminal) != GHOSTTY_SUCCESS) {
            GhosttyTerminalModeConfig mode = { .mode = GHOSTTY_MODE_SYNC_OUTPUT, .value = false };
            ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_MODE, &mode);
            if (t->render_released) release_render_state_locked(t);
            return;
        }
        GhosttyRenderStateDirty raw_dirty = GHOSTTY_RENDER_STATE_DIRTY_FALSE;
        ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_DIRTY, &raw_dirty);
        t->hold_had_unrendered_dirty = (raw_dirty != GHOSTTY_RENDER_STATE_DIRTY_FALSE);
        // Only compute search highlights when Find is active; viewport text is formatted
        // lazily from the frozen render state only if queried while held.
        t->held_highlights = t->search ? search_highlights(t, &t->held_search_columns, &t->held_search_rows) : NULL;
        t->held_viewport = NULL;
        t->held_viewport_length = 0;
        t->held_viewport_computed = false;
        t->held_scrollbar_valid = tc_terminal_scrollbar(t, &t->held_scrollbar);
        t->hold_started = monotonic_time();
        t->render_held = true;
    } else {
        bool force_full = t->hold_had_unrendered_dirty || t->search != NULL;
        clear_held_frame(t);
        t->render_held = false;
        // Preserve libghostty per-row dirty bits across normal BSU/ESU cycles so TUI
        // frames that only mutate a subset of rows stay on the incremental partial path.
        if (force_full) t->render_dirty_force_full = true;
        // A released (hidden) terminal keeps the state this hold needed: a TUI sends a BSU/ESU
        // pair with every frame, and freeing here made each frame allocate, fill and free the
        // whole state again on the main thread (the free is an madvise, seconds under memory
        // pressure). The owner frees it once the frames stop (tc_terminal_release_lingering_render_state).
    }
    const uint8_t value = held ? 1 : 0;
    if (t->event) t->event(t->context, 5, &value, 1);
}
void tc_terminal_release_render_hold(TCTerminal *t) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    if (!t->render_held) return;
    GhosttyTerminalModeConfig mode = { .mode = GHOSTTY_MODE_SYNC_OUTPUT, .value = false };
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_MODE, &mode);
    // Setting a mode through the API deliberately does not invoke the callback.
    on_render_hold(t->terminal, t, false);
}
void tc_terminal_release_render_state(TCTerminal *t) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    t->render_released = true;
    if (t->render_held && monotonic_time() - t->hold_started >= 1.0) {
        tc_terminal_release_render_hold(t);
    }
    if (t->render_held) return;
    release_render_state_locked(t);
}
bool tc_terminal_render_state_lingers(TCTerminal *t) {
    if (!t) return false;
    TC_SCOPED_UI_LOCK(t);
    return t->render_released && !t->render_held && t->render != NULL;
}
void tc_terminal_release_lingering_render_state(TCTerminal *t) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    if (t->render_released && !t->render_held) release_render_state_locked(t);
}
bool tc_terminal_has_render_state(TCTerminal *t) {
    if (!t) return false;
    TC_SCOPED_UI_LOCK(t);
    return t->render != NULL || t->iterator != NULL || t->cells != NULL ||
        t->row_cell_buf != NULL || t->row_cp_buf != NULL || t->row_cp_offsets != NULL;
}
bool tc_terminal_render_held(TCTerminal *t) {
    if (!t) return false;
    TC_SCOPED_UI_LOCK(t);
    if (t->render_held && monotonic_time() - t->hold_started >= 1.0)
        tc_terminal_release_render_hold(t);
    return t->render_held;
}
static bool update_render_state(TCTerminal *t) {
    if (tc_terminal_render_held(t)) return t->render != NULL;
    if (!ensure_render_state(t)) return false;
    return ghostty_render_state_update(t->render, t->terminal) == GHOSTTY_SUCCESS;
}

static void on_write(GhosttyTerminal terminal, void *context, const uint8_t *data, size_t len) {
    (void)terminal;
    TCTerminal *t = context;
    if (t->event && !t->reply_disabled) t->event(t->context, 1, data, len);
}
static void on_title(GhosttyTerminal terminal, void *context) {
    (void)terminal;
    TCTerminal *t = context;
    t->title_changed = true;
}
static void on_pwd(GhosttyTerminal terminal, void *context) {
    (void)terminal;
    TCTerminal *t = context;
    t->pwd_changed = true;
}
static void on_status(GhosttyTerminal terminal, void *context, const GhosttyTerminalProgramStatus *r) {
    (void)terminal;
    TCTerminal *t = context;
    if (!t->status) return;
    char *id = strndup((const char *)r->id.ptr, r->id.len);
    char *app = strndup((const char *)r->app.ptr, r->app.len);
    char *msg = strndup((const char *)r->message.ptr, r->message.len);
    char *title = strndup((const char *)r->title.ptr, r->title.len);
    if (id && app && msg && title) t->status(t->context, r->state, r->kind, r->progress, id, app, msg, title);
    free(id); free(app); free(msg); free(title);
}
/* Event kinds 6 (clipboard text written via OSC 52 / OSC 1337 / OSC 5522) and 7 (BEL). */
static void on_clipboard_write(GhosttyTerminal terminal, void *context, const GhosttyClipboardWrite *write) {
    (void)terminal;
    TCTerminal *t = context;
    if (!write || !write->reply) return;
    GhosttyClipboardWriteReply reply = {.size = sizeof(reply), .result = GHOSTTY_CLIPBOARD_WRITE_RESULT_DENIED};
    if (t->event && write->location == GHOSTTY_CLIPBOARD_LOCATION_STANDARD && write->contents_len > 0) {
        for (size_t i = 0; i < write->contents_len; i++) {
            const GhosttyClipboardContent *content = &write->contents[i];
            const char *mime = (const char *)content->mime.ptr;
            bool text = content->mime.len == 0 ||
                (content->mime.len >= 10 && strncmp(mime, "text/plain", 10) == 0);
            if (!text) continue;
            t->event(t->context, 6, content->data.ptr, content->data.len);
            reply.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS;
            break;
        }
        if (reply.result != GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS) reply.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_UNSUPPORTED;
    }
    write->reply(write, &reply);
}
/* Event kind 8: OSC 9;4 progress, as two bytes (state, progress or 0xff when omitted). */
static void on_progress(GhosttyTerminal terminal, void *context, const GhosttyTerminalProgressReport *report) {
    (void)terminal;
    TCTerminal *t = context;
    if (!t->event || !report || report->size < offsetof(GhosttyTerminalProgressReport, progress) + sizeof(report->progress)) return;
    uint8_t bytes[2] = {(uint8_t)report->state, (uint8_t)report->progress};
    t->event(t->context, 8, bytes, 2);
}
static void on_bell(GhosttyTerminal terminal, void *context) {
    (void)terminal;
    TCTerminal *t = context;
    if (t->event) t->event(t->context, 7, NULL, 0);
}
static void on_prompt(GhosttyTerminal terminal, void *context, const GhosttyTerminalSemanticPrompt *prompt) {
    (void)terminal;
    TCTerminal *t = context;
    if (prompt->kind == GHOSTTY_SEMANTIC_PROMPT_PROMPT_START && t->event)
        t->event(t->context, 4, NULL, 0);
}
static void on_notification(GhosttyTerminal terminal, void *context, const GhosttyTerminalDesktopNotification *notice) {
    (void)terminal;
    TCTerminal *t = context;
    if (!notice || !t->notification || notice->size < offsetof(GhosttyTerminalDesktopNotification, body) + sizeof(notice->body)) return;
    t->notification(t->context, notice->title.ptr, notice->title.len, notice->body.ptr, notice->body.len);
}
void tc_terminal_notification_callback(TCTerminal *t, TCNotificationFn callback) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    t->notification = callback;
}

/* ---- Kitty graphics ------------------------------------------------------------ */

#define TC_KITTY_PLACEHOLDER 0x10EEEEu
#define TC_DEFAULT_IMAGE_STORAGE_LIMIT (320ull * 1000ull * 1000ull)

/* PNG decoder for Kitty f=100 payloads. The library stores straight-alpha RGBA (frame
   composition blends in that space), while CoreGraphics only draws premultiplied, so the
   result is un-premultiplied after drawing. Only PNG is accepted: f=100 means PNG, and
   refusing other formats keeps ImageIO's other decoders away from untrusted output.
   Runs on whichever thread feeds the terminal; ImageIO is safe for separate sources. */
static bool decode_png(void *userdata, const GhosttyAllocator *allocator,
                       const uint8_t *data, size_t data_len, GhosttySysImage *out) {
    (void)userdata;
    if (!allocator || !data || !data_len || data_len > (size_t)LONG_MAX || !out) return false;
    CFDataRef bytes = CFDataCreateWithBytesNoCopy(kCFAllocatorDefault, data, (CFIndex)data_len, kCFAllocatorNull);
    if (!bytes) return false;
    const void *keys[] = { kCGImageSourceShouldCache, kCGImageSourceTypeIdentifierHint };
    const void *values[] = { kCFBooleanFalse, CFSTR("public.png") };
    CFDictionaryRef options = CFDictionaryCreate(kCFAllocatorDefault, keys, values, 2,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CGImageSourceRef source = options ? CGImageSourceCreateWithData(bytes, options) : NULL;
    CFRelease(bytes);
    CGImageRef image = NULL;
    if (source) {
        CFStringRef type = CGImageSourceGetType(source);
        if (type && CFStringCompare(type, CFSTR("public.png"), 0) == kCFCompareEqualTo)
            image = CGImageSourceCreateImageAtIndex(source, 0, options);
        CFRelease(source);
    }
    if (options) CFRelease(options);
    if (!image) return false;
    size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
    bool ok = false;
    if (width && height && width <= UINT32_MAX && height <= UINT32_MAX && width <= SIZE_MAX / 4 / height) {
        size_t length = width * height * 4;
        uint8_t *pixels = ghostty_alloc(allocator, length);
        CGColorSpaceRef space = pixels ? CGColorSpaceCreateWithName(kCGColorSpaceSRGB) : NULL;
        CGContextRef context = space ? CGBitmapContextCreate(pixels, width, height, 8, width * 4, space,
            (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big) : NULL;
        if (context) {
            CGRect rect = CGRectMake(0, 0, (CGFloat)width, (CGFloat)height);
            CGContextClearRect(context, rect);
            CGContextSetBlendMode(context, kCGBlendModeCopy);
            CGContextDrawImage(context, rect, image);
            CGContextRelease(context);
            tc_unpremultiply_rgba(pixels, width * height);
            *out = (GhosttySysImage){ .width = (uint32_t)width, .height = (uint32_t)height,
                                      .data = pixels, .data_len = length };
            ok = true;
        } else if (pixels) {
            ghostty_free(allocator, pixels, length);
        }
        if (space) CGColorSpaceRelease(space);
    }
    CGImageRelease(image);
    return ok;
}

static pthread_once_t image_decoder_once = PTHREAD_ONCE_INIT;
/* The decoder is process-global in libghostty-vt; install it once for every terminal. */
static void install_image_decoder(void) {
    ghostty_sys_set(GHOSTTY_SYS_OPT_DECODE_PNG, (const void *)decode_png);
}

static void configure_kitty_graphics(TCTerminal *t) {
    pthread_once(&image_decoder_once, install_image_decoder);
    uint64_t limit = TC_DEFAULT_IMAGE_STORAGE_LIMIT;
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &limit);
    // Same mediums as Ghostty: libghostty-vt only reads regular files, deletes temporary
    // files after reading, and accepts those only from /tmp or the user's temporary dir
    // when the name contains "tty-graphics-protocol".
    bool enabled = true;
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_FILE, &enabled);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_SHARED_MEM, &enabled);
    char temp_dir[PATH_MAX];
    size_t needed = confstr(_CS_DARWIN_USER_TEMP_DIR, temp_dir, sizeof temp_dir);
    if (needed == 0 || needed > sizeof temp_dir) strcpy(temp_dir, "/tmp");
    size_t length = strlen(temp_dir);
    while (length > 1 && temp_dir[length - 1] == '/') temp_dir[--length] = '\0';
    GhosttyString directory = { .ptr = (const uint8_t *)temp_dir, .len = length };
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_TEMP_FILE, &directory);
}

void tc_terminal_set_image_storage_limit(TCTerminal *t, uint64_t bytes) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    t->images_disabled = bytes == 0;
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &bytes);
    atomic_fetch_add_explicit(&t->generation, 1, memory_order_release);
}

static GhosttyKittyGraphics kitty_graphics(TCTerminal *t) {
    GhosttyKittyGraphics graphics = NULL;
    if (ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS, &graphics) != GHOSTTY_SUCCESS)
        return NULL;
    return graphics;
}

static uint64_t monotonic_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000u + (uint64_t)now.tv_nsec / 1000000u;
}

bool tc_terminal_image_animation_tick(TCTerminal *t, uint64_t *delay_ms) {
    if (delay_ms) *delay_ms = 0;
    if (!t || !delay_ms) return false;
    TC_SCOPED_UI_LOCK(t);
    // A synchronized-output hold freezes the frame; animations resume when it ends.
    if (tc_terminal_render_held(t)) return false;
    GhosttyKittyGraphics graphics = kitty_graphics(t);
    if (!graphics) return false;
    uint64_t now = monotonic_ms(), next = 0;
    if (ghostty_kitty_graphics_animation_tick(graphics, now, &next) != GHOSTTY_SUCCESS) return false;
    *delay_ms = next > now ? next - now : 0;
    return true;
}

uint64_t tc_terminal_image_list_token(TCTerminal *t) {
    if (!t) return 0;
    TC_SCOPED_UI_LOCK(t);
    if (!t->render) return t->image_list_token;
    uint64_t generation = 0;
    ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_IMAGE_PLACEMENTS_GENERATION, &generation);
    // The library's generation is only comparable within one render state, so a rebuilt
    // state always yields a new token.
    if (t->image_state_fresh || generation != t->image_seen_generation) {
        t->image_state_fresh = false;
        t->image_seen_generation = generation;
        t->image_list_token++;
    }
    return t->image_list_token;
}

size_t tc_terminal_image_placements(TCTerminal *t, TCImagePlacement *out, size_t capacity) {
    if (!t) return 0;
    TC_SCOPED_UI_LOCK(t);
    if (!t->render) return 0;
    if (!t->images && ghostty_render_state_image_iterator_new(NULL, &t->images) != GHOSTTY_SUCCESS) return 0;
    if (ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_IMAGE_ITERATOR, &t->images) != GHOSTTY_SUCCESS)
        return 0;
    size_t count = 0;
    while (ghostty_render_state_image_iterator_next(t->images)) {
        GhosttyImageProtocol protocol = GHOSTTY_IMAGE_PROTOCOL_MAX_VALUE;
        GhosttyRenderStateImageLayer layer = GHOSTTY_RENDER_STATE_IMAGE_LAYER_ABOVE_TEXT;
        TCImagePlacement p = {0};
        GhosttyRenderStateImageData keys[] = {
            GHOSTTY_RENDER_STATE_IMAGE_DATA_PROTOCOL,
            GHOSTTY_RENDER_STATE_IMAGE_DATA_IMAGE_ID,
            GHOSTTY_RENDER_STATE_IMAGE_DATA_IMAGE_GENERATION,
            GHOSTTY_RENDER_STATE_IMAGE_DATA_LAYER,
            GHOSTTY_RENDER_STATE_IMAGE_DATA_Z,
            GHOSTTY_RENDER_STATE_IMAGE_DATA_VIEWPORT_COL,
            GHOSTTY_RENDER_STATE_IMAGE_DATA_VIEWPORT_ROW,
            GHOSTTY_RENDER_STATE_IMAGE_DATA_GRID_COLS,
            GHOSTTY_RENDER_STATE_IMAGE_DATA_GRID_ROWS,
            GHOSTTY_RENDER_STATE_IMAGE_DATA_CELL_OFFSET_X,
            GHOSTTY_RENDER_STATE_IMAGE_DATA_CELL_OFFSET_Y,
            GHOSTTY_RENDER_STATE_IMAGE_DATA_PIXEL_WIDTH,
            GHOSTTY_RENDER_STATE_IMAGE_DATA_PIXEL_HEIGHT,
            GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_X,
            GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_Y,
            GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_WIDTH,
            GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_HEIGHT,
        };
        void *values[] = {
            &protocol, &p.image_id, &p.image_generation, &layer, &p.z,
            &p.viewport_column, &p.viewport_row, &p.grid_columns, &p.grid_rows,
            &p.offset_x, &p.offset_y, &p.pixel_width, &p.pixel_height,
            &p.source_x, &p.source_y, &p.source_width, &p.source_height,
        };
        size_t key_count = sizeof keys / sizeof keys[0];
        // Skip protocols this renderer does not know; later libraries may add some.
        if (ghostty_render_state_image_get_multi(t->images, key_count, keys, values, NULL) != GHOSTTY_SUCCESS ||
            protocol != GHOSTTY_IMAGE_PROTOCOL_KITTY || !p.pixel_width || !p.pixel_height) continue;
        p.layer = (uint8_t)layer;
        if (out && count < capacity) out[count] = p;
        count++;
    }
    return count;
}

void tc_image_free(void *pixels) { free(pixels); }

uint8_t *tc_terminal_image_rgba(TCTerminal *t, uint32_t image_id, uint32_t *width, uint32_t *height,
                                uint64_t *generation) {
    if (width) *width = 0;
    if (height) *height = 0;
    if (generation) *generation = 0;
    if (!t) return NULL;
    TC_SCOPED_UI_LOCK(t);
    GhosttyKittyGraphics graphics = kitty_graphics(t);
    // A placement can outlive its image for one frame under a synchronized-output hold.
    GhosttyKittyGraphicsImage image = graphics ? ghostty_kitty_graphics_image(graphics, image_id) : NULL;
    if (!image) return NULL;
    uint32_t w = 0, h = 0;
    GhosttyKittyImageFormat format = GHOSTTY_KITTY_IMAGE_FORMAT_RGBA;
    const uint8_t *data = NULL;
    size_t length = 0;
    uint64_t current = 0;
    if (ghostty_kitty_graphics_image_get(image, GHOSTTY_KITTY_IMAGE_DATA_WIDTH, &w) != GHOSTTY_SUCCESS ||
        ghostty_kitty_graphics_image_get(image, GHOSTTY_KITTY_IMAGE_DATA_HEIGHT, &h) != GHOSTTY_SUCCESS ||
        ghostty_kitty_graphics_image_get(image, GHOSTTY_KITTY_IMAGE_DATA_FORMAT, &format) != GHOSTTY_SUCCESS ||
        ghostty_kitty_graphics_image_get(image, GHOSTTY_KITTY_IMAGE_DATA_GENERATION, &current) != GHOSTTY_SUCCESS ||
        ghostty_kitty_graphics_image_get(image, GHOSTTY_KITTY_IMAGE_DATA_DATA_PTR, &data) != GHOSTTY_SUCCESS ||
        ghostty_kitty_graphics_image_get(image, GHOSTTY_KITTY_IMAGE_DATA_DATA_LEN, &length) != GHOSTTY_SUCCESS ||
        !data || !w || !h) return NULL;
    size_t bytes_per_pixel = format == GHOSTTY_KITTY_IMAGE_FORMAT_RGBA ? 4 :
        format == GHOSTTY_KITTY_IMAGE_FORMAT_RGB ? 3 :
        format == GHOSTTY_KITTY_IMAGE_FORMAT_GRAY_ALPHA ? 2 :
        format == GHOSTTY_KITTY_IMAGE_FORMAT_GRAY ? 1 : 0;
    if (!bytes_per_pixel || (size_t)w > SIZE_MAX / 4 / h) return NULL;
    size_t count = (size_t)w * h;
    if (length < count * bytes_per_pixel) return NULL;
    uint8_t *pixels = malloc(count * 4);
    if (!pixels) return NULL;
    uint8_t *o = pixels;
    for (size_t i = 0; i < count; i++, o += 4) {
        uint8_t r, g, b, a;
        const uint8_t *s = data + i * bytes_per_pixel;
        switch (bytes_per_pixel) {
        case 4: r = s[0]; g = s[1]; b = s[2]; a = s[3]; break;
        case 3: r = s[0]; g = s[1]; b = s[2]; a = 255; break;
        case 2: r = g = b = s[0]; a = s[1]; break;
        default: r = g = b = s[0]; a = 255; break;
        }
        if (a != 255) {
            r = (uint8_t)(((unsigned)r * a + 127u) / 255u);
            g = (uint8_t)(((unsigned)g * a + 127u) / 255u);
            b = (uint8_t)(((unsigned)b * a + 127u) / 255u);
        }
        o[0] = r; o[1] = g; o[2] = b; o[3] = a;
    }
    if (width) *width = w;
    if (height) *height = h;
    if (generation) *generation = current;
    return pixels;
}

static void install_terminal_hooks(TCTerminal *t) {
    size_t scrollback = 16 * 1024 * 1024;
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &scrollback);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_USERDATA, t);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY, (void *)on_write);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_SIZE, (void *)on_size);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, (void *)on_title);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_PWD_CHANGED, (void *)on_pwd);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS, (void *)on_status);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_DESKTOP_NOTIFICATION, (void *)on_notification);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT, (void *)on_prompt);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_RENDER_HOLD, (void *)on_render_hold);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE, (void *)on_clipboard_write);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_BELL, (void *)on_bell);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_PROGRESS_REPORT, (void *)on_progress);
    /* Also after a snapshot restore: the terminal it makes starts without the image settings. */
    configure_kitty_graphics(t);
}

TCTerminal *tc_terminal_new(uint16_t columns, uint16_t rows) {
    TCTerminal *t = calloc(1, sizeof(*t));
    if (!t) return NULL;
    pthread_mutexattr_t attr;
    if (pthread_mutexattr_init(&attr) != 0) {
        free(t); return NULL;
    }
    pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE);
    int mutex_err = pthread_mutex_init(&t->lock, &attr);
    pthread_mutexattr_destroy(&attr);
    if (mutex_err != 0) {
        free(t); return NULL;
    }
    t->lock_initialized = true;
    atomic_init(&t->ui_waiters, 0);
    atomic_init(&t->generation, 0);
    if (ghostty_terminal_new(NULL, &t->terminal, columns, rows) != GHOSTTY_SUCCESS ||
        ghostty_key_encoder_new(NULL, &t->encoder) != GHOSTTY_SUCCESS ||
        ghostty_mouse_encoder_new(NULL, &t->mouse_encoder) != GHOSTTY_SUCCESS ||
        ghostty_selection_gesture_new(NULL, &t->selection_gesture) != GHOSTTY_SUCCESS) {
        tc_terminal_free(t); return NULL;
    }
    t->render_dirty_force_full = true;
    t->pixels_per_point = 2;
    t->inline_images_use_shm = true;
    install_terminal_hooks(t);
    tc_terminal_theme(t, false);
    bool deduplicate = true;
    ghostty_mouse_encoder_setopt(t->mouse_encoder, GHOSTTY_MOUSE_ENCODER_OPT_TRACK_LAST_CELL, &deduplicate);
    t->mouse_options_dirty = true;
    return t;
}

void tc_terminal_set_reply_enabled(TCTerminal *t, bool enabled) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    t->reply_disabled = !enabled;
}

bool tc_terminal_restore_snapshot(TCTerminal *t, const uint8_t *data, size_t len) {
    if (!t || !data || len == 0) return false;
    GhosttySnapshotDecoder decoder = NULL;
    if (ghostty_snapshot_decoder_new_buf(NULL, &decoder, data, len) != GHOSTTY_SUCCESS) {
        return false;
    }
    GhosttyTerminal decoded = NULL;
    GhosttyResult res = ghostty_snapshot_decoder_decode(decoder, &decoded);
    ghostty_snapshot_decoder_free(decoder);
    if (res != GHOSTTY_SUCCESS || !decoded) return false;

    TC_SCOPED_UI_LOCK(t);
    tc_terminal_release_render_hold(t);
    if (t->search) { ghostty_search_free(t->search); t->search = NULL; t->search_generation++; }
    if (t->selection_gesture) ghostty_selection_gesture_reset(t->selection_gesture, t->terminal);
    if (t->terminal) ghostty_terminal_free(t->terminal);
    t->terminal = decoded;
    install_terminal_hooks(t);
    if (t->has_theme) {
        tc_terminal_apply_vt_theme_palette(t, &t->cached_theme, t->cached_palette);
    } else {
        tc_terminal_theme(t, false);
    }
    ghostty_mouse_encoder_reset(t->mouse_encoder);
    t->mouse_options_dirty = true;
    t->title_changed = false;
    t->pwd_changed = false;
    t->render_dirty_force_full = true;
    atomic_fetch_add_explicit(&t->generation, 1, memory_order_acq_rel);
    return true;
}
void tc_terminal_free(TCTerminal *t) {
    if (!t) return;
    clear_held_frame(t);
    discard_pending_images(t);
    tc_bytes_free(&t->osc_content);
    tc_bytes_free(&t->multipart_arguments);
    tc_bytes_free(&t->multipart_payload);
    tc_bytes_free(&t->pending_commands);
    tc_bytes_free(&t->pending_shm);
    free(t->row_cell_buf);
    free(t->row_cp_buf);
    free(t->row_cp_offsets);
    if (t->search) ghostty_search_free(t->search);
    if (t->selection_gesture) ghostty_selection_gesture_free(t->selection_gesture, t->terminal);
    if (t->encoder) ghostty_key_encoder_free(t->encoder);
    if (t->mouse_encoder) ghostty_mouse_encoder_free(t->mouse_encoder);
    if (t->cells) ghostty_render_state_row_cells_free(t->cells);
    if (t->iterator) ghostty_render_state_row_iterator_free(t->iterator);
    if (t->images) ghostty_render_state_image_iterator_free(t->images);
    if (t->render) ghostty_render_state_free(t->render);
    if (t->terminal) ghostty_terminal_free(t->terminal);
    if (t->lock_initialized) {
        pthread_mutex_destroy(&t->lock);
        t->lock_initialized = false;
    }
    free(t);
}
void tc_terminal_callbacks(TCTerminal *t, void *context, TCEventFn event, TCStatusFn status) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    t->context = context; t->event = event; t->status = status;
}
void tc_terminal_set_scrollback_max_bytes(TCTerminal *t, size_t max_bytes) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    if (!t->terminal) return;
    const size_t min_bytes = 4 * 1024 * 1024;
    const size_t max_cap = 512 * 1024 * 1024;
    size_t clamped = max_bytes < min_bytes ? min_bytes : (max_bytes > max_cap ? max_cap : max_bytes);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &clamped);
}
/* ---- iTerm2 inline images (OSC 1337 File=) ------------------------------------------- */
/* libghostty-vt does not implement them, so their content is teed off the stream: every byte
   still goes to the terminal (which discards the sequence), and a copy of the content between
   OSC start and end is kept only when it starts with one of the prefixes below. A finished
   image becomes Kitty graphics commands, written once the stream is back at ground. */

enum { TC_OSC_IDLE, TC_OSC_DECIDING, TC_OSC_CAPTURING, TC_OSC_IGNORING };
#define TC_OSC_DECIDE_BYTES 20 /* longest prefix is 19 bytes */
static const char *const iterm_prefixes[] = {
    "1337;File=", "1337;MultipartFile=", "1337;FilePart=", "1337;FileEnd",
};

static void multipart_reset(TCTerminal *t) {
    t->multipart_active = false;
    tc_bytes_clear(&t->multipart_arguments);
    tc_bytes_clear(&t->multipart_payload);
}

static void discard_pending_images(TCTerminal *t) {
    tc_bytes_clear(&t->pending_commands);
    tc_shm_unlink_all(&t->pending_shm);
    tc_bytes_clear(&t->pending_shm);
}

static void iterm_reset(TCTerminal *t) {
    t->osc_state = TC_OSC_IDLE;
    tc_bytes_clear(&t->osc_content);
    multipart_reset(t);
    discard_pending_images(t);
}

static void osc_ignore(TCTerminal *t) {
    static const char part[] = "1337;FilePart=";
    // A part that cannot be kept spoils the whole multipart transfer.
    if (t->osc_state == TC_OSC_CAPTURING && t->osc_content.length >= sizeof part - 1 &&
        memcmp(t->osc_content.bytes, part, sizeof part - 1) == 0) multipart_reset(t);
    t->osc_state = TC_OSC_IGNORING;
    tc_bytes_clear(&t->osc_content);
}

/* Whether OSC content starting with `bytes` is an iTerm2 file sequence: TC_OSC_CAPTURING
   when a prefix matches, TC_OSC_IGNORING when none can, TC_OSC_DECIDING when too short. */
static uint8_t classify_osc(const uint8_t *bytes, size_t length) {
    bool possible = false;
    for (size_t i = 0; i < sizeof iterm_prefixes / sizeof iterm_prefixes[0]; i++) {
        size_t prefix = strlen(iterm_prefixes[i]);
        size_t compared = length < prefix ? length : prefix;
        if (memcmp(bytes, iterm_prefixes[i], compared) != 0) continue;
        if (length >= prefix) return TC_OSC_CAPTURING;
        possible = true;
    }
    return possible ? TC_OSC_DECIDING : TC_OSC_IGNORING;
}

static void osc_decide(TCTerminal *t) {
    uint8_t state = classify_osc(t->osc_content.bytes, t->osc_content.length);
    if (state == TC_OSC_IGNORING) osc_ignore(t);
    else t->osc_state = state;
}

static void osc_tee(TCTerminal *t, const uint8_t *bytes, size_t length) {
    if (t->osc_state == TC_OSC_DECIDING) {
        size_t room = TC_OSC_DECIDE_BYTES - t->osc_content.length;
        size_t take = length < room ? length : room;
        if (!tc_bytes_append(&t->osc_content, bytes, take)) { osc_ignore(t); return; }
        bytes += take;
        length -= take;
        osc_decide(t);
    }
    if (t->osc_state != TC_OSC_CAPTURING || !length) return;
    if (t->osc_content.length + length > (size_t)TC_ITERM_MAX_PAYLOAD + 4096 ||
        !tc_bytes_append(&t->osc_content, bytes, length)) osc_ignore(t);
}

static void iterm_show(TCTerminal *t, const uint8_t *arguments, size_t arguments_length,
                       const uint8_t *file, size_t file_length) {
    uint16_t columns = 0, rows = 0;
    uint32_t width = 0, height = 0;
    if (t->images_disabled || !file_length ||
        ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_COLS, &columns) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_ROWS, &rows) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_WIDTH_PX, &width) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_HEIGHT_PX, &height) != GHOSTTY_SUCCESS ||
        !columns || !rows || width < columns || height < rows) return;
    // Kitty clients pick their own IDs, usually small ones; stay out of their way.
    if (t->next_inline_image_id < 0xF0000000u) t->next_inline_image_id = 0xF0000000u;
    TCInlineImageTarget target = {
        .cell_width = width / columns, .cell_height = height / rows,
        .pixels_per_point = t->pixels_per_point, .columns = columns, .rows = rows,
        .image_id = t->next_inline_image_id++, .shared_memory = t->inline_images_use_shm,
    };
    tc_iterm_image_commands((const char *)arguments, arguments_length, file, file_length, &target,
                            &t->pending_commands, &t->pending_shm);
}

static bool content_starts(const TCBytes *content, const char *prefix) {
    size_t length = strlen(prefix);
    return content->length >= length && memcmp(content->bytes, prefix, length) == 0;
}

static void osc_finish(TCTerminal *t, GhosttyTerminalStringEnd end) {
    bool complete = end == GHOSTTY_TERMINAL_STRING_END_BEL || end == GHOSTTY_TERMINAL_STRING_END_ST_ESC ||
        end == GHOSTTY_TERMINAL_STRING_END_ST_C1;
    TCBytes *content = &t->osc_content;
    if (complete && t->osc_state == TC_OSC_CAPTURING) {
        if (content_starts(content, "1337;File=")) {
            const uint8_t *arguments = content->bytes + 10;
            size_t rest = content->length - 10;
            const uint8_t *colon = memchr(arguments, ':', rest);
            if (colon) {
                TCBytes file = {0};
                size_t arguments_length = (size_t)(colon - arguments);
                if (tc_base64_decode_append(colon + 1, rest - arguments_length - 1, &file))
                    iterm_show(t, arguments, arguments_length, file.bytes, file.length);
                tc_bytes_free(&file);
            }
        } else if (content_starts(content, "1337;MultipartFile=")) {
            multipart_reset(t);
            t->multipart_active = tc_bytes_append(&t->multipart_arguments, content->bytes + 19, content->length - 19);
        } else if (content_starts(content, "1337;FilePart=")) {
            size_t length = content->length - 14;
            if (t->multipart_active &&
                (t->multipart_payload.length + length > TC_ITERM_MAX_PAYLOAD ||
                 !tc_bytes_append(&t->multipart_payload, content->bytes + 14, length))) multipart_reset(t);
        } else if (content->length == 12 && content_starts(content, "1337;FileEnd")) {
            if (t->multipart_active) {
                TCBytes file = {0};
                if (tc_base64_decode_append(t->multipart_payload.bytes, t->multipart_payload.length, &file))
                    iterm_show(t, t->multipart_arguments.bytes, t->multipart_arguments.length, file.bytes, file.length);
                tc_bytes_free(&file);
            }
            multipart_reset(t);
        }
    }
    t->osc_state = TC_OSC_IDLE;
    tc_bytes_clear(content);
}

static void write_pending_images(TCTerminal *t) {
    if (!t->pending_commands.length) return;
    ghostty_terminal_vt_write(t->terminal, t->pending_commands.bytes, t->pending_commands.length);
    // The terminal unlinks the shared memory it read; remove anything it did not.
    discard_pending_images(t);
}

/* Feeds the stream to libghostty-vt in order, stopping at OSC boundaries to tee iTerm2
   image content and at ground to write the Kitty commands for a finished image. */
static void feed_stream(TCTerminal *t, const uint8_t *data, size_t len) {
    size_t offset = 0;
    while (offset < len || t->pending_commands.length) {
        // An OSC already known not to be an image needs no stop at its end: the next start
        // resets the state anyway.
        uint32_t want = GHOSTTY_TERMINAL_BOUNDARY_OSC_START;
        if (t->osc_state == TC_OSC_DECIDING || t->osc_state == TC_OSC_CAPTURING)
            want |= GHOSTTY_TERMINAL_BOUNDARY_OSC_END;
        if (t->pending_commands.length) want |= GHOSTTY_TERMINAL_BOUNDARY_GROUND;
        GhosttyTerminalWriteStop stop = GHOSTTY_INIT_SIZED(GhosttyTerminalWriteStop);
        const uint8_t *rest = offset < len ? data + offset : NULL;
        GhosttyResult result = ghostty_terminal_vt_write_until(t->terminal, rest, len - offset, want, &stop);
        if (result == GHOSTTY_INVALID_VALUE) {
            if (offset < len) ghostty_terminal_vt_write(t->terminal, data + offset, len - offset);
            iterm_reset(t);
            return;
        }
        size_t consumed = stop.consumed;
        if (t->osc_state == TC_OSC_DECIDING || t->osc_state == TC_OSC_CAPTURING) {
            size_t content = consumed;
            if ((stop.reached & GHOSTTY_TERMINAL_BOUNDARY_OSC_END) && content) content--; // the terminator
            osc_tee(t, data + offset, content);
        }
        offset += consumed;
        if (result != GHOSTTY_SUCCESS) break; // consumed the rest without reaching a boundary
        if (stop.reached & GHOSTTY_TERMINAL_BOUNDARY_OSC_END) osc_finish(t, stop.end);
        if (stop.reached & GHOSTTY_TERMINAL_BOUNDARY_OSC_START) {
            tc_bytes_clear(&t->osc_content);
            // Most OSCs (titles, prompts, links) are told apart by their first bytes, which
            // are usually in this chunk already.
            size_t visible = len - offset < TC_OSC_DECIDE_BYTES ? len - offset : TC_OSC_DECIDE_BYTES;
            t->osc_state = classify_osc(data + offset, visible);
            if (t->osc_state == TC_OSC_CAPTURING) t->osc_state = TC_OSC_DECIDING; // tee from the start
        }
        if (stop.reached & GHOSTTY_TERMINAL_BOUNDARY_GROUND) write_pending_images(t);
    }
}

void tc_terminal_set_inline_image_shared_memory(TCTerminal *t, bool enabled) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    t->inline_images_use_shm = enabled;
}

void tc_terminal_set_image_scale(TCTerminal *t, double pixels_per_point) {
    if (!t || !(pixels_per_point > 0) || pixels_per_point > 16) return;
    TC_SCOPED_UI_LOCK(t);
    t->pixels_per_point = pixels_per_point;
}

static void terminal_write_locked(TCTerminal *t, const uint8_t *data, size_t len) {
    feed_stream(t, data, len);
    if (len) {
        t->mouse_options_dirty = true;
        atomic_fetch_add_explicit(&t->generation, 1, memory_order_release);
    }
    if (t->event && t->title_changed) {
        GhosttyString title;
        if (ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_TITLE, &title) == GHOSTTY_SUCCESS)
            t->event(t->context, 2, title.ptr, title.len);
    }
    if (t->event && t->pwd_changed) {
        GhosttyString pwd;
        if (ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_PWD, &pwd) == GHOSTTY_SUCCESS)
            t->event(t->context, 3, pwd.ptr, pwd.len);
    }
    t->title_changed = false; t->pwd_changed = false;
}
void tc_terminal_write(TCTerminal *t, const uint8_t *data, size_t len) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    terminal_write_locked(t, data, len);
}
void tc_terminal_write_background(TCTerminal *t, const uint8_t *data, size_t len) {
    if (!t) return;
    pthread_mutex_lock(&t->lock);
    TCTerminal *tc_scoped_lock_guard_ __attribute__((cleanup(tc_unlock_scoped), unused)) = (t);
    terminal_write_locked(t, data, len);
}
void tc_terminal_resize(TCTerminal *t, uint16_t columns, uint16_t rows) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    if (!t->terminal) return;
    ghostty_terminal_resize(t->terminal, columns, rows, 9, 20);
    atomic_fetch_add_explicit(&t->generation, 1, memory_order_release);
}
void tc_terminal_resize_cells(TCTerminal *t, uint16_t columns, uint16_t rows,
                              uint32_t cell_width, uint32_t cell_height) {
    if (!t || !cell_width || !cell_height) return;
    TC_SCOPED_UI_LOCK(t);
    ghostty_terminal_resize(t->terminal, columns, rows, cell_width, cell_height);
    atomic_fetch_add_explicit(&t->generation, 1, memory_order_release);
}
void tc_terminal_reset(TCTerminal *t) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    tc_terminal_release_render_hold(t);
    if (t->search) { ghostty_search_free(t->search); t->search = NULL; t->search_generation++; }
    ghostty_selection_gesture_reset(t->selection_gesture, t->terminal);
    ghostty_terminal_reset(t->terminal);
    iterm_reset(t);
    ghostty_mouse_encoder_reset(t->mouse_encoder);
    t->mouse_options_dirty = true;
    t->title_changed = false; t->pwd_changed = false;
    t->render_dirty_force_full = true;
    atomic_fetch_add_explicit(&t->generation, 1, memory_order_release);
}
TCVTThemeColors tc_vt_theme_colors(bool dark) {
    return dark ? fugue_dark_theme : fugue_light_theme;
}
static GhosttyColorRgb color_rgb(uint32_t color) {
    return (GhosttyColorRgb){ .r = color >> 16, .g = color >> 8, .b = color };
}
static void tc_terminal_apply_vt_theme(TCTerminal *t, const TCVTThemeColors *colors, const uint32_t *ansi16, bool generate, bool harmonious);
void tc_terminal_theme(TCTerminal *t, bool dark) {
    TCVTThemeColors colors = tc_vt_theme_colors(dark);
    tc_terminal_apply_vt_theme(t, &colors, dark ? fugue_dark_palette : fugue_light_palette,
        dark ? fugue_dark_palette_generate : fugue_light_palette_generate,
        dark ? fugue_dark_palette_harmonious : fugue_light_palette_harmonious);
}
bool tc_color_parse(const char *text, size_t length, uint32_t *output) {
    if (!text || !output) return false;
    GhosttyColorRgb color;
    if (ghostty_color_parse(text, length, &color) != GHOSTTY_SUCCESS) return false;
    *output = (uint32_t)color.r << 16 | (uint32_t)color.g << 8 | color.b;
    return true;
}
void tc_vt_theme_palette(const TCVTThemeColors *colors, const uint32_t *ansi16, bool generate, bool harmonious, uint32_t *output) {
    if (!colors || !ansi16 || !output) return;
    GhosttyColorRgb foreground = color_rgb(colors->foreground), background = color_rgb(colors->background), palette[256];
    ghostty_color_palette_default(palette);
    for (size_t i = 0; i < 16; i++) palette[i] = color_rgb(ansi16[i]);
    if (generate) ghostty_color_palette_generate(palette, NULL, &background, &foreground, harmonious, palette);
    for (size_t i = 0; i < 256; i++) output[i] = (uint32_t)palette[i].r << 16 | (uint32_t)palette[i].g << 8 | palette[i].b;
}
static void tc_terminal_apply_vt_theme(TCTerminal *t, const TCVTThemeColors *colors, const uint32_t *ansi16, bool generate, bool harmonious) {
    if (!t || !colors || !ansi16) return;
    uint32_t palette[256];
    tc_vt_theme_palette(colors, ansi16, generate, harmonious, palette);
    tc_terminal_apply_vt_theme_palette(t, colors, palette);
}
void tc_terminal_apply_vt_theme_palette(TCTerminal *t, const TCVTThemeColors *configured, const uint32_t *palette256) {
    if (!t || !configured || !palette256) return;
    TC_SCOPED_UI_LOCK(t);
    t->has_theme = true;
    t->cached_theme = *configured;
    memcpy(t->cached_palette, palette256, sizeof(t->cached_palette));
    tc_terminal_release_render_hold(t);
    GhosttyColorRgb foreground = color_rgb(configured->foreground), background = color_rgb(configured->background);
    GhosttyColorRgb cursor = color_rgb(configured->cursor), palette[256];
    for (size_t i = 0; i < 256; i++) palette[i] = color_rgb(palette256[i]);
    // Defaults retain program OSC overrides; OSC resets reveal the current theme.
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &foreground);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &background);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &cursor);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, palette);
    t->render_dirty_force_full = true;
}
static uint32_t rgb(GhosttyColorRgb c) { return (uint32_t)c.r << 16 | (uint32_t)c.g << 8 | c.b; }
bool tc_terminal_background(TCTerminal *t, uint32_t *background) {
    if (!t || !background) return false;
    TC_SCOPED_UI_LOCK(t);
    if (!update_render_state(t)) return false;
    GhosttyRenderStateColors colors = GHOSTTY_INIT_SIZED(GhosttyRenderStateColors);
    if (ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors) != GHOSTTY_SUCCESS) return false;
    *background = rgb(colors.background);
    return true;
}
static bool render_cursor_with_colors(TCTerminal *t, const GhosttyRenderStateColors *colors, TCCursor *cursor) {
    *cursor = (TCCursor){0};
    GhosttyRenderStateCursor c = GHOSTTY_INIT_SIZED(GhosttyRenderStateCursor);
    if (ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_CURSOR, &c) != GHOSTTY_SUCCESS ||
        !c.viewport_has_value) return false;
    bool has_color = colors && colors->cursor_has_value;
    *cursor = (TCCursor){ .column = c.viewport_x, .row = c.viewport_y, .style = c.visual_style,
        .visible = c.visible, .blinking = c.blinking, .wide_tail = c.wide_tail,
        .has_color = has_color, .color = has_color ? rgb(colors->cursor) : 0 };
    return true;
}
static bool render_cursor(TCTerminal *t, TCCursor *cursor) {
    GhosttyRenderStateColors colors = GHOSTTY_INIT_SIZED(GhosttyRenderStateColors);
    bool has_colors = ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors) == GHOSTTY_SUCCESS;
    return render_cursor_with_colors(t, has_colors ? &colors : NULL, cursor);
}
bool tc_terminal_cursor(TCTerminal *t, TCCursor *cursor) {
    if (!cursor) return false;
    *cursor = (TCCursor){0};
    if (!t) return false;
    TC_SCOPED_UI_LOCK(t);
    if (!update_render_state(t)) return false;
    return render_cursor(t, cursor);
}
bool tc_terminal_cursor_defaults(TCTerminal *t, int style, bool blink) {
    if (!t || style < 0 || style > 2) return false;
    TC_SCOPED_UI_LOCK(t);
    GhosttyTerminalCursorStyle configured = (GhosttyTerminalCursorStyle)style;
    return ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_STYLE, &configured) == GHOSTTY_SUCCESS &&
        ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_BLINK, &blink) == GHOSTTY_SUCCESS;
}
static bool link_row(TCTerminal *t, uint32_t y, GhosttyGridRef *ref, bool *wrap, bool *continuation) {
    GhosttyPoint point = { .tag = GHOSTTY_POINT_TAG_SCREEN, .value.coordinate = { 0, y } };
    GhosttyRow row;
    return ghostty_terminal_grid_ref(t->terminal, point, ref) == GHOSTTY_SUCCESS &&
        ghostty_grid_ref_row(ref, &row) == GHOSTTY_SUCCESS &&
        ghostty_row_get(row, GHOSTTY_ROW_DATA_WRAP, wrap) == GHOSTTY_SUCCESS &&
        ghostty_row_get(row, GHOSTTY_ROW_DATA_WRAP_CONTINUATION, continuation) == GHOSTTY_SUCCESS;
}
static bool link_scalar(char **buffer, size_t *capacity, char *stack, size_t *length, uint32_t scalar) {
    if (scalar > 0x10ffff || (scalar >= 0xd800 && scalar <= 0xdfff)) return false;
    size_t count = scalar < 0x80 ? 1 : scalar < 0x800 ? 2 : scalar < 0x10000 ? 3 : 4;
    if (*length > 65536 - count) return false;
    if (*length + count > *capacity) {
        size_t next_cap = 65536;
        char *grown = malloc(next_cap);
        if (!grown) return false;
        memcpy(grown, *buffer, *length);
        if (*buffer != stack) free(*buffer);
        *buffer = grown;
        *capacity = next_cap;
    }
    char *dst = *buffer;
    if (count == 1) dst[(*length)++] = (char)scalar;
    else {
        dst[(*length)++] = (char)((count == 2 ? 0xc0 : count == 3 ? 0xe0 : 0xf0) |
                                  (scalar >> (6 * (count - 1))));
        for (size_t i = count - 1; i > 0; i--) dst[(*length)++] = (char)(0x80 | ((scalar >> (6 * (i - 1))) & 0x3f));
    }
    return true;
}
static bool viewport_point(TCTerminal *t, int column, int row, bool overscan, GhosttyPoint *point) {
    uint16_t columns = 0, rows = 0;
    TCScrollbar scrollbar;
    if (column < 0 || row < 0 ||
        ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_COLS, &columns) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_ROWS, &rows) != GHOSTTY_SUCCESS ||
        column >= columns || (uint32_t)row >= (uint32_t)rows + (overscan ? 1 : 0) ||
        !tc_terminal_scrollbar(t, &scrollbar) || scrollbar.offset + (uint32_t)row >= scrollbar.total ||
        scrollbar.offset + (uint32_t)row > UINT32_MAX) return false;
    *point = (GhosttyPoint){ .tag = GHOSTTY_POINT_TAG_SCREEN,
        .value.coordinate = { (uint16_t)column, (uint32_t)(scrollbar.offset + (uint32_t)row) } };
    return true;
}
static char *link_context(TCTerminal *t, int column, int row, bool overscan, TCLinkContext *context, size_t *length) {
    *context = (TCLinkContext){0};
    *length = 0;
    if (tc_terminal_render_held(t)) return NULL;
    GhosttyPoint point;
    if (!viewport_point(t, column, row, overscan, &point)) return NULL;
    uint16_t columns = 0;
    ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_COLS, &columns);
    GhosttyGridRef hit;
    GhosttyCell cell;
    GhosttyCellWide wide;
    GhosttyStyle style = GHOSTTY_INIT_SIZED(GhosttyStyle);
    if (ghostty_terminal_grid_ref(t->terminal, point, &hit) != GHOSTTY_SUCCESS ||
        ghostty_grid_ref_cell(&hit, &cell) != GHOSTTY_SUCCESS ||
        ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &wide) != GHOSTTY_SUCCESS ||
        wide == GHOSTTY_CELL_WIDE_SPACER_HEAD) return NULL;
    if (wide == GHOSTTY_CELL_WIDE_SPACER_TAIL) {
        if (!hit.x) return NULL;
        hit.x--;
    }
    if (ghostty_grid_ref_style(&hit, &style) != GHOSTTY_SUCCESS || style.invisible) return NULL;
    size_t uri_length = 0;
    GhosttyResult result = ghostty_grid_ref_hyperlink_uri(&hit, NULL, 0, &uri_length);
    if (result != GHOSTTY_SUCCESS && result != GHOSTTY_OUT_OF_SPACE) return NULL;
    if (uri_length) {
        if (uri_length > 65536) return NULL;
        size_t alloc_len = uri_length;
        uint8_t *uri = ghostty_alloc(NULL, alloc_len);
        if (!uri) return NULL;
        if (ghostty_grid_ref_hyperlink_uri(&hit, uri, alloc_len, &uri_length) != GHOSTTY_SUCCESS ||
            uri_length != alloc_len) {
            ghostty_free(NULL, uri, alloc_len);
            return NULL;
        }
        context->explicit_uri = true;
        *length = uri_length;
        return (char *)uri;
    }
    GhosttyPointCoordinate anchor;
    if (ghostty_terminal_point_from_grid_ref(t->terminal, &hit, GHOSTTY_POINT_TAG_SCREEN, &anchor) != GHOSTTY_SUCCESS) return NULL;
    uint32_t first = anchor.y, last = anchor.y;
    GhosttyGridRef ref;
    bool wrap, continuation;
    while (true) {
        if (!link_row(t, first, &ref, &wrap, &continuation)) return NULL;
        if (!continuation) break;
        if (!first || anchor.y - first >= 255) return NULL;
        first--;
    }
    while (true) {
        if (!link_row(t, last, &ref, &wrap, &continuation)) return NULL;
        if (!wrap) break;
        if (last == UINT32_MAX || last - first >= 255) return NULL;
        last++;
    }
    char scratch_stack[4096];
    char *buffer = scratch_stack;
    size_t capacity = sizeof(scratch_stack);
    size_t used = 0, offset = 0;
    bool found = false;
    for (uint32_t y = first; ; y++) {
        if (!link_row(t, y, &ref, &wrap, &continuation)) goto fail;
        for (uint16_t x = 0; x < columns; x++) {
            GhosttyGridRef current = ref;
            current.x = x;
            if (ghostty_grid_ref_cell(&current, &cell) != GHOSTTY_SUCCESS ||
                ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &wide) != GHOSTTY_SUCCESS) goto fail;
            if (y == anchor.y && x == anchor.x) { offset = used; found = true; }
            if (wide == GHOSTTY_CELL_WIDE_SPACER_TAIL || wide == GHOSTTY_CELL_WIDE_SPACER_HEAD) continue;
            style = (GhosttyStyle)GHOSTTY_INIT_SIZED(GhosttyStyle);
            if (ghostty_grid_ref_style(&current, &style) != GHOSTTY_SUCCESS) goto fail;
            size_t count = 0;
            result = ghostty_grid_ref_graphemes(&current, NULL, 0, &count);
            if ((result != GHOSTTY_SUCCESS && result != GHOSTTY_OUT_OF_SPACE) || count > 16384) goto fail;
            if (!count || style.invisible) {
                if (!link_scalar(&buffer, &capacity, scratch_stack, &used, ' ')) goto fail;
                continue;
            }
            uint32_t stack[32];
            uint32_t *points = count > 32 ? malloc(count * sizeof(uint32_t)) : stack;
            if (!points) goto fail;
            bool valid = ghostty_grid_ref_graphemes(&current, points, count, &count) == GHOSTTY_SUCCESS;
            for (size_t i = 0; valid && i < count; i++) valid = link_scalar(&buffer, &capacity, scratch_stack, &used, points[i]);
            if (points != stack) free(points);
            if (!valid) goto fail;
        }
        if (y == last) break;
    }
    if (!found || offset >= used) goto fail;
    uint8_t *out = ghostty_alloc(NULL, used);
    if (!out) goto fail;
    memcpy(out, buffer, used);
    if (buffer != scratch_stack) free(buffer);
    context->byte_offset = offset;
    *length = used;
    return (char *)out;
fail:
    if (buffer != scratch_stack) free(buffer);
    return NULL;
}
static void mark_search_selection(TCTerminal *t, const GhosttySelection *selection,
                                  uint8_t *mask, uint16_t columns, uint16_t rows, uint8_t flag) {
    GhosttyPointCoordinate start, end;
    bool first = ghostty_terminal_point_from_grid_ref(t->terminal, &selection->start,
        GHOSTTY_POINT_TAG_VIEWPORT, &start) == GHOSTTY_SUCCESS && start.y < rows;
    bool last = ghostty_terminal_point_from_grid_ref(t->terminal, &selection->end,
        GHOSTTY_POINT_TAG_VIEWPORT, &end) == GHOSTTY_SUCCESS && end.y < rows;
    if (!first && !last) {
        bool contains = false;
        GhosttyPoint point = { .tag = GHOSTTY_POINT_TAG_VIEWPORT, .value = { .coordinate = {0, 0} } };
        if (ghostty_terminal_selection_contains(t->terminal, selection, point, &contains) != GHOSTTY_SUCCESS || !contains) return;
    }
    if (!first) start = (GhosttyPointCoordinate){0, 0};
    if (!last) end = (GhosttyPointCoordinate){columns - 1, rows - 1};
    for (uint32_t y = start.y; y <= end.y; y++) {
        uint32_t left = y == start.y ? start.x : 0;
        uint32_t right = y == end.y ? end.x : columns - 1;
        for (uint32_t x = left; x <= right && x < columns; x++) mask[(size_t)y * columns + x] |= flag;
    }
}
static uint8_t *search_highlights(TCTerminal *t, uint16_t *columns, uint16_t *rows) {
    if (!t->search || ghostty_search_feed(t->search) != GHOSTTY_SUCCESS) return NULL;
    ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_COLS, columns);
    ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_ROWS, rows);
    if (!*columns || !*rows) return NULL;
    uint8_t *mask = calloc((size_t)*columns * *rows, 1);
    if (!mask) return NULL;
    GhosttySelectionBuffer matches = {0};
    GhosttyResult result = ghostty_search_get(t->search, GHOSTTY_SEARCH_DATA_VIEWPORT_MATCHES, &matches);
    if (result == GHOSTTY_OUT_OF_SPACE && matches.len <= SIZE_MAX / sizeof(GhosttySelection)) {
        matches.ptr = malloc(matches.len * sizeof(GhosttySelection));
        matches.cap = matches.len;
        if (matches.ptr && ghostty_search_get(t->search, GHOSTTY_SEARCH_DATA_VIEWPORT_MATCHES, &matches) == GHOSTTY_SUCCESS) {
            for (size_t i = 0; i < matches.len; i++) mark_search_selection(t, &matches.ptr[i], mask, *columns, *rows, 1);
        }
        free(matches.ptr);
    }
    GhosttySelection active = GHOSTTY_INIT_SIZED(GhosttySelection);
    if (ghostty_search_get(t->search, GHOSTTY_SEARCH_DATA_SELECTED_MATCH, &active) == GHOSTTY_SUCCESS)
        mark_search_selection(t, &active, mask, *columns, *rows, 2);
    return mask;
}
char *tc_terminal_link_context(TCTerminal *t, int column, int row, TCLinkContext *context, size_t *length) {
    if (!t || !context || !length) return NULL;
    TC_SCOPED_UI_LOCK(t);
    return link_context(t, column, row, false, context, length);
}
char *tc_terminal_link_context_scrolling(TCTerminal *t, int column, int row, TCLinkContext *context, size_t *length) {
    if (!t || !context || !length) return NULL;
    TC_SCOPED_UI_LOCK(t);
    return link_context(t, column, row, true, context, length);
}

static bool ensure_row_cell_capacity(TCTerminal *t, size_t needed) {
    if (needed <= t->row_cell_cap && needed <= t->row_cp_offsets_cap) return true;
    size_t next = t->row_cell_cap ? t->row_cell_cap * 2 : 256;
    while (next < needed) {
        if (next > SIZE_MAX / 2) return false;
        next *= 2;
    }
    if (next > SIZE_MAX / sizeof(TCCell) || next > SIZE_MAX / sizeof(size_t)) return false;
    TCCell *cells = realloc(t->row_cell_buf, next * sizeof(TCCell));
    if (!cells) return false;
    t->row_cell_buf = cells;
    t->row_cell_cap = next;
    size_t *offsets = realloc(t->row_cp_offsets, next * sizeof(size_t));
    if (!offsets) return false;
    t->row_cp_offsets = offsets;
    t->row_cp_offsets_cap = next;
    return true;
}

static bool ensure_row_cp_capacity(TCTerminal *t, size_t needed) {
    if (needed <= t->row_cp_cap) return true;
    size_t next = t->row_cp_cap ? t->row_cp_cap * 2 : 512;
    while (next < needed) {
        if (next > SIZE_MAX / 2) return false;
        next *= 2;
    }
    if (next > SIZE_MAX / sizeof(uint32_t)) return false;
    uint32_t *buf = realloc(t->row_cp_buf, next * sizeof(uint32_t));
    if (!buf) return false;
    t->row_cp_buf = buf;
    t->row_cp_cap = next;
    return true;
}

static size_t extract_current_row_cells_batched(TCTerminal *t, uint16_t y, const GhosttyRenderStateColors *colors,
                                                const uint8_t *highlights, uint16_t search_columns, uint16_t search_rows,
                                                bool include_color_sources) {
    GhosttyRenderStateRowSelection row_sel = GHOSTTY_INIT_SIZED(GhosttyRenderStateRowSelection);
    bool has_selection = ghostty_render_state_row_get(t->iterator, GHOSTTY_RENDER_STATE_ROW_DATA_SELECTION, &row_sel) == GHOSTTY_SUCCESS;
    ghostty_render_state_row_get(t->iterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &t->cells);
    size_t cell_count = 0;
    size_t cp_used = 0;
    uint16_t x = 0;
    while (ghostty_render_state_row_cells_next(t->cells)) {
        uint32_t count = 0;
        ghostty_render_state_row_cells_get(t->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN, &count);
        if (count > 16384) { x++; continue; }
        if (!ensure_row_cell_capacity(t, cell_count + 1)) break;
        size_t cp_offset = cp_used;
        if (count > 0) {
            if (count > SIZE_MAX - cp_used || !ensure_row_cp_capacity(t, cp_used + count)) { x++; continue; }
            ghostty_render_state_row_cells_get(t->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF,
                                               t->row_cp_buf + cp_offset);
            if (t->row_cp_buf[cp_offset] == TC_KITTY_PLACEHOLDER) count = 0;
            else cp_used += count;
        }
        GhosttyStyle style = GHOSTTY_INIT_SIZED(GhosttyStyle);
        ghostty_render_state_row_cells_get(t->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style);
        GhosttyCell raw;
        GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;
        ghostty_render_state_row_cells_get(t->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw);
        ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &wide);
        GhosttyColorRgb fg = colors->foreground, bg = colors->background;
        bool selected = has_selection && x >= row_sel.start_x && x <= row_sel.end_x;
        if (count > 0 || style.inverse || selected || style.underline != 0 || style.strikethrough || include_color_sources) {
            ghostty_render_state_row_cells_get(t->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &fg);
        }
        bool background_explicit = ghostty_render_state_row_cells_get(t->cells,
            GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &bg) == GHOSTTY_SUCCESS;
        uint8_t highlight = highlights && x < search_columns && y < search_rows ?
            highlights[(size_t)y * search_columns + x] : 0;
        int16_t fg_source = -1;
        int16_t bg_source = -1;
        if (include_color_sources) {
            fg_source = style.fg_color.tag == GHOSTTY_STYLE_COLOR_PALETTE ? style.fg_color.value.palette : style.fg_color.tag == GHOSTTY_STYLE_COLOR_RGB ? -2 : -1;
            bg_source = style.bg_color.tag == GHOSTTY_STYLE_COLOR_PALETTE ? style.bg_color.value.palette : style.bg_color.tag == GHOSTTY_STYLE_COLOR_RGB ? -2 : -1;
            GhosttyCellContentTag content;
            if (ghostty_cell_get(raw, GHOSTTY_CELL_DATA_CONTENT_TAG, &content) == GHOSTTY_SUCCESS) {
                if (content == GHOSTTY_CELL_CONTENT_BG_COLOR_RGB) bg_source = -2;
                else if (content == GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE) {
                    GhosttyColorPaletteIndex index = 0;
                    if (ghostty_cell_get(raw, GHOSTTY_CELL_DATA_COLOR_PALETTE, &index) == GHOSTTY_SUCCESS) bg_source = index;
                }
            }
        }
        t->row_cp_offsets[cell_count] = cp_offset;
        t->row_cell_buf[cell_count] = (TCCell){
            x, y, NULL, count, rgb(fg), rgb(bg), style.bold, style.italic,
            style.underline != 0, style.strikethrough, style.faint, style.inverse, style.invisible,
            wide == GHOSTTY_CELL_WIDE_WIDE ? 2 : wide == GHOSTTY_CELL_WIDE_NARROW ? 1 : 0,
            selected, (highlight & 1) != 0, (highlight & 2) != 0, background_explicit, fg_source, bg_source
        };
        cell_count++;
        x++;
    }
    for (size_t i = 0; i < cell_count; i++) {
        t->row_cell_buf[i].codepoints = t->row_cell_buf[i].length ? (t->row_cp_buf + t->row_cp_offsets[i]) : NULL;
    }
    return cell_count;
}

static void extract_current_row_cells(TCTerminal *t, uint16_t y, const GhosttyRenderStateColors *colors,
                                      const uint8_t *highlights, uint16_t search_columns, uint16_t search_rows,
                                      bool include_color_sources, void *context, TCCellFn callback) {
    size_t count = extract_current_row_cells_batched(t, y, colors, highlights, search_columns, search_rows, include_color_sources);
    if (!callback) return;
    for (size_t i = 0; i < count; i++) {
        callback(context, &t->row_cell_buf[i]);
    }
}

bool tc_terminal_render_begin(TCTerminal *t, uint16_t below, TCRenderFrame *frame) {
    if (!t || !frame) return false;
    TC_SCOPED_UI_LOCK(t);
    *frame = (TCRenderFrame){0};
    t->render_released = false;
    bool held = tc_terminal_render_held(t);
    if (!ensure_render_state(t)) return false;
    uint16_t want_below = below ? 1 : 0;
    if (!held && want_below != t->render_overscan_below) {
        GhosttyRenderStateOverscan request = { .above = 0, .below = want_below };
        if (ghostty_render_state_set(t->render, GHOSTTY_RENDER_STATE_OPTION_OVERSCAN, &request) == GHOSTTY_SUCCESS) {
            t->render_overscan_below = want_below;
            t->render_dirty_force_full = true;
        }
    }
    if (!held && ghostty_render_state_update(t->render, t->terminal) != GHOSTTY_SUCCESS) return false;
    GhosttyRenderStateColors colors = GHOSTTY_INIT_SIZED(GhosttyRenderStateColors);
    if (ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors) != GHOSTTY_SUCCESS) return false;
    frame->background = rgb(colors.background);
    frame->cursor_in_viewport = render_cursor_with_colors(t, &colors, &frame->cursor);
    GhosttyRenderStateOverscan captured = {0};
    ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_COLS, &frame->columns);
    ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_ROWS, &frame->rows);
    ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_OVERSCAN, &captured);
    frame->extra_rows = (want_below && captured.below) ? 1 : 0;
    t->render_frame_extra_rows = frame->extra_rows;
    GhosttyRenderStateDirty raw_dirty = GHOSTTY_RENDER_STATE_DIRTY_FULL;
    ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_DIRTY, &raw_dirty);
    if (t->render_dirty_force_full || raw_dirty == GHOSTTY_RENDER_STATE_DIRTY_FULL) {
        frame->dirty = TC_RENDER_DIRTY_FULL;
    } else if (raw_dirty == GHOSTTY_RENDER_STATE_DIRTY_PARTIAL) {
        frame->dirty = (!held && t->search != NULL) ? TC_RENDER_DIRTY_FULL : TC_RENDER_DIRTY_PARTIAL;
    } else {
        frame->dirty = TC_RENDER_DIRTY_NONE;
    }
    frame->alternate_screen = tc_terminal_alternate_screen(t);
    frame->render_held = held;
    frame->search_generation = t->search_generation;
    frame->scrollbar_valid = tc_terminal_scrollbar(t, &frame->scrollbar);
    return true;
}

uint8_t tc_terminal_peek_dirty_rows(TCTerminal *t, uint16_t *min_row, uint16_t *max_row) {
    if (min_row) *min_row = 0;
    if (max_row) *max_row = 0;
    if (!t) return TC_RENDER_DIRTY_FULL;
    TC_SCOPED_UI_LOCK(t);
    bool held = tc_terminal_render_held(t);
    if (t->render_dirty_force_full || (!held && t->search != NULL)) {
        return TC_RENDER_DIRTY_FULL;
    }
    if (!ensure_render_state(t)) {
        return TC_RENDER_DIRTY_FULL;
    }
    if (!held && ghostty_render_state_update(t->render, t->terminal) != GHOSTTY_SUCCESS) {
        return TC_RENDER_DIRTY_FULL;
    }
    GhosttyRenderStateDirty raw_dirty = GHOSTTY_RENDER_STATE_DIRTY_FULL;
    ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_DIRTY, &raw_dirty);
    if (raw_dirty == GHOSTTY_RENDER_STATE_DIRTY_FALSE) {
        return TC_RENDER_DIRTY_NONE;
    }
    if (raw_dirty == GHOSTTY_RENDER_STATE_DIRTY_FULL) {
        return TC_RENDER_DIRTY_FULL;
    }
    uint16_t viewport_rows = 0;
    ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_ROWS, &viewport_rows);
    uint32_t max_rows = (uint32_t)viewport_rows + (uint32_t)t->render_frame_extra_rows;
    if (max_rows > UINT16_MAX) max_rows = UINT16_MAX;
    ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &t->iterator);
    bool found = false;
    uint16_t lo = UINT16_MAX;
    uint16_t hi = 0;
    uint16_t iter_y = 0;
    while (ghostty_render_state_row_iterator_next_dirty(t->iterator, &iter_y)) {
        int32_t y = 0;
        ghostty_render_state_row_get(t->iterator, GHOSTTY_RENDER_STATE_ROW_DATA_VIEWPORT_Y, &y);
        if (y < 0 || y > UINT16_MAX || (uint32_t)y >= max_rows) continue;
        uint16_t row = (uint16_t)y;
        if (!found || row < lo) lo = row;
        if (!found || row > hi) hi = row;
        found = true;
    }
    if (!found) return TC_RENDER_DIRTY_NONE;
    if (min_row) *min_row = lo;
    if (max_row) *max_row = hi;
    return TC_RENDER_DIRTY_PARTIAL;
}

static uint16_t render_extract_impl(TCTerminal *t, bool force_full, bool include_color_sources, void *context,
                                    TCRowBeginFn row_begin, TCCellFn cell_cb, TCRowCellsFn row_cells_cb) {
    if (!t || (!cell_cb && !row_cells_cb)) return 0;
    if (!ensure_render_state(t)) return 0;
    GhosttyRenderStateDirty raw_dirty = GHOSTTY_RENDER_STATE_DIRTY_FULL;
    ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_DIRTY, &raw_dirty);
    bool held = t->render_held;
    bool full = force_full || t->render_dirty_force_full ||
                raw_dirty == GHOSTTY_RENDER_STATE_DIRTY_FULL ||
                (!held && t->search != NULL && raw_dirty != GHOSTTY_RENDER_STATE_DIRTY_FALSE);
    if (!full && raw_dirty == GHOSTTY_RENDER_STATE_DIRTY_FALSE) {
        return 0;
    }
    uint16_t viewport_rows = 0;
    ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_ROWS, &viewport_rows);
    uint32_t max_rows = (uint32_t)viewport_rows + (uint32_t)t->render_frame_extra_rows;
    if (max_rows > UINT16_MAX) max_rows = UINT16_MAX;
    uint16_t search_columns = 0, search_rows = 0;
    uint8_t *highlights = NULL;
    if (held) {
        highlights = t->held_highlights;
        search_columns = t->held_search_columns;
        search_rows = t->held_search_rows;
    } else if (t->search) {
        highlights = search_highlights(t, &search_columns, &search_rows);
    }
    GhosttyRenderStateColors colors = GHOSTTY_INIT_SIZED(GhosttyRenderStateColors);
    ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors);
    ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &t->iterator);
    uint16_t extracted_rows = 0;
    if (full) {
        while (ghostty_render_state_row_iterator_next(t->iterator)) {
            int32_t y = 0;
            ghostty_render_state_row_get(t->iterator, GHOSTTY_RENDER_STATE_ROW_DATA_VIEWPORT_Y, &y);
            if (y < 0 || y > UINT16_MAX || (uint32_t)y >= max_rows) continue;
            if (row_cells_cb) {
                size_t n = extract_current_row_cells_batched(t, (uint16_t)y, &colors, highlights, search_columns, search_rows, include_color_sources);
                row_cells_cb(context, (uint16_t)y, t->row_cell_buf, n);
            } else {
                if (row_begin) row_begin(context, (uint16_t)y);
                extract_current_row_cells(t, (uint16_t)y, &colors, highlights, search_columns, search_rows, include_color_sources, context, cell_cb);
            }
            extracted_rows++;
        }
    } else {
        uint16_t iter_y = 0;
        while (ghostty_render_state_row_iterator_next_dirty(t->iterator, &iter_y)) {
            int32_t y = 0;
            ghostty_render_state_row_get(t->iterator, GHOSTTY_RENDER_STATE_ROW_DATA_VIEWPORT_Y, &y);
            if (y < 0 || y > UINT16_MAX || (uint32_t)y >= max_rows) continue;
            if (row_cells_cb) {
                size_t n = extract_current_row_cells_batched(t, (uint16_t)y, &colors, highlights, search_columns, search_rows, include_color_sources);
                row_cells_cb(context, (uint16_t)y, t->row_cell_buf, n);
            } else {
                if (row_begin) row_begin(context, (uint16_t)y);
                extract_current_row_cells(t, (uint16_t)y, &colors, highlights, search_columns, search_rows, include_color_sources, context, cell_cb);
            }
            extracted_rows++;
        }
    }
    ghostty_render_state_clean(t->render);
    t->render_dirty_force_full = false;
    t->hold_had_unrendered_dirty = false;
    if (!held) free(highlights);
    return extracted_rows;
}

uint16_t tc_terminal_render_extract_rows(TCTerminal *t, bool force_full, void *context,
                                         TCRowCellsFn callback) {
    if (!t) return 0;
    TC_SCOPED_UI_LOCK(t);
    return render_extract_impl(t, force_full, false, context, NULL, NULL, callback);
}

uint16_t tc_terminal_render_scrolling(TCTerminal *t, void *context, TCCellFn callback, TCCursor *cursor, uint16_t below) {
    if (!cursor) return 0;
    *cursor = (TCCursor){0};
    if (!t) return 0;
    TC_SCOPED_UI_LOCK(t);
    t->render_released = false;
    if (!ensure_render_state(t)) return 0;
    uint16_t want_below = below ? 1 : 0;
    if (!t->render_held && want_below != t->render_overscan_below) {
        GhosttyRenderStateOverscan request = { .above = 0, .below = want_below };
        if (ghostty_render_state_set(t->render, GHOSTTY_RENDER_STATE_OPTION_OVERSCAN, &request) == GHOSTTY_SUCCESS) {
            t->render_overscan_below = want_below;
        }
    }
    if (!update_render_state(t)) return 0;
    GhosttyRenderStateOverscan captured = {0};
    uint16_t viewport_rows = 0;
    ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_OVERSCAN, &captured);
    ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_ROWS, &viewport_rows);
    uint16_t extra = want_below && captured.below ? 1 : 0;
    uint16_t search_columns = 0, search_rows = 0;
    uint8_t *highlights;
    if (t->render_held) {
        highlights = t->held_highlights;
        search_columns = t->held_search_columns; search_rows = t->held_search_rows;
    } else { highlights = search_highlights(t, &search_columns, &search_rows); }
    GhosttyRenderStateColors colors = GHOSTTY_INIT_SIZED(GhosttyRenderStateColors);
    ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors);
    render_cursor_with_colors(t, &colors, cursor);
    ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &t->iterator);
    while (ghostty_render_state_row_iterator_next(t->iterator)) {
        int32_t y = 0;
        ghostty_render_state_row_get(t->iterator, GHOSTTY_RENDER_STATE_ROW_DATA_VIEWPORT_Y, &y);
        if (y < 0 || y > UINT16_MAX || (uint32_t)y >= (uint32_t)viewport_rows + extra) continue;
        extract_current_row_cells(t, (uint16_t)y, &colors, highlights, search_columns, search_rows, true, context, callback);
    }
    ghostty_render_state_clean(t->render);
    // Isolate legacy full-snapshot callers (web terminal export, tests) so they
    // never steal incremental dirty flags from TerminalView's persistent cache.
    t->render_dirty_force_full = true;
    t->hold_had_unrendered_dirty = false;
    if (!t->render_held) free(highlights);
    return extra;
}
void tc_terminal_render(TCTerminal *t, void *context, TCCellFn callback, TCCursor *cursor) {
    (void)tc_terminal_render_scrolling(t, context, callback, cursor, 0);
}
void tc_terminal_search_end(TCTerminal *t) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    tc_terminal_release_render_hold(t);
    if (t->search) {
        ghostty_search_free(t->search);
        t->search = NULL;
        t->search_generation++;
    }
}
bool tc_terminal_search_set(TCTerminal *t, const uint8_t *bytes, size_t length) {
    if (!t) return false;
    TC_SCOPED_UI_LOCK(t);
    if (!length) { tc_terminal_search_end(t); return true; }
    if (!bytes) return false;
    tc_terminal_release_render_hold(t);
    if (!t->search && ghostty_search_new(NULL, &t->search, t->terminal) != GHOSTTY_SUCCESS) return false;
    GhosttyString needle = { .ptr = bytes, .len = length };
    bool ok = ghostty_search_set(t->search, GHOSTTY_SEARCH_OPT_NEEDLE, &needle) == GHOSTTY_SUCCESS;
    if (ok) t->search_generation++;
    return ok;
}
static bool search_state(TCTerminal *t, TCSearchState *state) {
    *state = (TCSearchState){0};
    if (!t->search) return true;
    GhosttySearchStatus status;
    if (ghostty_search_get(t->search, GHOSTTY_SEARCH_DATA_STATUS, &status) != GHOSTTY_SUCCESS ||
        ghostty_search_get(t->search, GHOSTTY_SEARCH_DATA_TOTAL_MATCHES, &state->total) != GHOSTTY_SUCCESS) return false;
    state->busy = status != GHOSTTY_SEARCH_STATUS_COMPLETE;
    state->has_selected = ghostty_search_get(t->search, GHOSTTY_SEARCH_DATA_SELECTED_INDEX, &state->selected) == GHOSTTY_SUCCESS;
    return true;
}
bool tc_terminal_search_step(TCTerminal *t, TCSearchState *state) {
    if (!t || !state) return false;
    TC_SCOPED_UI_LOCK(t);
    TCSearchState before = {0};
    bool had_search = t->search != NULL;
    if (had_search) search_state(t, &before);
    if (t->search && (ghostty_search_feed(t->search) != GHOSTTY_SUCCESS ||
        ghostty_search_tick(t->search, NULL) != GHOSTTY_SUCCESS)) return false;
    if (!search_state(t, state)) return false;
    if (had_search && (before.busy || state->busy || before.total != state->total ||
                       before.has_selected != state->has_selected || before.selected != state->selected)) {
        t->search_generation++;
    }
    return true;
}
int tc_terminal_search_move(TCTerminal *t, bool older, TCSearchState *state) {
    if (!t || !state) return -1;
    TC_SCOPED_UI_LOCK(t);
    if (!tc_terminal_search_step(t, state)) return -1;
    if (!t->search || state->busy || !state->total) return 0;
    tc_terminal_release_render_hold(t);
    // The select convenience catches up internally; only call it once the bounded scan is complete.
    GhosttyResult result = ghostty_search_set(t->search,
        older ? GHOSTTY_SEARCH_OPT_SELECT_NEXT : GHOSTTY_SEARCH_OPT_SELECT_PREV, NULL);
    if (result != GHOSTTY_SUCCESS && result != GHOSTTY_NO_VALUE) return -1;
    if (!search_state(t, state)) return -1;
    t->search_generation++;
    return result == GHOSTTY_SUCCESS ? 1 : 0;
}
void tc_terminal_scroll(TCTerminal *t, int delta) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    if (delta != 0) tc_terminal_release_render_hold(t);
    GhosttyTerminalScrollViewport scroll = { .tag = GHOSTTY_SCROLL_VIEWPORT_DELTA, .value = { .delta = delta } };
    ghostty_terminal_scroll_viewport(t->terminal, scroll);
}
void tc_terminal_scroll_prompt(TCTerminal *t, int delta) {
    if (!t || delta == 0) return;
    TC_SCOPED_UI_LOCK(t);
    tc_terminal_release_render_hold(t);
    GhosttyTerminalScrollViewport scroll = { .tag = GHOSTTY_SCROLL_VIEWPORT_DELTA_PROMPT, .value = { .delta_prompt = delta } };
    ghostty_terminal_scroll_viewport(t->terminal, scroll);
}
void tc_terminal_bottom(TCTerminal *t) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    tc_terminal_release_render_hold(t);
    GhosttyTerminalScrollViewport scroll = { .tag = GHOSTTY_SCROLL_VIEWPORT_BOTTOM };
    ghostty_terminal_scroll_viewport(t->terminal, scroll);
}
bool tc_terminal_scrollbar(TCTerminal *t, TCScrollbar *state) {
    if (!t || !state) return false;
    TC_SCOPED_UI_LOCK(t);
    *state = (TCScrollbar){0};
    if (tc_terminal_render_held(t)) {
        *state = t->held_scrollbar;
        return t->held_scrollbar_valid;
    }
    GhosttyTerminalScrollbar scrollbar;
    if (ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &scrollbar) != GHOSTTY_SUCCESS) return false;
    *state = (TCScrollbar){scrollbar.total, scrollbar.offset, scrollbar.len};
    return true;
}
void tc_terminal_top(TCTerminal *t) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    tc_terminal_release_render_hold(t);
    GhosttyTerminalScrollViewport scroll = { .tag = GHOSTTY_SCROLL_VIEWPORT_TOP };
    ghostty_terminal_scroll_viewport(t->terminal, scroll);
}
void tc_terminal_scroll_to_row(TCTerminal *t, uint64_t row) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    tc_terminal_release_render_hold(t);
    GhosttyTerminalScrollViewport scroll = { .tag = GHOSTTY_SCROLL_VIEWPORT_ROW,
        .value = { .row = row > SIZE_MAX ? SIZE_MAX : (size_t)row } };
    ghostty_terminal_scroll_viewport(t->terminal, scroll);
}
bool tc_terminal_mouse_tracking(TCTerminal *t) {
    if (!t) return false;
    TC_SCOPED_UI_LOCK(t);
    bool tracking = false;
    ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &tracking);
    return tracking;
}
bool tc_terminal_alternate_screen(TCTerminal *t) {
    if (!t) return false;
    TC_SCOPED_UI_LOCK(t);
    GhosttyTerminalScreen screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY;
    ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen);
    return screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE;
}
bool tc_terminal_alternate_scroll(TCTerminal *t) {
    if (!t) return false;
    TC_SCOPED_UI_LOCK(t);
    GhosttyTerminalScreen screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY;
    ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen);
    GhosttyTerminalModeConfig mode = { .mode = GHOSTTY_MODE_ALT_SCROLL };
    ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_MODE, &mode);
    return screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE && mode.value;
}
size_t tc_terminal_focus(TCTerminal *t, bool focused, char *output, size_t capacity) {
    if (!t) return 0;
    TC_SCOPED_UI_LOCK(t);
    GhosttyTerminalModeConfig mode = { .mode = GHOSTTY_MODE_FOCUS_EVENT };
    if (ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_MODE, &mode) != GHOSTTY_SUCCESS || !mode.value)
        return 0;
    size_t written = 0;
    GhosttyResult result = ghostty_focus_encode(focused ? GHOSTTY_FOCUS_GAINED : GHOSTTY_FOCUS_LOST,
                                               output, capacity, &written);
    return result == GHOSTTY_SUCCESS ? written : 0;
}
size_t tc_terminal_mouse(TCTerminal *t, const TCMouseEvent *input, char *output, size_t capacity) {
    if (!t || !input || input->action < 0 || input->action > 2 || input->button < 0 || input->button > 7 ||
        !input->cell_width || !input->cell_height) return 0;
    TC_SCOPED_UI_LOCK(t);
    GhosttyMouseEncoderSize size = GHOSTTY_INIT_SIZED(GhosttyMouseEncoderSize);
    size.screen_width = input->screen_width; size.screen_height = input->screen_height;
    size.cell_width = input->cell_width; size.cell_height = input->cell_height;
    size.padding_top = input->padding_top; size.padding_bottom = input->padding_bottom;
    size.padding_right = input->padding_right; size.padding_left = input->padding_left;
    // Setting identical geometry resets Ghostty's last-cell motion deduplication.
    if (memcmp(&t->mouse_size, &size, sizeof(size))) {
        ghostty_mouse_encoder_setopt(t->mouse_encoder, GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &size);
        t->mouse_size = size;
    }
    if (t->mouse_options_dirty) {
        ghostty_mouse_encoder_setopt_from_terminal(t->mouse_encoder, t->terminal);
        t->mouse_options_dirty = false;
    }
    ghostty_mouse_encoder_setopt(t->mouse_encoder, GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &input->any_button_pressed);
    GhosttyMouseEvent event = NULL;
    if (ghostty_mouse_event_new(NULL, &event) != GHOSTTY_SUCCESS) return 0;
    ghostty_mouse_event_set_action(event, (GhosttyMouseAction)input->action);
    if (input->button) ghostty_mouse_event_set_button(event, (GhosttyMouseButton)input->button);
    ghostty_mouse_event_set_mods(event, input->modifiers);
    ghostty_mouse_event_set_position(event, (GhosttyMousePosition){ input->x, input->y });
    size_t written = 0;
    GhosttyResult result = ghostty_mouse_encoder_encode(t->mouse_encoder, event, output, capacity, &written);
    ghostty_mouse_event_free(event);
    return result == GHOSTTY_SUCCESS ? written : 0;
}
void tc_terminal_selection_cancel(TCTerminal *t) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    ghostty_selection_gesture_reset(t->selection_gesture, t->terminal);
}
void tc_terminal_selection_clear(TCTerminal *t) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    tc_terminal_release_render_hold(t);
    tc_terminal_selection_cancel(t);
    ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, NULL);
}
void tc_terminal_selection_all(TCTerminal *t) {
    if (!t) return;
    TC_SCOPED_UI_LOCK(t);
    tc_terminal_release_render_hold(t);
    ghostty_selection_gesture_reset(t->selection_gesture, t->terminal);
    GhosttySelection selection = GHOSTTY_INIT_SIZED(GhosttySelection);
    if (ghostty_terminal_select_all(t->terminal, &selection) == GHOSTTY_SUCCESS)
        ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &selection);
}
void tc_terminal_selection_mouse(TCTerminal *t, const TCSelectionEvent *input) {
    if (!t || !input || input->kind < 0 || input->kind > 2) return;
    TC_SCOPED_UI_LOCK(t);
    GhosttyPoint point;
    if (!viewport_point(t, input->column, input->row, true, &point)) return;
    GhosttyGridRef ref = GHOSTTY_INIT_SIZED(GhosttyGridRef);
    if (ghostty_terminal_grid_ref(t->terminal, point, &ref) != GHOSTTY_SUCCESS) return;
    tc_terminal_release_render_hold(t);
    if (input->kind == 0) ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, NULL);
    GhosttySelectionGestureEvent event = NULL;
    if (ghostty_selection_gesture_event_new(NULL, &event,
        (GhosttySelectionGestureEventType)input->kind) != GHOSTTY_SUCCESS) return;
    ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REF, &ref);
    if (input->kind != 1) {
        GhosttySurfacePosition position = { input->x, input->y };
        ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_POSITION, &position);
    }
    if (input->kind == 0) {
        // AppKit already recognizes repeat clicks; use its count rather than a second clock.
        GhosttySelectionGestureBehavior behavior = input->clicks >= 3 ? GHOSTTY_SELECTION_GESTURE_BEHAVIOR_LINE :
            input->clicks == 2 ? GHOSTTY_SELECTION_GESTURE_BEHAVIOR_WORD : GHOSTTY_SELECTION_GESTURE_BEHAVIOR_CELL;
        GhosttySelectionGestureBehaviors behaviors = { behavior, behavior, behavior };
        ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_BEHAVIORS, &behaviors);
    } else if (input->kind == 2) {
        GhosttySelectionGestureGeometry geometry = {
            input->columns, input->cell_width, input->padding_left, input->screen_height };
        ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_GEOMETRY, &geometry);
        ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_RECTANGLE, &input->rectangle);
    }
    GhosttySelection selection = GHOSTTY_INIT_SIZED(GhosttySelection);
    if (ghostty_selection_gesture_event(t->selection_gesture, t->terminal, event, &selection) == GHOSTTY_SUCCESS)
        ghostty_terminal_set(t->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &selection);
    ghostty_selection_gesture_event_free(event);
}
char *tc_terminal_selection_text(TCTerminal *t, size_t *length) {
    if (!t || !length) return NULL;
    TC_SCOPED_UI_LOCK(t);
    GhosttyTerminalSelectionFormatOptions options = GHOSTTY_INIT_SIZED(GhosttyTerminalSelectionFormatOptions);
    options.emit = GHOSTTY_FORMATTER_FORMAT_PLAIN;
    options.unwrap = true; options.trim = true;
    uint8_t *buffer = NULL;
    return ghostty_terminal_selection_format_alloc(t->terminal, NULL, options, &buffer, length) == GHOSTTY_SUCCESS ?
        (char *)buffer : NULL;
}
static bool append_utf8_scalar(char **buffer, size_t *capacity, size_t *used, uint32_t scalar) {
    if (scalar > 0x10ffff || (scalar >= 0xd800 && scalar <= 0xdfff)) return true;
    size_t count = scalar < 0x80 ? 1 : scalar < 0x800 ? 2 : scalar < 0x10000 ? 3 : 4;
    if (*used + count > *capacity) {
        size_t next_cap = *capacity ? (*capacity * 2) : 4096;
        while (next_cap < *used + count) {
            if (next_cap > SIZE_MAX / 2) return false;
            next_cap *= 2;
        }
        char *grown = realloc(*buffer, next_cap);
        if (!grown) return false;
        *buffer = grown;
        *capacity = next_cap;
    }
    char *dst = *buffer;
    if (count == 1) dst[(*used)++] = (char)scalar;
    else {
        dst[(*used)++] = (char)((count == 2 ? 0xc0 : count == 3 ? 0xe0 : 0xf0) |
                                (scalar >> (6 * (count - 1))));
        for (size_t i = count - 1; i > 0; i--)
            dst[(*used)++] = (char)(0x80 | ((scalar >> (6 * (i - 1))) & 0x3f));
    }
    return true;
}

static char *format_render_state_viewport_text(TCTerminal *t, size_t *length) {
    *length = 0;
    if (!t->render || !t->iterator || !t->cells) return NULL;
    uint16_t viewport_rows = 0;
    if (ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_ROWS, &viewport_rows) != GHOSTTY_SUCCESS || !viewport_rows) {
        return NULL;
    }
    ghostty_render_state_get(t->render, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &t->iterator);
    char *buf = NULL;
    size_t cap = 0, used = 0;
    size_t last_nonempty_end = 0;
    bool any_row = false;
    bool ok = true;
    while (ok && ghostty_render_state_row_iterator_next(t->iterator)) {
        int32_t y = 0;
        ghostty_render_state_row_get(t->iterator, GHOSTTY_RENDER_STATE_ROW_DATA_VIEWPORT_Y, &y);
        if (y < 0 || y >= (int32_t)viewport_rows) continue;
        if (any_row) {
            ok = append_utf8_scalar(&buf, &cap, &used, '\n');
            if (!ok) break;
        }
        any_row = true;
        size_t row_start = used;
        ghostty_render_state_row_get(t->iterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &t->cells);
        while (ok && ghostty_render_state_row_cells_next(t->cells)) {
            GhosttyCell raw;
            GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;
            ghostty_render_state_row_cells_get(t->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw);
            ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &wide);
            if (wide == GHOSTTY_CELL_WIDE_SPACER_TAIL || wide == GHOSTTY_CELL_WIDE_SPACER_HEAD) continue;
            uint32_t count = 0;
            ghostty_render_state_row_cells_get(t->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN, &count);
            if (!count || count > 16384) {
                ok = append_utf8_scalar(&buf, &cap, &used, ' ');
                continue;
            }
            uint32_t stack[32];
            uint32_t *points = count > 32 ? malloc(count * sizeof(uint32_t)) : stack;
            if (!points) { ok = false; break; }
            ghostty_render_state_row_cells_get(t->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF, points);
            for (uint32_t i = 0; ok && i < count; i++) {
                ok = append_utf8_scalar(&buf, &cap, &used, points[i]);
            }
            if (points != stack) free(points);
        }
        while (used > row_start && buf[used - 1] == ' ') used--;
        if (used > row_start) last_nonempty_end = used;
    }
    if (!ok || last_nonempty_end == 0) {
        free(buf);
        return NULL;
    }
    uint8_t *out = ghostty_alloc(NULL, last_nonempty_end);
    if (!out) {
        free(buf);
        return NULL;
    }
    memcpy(out, buf, last_nonempty_end);
    free(buf);
    *length = last_nonempty_end;
    return (char *)out;
}

char *tc_terminal_viewport_text(TCTerminal *t, size_t *length) {
    if (!length) return NULL;
    *length = 0;
    if (!t) return NULL;
    TC_SCOPED_UI_LOCK(t);
    if (tc_terminal_render_held(t)) {
        if (!t->held_viewport_computed) {
            t->held_viewport = format_render_state_viewport_text(t, &t->held_viewport_length);
            t->held_viewport_computed = true;
        }
        if (!t->held_viewport) return NULL;
        uint8_t *copy = ghostty_alloc(NULL, t->held_viewport_length);
        if (!copy) return NULL;
        memcpy(copy, t->held_viewport, t->held_viewport_length);
        *length = t->held_viewport_length;
        return (char *)copy;
    }
    uint16_t columns = 0, rows = 0;
    if (ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_COLS, &columns) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_ROWS, &rows) != GHOSTTY_SUCCESS || !columns || !rows)
        return NULL;
    GhosttySelection range = GHOSTTY_INIT_SIZED(GhosttySelection);
    range.start.size = sizeof(GhosttyGridRef); range.end.size = sizeof(GhosttyGridRef);
    GhosttyPoint first = { .tag = GHOSTTY_POINT_TAG_VIEWPORT, .value = { .coordinate = { 0, 0 } } };
    GhosttyPoint last = { .tag = GHOSTTY_POINT_TAG_VIEWPORT,
        .value = { .coordinate = { columns - 1, rows - 1 } } };
    if (ghostty_terminal_grid_ref(t->terminal, first, &range.start) != GHOSTTY_SUCCESS ||
        ghostty_terminal_grid_ref(t->terminal, last, &range.end) != GHOSTTY_SUCCESS) return NULL;
    GhosttyFormatterTerminalOptions options = GHOSTTY_INIT_SIZED(GhosttyFormatterTerminalOptions);
    options.emit = GHOSTTY_FORMATTER_FORMAT_PLAIN; options.trim = true; options.selection = &range;
    GhosttyFormatter formatter = NULL;
    if (ghostty_formatter_terminal_new(NULL, &formatter, t->terminal, options) != GHOSTTY_SUCCESS) return NULL;
    uint8_t *buffer = NULL;
    GhosttyResult result = ghostty_formatter_format_alloc(formatter, NULL, &buffer, length);
    ghostty_formatter_free(formatter);
    return result == GHOSTTY_SUCCESS ? (char *)buffer : NULL;
}
char *tc_terminal_capture(TCTerminal *t, size_t *length) {
    if (!t || !length) return NULL;
    TC_SCOPED_UI_LOCK(t);
    GhosttyFormatter formatter = NULL;
    GhosttyFormatterTerminalOptions opts = GHOSTTY_INIT_SIZED(GhosttyFormatterTerminalOptions);
    opts.emit = GHOSTTY_FORMATTER_FORMAT_PLAIN; opts.unwrap = true; opts.trim = true;
    if (ghostty_formatter_terminal_new(NULL, &formatter, t->terminal, opts) != GHOSTTY_SUCCESS) return NULL;
    uint8_t *buffer = NULL;
    GhosttyResult result = ghostty_formatter_format_alloc(formatter, NULL, &buffer, length);
    ghostty_formatter_free(formatter);
    return result == GHOSTTY_SUCCESS ? (char *)buffer : NULL;
}
char *tc_terminal_capture_tail(TCTerminal *t, uint32_t max_rows, size_t *length) {
    if (!t || !length) return NULL;
    TC_SCOPED_UI_LOCK(t);
    *length = 0;
    if (max_rows == 0) return tc_terminal_capture(t, length);
    uint16_t columns = 0;
    GhosttyTerminalScrollbar scrollbar;
    if (ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_COLS, &columns) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &scrollbar) != GHOSTTY_SUCCESS ||
        !columns || !scrollbar.total) {
        return NULL;
    }
    if (scrollbar.total <= (uint64_t)max_rows || scrollbar.total > (uint64_t)UINT32_MAX) {
        return tc_terminal_capture(t, length);
    }
    GhosttySelection range = GHOSTTY_INIT_SIZED(GhosttySelection);
    range.start.size = sizeof(GhosttyGridRef);
    range.end.size = sizeof(GhosttyGridRef);
    uint32_t start_row = (uint32_t)(scrollbar.total - (uint64_t)max_rows);
    uint32_t end_row = (uint32_t)(scrollbar.total - 1);
    GhosttyPoint first = { .tag = GHOSTTY_POINT_TAG_SCREEN, .value = { .coordinate = { 0, start_row } } };
    GhosttyPoint last = { .tag = GHOSTTY_POINT_TAG_SCREEN, .value = { .coordinate = { (uint16_t)(columns - 1), end_row } } };
    if (ghostty_terminal_grid_ref(t->terminal, first, &range.start) != GHOSTTY_SUCCESS ||
        ghostty_terminal_grid_ref(t->terminal, last, &range.end) != GHOSTTY_SUCCESS) {
        return tc_terminal_capture(t, length);
    }
    GhosttyFormatter formatter = NULL;
    GhosttyFormatterTerminalOptions opts = GHOSTTY_INIT_SIZED(GhosttyFormatterTerminalOptions);
    opts.emit = GHOSTTY_FORMATTER_FORMAT_PLAIN;
    opts.unwrap = true;
    opts.trim = true;
    opts.selection = &range;
    if (ghostty_formatter_terminal_new(NULL, &formatter, t->terminal, opts) != GHOSTTY_SUCCESS) return NULL;
    uint8_t *buffer = NULL;
    GhosttyResult result = ghostty_formatter_format_alloc(formatter, NULL, &buffer, length);
    ghostty_formatter_free(formatter);
    return result == GHOSTTY_SUCCESS ? (char *)buffer : NULL;
}
uint64_t tc_terminal_generation(TCTerminal *t) {
    return t ? atomic_load_explicit(&t->generation, memory_order_acquire) : 0;
}
bool tc_terminal_compression_activity(TCTerminal *t, uint64_t *activity) {
    if (!t || !activity) return false;
    TC_SCOPED_UI_LOCK(t);
    return ghostty_terminal_compression_activity(t->terminal, activity) == GHOSTTY_SUCCESS;
}
int tc_terminal_compress_step(TCTerminal *t) {
    if (!t) return 0;
    TC_SCOPED_UI_LOCK(t);
    GhosttyTerminalCompressionResult result = GHOSTTY_TERMINAL_COMPRESSION_RESULT_UNSUPPORTED;
    if (ghostty_terminal_compress(t->terminal, GHOSTTY_TERMINAL_COMPRESSION_MODE_INCREMENTAL, &result) != GHOSTTY_SUCCESS)
        return 0;
    return (int)result;
}
bool tc_terminal_memory_usage(TCTerminal *t, TCMemoryUsage *out) {
    if (!t || !out) return false;
    TC_SCOPED_UI_LOCK(t);
    *out = (TCMemoryUsage){0};
    GhosttyTerminalMemoryUsage usage = GHOSTTY_INIT_SIZED(GhosttyTerminalMemoryUsage);
    if (ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_MEMORY_USAGE, &usage) != GHOSTTY_SUCCESS)
        return false;
    out->compression_supported = usage.compression_supported;
    out->primary_pages = usage.primary_pages;
    out->primary_virtual_bytes = usage.primary_virtual_bytes;
    out->primary_resident_bytes = usage.primary_resident_bytes;
    out->primary_compressed_pages = usage.primary_compressed_pages;
    out->primary_compressed_bytes = usage.primary_compressed_bytes;
    out->primary_image_bytes = usage.primary_image_bytes;
    out->alternate_pages = usage.alternate_pages;
    out->alternate_virtual_bytes = usage.alternate_virtual_bytes;
    out->alternate_resident_bytes = usage.alternate_resident_bytes;
    return true;
}
void tc_buffer_free(void *buffer, size_t length) { if (buffer) ghostty_free(NULL, buffer, length); }

static GhosttyKey mac_key(uint16_t code) {
    switch (code) {
    case 0: return GHOSTTY_KEY_A; case 1: return GHOSTTY_KEY_S; case 2: return GHOSTTY_KEY_D;
    case 3: return GHOSTTY_KEY_F; case 4: return GHOSTTY_KEY_H; case 5: return GHOSTTY_KEY_G;
    case 6: return GHOSTTY_KEY_Z; case 7: return GHOSTTY_KEY_X; case 8: return GHOSTTY_KEY_C;
    case 9: return GHOSTTY_KEY_V; case 11: return GHOSTTY_KEY_B; case 12: return GHOSTTY_KEY_Q;
    case 13: return GHOSTTY_KEY_W; case 14: return GHOSTTY_KEY_E; case 15: return GHOSTTY_KEY_R;
    case 16: return GHOSTTY_KEY_Y; case 17: return GHOSTTY_KEY_T; case 31: return GHOSTTY_KEY_O;
    case 32: return GHOSTTY_KEY_U; case 34: return GHOSTTY_KEY_I; case 35: return GHOSTTY_KEY_P;
    case 37: return GHOSTTY_KEY_L; case 38: return GHOSTTY_KEY_J; case 40: return GHOSTTY_KEY_K;
    case 45: return GHOSTTY_KEY_N; case 46: return GHOSTTY_KEY_M;
    case 18: return GHOSTTY_KEY_DIGIT_1; case 19: return GHOSTTY_KEY_DIGIT_2;
    case 20: return GHOSTTY_KEY_DIGIT_3; case 21: return GHOSTTY_KEY_DIGIT_4;
    case 23: return GHOSTTY_KEY_DIGIT_5; case 22: return GHOSTTY_KEY_DIGIT_6;
    case 26: return GHOSTTY_KEY_DIGIT_7; case 28: return GHOSTTY_KEY_DIGIT_8;
    case 25: return GHOSTTY_KEY_DIGIT_9; case 29: return GHOSTTY_KEY_DIGIT_0;
    case 24: return GHOSTTY_KEY_EQUAL; case 27: return GHOSTTY_KEY_MINUS;
    case 33: return GHOSTTY_KEY_BRACKET_LEFT; case 30: return GHOSTTY_KEY_BRACKET_RIGHT;
    case 39: return GHOSTTY_KEY_QUOTE; case 41: return GHOSTTY_KEY_SEMICOLON;
    case 42: return GHOSTTY_KEY_BACKSLASH; case 43: return GHOSTTY_KEY_COMMA;
    case 44: return GHOSTTY_KEY_SLASH; case 47: return GHOSTTY_KEY_PERIOD;
    case 50: return GHOSTTY_KEY_BACKQUOTE; case 10: return GHOSTTY_KEY_INTL_BACKSLASH;
    case 93: return GHOSTTY_KEY_INTL_YEN; case 94: return GHOSTTY_KEY_INTL_RO;
    case 65: return GHOSTTY_KEY_NUMPAD_DECIMAL; case 67: return GHOSTTY_KEY_NUMPAD_MULTIPLY;
    case 69: return GHOSTTY_KEY_NUMPAD_ADD; case 71: return GHOSTTY_KEY_NUMPAD_CLEAR;
    case 75: return GHOSTTY_KEY_NUMPAD_DIVIDE; case 76: return GHOSTTY_KEY_NUMPAD_ENTER;
    case 78: return GHOSTTY_KEY_NUMPAD_SUBTRACT; case 81: return GHOSTTY_KEY_NUMPAD_EQUAL;
    case 82: return GHOSTTY_KEY_NUMPAD_0; case 83: return GHOSTTY_KEY_NUMPAD_1;
    case 84: return GHOSTTY_KEY_NUMPAD_2; case 85: return GHOSTTY_KEY_NUMPAD_3;
    case 86: return GHOSTTY_KEY_NUMPAD_4; case 87: return GHOSTTY_KEY_NUMPAD_5;
    case 88: return GHOSTTY_KEY_NUMPAD_6; case 89: return GHOSTTY_KEY_NUMPAD_7;
    case 91: return GHOSTTY_KEY_NUMPAD_8; case 92: return GHOSTTY_KEY_NUMPAD_9;
    case 95: return GHOSTTY_KEY_NUMPAD_COMMA;
    case 36: return GHOSTTY_KEY_ENTER; case 48: return GHOSTTY_KEY_TAB;
    case 49: return GHOSTTY_KEY_SPACE; case 51: return GHOSTTY_KEY_BACKSPACE;
    case 53: return GHOSTTY_KEY_ESCAPE; case 117: return GHOSTTY_KEY_DELETE;
    case 123: return GHOSTTY_KEY_ARROW_LEFT; case 124: return GHOSTTY_KEY_ARROW_RIGHT;
    case 125: return GHOSTTY_KEY_ARROW_DOWN; case 126: return GHOSTTY_KEY_ARROW_UP;
    case 115: return GHOSTTY_KEY_HOME; case 119: return GHOSTTY_KEY_END;
    case 116: return GHOSTTY_KEY_PAGE_UP; case 121: return GHOSTTY_KEY_PAGE_DOWN;
    case 122: return GHOSTTY_KEY_F1; case 120: return GHOSTTY_KEY_F2;
    case 99: return GHOSTTY_KEY_F3; case 118: return GHOSTTY_KEY_F4;
    case 96: return GHOSTTY_KEY_F5; case 97: return GHOSTTY_KEY_F6;
    case 98: return GHOSTTY_KEY_F7; case 100: return GHOSTTY_KEY_F8;
    case 101: return GHOSTTY_KEY_F9; case 109: return GHOSTTY_KEY_F10;
    case 103: return GHOSTTY_KEY_F11; case 111: return GHOSTTY_KEY_F12;
    case 105: return GHOSTTY_KEY_F13; case 107: return GHOSTTY_KEY_F14;
    case 113: return GHOSTTY_KEY_F15; case 106: return GHOSTTY_KEY_F16;
    case 64: return GHOSTTY_KEY_F17; case 79: return GHOSTTY_KEY_F18;
    case 80: return GHOSTTY_KEY_F19; case 90: return GHOSTTY_KEY_F20;
    default: return GHOSTTY_KEY_UNIDENTIFIED;
    }
}
size_t tc_terminal_key(TCTerminal *t, uint16_t code, uint8_t mods, const char *text,
                       size_t length, char *output, size_t capacity) {
    TCKeyEvent input = { code, mods, 1, text && length == 1 ? (uint8_t)text[0] : 0, text, length, false };
    return tc_terminal_key_event(t, &input, output, capacity);
}
size_t tc_terminal_key_event(TCTerminal *t, const TCKeyEvent *input, char *output, size_t capacity) {
    if (!t || !input || input->action > 2) return 0;
    TC_SCOPED_UI_LOCK(t);
    GhosttyKeyEvent event = NULL;
    if (ghostty_key_event_new(NULL, &event) != GHOSTTY_SUCCESS) return 0;
    ghostty_key_event_set_action(event, (GhosttyKeyAction)input->action);
    ghostty_key_event_set_key(event, mac_key(input->mac_keycode));
    ghostty_key_event_set_mods(event, input->modifiers);
    // Modifiers that produced printable text are consumed, as in Ghostty's macOS app: without
    // this, Kitty disambiguate mode reports Shift+2 as CSI 50;2u instead of typing "@". Ctrl and
    // Command never translate text; Option does only when it is neither Alt nor paired with
    // Ctrl (whose text ignores Option), so Ctrl+Option keeps its Alt escape prefix. Control
    // text (Shift+Enter's "\r") consumes nothing, so such keys still report their modifiers.
    bool printable = input->text && input->text_length;
    for (size_t i = 0; printable && i < input->text_length; i++) {
        unsigned char byte = (unsigned char)input->text[i];
        if (byte < 0x20 || byte == 0x7f) printable = false;
    }
    if (printable) {
        GhosttyMods consumed = input->modifiers & (GHOSTTY_MODS_SHIFT | GHOSTTY_MODS_CAPS_LOCK);
        if (!input->logical_alt && !(input->modifiers & GHOSTTY_MODS_CTRL))
            consumed |= input->modifiers & GHOSTTY_MODS_ALT;
        ghostty_key_event_set_consumed_mods(event, consumed);
    }
    ghostty_key_event_set_unshifted_codepoint(event, input->unshifted_codepoint);
    if (input->text && input->text_length)
        ghostty_key_event_set_utf8(event, input->text, input->text_length);
    ghostty_key_encoder_setopt_from_terminal(t->encoder, t->terminal);
    if (input->logical_alt) {
        // Terminal synchronization resets this macOS-only option; explicit Alt bindings are not Option text.
        GhosttyOptionAsAlt option = GHOSTTY_OPTION_AS_ALT_TRUE;
        ghostty_key_encoder_setopt(t->encoder, GHOSTTY_KEY_ENCODER_OPT_MACOS_OPTION_AS_ALT, &option);
    }
    size_t written = 0;
    GhosttyResult result = ghostty_key_encoder_encode(t->encoder, event, output, capacity, &written);
    ghostty_key_event_free(event);
    // Unnegotiated shells expect these historical aliases; keep explicit protocols distinct.
    uint8_t kitty_flags = 0;
    ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_KITTY_KEYBOARD_FLAGS, &kitty_flags);
    if (result == GHOSTTY_SUCCESS && !kitty_flags && (input->modifiers & 15) == 2) {
        const struct { const char *sequence; char byte; } aliases[] = {
            { "\033[91;5u", 27 }, { "\033[105;5u", 9 }, { "\033[109;5u", 13 }
        };
        for (size_t i = 0; i < sizeof(aliases) / sizeof(aliases[0]); i++) {
            if (written == strlen(aliases[i].sequence) && !memcmp(output, aliases[i].sequence, written)) {
                output[0] = aliases[i].byte; written = 1; break;
            }
        }
    }
    return result == GHOSTTY_SUCCESS ? written : 0;
}
size_t tc_terminal_paste(TCTerminal *t, const char *text, size_t len, char *out, size_t capacity) {
    if (!t || (len > 0 && !text)) return 0;
    TC_SCOPED_UI_LOCK(t);
    if (!t->terminal) return 0;
    GhosttyTerminalModeConfig mode = { .mode = GHOSTTY_MODE_BRACKETED_PASTE };
    ghostty_terminal_get(t->terminal, GHOSTTY_TERMINAL_DATA_MODE, &mode);
    bool bracketed = mode.value;
    char *mutable = malloc(len ? len : 1);
    if (!mutable) return 0;
    if (len && text) memcpy(mutable, text, len);
    size_t written = 0;
    GhosttyResult result = ghostty_paste_encode(mutable, len, bracketed, out, capacity, &written);
    free(mutable);
    return result == GHOSTTY_SUCCESS ? written : 0;
}

extern char **environ;
static const char *tc_env_value(char *const *environment, const char *key) {
    size_t length = strlen(key);
    for (size_t i = 0; environment[i]; i++)
        if (!strncmp(environment[i], key, length) && environment[i][length] == '=') return environment[i] + length + 1;
    return NULL;
}
static bool tc_env_push(char ***env, size_t *len, size_t *cap, char *entry) {
    if (*len + 1 >= *cap) {
        size_t next = *cap ? (*cap * 2) : 16;
        if (next <= *len + 1 || next > SIZE_MAX / sizeof(char *)) return false;
        char **grown = realloc(*env, next * sizeof(char *));
        if (!grown) return false;
        *env = grown;
        *cap = next;
    }
    (*env)[(*len)++] = entry;
    (*env)[*len] = NULL;
    return true;
}
static int tc_spawn_impl(char *const *environment, const char *launcher, const char *shell, const char *cwd, const char *pane_id,
                         uint16_t columns, uint16_t rows, const char *startup,
                         const char *mode, char *const *arguments, int *pid_out) {
    if (!pid_out) { errno = EINVAL; return -1; }
    *pid_out = 0;
    size_t count = 0;
    while (environment[count]) count++;
    bool is_zsh = startup && mode && strcmp(mode, "zsh") == 0;
    bool is_bash = startup && mode && strcmp(mode, "bash") == 0;
    // Exact headroom: 4 base + up to 4 startup vars + 1 bootstrap + 1 NULL terminator.
    size_t extra_slots = 4 + (startup ? (is_zsh ? 2 : 4) : 0) + (launcher ? 1 : 0) + 1;
    size_t env_cap = count + extra_slots;
    if (env_cap < count || env_cap > SIZE_MAX / sizeof(char *)) { errno = ENOMEM; return -1; }
    char **env = calloc(env_cap, sizeof(char *));
    if (!env) return -1;
    size_t e = 0;
    char *identifier = NULL;
    char *startup_env = NULL, *original_env = NULL;
    char **launch_argv = NULL;
    for (size_t i = 0; i < count; i++) {
        if (strncmp(environment[i], "TERM=", 5) && strncmp(environment[i], "COLORTERM=", 10) &&
            strncmp(environment[i], "TERM_PROGRAM=", 13) && strncmp(environment[i], "FUGUE_PANE=", 11) &&
            strncmp(environment[i], "FUGUE_PTY_BOOTSTRAP=", 20) &&
            (!startup || !is_zsh || (strncmp(environment[i], "ZDOTDIR=", 8) && strncmp(environment[i], "FUGUE_ZSH_ZDOTDIR=", 18))) &&
            (!startup || is_zsh || (strncmp(environment[i], "ENV=", 4) && strncmp(environment[i], "FUGUE_BASH_MODE=", 16) &&
              strncmp(environment[i], "FUGUE_BASH_ENV=", 15) && strncmp(environment[i], "FUGUE_BASH_DEFAULT_HISTORY=", 27)))) {
            if (!tc_env_push(&env, &e, &env_cap, environment[i])) goto alloc_fail;
        }
    }
    if (!tc_env_push(&env, &e, &env_cap, "TERM=xterm-256color") ||
        !tc_env_push(&env, &e, &env_cap, "COLORTERM=truecolor") ||
        !tc_env_push(&env, &e, &env_cap, "TERM_PROGRAM=Fugue")) goto alloc_fail;
    if (asprintf(&identifier, "FUGUE_PANE=%s", pane_id) < 0 ||
        !tc_env_push(&env, &e, &env_cap, identifier)) goto alloc_fail;
    if (is_zsh) {
        const char *previous = tc_env_value(environment, "ZDOTDIR");
        const char *slash = strrchr(startup, '/');
        if (!slash || asprintf(&startup_env, "ZDOTDIR=%.*s/zsh", (int)(slash - startup), startup) < 0 ||
            (previous && asprintf(&original_env, "FUGUE_ZSH_ZDOTDIR=%s", previous) < 0)) goto alloc_fail;
        if (!tc_env_push(&env, &e, &env_cap, startup_env)) goto alloc_fail;
        if (original_env && !tc_env_push(&env, &e, &env_cap, original_env)) goto alloc_fail;
    } else if (startup) {
        const char *previous = tc_env_value(environment, "ENV");
        if (asprintf(&startup_env, "ENV=%s", startup) < 0 ||
            (previous && asprintf(&original_env, "FUGUE_BASH_ENV=%s", previous) < 0)) goto alloc_fail;
        if (!tc_env_push(&env, &e, &env_cap, startup_env)) goto alloc_fail;
        if (original_env && !tc_env_push(&env, &e, &env_cap, original_env)) goto alloc_fail;
        if (!tc_env_push(&env, &e, &env_cap, is_bash ? "FUGUE_BASH_MODE=bash" : "FUGUE_BASH_MODE=sh")) goto alloc_fail;
        if (is_bash && !tc_env_value(environment, "HISTFILE")) {
            if (!tc_env_push(&env, &e, &env_cap, "FUGUE_BASH_DEFAULT_HISTORY=1")) goto alloc_fail;
        }
    }
    char *const argv[] = {(char *)shell, "-l", NULL};
    char *const bash_argv[] = {(char *)shell, "--posix", "-l", NULL};
    char *const *child_argv = arguments ? arguments : is_bash ? bash_argv : argv;
    size_t argc = 0;
    while (child_argv[argc]) argc++;
    size_t offset = arguments ? 4 : 3;
    launch_argv = calloc(offset + argc + 1, sizeof(char *));
    if (!launch_argv) goto alloc_fail;
    launch_argv[0] = (char *)launcher;
    launch_argv[1] = arguments ? "--fugue-pty-child-argv" : "--fugue-pty-child";
    launch_argv[2] = (char *)cwd;
    if (arguments) launch_argv[3] = (char *)shell;
    for (size_t i = 0; i < argc; i++) launch_argv[offset + i] = child_argv[i];
    if (launcher && !tc_env_push(&env, &e, &env_cap, "FUGUE_PTY_BOOTSTRAP=1")) goto alloc_fail;
    struct winsize size = {.ws_row = rows, .ws_col = columns};
    int fd = -1, slave = -1;
    pid_t pid = 0;
    int error = 0;
    if (launcher) {
        error = openpty(&fd, &slave, NULL, NULL, &size) == 0 ? 0 : errno;
        // Keep the source descriptor out of stdio so dup2 actions cannot
        // overwrite it when the parent was launched with closed descriptors.
        if (!error && slave <= STDERR_FILENO) {
            int copy = fcntl(slave, F_DUPFD_CLOEXEC, STDERR_FILENO + 1);
            if (copy < 0) error = errno;
            else { close(slave); slave = copy; }
        }
        posix_spawn_file_actions_t actions;
        posix_spawnattr_t attributes;
        bool ready = false, attributes_ready = false;
        if (!error) { error = posix_spawn_file_actions_init(&actions); ready = error == 0; }
        if (!error) { error = posix_spawnattr_init(&attributes); attributes_ready = error == 0; }
        sigset_t defaults, mask;
        sigfillset(&defaults); sigdelset(&defaults, SIGKILL); sigdelset(&defaults, SIGSTOP);
        sigemptyset(&mask);
        if (!error) error = posix_spawnattr_setsigdefault(&attributes, &defaults);
        if (!error) error = posix_spawnattr_setsigmask(&attributes, &mask);
        // Only the PTY reaches the child: without CLOEXEC_DEFAULT every descriptor the app holds
        // without FD_CLOEXEC (listening sockets, caches, saved state) leaks into each shell and
        // every program started from it.
        if (!error) error = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT);
        if (!error) error = posix_spawn_file_actions_addclose(&actions, fd);
        if (!error) error = posix_spawn_file_actions_adddup2(&actions, slave, STDIN_FILENO);
        if (!error) error = posix_spawn_file_actions_adddup2(&actions, slave, STDOUT_FILENO);
        if (!error) error = posix_spawn_file_actions_adddup2(&actions, slave, STDERR_FILENO);
        if (!error) error = posix_spawn_file_actions_addclose(&actions, slave);
        if (!error) error = posix_spawn(&pid, launcher, &actions, &attributes, launch_argv, env);
        if (ready) posix_spawn_file_actions_destroy(&actions);
        if (attributes_ready) posix_spawnattr_destroy(&attributes);
        if (slave >= 0) close(slave);
    } else {
        // Raw C callers may not have an executable that handles the bootstrap.
        pid = forkpty(&fd, NULL, NULL, &size);
        if (pid == 0) {
            // Terminal jobs must not inherit ignored GUI/launcher signals or
            // the spawning worker's blocked mask. Keep the raw C path aligned
            // with the posix_spawn bootstrap without altering the parent.
            struct sigaction action = {.sa_handler = SIG_DFL};
            sigemptyset(&action.sa_mask);
            for (int signal = 1; signal < NSIG; signal++) {
                if (signal != SIGKILL && signal != SIGSTOP) sigaction(signal, &action, NULL);
            }
            sigset_t mask;
            sigemptyset(&mask); sigprocmask(SIG_SETMASK, &mask, NULL);
            // Same as POSIX_SPAWN_CLOEXEC_DEFAULT on the bootstrap path: keep only stdio.
            int limit = getdtablesize();
            if (limit < 0 || limit > 65536) limit = 65536;
            for (int descriptor = STDERR_FILENO + 1; descriptor < limit; descriptor++) close(descriptor);
            if (chdir(cwd) != 0) _exit(126);
            if (arguments) { environ = env; execvp(shell, child_argv); }
            else execve(shell, child_argv, env);
            _exit(127);
        }
        if (pid < 0) error = errno;
    }
    free(launch_argv); free(startup_env); free(original_env); free(identifier); free(env);
    if (error) { if (fd >= 0) close(fd); errno = error; return -1; }
    (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
    int fl = fcntl(fd, F_GETFL);
    if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    *pid_out = pid;
    return fd;
alloc_fail:
    free(launch_argv); free(startup_env); free(original_env); free(identifier); free(env);
    errno = ENOMEM;
    return -1;
}
int tc_spawn(const char *shell, const char *cwd, const char *pane_id,
             uint16_t columns, uint16_t rows, int *pid_out) {
    return tc_spawn_impl(environ, NULL, shell, cwd, pane_id, columns, rows, NULL, NULL, NULL, pid_out);
}
int tc_spawn_integrated_with_launcher(const char *launcher, const char *shell, const char *cwd, const char *pane_id,
                        uint16_t columns, uint16_t rows, const char *startup, int *pid_out) {
    return tc_spawn_integrated_with_environment(launcher, shell, cwd, pane_id, columns, rows, startup, environ, pid_out);
}
static int tc_spawn_arguments(const char *launcher, const char *shell, const char *cwd, const char *pane_id,
                        uint16_t columns, uint16_t rows, const char *startup, char *const *environment, char *const *arguments, int *pid_out) {
    if (!environment) { if (pid_out) *pid_out = 0; errno = EINVAL; return -1; }
    const char *name = strrchr(shell, '/');
    name = name ? name + 1 : shell;
    const char *mode = strcmp(name, "zsh") == 0 ? "zsh" : strcmp(name, "bash") == 0 ? "bash" : strcmp(shell, "/bin/sh") == 0 ? "sh" : NULL;
    // Apple's Bash disables ENV startup in --posix mode; preserve its native login path.
    if (strcmp(shell, "/bin/bash") == 0) mode = NULL;
    const char *enabled = tc_env_value(environment, "FUGUE_SHELL_INTEGRATION");
    if (!mode || !startup || (enabled && strcmp(enabled, "0") == 0) || access(startup, R_OK) != 0) startup = NULL;
    if (startup && strcmp(mode, "zsh") == 0) {
        const char *slash = strrchr(startup, '/');
        char *entry = NULL;
        if (!slash || asprintf(&entry, "%.*s/zsh/.zshenv", (int)(slash - startup), startup) < 0 || access(entry, R_OK) != 0)
            startup = NULL;
        free(entry);
    }
    return tc_spawn_impl(environment, launcher, shell, cwd, pane_id, columns, rows, startup, mode, arguments, pid_out);
}
int tc_spawn_integrated_with_environment(const char *launcher, const char *shell, const char *cwd, const char *pane_id,
                        uint16_t columns, uint16_t rows, const char *startup, char *const *environment, int *pid_out) {
    return tc_spawn_arguments(launcher, shell, cwd, pane_id, columns, rows, startup, environment, NULL, pid_out);
}
int tc_spawn_command_with_environment(const char *launcher, const char *executable, char *const *arguments,
                        const char *cwd, const char *pane_id, uint16_t columns, uint16_t rows, const char *startup,
                        char *const *environment, int *pid_out) {
    if (!arguments || !arguments[0] || !arguments[0][0]) { if (pid_out) *pid_out = 0; errno = EINVAL; return -1; }
    return tc_spawn_arguments(launcher, executable, cwd, pane_id, columns, rows, startup, environment, arguments, pid_out);
}
int tc_resize_pty(int fd, uint16_t columns, uint16_t rows) {
    struct winsize size = {.ws_row = rows, .ws_col = columns};
    return ioctl(fd, TIOCSWINSZ, &size);
}
int tc_resize_pty_cells(int fd, uint16_t columns, uint16_t rows,
                        uint32_t cell_width, uint32_t cell_height) {
    if (!cell_width || !cell_height) { errno = EINVAL; return -1; }
    uint64_t width = (uint64_t)columns * cell_width, height = (uint64_t)rows * cell_height;
    struct winsize size = {.ws_row = rows, .ws_col = columns,
        .ws_xpixel = width > UINT16_MAX ? UINT16_MAX : (uint16_t)width,
        .ws_ypixel = height > UINT16_MAX ? UINT16_MAX : (uint16_t)height};
    return ioctl(fd, TIOCSWINSZ, &size);
}
int tc_child_status(int pid, int *status) {
    int raw = 0;
    pid_t result = waitpid(pid, &raw, WNOHANG);
    if (result == pid) *status = WIFEXITED(raw) ? WEXITSTATUS(raw) : 128 + WTERMSIG(raw);
    return result;
}
void tc_close_pty(int fd, int pid) {
    pid_t foreground = fd >= 0 ? tcgetpgrp(fd) : -1;
    if (foreground > 0 && foreground != getpgrp()) kill(-foreground, SIGHUP);
    if (fd >= 0) close(fd);
    if (pid > 0) { kill(-pid, SIGHUP); kill(pid, SIGHUP); }
}
static int tc_pid_order(const void *left, const void *right) {
    pid_t a = *(const pid_t *)left, b = *(const pid_t *)right;
    return (a > b) - (a < b);
}
static bool tc_is_known_shell_name(const char *name) {
    if (!name || !name[0]) return false;
    const char *known[] = {"sh","bash","zsh","fish","dash","ksh","csh","tcsh","nu","xonsh",NULL};
    for (size_t i = 0; known[i]; i++) if (!strcmp(name, known[i])) return true;
    return false;
}
typedef struct {
    char *buffer;
    const char *exec_path;
    const char **argv;
    const char *inline_argv[64];
    int argc;
    int parsed_argc;
} TCProcArgs2;

static void tc_free_procargs2(TCProcArgs2 *args) {
    if (!args) return;
    if (args->argv && args->argv != args->inline_argv) free(args->argv);
    free(args->buffer);
    args->argv = NULL;
    args->buffer = NULL;
    args->exec_path = NULL;
    args->argc = 0;
    args->parsed_argc = 0;
}

static bool tc_read_procargs2(pid_t pid, int max_args, TCProcArgs2 *out) {
    if (!out || pid <= 0) return false;
    *out = (TCProcArgs2){0};
    int mib[] = {CTL_KERN, KERN_PROCARGS2, pid};
    size_t size = 0;
    if (sysctl(mib, 3, NULL, &size, NULL, 0) != 0 || size < sizeof(int) || size > 1024 * 1024) return false;
    char *buffer = malloc(size);
    if (!buffer) return false;
    if (sysctl(mib, 3, buffer, &size, NULL, 0) != 0 || size < sizeof(int)) {
        free(buffer);
        return false;
    }
    int argc = 0;
    memcpy(&argc, buffer, sizeof(argc));
    char *p = buffer + sizeof(argc), *end = buffer + size;
    char *zero = memchr(p, 0, (size_t)(end - p));
    if (!zero) {
        free(buffer);
        return false;
    }
    const char *exec_path = p;
    p = zero + 1;
    while (p < end && !*p) p++;
    int limit = argc > 0 ? argc : 0;
    if (max_args > 0 && limit > max_args) limit = max_args;
    if (limit > 16384) limit = 16384;
    const char **argv = out->inline_argv;
    if (limit > (int)(sizeof(out->inline_argv) / sizeof(out->inline_argv[0]))) {
        argv = malloc((size_t)limit * sizeof(const char *));
        if (!argv) {
            free(buffer);
            return false;
        }
    }
    int parsed = 0;
    for (int i = 0; i < limit && p < end; i++) {
        zero = memchr(p, 0, (size_t)(end - p));
        if (!zero) break;
        argv[parsed++] = p;
        p = zero + 1;
    }
    out->buffer = buffer;
    out->exec_path = exec_path;
    out->argv = argv;
    out->argc = argc;
    out->parsed_argc = parsed;
    return true;
}

int tc_process_describe(int pid, const char *kernel_name, char *command, size_t command_size, bool *interactive_shell) {
    if (command && command_size) command[0] = 0;
    if (interactive_shell) *interactive_shell = false;
    if (pid <= 0) return -1;

    bool check_shell = false;
    if (interactive_shell) {
        char local_name[256] = {0};
        const char *effective_name = kernel_name;
        if (!effective_name) {
            proc_name(pid, local_name, sizeof(local_name));
            effective_name = local_name;
        }
        if (tc_is_known_shell_name(effective_name)) {
            // A subshell `(cd /tmp; sleep 9)` is a fork of the interactive shell with the same
            // arguments. It never called exec, which is what tells it from a shell the user started.
            struct kinfo_proc proc; size_t proc_size = sizeof(proc);
            int proc_mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
            if (sysctl(proc_mib, 4, &proc, &proc_size, NULL, 0) == 0 &&
                proc_size == sizeof(proc) && (proc.kp_proc.p_flag & P_EXEC)) {
                check_shell = true;
            }
        }
    }

    if (!check_shell && (!command || !command_size)) return 0;

    TCProcArgs2 args;
    if (!tc_read_procargs2((pid_t)pid, 0, &args)) return -1;
    int result = -1;
    if (command && command_size && args.parsed_argc > 0 && args.argv[0][0]) {
        const char *argv0 = args.argv[0];
        const char *slash = strrchr(argv0, '/'), *base = slash ? slash + 1 : argv0;
        while (*base == '-') base++;
        strlcpy(command, base, command_size);
        result = 0;
    }
    if (check_shell) {
        bool interactive = false, cmd = false, script = false, skip = false, stdin_script = false, options = true;
        for (int i = 1; i < args.parsed_argc; i++) {
            const char *p = args.argv[i];
            if (!options) { if (!stdin_script) script = true; }
            else if (!strcmp(p, "--")) options = false;
            else if (skip) skip = false;
            else if (!strcmp(p, "--interactive")) interactive = true;
            else if (!strcmp(p, "--rcfile") || !strcmp(p, "--init-file") || !strcmp(p, "-o") || !strcmp(p, "-O") || !strcmp(p, "+o")) skip = true;
            else if (p[0] == '-' && p[1] && p[1] != '-') {
                if (strchr(p + 1, 'i')) interactive = true;
                if (strchr(p + 1, 'c')) { cmd = true; skip = true; }
                if (strchr(p + 1, 's')) stdin_script = true;
            } else if (p[0] != '-' && !stdin_script) script = true;
        }
        bool valid = args.argc > 0 && args.parsed_argc == args.argc;
        *interactive_shell = valid && (interactive || (!cmd && !script));
        if ((!command || !command_size) && valid) result = 0;
    }
    tc_free_procargs2(&args);
    return result;
}
static int tc_fdinfo_desc_order(const void *left, const void *right) {
    int a = ((const struct proc_fdinfo *)left)->proc_fd;
    int b = ((const struct proc_fdinfo *)right)->proc_fd;
    return (b > a) - (b < a);
}

static bool tc_foreach_pgrp_pid(pid_t pgrp, pid_t exclude_pid,
                                bool (*callback)(pid_t member, void *context), void *context) {
    if (pgrp <= 0 || !callback) return false;
    int estimate = proc_listpids(PROC_PGRP_ONLY, (uint32_t)pgrp, NULL, 0);
    if (estimate <= 0 || estimate > 4 * 1024 * 1024) return false;
    // Allocate +25% headroom to absorb concurrent spawns between size query and fetch.
    size_t capacity = (size_t)estimate + (size_t)estimate / 4 + 4 * sizeof(pid_t);
    if (capacity > 5 * 1024 * 1024) capacity = 5 * 1024 * 1024;
    pid_t *members = malloc(capacity);
    if (!members) return false;
    bool matched = false;
    int bytes = proc_listpids(PROC_PGRP_ONLY, (uint32_t)pgrp, members, (int)capacity);
    if (bytes > 0 && (size_t)bytes <= capacity) {
        size_t count = (size_t)bytes / sizeof(pid_t);
        qsort(members, count, sizeof(pid_t), tc_pid_order);
        for (size_t i = 0; i < count; i++) {
            pid_t member = members[i];
            if (member <= 0 || member == exclude_pid || getpgid(member) != pgrp) continue;
            if (callback(member, context)) {
                matched = true;
                break;
            }
        }
    }
    free(members);
    return matched;
}

typedef struct {
    const char *flag;
    size_t flag_len;
    const char *value;
} TCArgSearchContext;

static bool tc_pid_has_arg(pid_t pid, const TCArgSearchContext *ctx) {
    if (pid <= 0 || !ctx || !ctx->flag || !ctx->flag[0]) return false;
    TCProcArgs2 args;
    if (!tc_read_procargs2(pid, 0, &args)) return false;
    bool found = false;
    bool expect_value = false;
    for (int i = 1; i < args.parsed_argc; i++) {
        const char *p = args.argv[i];
        if (expect_value) {
            if (strcmp(p, ctx->value) == 0) {
                found = true;
                break;
            }
            expect_value = false;
        }
        if (!ctx->value) {
            if (strcmp(p, ctx->flag) == 0) {
                found = true;
                break;
            }
        } else {
            if (strcmp(p, ctx->flag) == 0) {
                expect_value = true;
            } else if (strncmp(p, ctx->flag, ctx->flag_len) == 0 &&
                       p[ctx->flag_len] == '=' &&
                       strcmp(p + ctx->flag_len + 1, ctx->value) == 0) {
                found = true;
                break;
            }
        }
    }
    tc_free_procargs2(&args);
    return found;
}

static bool tc_pgrp_has_arg_cb(pid_t member, void *context) {
    return tc_pid_has_arg(member, (const TCArgSearchContext *)context);
}

bool tc_process_group_has_arg(int pid, int pgrp, const char *flag, const char *value) {
    if (!flag || !flag[0]) return false;
    TCArgSearchContext ctx = { .flag = flag, .flag_len = strlen(flag), .value = value };
    if (pgrp > 0 && tc_pid_has_arg((pid_t)pgrp, &ctx)) return true;
    if (pid > 0 && pid != pgrp && tc_pid_has_arg((pid_t)pid, &ctx)) return true;
    if (pgrp > 0 && tc_foreach_pgrp_pid((pid_t)pgrp, (pid_t)pgrp, tc_pgrp_has_arg_cb, &ctx)) return true;
    return false;
}

typedef struct {
    TCProcessPidFn callback;
    void *context;
    pid_t skip_pid;
} TCProcessPidVisitCtx;

static bool tc_pgrp_visit_pid_cb(pid_t member, void *context) {
    TCProcessPidVisitCtx *ctx = (TCProcessPidVisitCtx *)context;
    if (member == ctx->skip_pid) return false;
    return ctx->callback((int)member, ctx->context);
}

bool tc_process_group_foreach_pid(int pid, int pgrp, TCProcessPidFn callback, void *context) {
    if (!callback) return false;
    if (pgrp > 0 && callback(pgrp, context)) return true;
    if (pid > 0 && pid != pgrp && callback(pid, context)) return true;
    if (pgrp > 0) {
        TCProcessPidVisitCtx ctx = { .callback = callback, .context = context, .skip_pid = (pid_t)pid };
        if (tc_foreach_pgrp_pid((pid_t)pgrp, (pid_t)pgrp, tc_pgrp_visit_pid_cb, &ctx)) return true;
    }
    return false;
}

typedef struct {
    TCProcessArgvFn callback;
    void *context;
    pid_t skip_pid;
} TCProcessArgvVisitCtx;

static bool tc_pid_visit_argv(pid_t pid, TCProcessArgvFn callback, void *context) {
    if (pid <= 0 || !callback) return false;
    TCProcArgs2 args;
    if (!tc_read_procargs2(pid, 256, &args)) return false;
    bool matched = false;
    if (args.parsed_argc > 0) {
        matched = callback(args.exec_path, args.parsed_argc, args.argv, context);
    }
    tc_free_procargs2(&args);
    return matched;
}

static bool tc_pgrp_visit_argv_cb(pid_t member, void *context) {
    TCProcessArgvVisitCtx *ctx = (TCProcessArgvVisitCtx *)context;
    if (member == ctx->skip_pid) return false;
    return tc_pid_visit_argv(member, ctx->callback, ctx->context);
}

bool tc_process_group_foreach_argv(int pid, int pgrp, TCProcessArgvFn callback, void *context) {
    if (!callback) return false;
    if (pgrp > 0 && tc_pid_visit_argv((pid_t)pgrp, callback, context)) return true;
    if (pid > 0 && pid != pgrp && tc_pid_visit_argv((pid_t)pid, callback, context)) return true;
    if (pgrp > 0) {
        TCProcessArgvVisitCtx ctx = { .callback = callback, .context = context, .skip_pid = (pid_t)pid };
        if (tc_foreach_pgrp_pid((pid_t)pgrp, (pid_t)pgrp, tc_pgrp_visit_argv_cb, &ctx)) return true;
    }
    return false;
}

static bool tc_foreach_vnode_fd(pid_t pid, bool highest_first,
                                bool (*callback)(const char *path, void *context), void *context) {
    if (pid <= 0 || !callback) return false;
    int estimate = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
    if (estimate <= 0 || estimate > 4 * 1024 * 1024) return false;
    // Allocate +25% headroom so newly opened descriptors do not cause TOCTOU truncation.
    size_t capacity = (size_t)estimate + (size_t)estimate / 4 + 4 * sizeof(struct proc_fdinfo);
    if (capacity > 5 * 1024 * 1024) capacity = 5 * 1024 * 1024;
    struct proc_fdinfo *fds = malloc(capacity);
    if (!fds) return false;
    int bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, (int)capacity);
    if (bytes <= 0 || (size_t)bytes > capacity) {
        free(fds);
        return false;
    }
    size_t count = (size_t)bytes / sizeof(struct proc_fdinfo);
    bool ascending = true;
    if (highest_first) {
        // XNU emits PROC_PIDLISTFDS in ascending proc_fd order; scan highest-FD first
        // and break on the first match to avoid querying lower-numbered descriptors.
        for (size_t i = 1; i < count; i++) {
            if (fds[i].proc_fd < fds[i - 1].proc_fd) { ascending = false; break; }
        }
        if (!ascending && count > 1) {
            qsort(fds, count, sizeof(struct proc_fdinfo), tc_fdinfo_desc_order);
        }
    }
    bool matched = false;
    for (size_t step = 0; step < count; step++) {
        size_t i = (highest_first && ascending) ? (count - 1 - step) : step;
        if (fds[i].proc_fdtype != PROX_FDTYPE_VNODE) continue;
        struct vnode_fdinfowithpath vinfo;
        if (proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDVNODEPATHINFO, &vinfo, sizeof(vinfo)) != sizeof(vinfo)) continue;
        const char *path = vinfo.pvip.vip_path;
        if (!path[0]) continue;
        if (callback(path, context)) {
            matched = true;
            break;
        }
    }
    free(fds);
    return matched;
}

typedef struct {
    bool highest_first;
    TCProcessVnodeFn callback;
    void *context;
} TCGroupVnodeVisitCtx;

static bool tc_pgrp_visit_vnode_cb(pid_t member, void *context) {
    TCGroupVnodeVisitCtx *ctx = (TCGroupVnodeVisitCtx *)context;
    return tc_foreach_vnode_fd(member, ctx->highest_first, ctx->callback, ctx->context);
}

bool tc_process_group_foreach_open_vnode(int pid, int pgrp, bool highest_first,
                                         TCProcessVnodeFn callback, void *context) {
    if (!callback) return false;
    if (pid > 0 && tc_foreach_vnode_fd((pid_t)pid, highest_first, callback, context)) return true;
    if (pgrp <= 0) return false;
    TCGroupVnodeVisitCtx ctx = {
        .highest_first = highest_first,
        .callback = callback,
        .context = context
    };
    return tc_foreach_pgrp_pid((pid_t)pgrp, (pid_t)pid, tc_pgrp_visit_vnode_cb, &ctx);
}

typedef struct {
    char *cwd;
    size_t cwd_size;
    bool got_cwd;
    double *start_time_out;
    bool got_start;
} TCProcessMetaCtx;

static bool tc_fill_pid_cwd_and_start(pid_t target, TCProcessMetaCtx *ctx) {
    if (target <= 0) return false;
    if (ctx->cwd && ctx->cwd_size > 0 && !ctx->got_cwd) {
        struct proc_vnodepathinfo vinfo;
        if (proc_pidinfo(target, PROC_PIDVNODEPATHINFO, 0, &vinfo, sizeof(vinfo)) == sizeof(vinfo) &&
            vinfo.pvi_cdir.vip_path[0]) {
            strlcpy(ctx->cwd, vinfo.pvi_cdir.vip_path, ctx->cwd_size);
            ctx->got_cwd = true;
        }
    }
    if (ctx->start_time_out && !ctx->got_start) {
        struct proc_bsdinfo bsd;
        if (proc_pidinfo(target, PROC_PIDTBSDINFO, 0, &bsd, sizeof(bsd)) == sizeof(bsd) &&
            bsd.pbi_start_tvsec > 0) {
            *ctx->start_time_out = (double)bsd.pbi_start_tvsec + ((double)bsd.pbi_start_tvusec / 1000000.0);
            ctx->got_start = true;
        }
    }
    bool need_cwd = (ctx->cwd && ctx->cwd_size > 0);
    bool need_start = (ctx->start_time_out != NULL);
    return (!need_cwd || ctx->got_cwd) && (!need_start || ctx->got_start);
}

static bool tc_pgrp_visit_meta_cb(pid_t member, void *context) {
    return tc_fill_pid_cwd_and_start(member, (TCProcessMetaCtx *)context);
}

bool tc_process_group_cwd_and_start_time(int pid, int pgrp, char *cwd, size_t cwd_size,
                                         double *start_time_out) {
    if (cwd && cwd_size > 0) cwd[0] = 0;
    if (start_time_out) *start_time_out = 0.0;
    if (pid <= 0 && pgrp <= 0) return false;
    TCProcessMetaCtx ctx = {
        .cwd = cwd,
        .cwd_size = cwd_size,
        .got_cwd = false,
        .start_time_out = start_time_out,
        .got_start = false
    };
    if (pid > 0 && tc_fill_pid_cwd_and_start((pid_t)pid, &ctx)) {
        return true;
    }
    if (pgrp > 0) {
        (void)tc_foreach_pgrp_pid((pid_t)pgrp, (pid_t)pid, tc_pgrp_visit_meta_cb, &ctx);
    }
    return ctx.got_cwd || ctx.got_start;
}

typedef struct {
    pid_t foreground;
    char *resolved_name;
    size_t resolved_name_size;
    char *name;
    size_t name_size;
    char *cwd;
    size_t cwd_size;
    pid_t target;
    int result;
} TCProcessInfoFallbackCtx;

static bool tc_process_info_pgrp_visit(pid_t member, void *context) {
    TCProcessInfoFallbackCtx *ctx = (TCProcessInfoFallbackCtx *)context;
    struct proc_vnodepathinfo info;
    int read = proc_pidinfo(member, PROC_PIDVNODEPATHINFO, 0, &info, sizeof(info));
    if (read != sizeof(info) || !info.pvi_cdir.vip_path[0] || getpgid(member) != ctx->foreground) return false;
    ctx->resolved_name[0] = 0;
    proc_name(member, ctx->resolved_name, (uint32_t)ctx->resolved_name_size);
    if (ctx->name && ctx->name_size) strlcpy(ctx->name, ctx->resolved_name, ctx->name_size);
    if (ctx->cwd && ctx->cwd_size) strlcpy(ctx->cwd, info.pvi_cdir.vip_path, ctx->cwd_size);
    ctx->target = member;
    ctx->result = read;
    return true;
}

static int tc_process_info_impl(pid_t foreground, int pid, char *name, size_t name_size, char *cwd, size_t cwd_size,
                                TCProcessMetadata *metadata) {
    if (metadata) *metadata = (TCProcessMetadata){0};
    if (name && name_size) name[0] = 0;
    if (cwd && cwd_size) cwd[0] = 0;
    bool grouped = foreground > 0;
    if (foreground <= 0) foreground = pid;
    pid_t target = foreground;
    char resolved_name[256] = {0};
    proc_name(foreground, resolved_name, sizeof(resolved_name));
    if (name && name_size) strlcpy(name, resolved_name, name_size);
    struct proc_vnodepathinfo info;
    int result = proc_pidinfo(foreground, PROC_PIDVNODEPATHINFO, 0, &info, sizeof(info));
    if (result == sizeof(info) && info.pvi_cdir.vip_path[0]) {
        if (cwd && cwd_size) strlcpy(cwd, info.pvi_cdir.vip_path, cwd_size);
    } else if (grouped) {
        // A foreground pipeline can outlive the process whose PID names its group.
        TCProcessInfoFallbackCtx ctx = {
            .foreground = foreground,
            .resolved_name = resolved_name,
            .resolved_name_size = sizeof(resolved_name),
            .name = name,
            .name_size = name_size,
            .cwd = cwd,
            .cwd_size = cwd_size,
            .target = target,
            .result = result
        };
        if (tc_foreach_pgrp_pid(foreground, foreground, tc_process_info_pgrp_visit, &ctx)) {
            target = ctx.target;
            result = ctx.result;
        }
    }
    if (metadata) {
        *metadata = (TCProcessMetadata){
            .process = target,
            .foreground_group = foreground,
            .interactive_shell = false
        };
    }
    return result;
}
int tc_process_info_foreground(int fd, int pid, char *name, size_t name_size, char *cwd, size_t cwd_size, TCProcessMetadata *metadata) {
    return tc_process_info_impl(tcgetpgrp(fd), pid, name, name_size, cwd, cwd_size, metadata);
}

int tc_process_info_foreground_of(int pid, int foreground_group, char *name, size_t name_size, char *cwd, size_t cwd_size,
                                  TCProcessMetadata *metadata) {
    // e_tpgid is the foreground group of `pid`'s controlling terminal: what tcgetpgrp would
    // return on the terminal's descriptor, read without holding one.
    pid_t foreground = 0;
    struct proc_bsdinfo info;
    if (pid > 0 && proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) == sizeof(info))
        foreground = (pid_t)info.e_tpgid;
    if (foreground <= 0) foreground = foreground_group;
    return tc_process_info_impl(foreground, pid, name, name_size, cwd, cwd_size, metadata);
}

int tc_process_command(int pid, char *command, size_t command_size) {
    if (!command || !command_size) return -1;
    return tc_process_describe(pid, NULL, command, command_size, NULL);
}

int tc_process_info(int fd, int pid, char *name, size_t name_size, char *cwd, size_t cwd_size) {
    return tc_process_info_impl(tcgetpgrp(fd), pid, name, name_size, cwd, cwd_size, NULL);
}
