#ifndef SC_AI_IPC_ENDPOINT_H
#define SC_AI_IPC_ENDPOINT_H

#include "common.h"

#include <stdbool.h>
#include <stdint.h>

bool
sc_ai_ipc_parse_endpoint(const char *endpoint, bool *is_unix, char **host_or_path,
                           uint16_t *port);

#endif
