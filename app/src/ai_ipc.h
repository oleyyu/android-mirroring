#ifndef SC_AI_IPC_H
#define SC_AI_IPC_H

#include "common.h"

#include <stdbool.h>
#include <stdint.h>

#include <libavutil/frame.h>

#include "ai_ipc_endpoint.h"
#include "coords.h"
#include "trait/frame_sink.h"
#include "util/thread.h"

struct sc_controller;

#define SC_AI_MAX_PENDING 32

struct sc_ai_pending_req {
    bool active;
    uint32_t id;
    bool done;
    bool ok;
    char *json;
};

struct sc_ai_ipc {
    struct sc_frame_sink frame_sink;

    const char *endpoint;
    struct sc_controller *controller;
    const char *device_name;
    const char *serial;
    bool has_video;
    bool has_control;

    sc_mutex frame_mutex;
    AVFrame *latest_frame;
    struct sc_size video_size;

    sc_mutex pending_mutex;
    sc_cond pending_cond;
    struct sc_ai_pending_req pending[SC_AI_MAX_PENDING];
    uint32_t next_req_id;
    bool stopped;

    bool is_unix;
    char *unix_path;
    int listen_fd;
    int wake_pipe[2];
    sc_thread thread;
};

struct sc_ai_ipc_params {
    const char *endpoint;
    struct sc_controller *controller;
    const char *device_name;
    const char *serial;
    bool has_video;
    bool has_control;
};

bool
sc_ai_ipc_init(struct sc_ai_ipc *ai, const struct sc_ai_ipc_params *params);

bool
sc_ai_ipc_start(struct sc_ai_ipc *ai);

void
sc_ai_ipc_stop(struct sc_ai_ipc *ai);

void
sc_ai_ipc_join(struct sc_ai_ipc *ai);

void
sc_ai_ipc_destroy(struct sc_ai_ipc *ai);

void
sc_ai_ipc_on_device_response(struct sc_ai_ipc *ai, uint32_t request_id,
                             bool ok, char *json);

#endif
