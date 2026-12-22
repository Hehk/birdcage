#include "birdcage.h"
#include "generated/bc_client.h"

static _Thread_local jmp_buf trap_target;

WASM_RT_NO_RETURN void bc_wasm_trap(wasm_rt_trap_t trap) {
    longjmp(trap_target, trap);
}

static uint8_t *span(w2c_bc__client *instance, uint32_t offset, uint32_t len) {
    wasm_rt_memory_t *memory = w2c_bc__client_memory(instance);
    if ((uint64_t)offset + len > memory->size) wasm_rt_trap(WASM_RT_TRAP_OOB);
    return memory->data + offset;
}

static uint32_t copy_input(w2c_bc__client *instance, BCBytes input) {
    // Zig's empty allocation is a sentinel, not a location in linear memory.
    if (!input.len) return 1;
    wasm_rt_memory_t *memory = w2c_bc__client_memory(instance);
    if (!input.data || input.len > memory->max_pages * memory->page_size)
        wasm_rt_trap(WASM_RT_TRAP_OOB);
    uint32_t offset = w2c_bc__client_alloc(instance, (uint32_t)input.len);
    memcpy(span(instance, offset, (uint32_t)input.len), input.data, input.len);
    return offset;
}

static BCBytes copy_result(w2c_bc__client *instance, uint64_t result) {
    // Zig packs the byte count above the wasm32 address.
    uint32_t len = result >> 32;
    if (!len) return (BCBytes){0};
    const uint8_t *source = span(instance, (uint32_t)result, len);
    uint8_t *copy = malloc(len);
    if (!copy) return (BCBytes){0};
    memcpy(copy, source, len);
    return (BCBytes){copy, len};
}

typedef enum { EVENTS_PATH, MESSAGE_BODY, PAGE } Operation;

static BCBytes invoke(w2c_bc__client *instance, Operation operation, int64_t after,
                      BCBytes first, BCBytes session, BCBytes id) {
    if (setjmp(trap_target) != 0) return (BCBytes){0};
    wasm2c_bc__client_instantiate(instance);
    uint64_t result = 0;
    switch (operation) {
        case EVENTS_PATH:
            result = w2c_bc__client_events_path(instance, after);
            break;
        case MESSAGE_BODY: {
            uint32_t message_offset = copy_input(instance, first);
            uint32_t session_offset = copy_input(instance, session);
            uint32_t id_offset = copy_input(instance, id);
            result = w2c_bc__client_message_body(instance, message_offset, (uint32_t)first.len,
                                                session_offset, (uint32_t)session.len,
                                                id_offset, (uint32_t)id.len);
            break;
        }
        case PAGE: {
            uint32_t offset = copy_input(instance, first);
            result = w2c_bc__client_page(instance, after, offset, (uint32_t)first.len);
            break;
        }
    }
    return copy_result(instance, result);
}

static BCBytes run(Operation operation, int64_t after, BCBytes first, BCBytes session, BCBytes id) {
    // Keep the instance outside the setjmp frame so partial initialization is safe to free.
    w2c_bc__client instance = {0};
    wasm_rt_init();
    BCBytes result = invoke(&instance, operation, after, first, session, id);
    wasm2c_bc__client_free(&instance);
    wasm_rt_free();
    return result;
}

BCBytes bc_events_path(int64_t after) {
    return run(EVENTS_PATH, after, (BCBytes){0}, (BCBytes){0}, (BCBytes){0});
}

BCBytes bc_message_body(BCBytes message, BCBytes session, BCBytes client_message_id) {
    return run(MESSAGE_BODY, 0, message, session, client_message_id);
}

BCBytes bc_page(int64_t after, BCBytes json) {
    return run(PAGE, after, json, (BCBytes){0}, (BCBytes){0});
}

void bc_free(BCBytes bytes) {
    free((void *)bytes.data);
}
