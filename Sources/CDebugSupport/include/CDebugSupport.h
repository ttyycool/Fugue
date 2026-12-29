#ifndef FUGUE_DEBUG_SUPPORT_H
#define FUGUE_DEBUG_SUPPORT_H
#include <stddef.h>
#include <stdint.h>
/* Debug caller supplies a thread port from this process. Reads only self-task
   stack memory, never suspends/signals a thread, and returns at most 64 PCs. */
size_t fugue_debug_thread_frames(uint32_t thread, uint64_t *frames, size_t capacity);
int fugue_debug_symbol(uint64_t address, char *image, size_t image_capacity,
                      char *symbol, size_t symbol_capacity);
#endif
