#include "CDebugSupport.h"
#if defined(FUGUE_DEBUG_SUPPORT)
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <string.h>
#if defined(__arm64__)
#include <mach/arm/thread_status.h>
#include <ptrauth.h>
#elif defined(__x86_64__)
#include <mach/i386/thread_status.h>
#endif

static uintptr_t strip(uintptr_t value) {
#if __has_feature(ptrauth_calls)
    return (uintptr_t)ptrauth_strip((void *)value, ptrauth_key_function_pointer);
#elif defined(__arm64__)
    /* System framework frame links can carry PAC in a baseline arm64 build. */
    return value & UINT64_C(0x0000ffffffffffff);
#else
    return value;
#endif
}

size_t fugue_debug_thread_frames(uint32_t thread, uint64_t *frames, size_t capacity) {
    if (!thread || !frames || !capacity) return 0;
    if (capacity > 64) capacity = 64;
    uintptr_t pc = 0, fp = 0;
#if defined(__arm64__)
    arm_thread_state64_t state;
    mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state, &count) != KERN_SUCCESS) return 0;
    pc = arm_thread_state64_get_pc(state); fp = arm_thread_state64_get_fp(state);
#elif defined(__x86_64__)
    x86_thread_state64_t state;
    mach_msg_type_number_t count = x86_THREAD_STATE64_COUNT;
    if (thread_get_state(thread, x86_THREAD_STATE64, (thread_state_t)&state, &count) != KERN_SUCCESS) return 0;
    pc = state.__rip; fp = state.__rbp;
#else
    return 0;
#endif
    size_t length = 0;
    if (pc) frames[length++] = strip(pc);
    /* Copy a bounded slice once to reduce races while an active (rather than
       sleeping) main thread changes its frame chain. No raw bytes are exposed. */
    uintptr_t base = fp;
    unsigned char snapshot[8192]; mach_vm_size_t copied = 0;
    for (size_t size=sizeof(snapshot); base && size>=256; size/=2) {
        if (mach_vm_read_overwrite(mach_task_self(), base, size, (mach_vm_address_t)snapshot, &copied)==KERN_SUCCESS) break;
        copied=0;
    }
    while (fp && length < capacity && !(fp & (sizeof(uintptr_t)-1))) {
        uintptr_t pair[2]; mach_vm_size_t bytes = 0;
        if (fp>=base && fp-base<=copied && copied-(fp-base)>=sizeof(pair)) {
            memcpy(pair,snapshot+(fp-base),sizeof(pair));
        } else if (mach_vm_read_overwrite(mach_task_self(), fp, sizeof(pair), (mach_vm_address_t)pair, &bytes) != KERN_SUCCESS || bytes != sizeof(pair)) break;
        uintptr_t next = strip(pair[0]), caller = strip(pair[1]);
        if (!caller) break;
        frames[length++] = caller;
        /* A running thread may change its chain. Reject nonascending/implausible
           frame links instead of dereferencing unchecked process pointers. */
        if (next <= fp || next-fp > 1024*1024) break;
        fp = next;
    }
    return length;
}

int fugue_debug_symbol(uint64_t address, char *image, size_t image_capacity,
                      char *symbol, size_t symbol_capacity) {
    Dl_info info;
    if (image && image_capacity) image[0] = 0;
    if (symbol && symbol_capacity) symbol[0] = 0;
    if (!dladdr((void *)(uintptr_t)address, &info)) return 0;
    if (image && image_capacity && info.dli_fname) {
        const char *name = strrchr(info.dli_fname, '/');
        strlcpy(image, name ? name+1 : info.dli_fname, image_capacity);
    }
    if (symbol && symbol_capacity && info.dli_sname) strlcpy(symbol, info.dli_sname, symbol_capacity);
    return 1;
}
#endif
