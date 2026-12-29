#ifndef FUGUE_TERMINAL_H
#define FUGUE_TERMINAL_H
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

typedef struct TCTerminal TCTerminal;
/* Events: 1 PTY reply, 2 title, 3 directory, 4 prompt-start, 5 render hold.
   Event 5 supplies one byte: 1 begins a one-second hold, 0 ends it. */
typedef void (*TCEventFn)(void *, int, const uint8_t *, size_t);
/* state, kind, progress, id, app, message, title */
typedef void (*TCStatusFn)(void *, int, int, int, const char *, const char *, const char *, const char *);
/* Notification bytes are borrowed only during this synchronous callback. */
typedef void (*TCNotificationFn)(void *, const uint8_t *, size_t, const uint8_t *, size_t);
typedef struct {
    uint16_t column, row;
    const uint32_t *codepoints;
    size_t length;
    uint32_t foreground, background;
    bool bold, italic, underline, strike, faint, inverse, invisible;
    int width;
    bool selected, search_match, search_active;
    /* Raw BG source, before inverse. Equal RGB values do not imply a default
       color: Glass must retain explicit RGB/palette/erase backgrounds. */
    bool background_explicit;
    /* Before inverse: -1 default, -2 explicit RGB, otherwise palette index. */
    int16_t foreground_source, background_source;
} TCCell;
typedef void (*TCCellFn)(void *, const TCCell *);
typedef void (*TCRowBeginFn)(void *, uint16_t row);
/* Batched per-row cell extraction callback. Both `cells` and each cell's `codepoints`
   are borrowed only for the duration of this synchronous callback. */
typedef void (*TCRowCellsFn)(void *, uint16_t row, const TCCell *cells, size_t count);
typedef struct {
    int column, row, style;
    bool visible, blinking, wide_tail, has_color;
    uint32_t color;
} TCCursor;
typedef struct { size_t total, selected; bool has_selected, busy; } TCSearchState;
typedef struct { uint64_t total, offset, visible; } TCScrollbar;
typedef struct { bool explicit_uri; size_t byte_offset; } TCLinkContext;
typedef enum {
    TC_RENDER_DIRTY_NONE = 0,
    TC_RENDER_DIRTY_PARTIAL = 1,
    TC_RENDER_DIRTY_FULL = 2,
} TCRenderDirty;
typedef struct {
    uint32_t background;
    TCCursor cursor;
    bool cursor_in_viewport;
    uint16_t columns, rows, extra_rows;
    uint8_t dirty; /* TCRenderDirty */
    bool alternate_screen;
    bool render_held;
    uint64_t search_generation;
    TCScrollbar scrollbar;
    bool scrollbar_valid;
} TCRenderFrame;
typedef struct {
    bool compression_supported;
    uint64_t primary_pages;
    uint64_t primary_virtual_bytes;
    uint64_t primary_resident_bytes;
    uint64_t primary_compressed_pages;
    uint64_t primary_compressed_bytes;
    uint64_t primary_image_bytes;
    uint64_t alternate_pages;
    uint64_t alternate_virtual_bytes;
    uint64_t alternate_resident_bytes;
} TCMemoryUsage;
/* Kitty graphics: one rectangle of one image found by the last render update, ready to
   draw. Pixel values use the cell size passed to tc_terminal_resize_cells. The placement
   can start left of or above the viewport and extend past it; clip it when drawing.
   layer: 0 below cell backgrounds, 1 below text, 2 above text. Within a layer, draw
   lower z first. */
