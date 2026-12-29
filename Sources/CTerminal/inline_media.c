#include "inline_media.h"
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

/* ---- Byte buffers and base64 ----------------------------------------------------- */

static bool reserve(TCBytes *b, size_t extra) {
    if (extra > SIZE_MAX - b->length) return false;
    size_t needed = b->length + extra;
    if (needed <= b->capacity) return true;
    size_t next = b->capacity ? b->capacity : 256;
    while (next < needed) {
        if (next > SIZE_MAX / 2) { next = needed; break; }
        next *= 2;
    }
    uint8_t *grown = realloc(b->bytes, next);
    if (!grown) return false;
    b->bytes = grown;
    b->capacity = next;
    return true;
}

bool tc_bytes_append(TCBytes *b, const void *data, size_t length) {
    if (!length) return true;
    if (!reserve(b, length)) return false;
    memcpy(b->bytes + b->length, data, length);
    b->length += length;
    return true;
}

static bool append_text(TCBytes *b, const char *text) { return tc_bytes_append(b, text, strlen(text)); }

void tc_bytes_clear(TCBytes *b) {
    b->length = 0;
    if (b->capacity > 64 * 1024) {
        free(b->bytes);
        b->bytes = NULL;
        b->capacity = 0;
    }
}

void tc_bytes_free(TCBytes *b) {
    free(b->bytes);
    *b = (TCBytes){0};
}

static const char base64_alphabet[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

bool tc_base64_encode_append(const uint8_t *data, size_t length, TCBytes *out) {
    if (length > (SIZE_MAX / 4 - 1) * 3) return false;
    size_t encoded = (length + 2) / 3 * 4;
    if (!reserve(out, encoded)) return false;
    uint8_t *o = out->bytes + out->length;
    size_t i = 0;
    for (; i + 3 <= length; i += 3) {
        uint32_t v = (uint32_t)data[i] << 16 | (uint32_t)data[i + 1] << 8 | data[i + 2];
        *o++ = (uint8_t)base64_alphabet[v >> 18];
        *o++ = (uint8_t)base64_alphabet[(v >> 12) & 63];
        *o++ = (uint8_t)base64_alphabet[(v >> 6) & 63];
        *o++ = (uint8_t)base64_alphabet[v & 63];
    }
    if (i < length) {
        uint32_t v = (uint32_t)data[i] << 16 | (i + 1 < length ? (uint32_t)data[i + 1] << 8 : 0);
        *o++ = (uint8_t)base64_alphabet[v >> 18];
        *o++ = (uint8_t)base64_alphabet[(v >> 12) & 63];
        *o++ = i + 1 < length ? (uint8_t)base64_alphabet[(v >> 6) & 63] : '=';
        *o++ = '=';
    }
    out->length += encoded;
    return true;
}

static int base64_value(uint8_t c) {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+' || c == '-') return 62;
    if (c == '/' || c == '_') return 63;
    return -1;
}

bool tc_base64_decode_append(const uint8_t *text, size_t length, TCBytes *out) {
    if (!reserve(out, length / 4 * 3 + 3)) return false;
    uint8_t *o = out->bytes + out->length;
    uint32_t accumulator = 0;
    int bits = 0;
    for (size_t i = 0; i < length; i++) {
        if (text[i] == '=') break;
        int value = base64_value(text[i]);
        if (value < 0) continue;
        accumulator = (accumulator << 6) | (uint32_t)value;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            *o++ = (uint8_t)(accumulator >> bits);
        }
    }
    out->length = (size_t)(o - out->bytes);
    return true;
}

/* ---- iTerm2 arguments ------------------------------------------------------------- */

typedef enum { DIM_AUTO, DIM_CELLS, DIM_PIXELS, DIM_PERCENT } DimKind;
typedef struct { DimKind kind; double value; } Dim;
typedef struct {
    bool inline_image, preserve_aspect, move_cursor;
    Dim width, height;
} ItermArguments;

static Dim parse_dim(const char *text, size_t length) {
    Dim dim = { DIM_AUTO, 0 };
    char buffer[40];
    if (!length || length >= sizeof buffer) return dim;
    memcpy(buffer, text, length);
    buffer[length] = '\0';
    char *end = NULL;
    double value = strtod(buffer, &end);
    if (end == buffer || !(value > 0) || !isfinite(value)) return dim;
    if (*end == '\0') dim.kind = DIM_CELLS;
    else if (strcmp(end, "px") == 0) dim.kind = DIM_PIXELS;
    else if (strcmp(end, "%") == 0) dim.kind = DIM_PERCENT;
    else return dim;
    dim.value = value;
    return dim;
}

