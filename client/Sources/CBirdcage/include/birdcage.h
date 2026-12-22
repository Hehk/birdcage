#pragma once
#include <stddef.h>
#include <stdint.h>

// Inputs are borrowed until return. Release each result with bc_free.
typedef struct { const uint8_t *data; size_t len; } BCBytes;
BCBytes bc_events_path(int64_t after);
BCBytes bc_message_body(BCBytes message, BCBytes session, BCBytes client_message_id);
BCBytes bc_page(int64_t after, BCBytes json);
void bc_free(BCBytes bytes);