typedef struct {
    uint32_t image_id;
    uint64_t image_generation;
    uint8_t layer;
    int32_t z;
    int32_t viewport_column, viewport_row;
    uint32_t grid_columns, grid_rows;
    uint32_t offset_x, offset_y;
    uint32_t pixel_width, pixel_height;
    uint32_t source_x, source_y, source_width, source_height;
} TCImagePlacement;
/* VT-only theme colors consumed by libghostty-vt / terminal.c. */
typedef struct {
    uint32_t foreground, background, cursor;
} TCVTThemeColors;
TCVTThemeColors tc_vt_theme_colors(bool dark);
typedef struct {
    int kind; /* 0 press, 1 release, 2 drag */
    uint16_t column, row;
    uint8_t clicks;
    bool rectangle;
    double x, y;
    uint32_t columns, cell_width, padding_left, screen_height;
} TCSelectionEvent;
typedef struct {
    int action; /* 0 press, 1 release, 2 motion */
    int button; /* 0 none, 1 left, 2 right, 3 middle, 4/5 wheel up/down */
    uint8_t modifiers;
    bool any_button_pressed;
    float x, y;
    uint32_t screen_width, screen_height, cell_width, cell_height;
    uint32_t padding_top, padding_bottom, padding_right, padding_left;
} TCMouseEvent;
typedef struct {
    uint16_t mac_keycode;
    uint8_t modifiers, action; /* action: 0 release, 1 press, 2 repeat */
    uint32_t unshifted_codepoint;
    const char *text;
    size_t text_length;
    bool logical_alt; /* Explicit Alt binding, not macOS Option-produced text. */
} TCKeyEvent;

TCTerminal *tc_terminal_new(uint16_t columns, uint16_t rows);
void tc_terminal_free(TCTerminal *);
/* Acquires the per-terminal recursive mutex with UI priority (signaling
   background PTY writers to yield between chunks). Every lock must be paired
   with tc_terminal_unlock on the same thread. */
void tc_terminal_lock(TCTerminal *);
void tc_terminal_unlock(TCTerminal *);
/* Lock-free hint checked by background PTY I/O loops between chunks so UI
   frames and input encoding are never starved during heavy output floods. */
bool tc_terminal_has_ui_waiters(TCTerminal *);
void tc_terminal_callbacks(TCTerminal *, void *, TCEventFn, TCStatusFn);
void tc_terminal_notification_callback(TCTerminal *, TCNotificationFn);
void tc_terminal_set_scrollback_max_bytes(TCTerminal *, size_t max_bytes);
void tc_terminal_write(TCTerminal *, const uint8_t *, size_t);
/* Background-priority VT write used by the off-main PTY I/O worker. Acquires
   the terminal mutex without bumping the UI-waiter priority counter. */
void tc_terminal_write_background(TCTerminal *, const uint8_t *, size_t);
/* Full local RIS: clears screens/history, selection, search and input modes,
   preserving dimensions, configured theme and the owning PTY. */
void tc_terminal_reset(TCTerminal *);
/* Controls whether VT queries (DSR/DA/size) emit event kind 1 replies.
   Server-backed clients disable local replies so the server stays the sole responder. */
void tc_terminal_set_reply_enabled(TCTerminal *, bool enabled);
/* Replaces the underlying GhosttyTerminal by decoding a GHOSTSNP binary snapshot.
   Preserves callbacks, resets selection/search/render-hold, and marks full redraw. */
bool tc_terminal_restore_snapshot(TCTerminal *, const uint8_t *data, size_t len);
/* Update configured defaults without replacing explicit DECSCUSR requests.
   Style: 0 bar, 1 block, 2 underline. Reset/default requests reuse these values. */
bool tc_terminal_cursor_defaults(TCTerminal *, int style, bool blink);
void tc_terminal_resize(TCTerminal *, uint16_t, uint16_t);
/* Native rendering geometry in backing pixels. Cell-only changes must still
   update size replies. The older resize entry point retains its 9x20 default. */
void tc_terminal_resize_cells(TCTerminal *, uint16_t columns, uint16_t rows,
                              uint32_t cell_width, uint32_t cell_height);
void tc_terminal_theme(TCTerminal *, bool dark);
/* Ghostty-compatible color parsing. Output is untouched on failure. */
bool tc_color_parse(const char *, size_t, uint32_t *);
/* Build 256 configured defaults from 16 ANSI entries; caller owns output256[256]. */
void tc_vt_theme_palette(const TCVTThemeColors *, const uint32_t *ansi16, bool generate, bool harmonious, uint32_t *output256);
/* Apply all 256 defaults. Program OSC overrides remain intact. */
void tc_terminal_apply_vt_theme_palette(TCTerminal *, const TCVTThemeColors *, const uint32_t *palette256);
/* Effective background of the visible render frame, including OSC overrides
   and reverse video. Shares the render hold/deadline policy with cells/cursor.
   Leaves output unchanged on failure; does not clean render dirtiness. */