static bool key_is(const char *key, size_t length, const char *name) {
    return strlen(name) == length && memcmp(key, name, length) == 0;
}

static ItermArguments parse_arguments(const char *text, size_t length) {
    // iTerm2 defaults: downloaded rather than shown, aspect ratio kept, cursor moved past.
    ItermArguments args = { .inline_image = false, .preserve_aspect = true, .move_cursor = true };
    size_t start = 0;
    while (start < length) {
        size_t end = start;
        while (end < length && text[end] != ';') end++;
        const char *equals = memchr(text + start, '=', end - start);
        if (equals) {
            const char *key = text + start, *value = equals + 1;
            size_t key_length = (size_t)(equals - key), value_length = (size_t)(text + end - value);
            bool one = value_length == 1 && value[0] == '1', zero = value_length == 1 && value[0] == '0';
            if (key_is(key, key_length, "inline")) args.inline_image = one;
            else if (key_is(key, key_length, "width")) args.width = parse_dim(value, value_length);
            else if (key_is(key, key_length, "height")) args.height = parse_dim(value, value_length);
            else if (key_is(key, key_length, "preserveAspectRatio")) args.preserve_aspect = !zero;
            else if (key_is(key, key_length, "doNotMoveCursor")) args.move_cursor = !one;
        }
        start = end + 1;
    }
    return args;
}

/* A dimension in backing pixels, or 0 for automatic. */
static double resolve_dim(Dim dim, double cell, double area, double scale) {
    switch (dim.kind) {
    case DIM_CELLS: return dim.value * cell;
    case DIM_PIXELS: return dim.value * scale; /* iTerm2 pixels are points */
    case DIM_PERCENT: return area * dim.value / 100.0;
    default: return 0;
    }
}

/* ---- Decoding ---------------------------------------------------------------------- */

void tc_unpremultiply_rgba(uint8_t *pixels, size_t count) {
    for (size_t i = 0; i < count; i++, pixels += 4) {
        unsigned a = pixels[3];
        if (a == 0 || a == 255) continue;
        for (int c = 0; c < 3; c++) {
            unsigned value = ((unsigned)pixels[c] * 255u + a / 2u) / a;
            pixels[c] = (uint8_t)(value > 255u ? 255u : value);
        }
    }
}

typedef struct { CFStringRef dictionary, unclamped, clamped, loop; } AnimationKeys;

/* Formats iTerm2 users send. TIFF, PDF and the rest of ImageIO stay out of reach of
   untrusted terminal output. */
static bool supported_type(CFStringRef type, AnimationKeys *animation) {
    char name[64];
    if (!type || !CFStringGetCString(type, name, sizeof name, kCFStringEncodingUTF8)) return false;
    *animation = (AnimationKeys){0};
    if (strcmp(name, "com.compuserve.gif") == 0) {
        *animation = (AnimationKeys){ kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime,
                                      kCGImagePropertyGIFDelayTime, kCGImagePropertyGIFLoopCount };
        return true;
    }
    if (strcmp(name, "public.png") == 0) {
        *animation = (AnimationKeys){ kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime,
                                      kCGImagePropertyAPNGDelayTime, kCGImagePropertyAPNGLoopCount };
        return true;
    }
    if (strcmp(name, "org.webmproject.webp") == 0) {
        *animation = (AnimationKeys){ kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime,
                                      kCGImagePropertyWebPDelayTime, kCGImagePropertyWebPLoopCount };
        return true;
    }
    return strcmp(name, "public.jpeg") == 0 || strcmp(name, "public.heic") == 0 ||
        strcmp(name, "public.heif") == 0 || strcmp(name, "com.microsoft.bmp") == 0;
}

static double dict_number(CFDictionaryRef dict, CFStringRef key, double fallback) {
    if (!dict || !key) return fallback;
    CFTypeRef value = CFDictionaryGetValue(dict, key);
    double number = 0;
    if (value && CFGetTypeID(value) == CFNumberGetTypeID() &&
        CFNumberGetValue((CFNumberRef)value, kCFNumberDoubleType, &number)) return number;
    return fallback;
}

static CFDictionaryRef dict_child(CFDictionaryRef dict, CFStringRef key) {
    if (!dict || !key) return NULL;
    CFTypeRef value = CFDictionaryGetValue(dict, key);
    return value && CFGetTypeID(value) == CFDictionaryGetTypeID() ? (CFDictionaryRef)value : NULL;
}

