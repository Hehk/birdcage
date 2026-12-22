#include "generated/wasm-rt.h"

// WABT checks growth failures but not the initial allocations for memory and tables.
static void *checked_calloc(size_t count, size_t size) {
    void *ptr = calloc(count, size);
    if (!ptr && count && size) wasm_rt_trap(WASM_RT_TRAP_EXHAUSTION);
    return ptr;
}

#define calloc checked_calloc
#include "generated/wasm-rt-impl.inc"
#include "generated/wasm-rt-mem-impl.inc"
#undef calloc