bool tc_terminal_background(TCTerminal *, uint32_t *);
/* Cell pointers are borrowed only for the synchronous callback. Callbacks must
   not re-enter terminal mutation, render or cursor refresh while iterating. */
void tc_terminal_render(TCTerminal *, void *, TCCellFn, TCCursor *);
/* Capture at most one extra row below the viewport. Callback row indices are
   viewport-relative, including row==viewport_rows. Returns captured extra rows. */
uint16_t tc_terminal_render_scrolling(TCTerminal *, void *, TCCellFn, TCCursor *, uint16_t below);
/* Consolidated single-update frame inspection for incremental rendering. Sets
   overscan only when `below` changes and leaves dirty flags intact for extract. */
bool tc_terminal_render_begin(TCTerminal *, uint16_t below, TCRenderFrame *);
/* Peeks the dirty viewport row range [min_row, max_row] after updating render
   state without clearing dirty flags. Returns TC_RENDER_DIRTY_NONE (0),
   TC_RENDER_DIRTY_PARTIAL (1), or TC_RENDER_DIRTY_FULL (2). */
uint8_t tc_terminal_peek_dirty_rows(TCTerminal *, uint16_t *min_row, uint16_t *max_row);
/* Extracts dirty rows (or all rows when `force_full` or DIRTY_FULL) from the
   render state updated by `tc_terminal_render_begin`, then cleans dirty flags.
   Emits 0 cells and returns 0 when DIRTY_NONE and !force_full.
   Invokes `callback` once per dirty row with a flat contiguous `TCCell` array,
   skipping `foreground_source`/`background_source` queries. */
uint16_t tc_terminal_render_extract_rows(TCTerminal *, bool force_full, void *, TCRowCellsFn callback);
/* Kitty graphics. New terminals keep up to 320 MB of images per screen and accept the
   direct, file, temporary-file and shared-memory mediums; PNG payloads are decoded with
   ImageIO. A limit of 0 turns Kitty graphics off and deletes every stored image. */
void tc_terminal_set_image_storage_limit(TCTerminal *, uint64_t bytes);
/* Backing pixels per point (the display's scale), used to size iTerm2 inline images
   (OSC 1337 File=), which are measured in points. Defaults to 2. */
void tc_terminal_set_image_scale(TCTerminal *, double pixels_per_point);
/* iTerm2 images reach the Kitty storage through POSIX shared memory, or inline base64 when
   that fails. Turning shared memory off forces base64 (tests, troubleshooting). */
void tc_terminal_set_inline_image_shared_memory(TCTerminal *, bool enabled);
/* Advances playing Kitty animations on a monotonic clock. Returns true and sets *delay_ms
   (milliseconds from now) when another frame is due; false when nothing plays or a
   synchronized-output hold freezes the frame. Call it before tc_terminal_render_begin,
   with the terminal locked, so that update picks up the new frame. */
bool tc_terminal_image_animation_tick(TCTerminal *, uint64_t *delay_ms);
/* A token that changes whenever the placement list found by the last render update may
   have changed: placements appeared, moved, disappeared or changed pixels, or the render
   state was rebuilt. Compare for equality only. Call after tc_terminal_render_begin or
   tc_terminal_peek_dirty_rows, with the terminal locked. */
uint64_t tc_terminal_image_list_token(TCTerminal *);
/* Copies up to `capacity` placements found by the last render update into `out` (which may
   be NULL) and returns how many there are. Call after tc_terminal_render_begin with the
   terminal locked. */
size_t tc_terminal_image_placements(TCTerminal *, TCImagePlacement *out, size_t capacity);
/* The current pixels of a Kitty image as tightly packed premultiplied RGBA8, owned by the
   caller (release with tc_image_free). NULL when the image is gone or still loading. For an
   animation these are the current frame's pixels; *generation identifies them. */
