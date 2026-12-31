#ifndef FUGUE_INLINE_MEDIA_H
#define FUGUE_INLINE_MEDIA_H
/* Private to CTerminal: iTerm2 inline images (OSC 1337 File=) translated into Kitty graphics
   commands, which libghostty-vt then stores, places and animates like any other image. */
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    uint8_t *bytes;
    size_t length, capacity;
} TCBytes;
bool tc_bytes_append(TCBytes *, const void *, size_t);
void tc_bytes_clear(TCBytes *);  /* keeps small buffers for reuse, releases large ones */
void tc_bytes_free(TCBytes *);

/* Converts premultiplied RGBA8 to straight alpha in place. */
void tc_unpremultiply_rgba(uint8_t *pixels, size_t count);

/* Standard base64. Padding is optional and bytes outside the alphabet are skipped. */
bool tc_base64_decode_append(const uint8_t *text, size_t length, TCBytes *out);
bool tc_base64_encode_append(const uint8_t *data, size_t length, TCBytes *out);

typedef struct {
    uint32_t cell_width, cell_height; /* backing pixels, as given to the terminal */
    double pixels_per_point;          /* backing scale, for "Npx" sizes and image DPI */
    uint16_t columns, rows;
    uint32_t image_id;
    bool shared_memory;               /* send pixels through POSIX shared memory when possible */
} TCInlineImageTarget;

/* Builds Kitty graphics commands that show an iTerm2 inline image at the cursor and move the
   cursor past it like iTerm2 does. `arguments` is the key=value list after "File=" or
   "MultipartFile=" (without the ':' payload separator); `file` is the decoded file. Shared
   memory objects it creates are listed, NUL-terminated, in `shm_names`; the terminal unlinks
   them after reading, and the caller unlinks any left over. Returns false and appends
   nothing when the image is not shown: inline=0, a format other than PNG, JPEG, GIF, WebP,
   HEIC or BMP, a decode failure, or an image over the size limits. */
bool tc_iterm_image_commands(const char *arguments, size_t arguments_length,
                             const uint8_t *file, size_t file_length,
                             const TCInlineImageTarget *target, TCBytes *commands, TCBytes *shm_names);

/* Unlinks every NUL-terminated shared memory name in `names`. */
void tc_shm_unlink_all(const TCBytes *names);

/* Limits for untrusted terminal output. Decoding runs on the terminal's write path. */
#define TC_ITERM_MAX_PAYLOAD (64u * 1024u * 1024u)        /* base64 text of one file */
#define TC_ITERM_MAX_FRAMES 300u
#define TC_ITERM_MAX_PIXELS_TOTAL (64u * 1024u * 1024u)   /* canvas pixels summed over frames */
#define TC_ITERM_MAX_SOURCE_PIXELS (100u * 1000u * 1000u) /* per decoded frame */
#define TC_ITERM_MAX_SOURCE_PIXELS_TOTAL (400.0 * 1000.0 * 1000.0) /* decoded over all frames */
#endif