/* Milliseconds a frame stays up. Browsers show frames shorter than 11 ms for 100 ms, and
   GIFs are made for browsers. */
static uint32_t frame_gap_ms(CGImageSourceRef source, size_t index, const AnimationKeys *keys) {
    CFDictionaryRef properties = CGImageSourceCopyPropertiesAtIndex(source, index, NULL);
    CFDictionaryRef format = dict_child(properties, keys->dictionary);
    double delay = dict_number(format, keys->unclamped, 0);
    if (!(delay > 0)) delay = dict_number(format, keys->clamped, 0);
    if (properties) CFRelease(properties);
    if (!(delay >= 0.011)) delay = 0.1;
    if (delay > 60) delay = 60;
    return (uint32_t)lround(delay * 1000);
}

static CGImageRef frame_image(CGImageSourceRef source, size_t index, bool still, double max_side) {
    if (!still) return CGImageSourceCreateImageAtIndex(source, index, NULL);
    // Applies EXIF orientation and downsamples while decoding.
    int max_pixels = (int)fmin(fmax(ceil(max_side), 1), 16384);
    CFNumberRef size = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &max_pixels);
    if (!size) return NULL;
    const void *keys[] = { kCGImageSourceCreateThumbnailFromImageAlways, kCGImageSourceCreateThumbnailWithTransform,
                           kCGImageSourceThumbnailMaxPixelSize, kCGImageSourceShouldCacheImmediately };
    const void *values[] = { kCFBooleanTrue, kCFBooleanTrue, size, kCFBooleanTrue };
    CFDictionaryRef options = CFDictionaryCreate(kCFAllocatorDefault, keys, values, 4,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFRelease(size);
    if (!options) return NULL;
    CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, index, options);
    CFRelease(options);
    return image;
}

/* Draws `image` at the canvas's top-left, `width` x `height` pixels, and returns straight-
   alpha RGBA (what Kitty f=32 carries). */