uint8_t *tc_terminal_image_rgba(TCTerminal *, uint32_t image_id, uint32_t *width, uint32_t *height,
                                uint64_t *generation);
void tc_image_free(void *);
/* Holds freeze render cells, cursor, search overlays and visible text/scrollbar.
   Inspection expires overdue holds using a monotonic one-second deadline.
   release resets mode 2026 and is idempotent; user browsing/selection can override. */
bool tc_terminal_render_held(TCTerminal *);
void tc_terminal_release_render_hold(TCTerminal *);
/* Releases per-pane render state and row extraction scratch buffers while a pane is
   hidden/occluded. Skips releasing while a synchronized render hold is active so
   frozen BSU/ESU frames remain intact. Re-allocated lazily on the next render. */
void tc_terminal_release_render_state(TCTerminal *);
/* A released terminal that receives synchronized output keeps the render state its hold needed
   after the hold ends, so a stream of BSU/ESU frames does not allocate and free it per frame.
   `lingers` is true while such state is allocated with no hold active; the owner calls
   `release_lingering` once the frames have stopped. It frees nothing if the terminal has been
   rendered since (it is no longer released) or a hold is active. */
bool tc_terminal_render_state_lingers(TCTerminal *);
void tc_terminal_release_lingering_render_state(TCTerminal *);
bool tc_terminal_has_render_state(TCTerminal *);
/* Raw viewport geometry plus terminal blink/color policy. wide_tail keeps the
   logical column; only painting shifts to the preceding wide-character lead.
   Refreshes without drawing cells or cleaning render dirtiness. Returns false
   with zeroed output when the cursor has no position in the current viewport. */
bool tc_terminal_cursor(TCTerminal *, TCCursor *);
/* Owned UTF-8 OSC 8 URI, or the complete soft-wrapped logical line containing
   the viewport cell. byte_offset identifies its grapheme in a plain line.
   Reads do not change selection, viewport or render dirtiness. NULL/zeroed
   outputs on invalid/invisible cells or contexts exceeding 256 rows/64 KiB.
   Free the returned bytes with tc_buffer_free. */
char *tc_terminal_link_context(TCTerminal *, int column, int row, TCLinkContext *, size_t *length);
/* Includes one real row below the viewport for a fractionally scrolled grid.
   Never changes the viewport or admits a nonexistent row at the bottom. */
char *tc_terminal_link_context_scrolling(TCTerminal *, int column, int row, TCLinkContext *, size_t *length);
void tc_terminal_scroll(TCTerminal *, int delta);
/* Moves the viewport by shell-integration prompt marks (OSC 133); negative is older. */
void tc_terminal_scroll_prompt(TCTerminal *, int delta);
void tc_terminal_bottom(TCTerminal *);
/* Absolute offsets count rows from the oldest retained row, not bytes or cells.
   Reads do not change selection. Positions clamp at the active area; alternate
   screens have no history. */
bool tc_terminal_scrollbar(TCTerminal *, TCScrollbar *);
void tc_terminal_top(TCTerminal *);
void tc_terminal_scroll_to_row(TCTerminal *, uint64_t row);
/* UTF-8 literal search; ASCII matching is case-insensitive, as in libghostty.
   step performs one bounded feed/tick. move returns 1 selected, 0 pending/empty,
   or -1 on failure, and never starts a blocking history scan. */
