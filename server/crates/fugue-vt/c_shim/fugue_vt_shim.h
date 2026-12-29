#ifndef FUGUE_VT_SHIM_H
#define FUGUE_VT_SHIM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct FugueVtTerminal FugueVtTerminal;

/*
 * Event kinds emitted synchronously during fugue_vt_write:
 *   1 = PTY reply bytes (DSR/DA/size query)
 *   2 = title changed (UTF-8)
 *   3 = pwd changed (UTF-8 URL/path)
 *   4 = semantic prompt start (OSC 133;A)
 *   6 = clipboard write (OSC 52)
 *   7 = bell (BEL)
 *   8 = progress report (2 bytes: state, progress)
 *   9 = the shell started a command (OSC 133;C)
 *   10 = that command is over (OSC 133;D)
 */
typedef void (*FugueVtEventFn)(void *ctx, int kind, const uint8_t *data, size_t len);
typedef void (*FugueVtStatusFn)(
    void *ctx,
    int state,
    int kind,
    int progress,
    const char *id,
    size_t id_len,
    const char *app,
    size_t app_len,
    const char *message,
    size_t message_len,
    const char *title,
    size_t title_len);
typedef void (*FugueVtNotificationFn)(
    void *ctx,
    const uint8_t *title,
    size_t title_len,
    const uint8_t *body,
    size_t body_len);

FugueVtTerminal *fugue_vt_new(uint16_t cols, uint16_t rows, size_t scrollback_max_bytes);
void fugue_vt_free(FugueVtTerminal *t);
void fugue_vt_set_callbacks(
    FugueVtTerminal *t,
    void *ctx,
    FugueVtEventFn event_fn,
    FugueVtStatusFn status_fn,
    FugueVtNotificationFn notification_fn);
void fugue_vt_write(FugueVtTerminal *t, const uint8_t *data, size_t len);
bool fugue_vt_resize(FugueVtTerminal *t, uint16_t cols, uint16_t rows, uint32_t cell_w, uint32_t cell_h);
void fugue_vt_reset(FugueVtTerminal *t);
bool fugue_vt_dimensions(FugueVtTerminal *t, uint16_t *cols_out, uint16_t *rows_out);
bool fugue_vt_is_alt_screen(FugueVtTerminal *t);
bool fugue_vt_has_graphics(FugueVtTerminal *t);
/* True when the terminal currently has DEC mode 2004 (bracketed paste) enabled. */
bool fugue_vt_bracketed_paste(FugueVtTerminal *t);
/* Encodes text using Ghostty's paste encoder for the terminal's current bracketed-paste mode.
 * Returns 0 on success, 1 when `capacity` is too small (with required size in `*out_len`), or -1 on error. */
int fugue_vt_encode_paste(
    FugueVtTerminal *t,
    const uint8_t *data,
    size_t len,
    uint8_t *out,
    size_t capacity,
    size_t *out_len);

/* Encodes a full GHOSTSNP binary snapshot. Caller frees with fugue_vt_free_buf. */
int fugue_vt_snapshot_encode(FugueVtTerminal *t, uint8_t **out_ptr, size_t *out_len);
/* Decodes a GHOSTSNP binary snapshot into a new FugueVtTerminal. */
FugueVtTerminal *fugue_vt_snapshot_decode(const uint8_t *data, size_t len);

/* Formats terminal content as plain text (0) or VT sequences (1). Caller frees with fugue_vt_free_buf. */
int fugue_vt_format(FugueVtTerminal *t, int format_kind, bool trim, bool unwrap, uint8_t **out_ptr, size_t *out_len);
/* Formats only the active screen viewport as plain text. Caller frees with fugue_vt_free_buf. */
int fugue_vt_viewport_plain(FugueVtTerminal *t, bool trim, uint8_t **out_ptr, size_t *out_len);

/* The screen rows (scrollback included, 0 = oldest) that start a shell prompt (OSC 133;A).
 * Writes at most `cap` into `out`; `*out_len` is how many there are, `*total_out` the screen's rows. */
int fugue_vt_prompt_rows(FugueVtTerminal *t, uint32_t *out, size_t cap, size_t *out_len, size_t *total_out);

/* The 256-entry palette as it is now (OSC 4 overrides included) and its defaults, as r,g,b bytes. */
int fugue_vt_palettes(FugueVtTerminal *t, uint8_t current_out[768], uint8_t defaults_out[768]);

void fugue_vt_free_buf(uint8_t *ptr, size_t len);

#ifdef __cplusplus
}
#endif

#endif