static uint8_t *render_canvas(CGImageRef image, uint32_t canvas_width, uint32_t canvas_height,
                              double width, double height, CGColorSpaceRef space) {
    size_t count = (size_t)canvas_width * canvas_height;
    uint8_t *pixels = calloc(count, 4);
    if (!pixels) return NULL;
    CGContextRef context = CGBitmapContextCreate(pixels, canvas_width, canvas_height, 8, (size_t)canvas_width * 4,
        space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (!context) {
        free(pixels);
        return NULL;
    }
    CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
    CGContextDrawImage(context, CGRectMake(0, canvas_height - height, width, height), image);
    CGContextRelease(context);
    tc_unpremultiply_rgba(pixels, count);
    return pixels;
}

/* ---- Kitty commands ---------------------------------------------------------------- */

static bool shm_write(const uint8_t *data, size_t length, char name[32]) {
    static _Atomic uint32_t counter;
    for (int attempt = 0; attempt < 4; attempt++) {
        // macOS caps shared memory names at 31 bytes.
        snprintf(name, 32, "/fugue-img-%d-%u", (int)getpid(), atomic_fetch_add(&counter, 1));
        int fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
        if (fd < 0) {
            if (errno == EEXIST) continue;
            return false;
        }
        bool ok = ftruncate(fd, (off_t)length) == 0;
        void *map = ok ? mmap(NULL, length, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0) : MAP_FAILED;
        if (map != MAP_FAILED) {
            memcpy(map, data, length);
            munmap(map, length);
        } else {
            ok = false;
        }
        close(fd);
        if (!ok) shm_unlink(name);
        return ok;
    }
    return false;
}

/* One frame of pixels: through shared memory when allowed and available, otherwise inline
   as base64 split over several commands. */
static bool emit_pixels(TCBytes *commands, TCBytes *shm_names, const char *keys,
                        const uint8_t *pixels, size_t length, bool shared_memory) {
    char name[32];
    if (shared_memory && shm_write(pixels, length, name)) {
        bool ok = append_text(commands, "\033_G") && append_text(commands, keys) && append_text(commands, ",t=s;") &&
            tc_base64_encode_append((const uint8_t *)name, strlen(name), commands) && append_text(commands, "\033\\") &&
            tc_bytes_append(shm_names, name, strlen(name) + 1);
        if (!ok) shm_unlink(name);
        return ok;
    }
    const size_t chunk = 3 * 64 * 1024;
    size_t offset = 0;
    bool first = true;
    do {
        size_t n = length - offset < chunk ? length - offset : chunk;
        bool more = offset + n < length;
        if (!append_text(commands, "\033_G")) return false;
        if (first && (!append_text(commands, keys) || !append_text(commands, ","))) return false;
        if (!append_text(commands, more ? "m=1,q=2;" : "m=0,q=2;") ||
            !tc_base64_encode_append(pixels + offset, n, commands) || !append_text(commands, "\033\\")) return false;
        offset += n;
        first = false;
    } while (offset < length);
    return true;
}

void tc_shm_unlink_all(const TCBytes *names) {
    size_t offset = 0;
    while (offset < names->length) {
        const char *name = (const char *)names->bytes + offset;
        shm_unlink(name);
        offset += strlen(name) + 1;
    }
}

bool tc_iterm_image_commands(const char *arguments, size_t arguments_length,
                             const uint8_t *file, size_t file_length,
                             const TCInlineImageTarget *target, TCBytes *commands, TCBytes *shm_names) {
    if (!target || !commands || !shm_names || !file || !file_length || file_length > (size_t)LONG_MAX) return false;
    ItermArguments args = parse_arguments(arguments ? arguments : "", arguments ? arguments_length : 0);
    if (!args.inline_image || !target->cell_width || !target->cell_height || !target->columns || !target->rows)
        return false;

    CFDataRef data = CFDataCreateWithBytesNoCopy(kCFAllocatorDefault, file, (CFIndex)file_length, kCFAllocatorNull);
    CGImageSourceRef source = data ? CGImageSourceCreateWithData(data, NULL) : NULL;
    if (data) CFRelease(data);
    if (!source) return false;
    AnimationKeys animation;
    size_t count = CGImageSourceGetCount(source);
    if (!supported_type(CGImageSourceGetType(source), &animation) || count == 0) {
        CFRelease(source);
        return false;
    }
    bool animated = animation.dictionary != NULL && count > 1;
    size_t frames = animated ? (count < TC_ITERM_MAX_FRAMES ? count : TC_ITERM_MAX_FRAMES) : 1;

    CFDictionaryRef first = CGImageSourceCopyPropertiesAtIndex(source, 0, NULL);
    double pixel_width = dict_number(first, kCGImagePropertyPixelWidth, 0);
    double pixel_height = dict_number(first, kCGImagePropertyPixelHeight, 0);
    double dpi_width = dict_number(first, kCGImagePropertyDPIWidth, 72);
    double dpi_height = dict_number(first, kCGImagePropertyDPIHeight, 72);
    int orientation = (int)dict_number(first, kCGImagePropertyOrientation, 1);
    if (first) CFRelease(first);
    if (!(pixel_width >= 1 && pixel_height >= 1) || pixel_width * pixel_height > TC_ITERM_MAX_SOURCE_PIXELS) {
        CFRelease(source);
        return false;
    }
    if (animated && pixel_width * pixel_height * frames > TC_ITERM_MAX_SOURCE_PIXELS_TOTAL) {
        animated = false; // decoding every frame would stall the terminal: show the first
        frames = 1;
    }
    if (!animated && orientation >= 5 && orientation <= 8) { // rotated a quarter turn
        double swap = pixel_width; pixel_width = pixel_height; pixel_height = swap;
        swap = dpi_width; dpi_width = dpi_height; dpi_height = swap;
    }
    if (!(dpi_width > 0)) dpi_width = 72;
    if (!(dpi_height > 0)) dpi_height = 72;

    // Sizes in backing pixels. Like iTerm2, an image is as many points as it has pixels at
    // 72 dpi, so a 144 dpi Retina screenshot shows at its real size.
    double scale = target->pixels_per_point > 0 ? target->pixels_per_point : 2;
    double natural_width = pixel_width * 72.0 / dpi_width * scale;
    double natural_height = pixel_height * 72.0 / dpi_height * scale;
    double cell_width = target->cell_width, cell_height = target->cell_height;
    double area_width = target->columns * cell_width, area_height = target->rows * cell_height;
    double wanted_width = resolve_dim(args.width, cell_width, area_width, scale);
    double wanted_height = resolve_dim(args.height, cell_height, area_height, scale);
    double width, height;
    if (!wanted_width && !wanted_height) {
        // Automatic size: natural size, shrunk to fit the visible terminal.
        double fit = fmin(1.0, fmin(area_width / natural_width, area_height / natural_height));
        width = natural_width * fit;
        height = natural_height * fit;
    } else if (wanted_width && !wanted_height) {
        width = wanted_width;
        height = args.preserve_aspect ? wanted_width * natural_height / natural_width : natural_height;
    } else if (!wanted_width && wanted_height) {
        height = wanted_height;
        width = args.preserve_aspect ? wanted_height * natural_width / natural_height : natural_width;
    } else if (args.preserve_aspect) {
        double fit = fmin(wanted_width / natural_width, wanted_height / natural_height);
        width = natural_width * fit;
        height = natural_height * fit;
    } else {
        width = wanted_width;
        height = wanted_height;
    }
    if (width > area_width) {
        if (args.preserve_aspect) height *= area_width / width;
        width = area_width;
    }
    width = fmax(1, width);
    height = fmax(1, height);
    uint32_t columns = (uint32_t)fmax(1, ceil(width / cell_width - 1e-6));
    uint32_t rows = (uint32_t)fmax(1, ceil(height / cell_height - 1e-6));
    if (columns > target->columns) columns = target->columns;
    if (rows > 10000) rows = 10000;

    // The canvas covers whole cells so Kitty never stretches the image. Shrink it uniformly
    // to stay under the library's 10000-pixel side and the pixel budget over all frames;
    // Kitty scales it back up to the same cells.
    double canvas_width = columns * cell_width, canvas_height = rows * cell_height;
    double shrink = fmin(1.0, fmin(10000.0 / canvas_width, 10000.0 / canvas_height));
    double budget = (double)TC_ITERM_MAX_PIXELS_TOTAL;
    if (canvas_width * canvas_height * frames * shrink * shrink > budget)
        shrink = sqrt(budget / (canvas_width * canvas_height * frames));
    if (shrink < 0.1 && frames > 1) { // too many large frames: show the first one only
        frames = 1;
        animated = false;
        shrink = fmin(1.0, fmin(10000.0 / canvas_width, 10000.0 / canvas_height));
        if (canvas_width * canvas_height * shrink * shrink > budget) shrink = sqrt(budget / (canvas_width * canvas_height));
    }
    uint32_t out_width = (uint32_t)fmax(1, lround(canvas_width * shrink));
    uint32_t out_height = (uint32_t)fmax(1, lround(canvas_height * shrink));
    double draw_width = fmin(width * shrink, out_width), draw_height = fmin(height * shrink, out_height);

    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    TCBytes built = {0}, names = {0};
    bool ok = space != NULL;
    size_t emitted = 0;
    char keys[192];
    for (size_t i = 0; ok && i < frames; i++) {
        CGImageRef image = frame_image(source, i, !animated, fmax(draw_width, draw_height));
        if (!image) break; // keep the frames that decoded
        uint8_t *pixels = render_canvas(image, out_width, out_height, draw_width, draw_height, space);
        CGImageRelease(image);
        if (!pixels) { ok = false; break; }
        if (i == 0) {
            snprintf(keys, sizeof keys, "a=T,f=32,s=%u,v=%u,c=%u,r=%u,i=%u,C=%d,q=2",
                     out_width, out_height, columns, rows, target->image_id, args.move_cursor ? 0 : 1);
        } else {
            snprintf(keys, sizeof keys, "a=f,f=32,s=%u,v=%u,i=%u,z=%u,q=2",
                     out_width, out_height, target->image_id, frame_gap_ms(source, i, &animation));
        }
        ok = emit_pixels(&built, &names, keys, pixels, (size_t)out_width * out_height * 4, target->shared_memory);
        free(pixels);
        if (ok) emitted++;
    }
    ok = ok && emitted > 0;
    if (ok && animated && emitted > 1) {
        CFDictionaryRef container = CGImageSourceCopyProperties(source, NULL);
        double loops = dict_number(dict_child(container, animation.dictionary), animation.loop, 0);
        if (container) CFRelease(container);
        unsigned plays = loops >= 1 && loops < 65535 ? (unsigned)loops + 1 : 1; // v=1 loops forever
        // The first frame starts without a gap in Kitty; give it its own.
        snprintf(keys, sizeof keys, "\033_Ga=a,i=%u,r=1,z=%u,q=2\033\\\033_Ga=a,i=%u,s=3,v=%u,q=2\033\\",
                 target->image_id, frame_gap_ms(source, 0, &animation), target->image_id, plays);
        ok = append_text(&built, keys);
    }
    if (space) CGColorSpaceRelease(space);
    CFRelease(source);
    if (ok) ok = tc_bytes_append(commands, built.bytes, built.length) &&
        tc_bytes_append(shm_names, names.bytes, names.length);
    if (!ok) tc_shm_unlink_all(&names);
    tc_bytes_free(&built);
    tc_bytes_free(&names);
    return ok;
}