bool tc_terminal_search_set(TCTerminal *, const uint8_t *, size_t);
bool tc_terminal_search_step(TCTerminal *, TCSearchState *);
int tc_terminal_search_move(TCTerminal *, bool older, TCSearchState *);
void tc_terminal_search_end(TCTerminal *);
bool tc_terminal_mouse_tracking(TCTerminal *);
bool tc_terminal_alternate_screen(TCTerminal *);
bool tc_terminal_alternate_scroll(TCTerminal *);
size_t tc_terminal_mouse(TCTerminal *, const TCMouseEvent *, char *, size_t);
/* Encodes CSI I/O only while DEC focus reporting mode 1004 is enabled. */
size_t tc_terminal_focus(TCTerminal *, bool focused, char *, size_t);
void tc_terminal_selection_mouse(TCTerminal *, const TCSelectionEvent *);
void tc_terminal_selection_all(TCTerminal *);
void tc_terminal_selection_clear(TCTerminal *);
/* Cancels the gesture and releases its references without clearing selected text. */
void tc_terminal_selection_cancel(TCTerminal *);
char *tc_terminal_selection_text(TCTerminal *, size_t *);
char *tc_terminal_viewport_text(TCTerminal *, size_t *);
char *tc_terminal_capture(TCTerminal *, size_t *);
/* Formats at most the trailing max_rows screen rows (scrollback + active area),
   unwrapped and trimmed. max_rows == 0 behaves like tc_terminal_capture. */
char *tc_terminal_capture_tail(TCTerminal *, uint32_t max_rows, size_t *);
uint64_t tc_terminal_generation(TCTerminal *);
/* Opaque activity token for lossless scrollback compression idle scheduling. */
bool tc_terminal_compression_activity(TCTerminal *, uint64_t *activity);
/* Runs one bounded incremental scrollback compression step (never MODE_FULL).
   Returns 0 = unsupported, 1 = pending, 2 = complete. */
int tc_terminal_compress_step(TCTerminal *);
/* Reports terminal page/compression memory usage without decompressing pages. */
bool tc_terminal_memory_usage(TCTerminal *, TCMemoryUsage *);
void tc_buffer_free(void *, size_t);
size_t tc_terminal_key(TCTerminal *, uint16_t mac_keycode, uint8_t modifiers,
                       const char *text, size_t text_len, char *output, size_t capacity);
size_t tc_terminal_key_event(TCTerminal *, const TCKeyEvent *, char *, size_t);
size_t tc_terminal_paste(TCTerminal *, const char *, size_t, char *, size_t);

/* Raw callers use forkpty. The UI host supplies its bootstrap executable below
   to avoid fork in its multithreaded process. Launch failure returns -1/errno
   and clears pid; child chdir/exec failures retain exit status 126/127. */
int tc_spawn(const char *shell, const char *cwd, const char *pane_id,
             uint16_t columns, uint16_t rows, int *pid);
int tc_resize_pty(int fd, uint16_t columns, uint16_t rows);
/* Updates rows/columns and the matching grid pixel extent; saturates pixel
   fields to winsize's uint16 range. Zero cell dimensions are rejected. */
int tc_resize_pty_cells(int fd, uint16_t columns, uint16_t rows,
                        uint32_t cell_width, uint32_t cell_height);
/* startup is the bundled startup.bash path; zsh uses its sibling zsh/.zshenv.
   Missing resources, explicit opt-out and Apple's /bin/bash retain native startup. */
int tc_spawn_integrated_with_launcher(const char *launcher, const char *shell, const char *cwd, const char *pane_id,
                        uint16_t columns, uint16_t rows, const char *startup, int *pid_out);
/* The asynchronous host snapshots environment strings before scheduling; this
   call borrows that immutable, NULL-terminated array only until it returns. */
int tc_spawn_integrated_with_environment(const char *launcher, const char *shell, const char *cwd, const char *pane_id,
                        uint16_t columns, uint16_t rows, const char *startup, char *const *environment, int *pid_out);
/* Literal argv, including argv[0]. No shell evaluation or implicit login flags.
   Bare executables search the captured PATH after entering cwd. */
int tc_spawn_command_with_environment(const char *launcher, const char *executable, char *const *arguments,
                        const char *cwd, const char *pane_id, uint16_t columns, uint16_t rows, const char *startup,
                        char *const *environment, int *pid_out);
int tc_child_status(int pid, int *status);
// Synchronous signal/descriptor teardown; kernel calls can block. The UI host
// must transfer exclusive fd/child ownership to its shutdown worker first.
void tc_close_pty(int fd, int pid);
/* Best-effort foreground metadata, falling back to a surviving member of that group.
   Supplied nonempty buffers are cleared and NUL-terminated; short buffers truncate.
   Returns the native directory query result. NULL/zero-size output buffers are allowed. */
int tc_process_info(int fd, int pid, char *name, size_t name_size, char *cwd, size_t cwd_size);
typedef struct { int process, foreground_group; bool interactive_shell; } TCProcessMetadata;
/* Resolves foreground process identity, kernel name and cwd without running
   argv/interactive-shell sysctls (leaves metadata->interactive_shell false). */
int tc_process_info_foreground(int fd, int pid, char *name, size_t name_size, char *cwd, size_t cwd_size, TCProcessMetadata *);
/* The same for a terminal whose PTY another process on this Mac holds (a pane hosted by
   fugue-server): the foreground group is read live from `pid`'s controlling terminal, else
   `foreground_group` (as the PTY's owner last reported it) is used. */
int tc_process_info_foreground_of(int pid, int foreground_group, char *name, size_t name_size, char *cwd, size_t cwd_size, TCProcessMetadata *);
/* The command a process was started as: argv[0]'s last path component, without a
   login shell's leading '-'. A program launched through a link (Claude Code's
   versions/<n> binary run as `claude`) keeps the link's name here. */
int tc_process_command(int pid, char *command, size_t command_size);
/* Combined argv[0] command lookup and interactive-shell classification in a single
   KERN_PROCARGS2 sysctl. Pass kernel_name if already known (or NULL to query). */
int tc_process_describe(int pid, const char *kernel_name, char *command, size_t command_size, bool *interactive_shell);
/* Returns true if `pid` or any process in foreground process group `pgrp` was started with `flag`
   in argv[1..argc-1]. When `value` is non-NULL, matches either `flag` followed by `value` or
   `flag=value`. Uses KERN_PROCARGS2 without spawning a subprocess. */
bool tc_process_group_has_arg(int pid, int pgrp, const char *flag, const char *value);
/* Callback invoked with each candidate PID in a process group.
   Return true to stop iterating further processes. */
typedef bool (*TCProcessPidFn)(int candidate_pid, void *context);
/* Visits `pgrp` (if > 0), `pid` (if > 0 and != pgrp), and surviving members of
   foreground process group `pgrp` (in ascending PID order, excluding `pgrp` and `pid`)
   until `callback` returns true. */
bool tc_process_group_foreach_pid(int pid, int pgrp, TCProcessPidFn callback, void *context);
/* Callback invoked with a process's exec path and raw argv[0..argc-1] from KERN_PROCARGS2.
   Strings are borrowed only for the duration of the synchronous callback.
   Return true to stop iterating further processes in the group. */
typedef bool (*TCProcessArgvFn)(const char *exec_path, int argc, const char *const *argv, void *context);
/* Visits `pgrp`, `pid`, and surviving members of foreground process group `pgrp`
   (each capped at 256 arguments) until `callback` returns true. */
bool tc_process_group_foreach_argv(int pid, int pgrp, TCProcessArgvFn callback, void *context);
/* Callback invoked with each open vnode path for a process or process group.
   The string is borrowed only for the duration of the synchronous callback.
   Return true to stop iterating further descriptors/processes. */
typedef bool (*TCProcessVnodeFn)(const char *path, void *context);
/* Visits open vnode file paths for `pid` (if > 0) and surviving members of process
   group `pgrp` (if > 0; excluding `pid`). When `highest_first` is true, each process's
   descriptors are scanned from highest FD number down so recently opened files match first.
   Returns true if `callback` returned true to stop early. */
bool tc_process_group_foreach_open_vnode(int pid, int pgrp, bool highest_first,
                                         TCProcessVnodeFn callback, void *context);
/* Reads the working directory and/or process start timestamp (Unix epoch seconds) for `pid`,
   falling back to surviving members of foreground process group `pgrp` if any requested field
   could not be read from `pid`. Either output pointer may be NULL. Returns true if at least
   one requested field was populated. */
bool tc_process_group_cwd_and_start_time(int pid, int pgrp, char *cwd, size_t cwd_size,
                                         double *start_time_out);
#endif
