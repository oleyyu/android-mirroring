#include "ai_ipc.h"

#include <arpa/inet.h>
#include <assert.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <unistd.h>

#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>
#include <libswscale/swscale.h>

#include "android/input.h"
#include "android/keycodes.h"
#include "control_msg.h"
#include "controller.h"
#include "util/log.h"
#include "util/strbuf.h"
#include "util/tick.h"

#define SC_AI_MAX_CLIENTS 16
#define SC_AI_MAX_LINE_LEN (512 * 1024)
#define SC_AI_DEFAULT_TIMEOUT_MS 10000

#define DOWNCAST_SINK(SINK) container_of(SINK, struct sc_ai_ipc, frame_sink)

/* ---- Minimal safe JSON parser for flat NDJSON requests ---- */

enum json_val_type {
    J_NULL,
    J_BOOL,
    J_NUMBER,
    J_STRING,
    J_RAW,
};

struct json_kv {
    char *key;
    enum json_val_type type;
    bool bval;
    int64_t ival;
    double dval;
    char *sval;
    char *raw;
};

struct json_obj {
    struct json_kv *items;
    size_t count;
    size_t cap;
};

static void
json_obj_destroy(struct json_obj *obj) {
    for (size_t i = 0; i < obj->count; ++i) {
        free(obj->items[i].key);
        free(obj->items[i].sval);
        free(obj->items[i].raw);
    }
    free(obj->items);
    obj->items = NULL;
    obj->count = 0;
    obj->cap = 0;
}

static const char *
skip_ws(const char *p) {
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') {
        ++p;
    }
    return p;
}

static int
hex_val(char c) {
    if (c >= '0' && c <= '9') {
        return c - '0';
    }
    if (c >= 'a' && c <= 'f') {
        return 10 + (c - 'a');
    }
    if (c >= 'A' && c <= 'F') {
        return 10 + (c - 'A');
    }
    return -1;
}

static bool
parse_hex4(const char *p, uint32_t *out) {
    uint32_t v = 0;
    for (int i = 0; i < 4; ++i) {
        int h = hex_val(p[i]);
        if (h < 0) {
            return false;
        }
        v = (v << 4) | (uint32_t) h;
    }
    *out = v;
    return true;
}

static bool
append_utf8_cp(struct sc_strbuf *sb, uint32_t cp) {
    if (cp <= 0x7F) {
        return sc_strbuf_append_char(sb, (char) cp);
    }
    if (cp <= 0x7FF) {
        char b[2] = {
            (char) (0xC0 | (cp >> 6)),
            (char) (0x80 | (cp & 0x3F)),
        };
        return sc_strbuf_append(sb, b, 2);
    }
    if (cp <= 0xFFFF) {
        char b[3] = {
            (char) (0xE0 | (cp >> 12)),
            (char) (0x80 | ((cp >> 6) & 0x3F)),
            (char) (0x80 | (cp & 0x3F)),
        };
        return sc_strbuf_append(sb, b, 3);
    }
    if (cp <= 0x10FFFF) {
        char b[4] = {
            (char) (0xF0 | (cp >> 18)),
            (char) (0x80 | ((cp >> 12) & 0x3F)),
            (char) (0x80 | ((cp >> 6) & 0x3F)),
            (char) (0x80 | (cp & 0x3F)),
        };
        return sc_strbuf_append(sb, b, 4);
    }
    return false;
}

static const char *
parse_json_string(const char *p, char **out) {
    if (*p != '"') {
        return NULL;
    }
    ++p;

    struct sc_strbuf sb;
    if (!sc_strbuf_init(&sb, 32)) {
        return NULL;
    }

    while (*p) {
        char c = *p++;
        if (c == '"') {
            *out = sb.s;
            return p;
        }
        if ((unsigned char) c < 0x20) {
            goto fail;
        }
        if (c != '\\') {
            if (!sc_strbuf_append_char(&sb, c)) {
                goto fail;
            }
            continue;
        }
        char esc = *p++;
        if (!esc) {
            goto fail;
        }
        switch (esc) {
            case '"':
            case '\\':
            case '/':
                if (!sc_strbuf_append_char(&sb, esc)) {
                    goto fail;
                }
                break;
            case 'b':
                if (!sc_strbuf_append_char(&sb, '\b')) {
                    goto fail;
                }
                break;
            case 'f':
                if (!sc_strbuf_append_char(&sb, '\f')) {
                    goto fail;
                }
                break;
            case 'n':
                if (!sc_strbuf_append_char(&sb, '\n')) {
                    goto fail;
                }
                break;
            case 'r':
                if (!sc_strbuf_append_char(&sb, '\r')) {
                    goto fail;
                }
                break;
            case 't':
                if (!sc_strbuf_append_char(&sb, '\t')) {
                    goto fail;
                }
                break;
            case 'u': {
                uint32_t cp;
                if (!parse_hex4(p, &cp)) {
                    goto fail;
                }
                p += 4;
                if (cp >= 0xD800 && cp <= 0xDBFF && p[0] == '\\' && p[1] == 'u') {
                    uint32_t low;
                    if (!parse_hex4(p + 2, &low)) {
                        goto fail;
                    }
                    if (low >= 0xDC00 && low <= 0xDFFF) {
                        cp = 0x10000 + (((cp - 0xD800) << 10) | (low - 0xDC00));
                        p += 6;
                    }
                }
                if (!append_utf8_cp(&sb, cp)) {
                    goto fail;
                }
                break;
            }
            default:
                goto fail;
        }
    }

fail:
    free(sb.s);
    return NULL;
}

static const char *
skip_json_value(const char *p) {
    p = skip_ws(p);
    if (!*p) {
        return NULL;
    }
    if (*p == '"') {
        char *tmp = NULL;
        p = parse_json_string(p, &tmp);
        free(tmp);
        return p;
    }
    if (*p == '{' || *p == '[') {
        char open = *p++;
        char close = open == '{' ? '}' : ']';
        int depth = 1;
        while (*p && depth > 0) {
            if (*p == '"') {
                char *tmp = NULL;
                p = parse_json_string(p, &tmp);
                free(tmp);
                if (!p) {
                    return NULL;
                }
                continue;
            }
            if (*p == open) {
                ++depth;
            } else if (*p == close) {
                --depth;
            }
            ++p;
        }
        return depth == 0 ? p : NULL;
    }
    if (!strncmp(p, "true", 4)) {
        return p + 4;
    }
    if (!strncmp(p, "false", 5)) {
        return p + 5;
    }
    if (!strncmp(p, "null", 4)) {
        return p + 4;
    }
    char *end = NULL;
    (void) strtod(p, &end);
    return end && end != p ? end : NULL;
}

static bool
json_obj_push(struct json_obj *obj, struct json_kv *kv) {
    if (obj->count == obj->cap) {
        size_t new_cap = obj->cap ? obj->cap * 2 : 8;
        struct json_kv *n = realloc(obj->items, new_cap * sizeof(*n));
        if (!n) {
            return false;
        }
        obj->items = n;
        obj->cap = new_cap;
    }
    obj->items[obj->count++] = *kv;
    return true;
}

static bool
parse_json_object(const char *input, struct json_obj *obj) {
    memset(obj, 0, sizeof(*obj));
    const char *p = skip_ws(input);
    if (*p != '{') {
        return false;
    }
    ++p;
    p = skip_ws(p);
    if (*p == '}') {
        p = skip_ws(p + 1);
        return *p == '\0';
    }

    for (;;) {
        p = skip_ws(p);
        char *key = NULL;
        p = parse_json_string(p, &key);
        if (!p) {
            goto fail;
        }
        p = skip_ws(p);
        if (*p != ':') {
            free(key);
            goto fail;
        }
        p = skip_ws(p + 1);

        struct json_kv kv;
        memset(&kv, 0, sizeof(kv));
        kv.key = key;

        const char *val_start = p;
        if (*p == '"') {
            char *sval = NULL;
            p = parse_json_string(p, &sval);
            if (!p) {
                free(key);
                goto fail;
            }
            kv.type = J_STRING;
            kv.sval = sval;
        } else if (!strncmp(p, "true", 4)
                && !isalnum((unsigned char) p[4]) && p[4] != '_') {
            p += 4;
            kv.type = J_BOOL;
            kv.bval = true;
        } else if (!strncmp(p, "false", 5)
                && !isalnum((unsigned char) p[5]) && p[5] != '_') {
            p += 5;
            kv.type = J_BOOL;
            kv.bval = false;
        } else if (!strncmp(p, "null", 4)
                && !isalnum((unsigned char) p[4]) && p[4] != '_') {
            p += 4;
            kv.type = J_NULL;
        } else if (*p == '{' || *p == '[') {
            p = skip_json_value(p);
            if (!p) {
                free(key);
                goto fail;
            }
            kv.type = J_RAW;
        } else {
            char *end_d = NULL;
            double d = strtod(p, &end_d);
            if (!end_d || end_d == p) {
                free(key);
                goto fail;
            }
            char *end_i = NULL;
            long long iv = strtoll(p, &end_i, 10);
            kv.type = J_NUMBER;
            kv.dval = d;
            kv.ival = (end_i == end_d) ? (int64_t) iv : (int64_t) d;
            p = end_d;
        }

        size_t raw_len = (size_t) (p - val_start);
        kv.raw = malloc(raw_len + 1);
        if (!kv.raw) {
            free(kv.key);
            free(kv.sval);
            goto fail;
        }
        memcpy(kv.raw, val_start, raw_len);
        kv.raw[raw_len] = '\0';

        if (!json_obj_push(obj, &kv)) {
            free(kv.key);
            free(kv.sval);
            free(kv.raw);
            goto fail;
        }

        p = skip_ws(p);
        if (*p == ',') {
            ++p;
            continue;
        }
        if (*p == '}') {
            p = skip_ws(p + 1);
            if (*p != '\0') {
                goto fail;
            }
            return true;
        }
        goto fail;
    }

fail:
    json_obj_destroy(obj);
    return false;
}

static const struct json_kv *
json_get(const struct json_obj *obj, const char *key) {
    for (size_t i = obj->count; i > 0; --i) {
        if (!strcmp(obj->items[i - 1].key, key)) {
            return &obj->items[i - 1];
        }
    }
    return NULL;
}

static const char *
json_get_str(const struct json_obj *obj, const char *key, const char *def) {
    const struct json_kv *kv = json_get(obj, key);
    return (kv && kv->type == J_STRING) ? kv->sval : def;
}

static bool
json_get_bool(const struct json_obj *obj, const char *key, bool def) {
    const struct json_kv *kv = json_get(obj, key);
    if (!kv) {
        return def;
    }
    if (kv->type == J_BOOL) {
        return kv->bval;
    }
    if (kv->type == J_NUMBER) {
        return kv->ival != 0;
    }
    return def;
}

static bool
json_get_i64(const struct json_obj *obj, const char *key, int64_t *out) {
    const struct json_kv *kv = json_get(obj, key);
    if (!kv || kv->type != J_NUMBER) {
        return false;
    }
    *out = kv->ival;
    return true;
}

static double
json_get_double(const struct json_obj *obj, const char *key, double def) {
    const struct json_kv *kv = json_get(obj, key);
    return (kv && kv->type == J_NUMBER) ? kv->dval : def;
}

static bool
append_json_escaped(struct sc_strbuf *sb, const char *s) {
    if (!sc_strbuf_append_char(sb, '"')) {
        return false;
    }
    if (s) {
        for (const unsigned char *p = (const unsigned char *) s; *p; ++p) {
            unsigned char c = *p;
            switch (c) {
                case '"':
                    if (!sc_strbuf_append_staticstr(sb, "\\\"")) {
                        return false;
                    }
                    break;
                case '\\':
                    if (!sc_strbuf_append_staticstr(sb, "\\\\")) {
                        return false;
                    }
                    break;
                case '\b':
                    if (!sc_strbuf_append_staticstr(sb, "\\b")) {
                        return false;
                    }
                    break;
                case '\f':
                    if (!sc_strbuf_append_staticstr(sb, "\\f")) {
                        return false;
                    }
                    break;
                case '\n':
                    if (!sc_strbuf_append_staticstr(sb, "\\n")) {
                        return false;
                    }
                    break;
                case '\r':
                    if (!sc_strbuf_append_staticstr(sb, "\\r")) {
                        return false;
                    }
                    break;
                case '\t':
                    if (!sc_strbuf_append_staticstr(sb, "\\t")) {
                        return false;
                    }
                    break;
                default:
                    if (c < 0x20) {
                        char esc[7];
                        snprintf(esc, sizeof(esc), "\\u%04x", (unsigned) c);
                        if (!sc_strbuf_append(sb, esc, 6)) {
                            return false;
                        }
                    } else if (!sc_strbuf_append_char(sb, (char) c)) {
                        return false;
                    }
                    break;
            }
        }
    }
    return sc_strbuf_append_char(sb, '"');
}

static bool
append_base64(struct sc_strbuf *sb, const uint8_t *data, size_t len) {
    static const char tbl[] =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    for (size_t i = 0; i < len; i += 3) {
        uint32_t a = data[i];
        uint32_t b = (i + 1 < len) ? data[i + 1] : 0;
        uint32_t c = (i + 2 < len) ? data[i + 2] : 0;
        uint32_t triple = (a << 16) | (b << 8) | c;

        char out[4] = {
            tbl[(triple >> 18) & 0x3F],
            tbl[(triple >> 12) & 0x3F],
            (i + 1 < len) ? tbl[(triple >> 6) & 0x3F] : '=',
            (i + 2 < len) ? tbl[triple & 0x3F] : '=',
        };
        if (!sc_strbuf_append(sb, out, 4)) {
            return false;
        }
    }
    return true;
}

static char *
build_response_error(const char *raw_id, const char *err) {
    struct sc_strbuf sb;
    if (!sc_strbuf_init(&sb, 128)) {
        return NULL;
    }
    bool ok = sc_strbuf_append_staticstr(&sb, "{\"id\":")
           && sc_strbuf_append_str(&sb, raw_id ? raw_id : "null")
           && sc_strbuf_append_staticstr(&sb, ",\"ok\":false,\"error\":")
           && append_json_escaped(&sb, err ? err : "unknown error")
           && sc_strbuf_append_staticstr(&sb, "}\n");
    if (!ok) {
        free(sb.s);
        return NULL;
    }
    return sb.s;
}

static char *
build_response_result_raw(const char *raw_id, bool success,
                          const char *result_json) {
    struct sc_strbuf sb;
    size_t est = result_json ? strlen(result_json) + 64 : 64;
    if (!sc_strbuf_init(&sb, est)) {
        return NULL;
    }
    bool ok = sc_strbuf_append_staticstr(&sb, "{\"id\":")
           && sc_strbuf_append_str(&sb, raw_id ? raw_id : "null")
           && sc_strbuf_append_str(&sb, success ? ",\"ok\":true,\"result\":"
                                                : ",\"ok\":false,\"result\":")
           && sc_strbuf_append_str(&sb, result_json ? result_json : "{}")
           && sc_strbuf_append_staticstr(&sb, "}\n");
    if (!ok) {
        free(sb.s);
        return NULL;
    }
    return sb.s;
}

/* ---- Frame sink & screenshot encoder ---- */

static bool
ai_frame_sink_open(struct sc_frame_sink *sink, const AVCodecContext *ctx,
                   const struct sc_stream_session *session) {
    (void) ctx;
    struct sc_ai_ipc *ai = DOWNCAST_SINK(sink);
    sc_mutex_lock(&ai->frame_mutex);
    ai->video_size.width = (uint16_t) session->video.width;
    ai->video_size.height = (uint16_t) session->video.height;
    sc_mutex_unlock(&ai->frame_mutex);
    return true;
}

static void
ai_frame_sink_close(struct sc_frame_sink *sink) {
    struct sc_ai_ipc *ai = DOWNCAST_SINK(sink);
    sc_mutex_lock(&ai->frame_mutex);
    if (ai->latest_frame) {
        av_frame_unref(ai->latest_frame);
    }
    sc_mutex_unlock(&ai->frame_mutex);
}

static enum sc_sink_result
ai_frame_sink_push(struct sc_frame_sink *sink, const AVFrame *frame) {
    struct sc_ai_ipc *ai = DOWNCAST_SINK(sink);
    sc_mutex_lock(&ai->frame_mutex);
    if (frame->width > 0 && frame->height > 0) {
        ai->video_size.width = (uint16_t) frame->width;
        ai->video_size.height = (uint16_t) frame->height;
    }
    if (ai->latest_frame) {
        av_frame_unref(ai->latest_frame);
        if (av_frame_ref(ai->latest_frame, frame) < 0) {
            LOGW("AI IPC: could not ref video frame");
        }
    }
    sc_mutex_unlock(&ai->frame_mutex);
    return SC_SINK_OK;
}

static enum sc_sink_result
ai_frame_sink_push_session(struct sc_frame_sink *sink,
                           const struct sc_stream_session *session) {
    struct sc_ai_ipc *ai = DOWNCAST_SINK(sink);
    sc_mutex_lock(&ai->frame_mutex);
    ai->video_size.width = (uint16_t) session->video.width;
    ai->video_size.height = (uint16_t) session->video.height;
    sc_mutex_unlock(&ai->frame_mutex);
    return SC_SINK_OK;
}

static char *
encode_screenshot(struct sc_ai_ipc *ai, const char *raw_id,
                  const char *format, int max_dim, int quality,
                  const char *out_path) {
    if (!ai->has_video) {
        return build_response_error(raw_id, "Video is disabled (--no-video)");
    }

    AVFrame *src_ref = av_frame_alloc();
    if (!src_ref) {
        return build_response_error(raw_id, "Out of memory");
    }

    sc_mutex_lock(&ai->frame_mutex);
    bool has_frame = ai->latest_frame
                  && (ai->latest_frame->data[0] || ai->latest_frame->data[3])
                  && ai->latest_frame->width > 0
                  && ai->latest_frame->height > 0;
    if (has_frame && av_frame_ref(src_ref, ai->latest_frame) < 0) {
        has_frame = false;
    }
    sc_mutex_unlock(&ai->frame_mutex);

    if (!has_frame) {
        av_frame_free(&src_ref);
        return build_response_error(raw_id, "No video frame decoded yet");
    }

    AVFrame *cpu_frame = NULL;
    const AVFrame *sw_src = src_ref;
    if (src_ref->hw_frames_ctx) {
        cpu_frame = av_frame_alloc();
        if (!cpu_frame) {
            av_frame_free(&src_ref);
            return build_response_error(raw_id, "Out of memory");
        }
        int tr = av_hwframe_transfer_data(cpu_frame, src_ref, 0);
        if (tr < 0) {
            av_frame_free(&cpu_frame);
            av_frame_free(&src_ref);
            return build_response_error(raw_id,
                                        "Failed to transfer hardware frame");
        }
        sw_src = cpu_frame;
    }

    bool is_png = format && !strcasecmp(format, "png");
    enum AVCodecID codec_id = is_png ? AV_CODEC_ID_PNG : AV_CODEC_ID_MJPEG;
    enum AVPixelFormat dst_fmt = is_png ? AV_PIX_FMT_RGB24
                                        : AV_PIX_FMT_YUV420P;

    int src_w = sw_src->width;
    int src_h = sw_src->height;
    int dst_w = src_w;
    int dst_h = src_h;
    if (max_dim > 0) {
        if (src_w >= src_h && src_w > max_dim) {
            dst_w = max_dim;
            dst_h = (int) (((int64_t) src_h * max_dim) / src_w);
        } else if (src_h > max_dim) {
            dst_h = max_dim;
            dst_w = (int) (((int64_t) src_w * max_dim) / src_h);
        }
    }
    if (!is_png) {
        dst_w = dst_w < 2 ? 2 : (dst_w & ~1);
        dst_h = dst_h < 2 ? 2 : (dst_h & ~1);
    } else {
        dst_w = dst_w < 1 ? 1 : dst_w;
        dst_h = dst_h < 1 ? 1 : dst_h;
    }

    const AVCodec *codec = avcodec_find_encoder(codec_id);
    if (!codec) {
        av_frame_free(&cpu_frame);
        av_frame_free(&src_ref);
        return build_response_error(raw_id, "Image encoder unavailable");
    }

    AVCodecContext *enc_ctx = avcodec_alloc_context3(codec);
    AVFrame *dst_frame = av_frame_alloc();
    AVPacket *pkt = av_packet_alloc();
    struct SwsContext *sws = sws_getContext(
        src_w, src_h, (enum AVPixelFormat) sw_src->format,
        dst_w, dst_h, dst_fmt,
        SWS_BILINEAR, NULL, NULL, NULL);

    if (!enc_ctx || !dst_frame || !pkt || !sws) {
        sws_freeContext(sws);
        av_packet_free(&pkt);
        av_frame_free(&dst_frame);
        avcodec_free_context(&enc_ctx);
        av_frame_free(&cpu_frame);
        av_frame_free(&src_ref);
        return build_response_error(raw_id, "Failed to allocate image encoder");
    }

    dst_frame->format = dst_fmt;
    dst_frame->width = dst_w;
    dst_frame->height = dst_h;
    if (av_frame_get_buffer(dst_frame, 1) < 0) {
        sws_freeContext(sws);
        av_packet_free(&pkt);
        av_frame_free(&dst_frame);
        avcodec_free_context(&enc_ctx);
        av_frame_free(&cpu_frame);
        av_frame_free(&src_ref);
        return build_response_error(raw_id, "Failed to allocate image buffer");
    }

    sws_scale(sws, (const uint8_t *const *) sw_src->data, sw_src->linesize,
              0, src_h, dst_frame->data, dst_frame->linesize);

    enc_ctx->width = dst_w;
    enc_ctx->height = dst_h;
    enc_ctx->pix_fmt = dst_fmt;
    enc_ctx->time_base = (AVRational) {1, 25};
    if (!is_png) {
        int qval = quality < 1 ? 80 : (quality > 100 ? 100 : quality);
        int qscale = 1 + ((100 - qval) * 30) / 99;
        enc_ctx->color_range = AVCOL_RANGE_JPEG;
        enc_ctx->strict_std_compliance = FF_COMPLIANCE_UNOFFICIAL;
        enc_ctx->flags |= AV_CODEC_FLAG_QSCALE;
        dst_frame->color_range = AVCOL_RANGE_JPEG;
        dst_frame->quality = FF_QP2LAMBDA * qscale;
    }

    char *resp = NULL;
    if (avcodec_open2(enc_ctx, codec, NULL) < 0) {
        resp = build_response_error(raw_id, "Failed to open image encoder");
        goto cleanup;
    }

    dst_frame->pts = 0;
    if (avcodec_send_frame(enc_ctx, dst_frame) < 0
            || avcodec_send_frame(enc_ctx, NULL) < 0
            || avcodec_receive_packet(enc_ctx, pkt) < 0) {
        resp = build_response_error(raw_id, "Failed to encode screenshot");
        goto cleanup;
    }

    const char *fmt_name = is_png ? "png" : "jpeg";
    if (out_path && *out_path) {
        FILE *f = fopen(out_path, "wb");
        if (!f) {
            resp = build_response_error(raw_id, "Could not open out_path");
            goto cleanup;
        }
        size_t written = fwrite(pkt->data, 1, (size_t) pkt->size, f);
        fclose(f);
        if (written != (size_t) pkt->size) {
            resp = build_response_error(raw_id, "Failed writing out_path");
            goto cleanup;
        }

        struct sc_strbuf sb;
        if (!sc_strbuf_init(&sb, 256)) {
            resp = build_response_error(raw_id, "Out of memory");
            goto cleanup;
        }
        char meta[160];
        snprintf(meta, sizeof(meta),
                 "{\"format\":\"%s\",\"width\":%d,\"height\":%d,"
                 "\"bytes\":%d,\"path\":",
                 fmt_name, dst_w, dst_h, pkt->size);
        bool ok = sc_strbuf_append_str(&sb, meta)
               && append_json_escaped(&sb, out_path)
               && sc_strbuf_append_char(&sb, '}');
        resp = ok ? build_response_result_raw(raw_id, true, sb.s)
                  : build_response_error(raw_id, "Out of memory");
        free(sb.s);
    } else {
        struct sc_strbuf sb;
        size_t b64_est = ((size_t) pkt->size * 4) / 3 + 128;
        if (!sc_strbuf_init(&sb, b64_est)) {
            resp = build_response_error(raw_id, "Out of memory");
            goto cleanup;
        }
        char meta[160];
        snprintf(meta, sizeof(meta),
                 "{\"format\":\"%s\",\"width\":%d,\"height\":%d,"
                 "\"bytes\":%d,\"base64\":\"",
                 fmt_name, dst_w, dst_h, pkt->size);
        bool ok = sc_strbuf_append_str(&sb, meta)
               && append_base64(&sb, pkt->data, (size_t) pkt->size)
               && sc_strbuf_append_staticstr(&sb, "\"}");
        resp = ok ? build_response_result_raw(raw_id, true, sb.s)
                  : build_response_error(raw_id, "Out of memory");
        free(sb.s);
    }

cleanup:
    sws_freeContext(sws);
    av_packet_free(&pkt);
    av_frame_free(&dst_frame);
    avcodec_free_context(&enc_ctx);
    av_frame_free(&cpu_frame);
    av_frame_free(&src_ref);
    return resp;
}

/* ---- Server request-response sync ---- */

static bool
reserve_pending_slot(struct sc_ai_ipc *ai, int *slot_idx, uint32_t *req_id) {
    sc_mutex_lock(&ai->pending_mutex);
    if (ai->stopped) {
        sc_mutex_unlock(&ai->pending_mutex);
        return false;
    }
    int idx = -1;
    for (int i = 0; i < SC_AI_MAX_PENDING; ++i) {
        if (!ai->pending[i].active) {
            idx = i;
            break;
        }
    }
    if (idx == -1) {
        sc_mutex_unlock(&ai->pending_mutex);
        return false;
    }
    uint32_t id = ++ai->next_req_id;
    if (id == 0) {
        id = ++ai->next_req_id;
    }
    ai->pending[idx].active = true;
    ai->pending[idx].id = id;
    ai->pending[idx].done = false;
    ai->pending[idx].ok = false;
    ai->pending[idx].json = NULL;
    *slot_idx = idx;
    *req_id = id;
    sc_mutex_unlock(&ai->pending_mutex);
    return true;
}

static void
release_pending_slot(struct sc_ai_ipc *ai, int slot_idx) {
    sc_mutex_lock(&ai->pending_mutex);
    free(ai->pending[slot_idx].json);
    ai->pending[slot_idx].json = NULL;
    ai->pending[slot_idx].active = false;
    sc_mutex_unlock(&ai->pending_mutex);
}

static char *
send_and_wait_device(struct sc_ai_ipc *ai, const char *raw_id,
                     struct sc_control_msg *msg, uint32_t *req_id_field,
                     int timeout_ms) {
    if (!ai->has_control || !ai->controller) {
        sc_control_msg_destroy(msg);
        return build_response_error(raw_id, "Control is disabled");
    }

    int slot_idx = -1;
    uint32_t req_id = 0;
    if (!reserve_pending_slot(ai, &slot_idx, &req_id)) {
        sc_control_msg_destroy(msg);
        return build_response_error(raw_id, "Too many concurrent AI requests");
    }

    *req_id_field = req_id;
    if (!sc_controller_push_msg(ai->controller, msg)) {
        sc_control_msg_destroy(msg);
        release_pending_slot(ai, slot_idx);
        return build_response_error(raw_id, "Failed to push control message");
    }

    sc_tick deadline = sc_tick_now() + SC_TICK_FROM_MS(
        timeout_ms > 0 ? timeout_ms : SC_AI_DEFAULT_TIMEOUT_MS);

    sc_mutex_lock(&ai->pending_mutex);
    while (!ai->stopped && !ai->pending[slot_idx].done) {
        if (!sc_cond_timedwait(&ai->pending_cond, &ai->pending_mutex,
                               deadline)) {
            break;
        }
    }

    bool done = ai->pending[slot_idx].done;
    bool ok = ai->pending[slot_idx].ok;
    char *json = ai->pending[slot_idx].json;
    ai->pending[slot_idx].json = NULL;
    ai->pending[slot_idx].active = false;
    bool stopped = ai->stopped;
    sc_mutex_unlock(&ai->pending_mutex);

    if (!done) {
        free(json);
        return build_response_error(raw_id,
                                    stopped ? "scrcpy shutting down"
                                            : "Timed out waiting for device");
    }

    char *resp = build_response_result_raw(raw_id, ok, json);
    free(json);
    return resp;
}

/* ---- Lookup tables for actions and keycodes ---- */

static int
parse_node_action(const char *action) {
    if (!action) {
        return -1;
    }
    static const struct {
        const char *name;
        int code;
    } map[] = {
        {"click", 0},
        {"long_click", 1},
        {"focus", 2},
        {"set_text", 3},
        {"scroll_forward", 4},
        {"scroll_backward", 5},
        {"clear_focus", 6},
        {"collapse", 7},
        {"expand", 8},
        {"back", 9},
        {"home", 10},
        {"recents", 11},
        {"app_switch", 11},
        {"notifications", 12},
        {"quick_settings", 13},
        {"collapse_panels", 14},
    };
    for (size_t i = 0; i < ARRAY_LEN(map); ++i) {
        if (!strcasecmp(action, map[i].name)) {
            return map[i].code;
        }
    }
    return -1;
}

static bool
parse_keycode_name(const char *name, int32_t *out) {
    if (!name || !*name) {
        return false;
    }
    char *end = NULL;
    long num = strtol(name, &end, 10);
    if (end && *end == '\0' && num >= 0 && num <= INT32_MAX) {
        *out = (int32_t) num;
        return true;
    }
    if (!strncasecmp(name, "AKEYCODE_", 9)) {
        name += 9;
    } else if (!strncasecmp(name, "KEYCODE_", 8)) {
        name += 8;
    }

    static const struct {
        const char *name;
        int32_t code;
    } map[] = {
        {"home", AKEYCODE_HOME},
        {"back", AKEYCODE_BACK},
        {"enter", AKEYCODE_ENTER},
        {"return", AKEYCODE_ENTER},
        {"del", AKEYCODE_DEL},
        {"backspace", AKEYCODE_DEL},
        {"forward_del", AKEYCODE_FORWARD_DEL},
        {"delete", AKEYCODE_FORWARD_DEL},
        {"tab", AKEYCODE_TAB},
        {"space", AKEYCODE_SPACE},
        {"esc", AKEYCODE_ESCAPE},
        {"escape", AKEYCODE_ESCAPE},
        {"up", AKEYCODE_DPAD_UP},
        {"dpad_up", AKEYCODE_DPAD_UP},
        {"down", AKEYCODE_DPAD_DOWN},
        {"dpad_down", AKEYCODE_DPAD_DOWN},
        {"left", AKEYCODE_DPAD_LEFT},
        {"dpad_left", AKEYCODE_DPAD_LEFT},
        {"right", AKEYCODE_DPAD_RIGHT},
        {"dpad_right", AKEYCODE_DPAD_RIGHT},
        {"center", AKEYCODE_DPAD_CENTER},
        {"dpad_center", AKEYCODE_DPAD_CENTER},
        {"power", AKEYCODE_POWER},
        {"wakeup", AKEYCODE_WAKEUP},
        {"sleep", AKEYCODE_SLEEP},
        {"volume_up", AKEYCODE_VOLUME_UP},
        {"volume_down", AKEYCODE_VOLUME_DOWN},
        {"mute", AKEYCODE_VOLUME_MUTE},
        {"menu", AKEYCODE_MENU},
        {"search", AKEYCODE_SEARCH},
        {"settings", AKEYCODE_SETTINGS},
        {"recents", AKEYCODE_APP_SWITCH},
        {"app_switch", AKEYCODE_APP_SWITCH},
        {"all_apps", AKEYCODE_ALL_APPS},
        {"copy", AKEYCODE_COPY},
        {"cut", AKEYCODE_CUT},
        {"paste", AKEYCODE_PASTE},
        {"page_up", AKEYCODE_PAGE_UP},
        {"page_down", AKEYCODE_PAGE_DOWN},
        {"move_home", AKEYCODE_MOVE_HOME},
        {"move_end", AKEYCODE_MOVE_END},
        {"media_play_pause", AKEYCODE_MEDIA_PLAY_PAUSE},
        {"media_next", AKEYCODE_MEDIA_NEXT},
        {"media_previous", AKEYCODE_MEDIA_PREVIOUS},
    };
    for (size_t i = 0; i < ARRAY_LEN(map); ++i) {
        if (!strcasecmp(name, map[i].name)) {
            *out = map[i].code;
            return true;
        }
    }
    return false;
}

/* ---- Command dispatcher ---- */

static char *
handle_info(struct sc_ai_ipc *ai, const char *raw_id) {
    sc_mutex_lock(&ai->frame_mutex);
    struct sc_size sz = ai->video_size;
    sc_mutex_unlock(&ai->frame_mutex);

    struct sc_strbuf sb;
    if (!sc_strbuf_init(&sb, 256)) {
        return build_response_error(raw_id, "Out of memory");
    }
    bool ok = sc_strbuf_append_staticstr(&sb, "{\"device\":")
           && append_json_escaped(&sb, ai->device_name ? ai->device_name : "")
           && sc_strbuf_append_staticstr(&sb, ",\"serial\":")
           && append_json_escaped(&sb, ai->serial ? ai->serial : "")
           && sc_strbuf_append_staticstr(&sb, ",\"video\":")
           && sc_strbuf_append_str(&sb, ai->has_video ? "true" : "false")
           && sc_strbuf_append_staticstr(&sb, ",\"control\":")
           && sc_strbuf_append_str(&sb, ai->has_control ? "true" : "false");

    char dim[96];
    snprintf(dim, sizeof(dim),
             ",\"video_size\":{\"width\":%" PRIu16 ",\"height\":%" PRIu16 "}}",
             sz.width, sz.height);
    ok = ok && sc_strbuf_append_str(&sb, dim);

    char *resp = ok ? build_response_result_raw(raw_id, true, sb.s)
                    : build_response_error(raw_id, "Out of memory");
    free(sb.s);
    return resp;
}

static char *
handle_scroll(struct sc_ai_ipc *ai, const char *raw_id,
              const struct json_obj *req) {
    if (!ai->has_control || !ai->controller) {
        return build_response_error(raw_id, "Control is disabled");
    }
    int64_t x = 0;
    int64_t y = 0;
    if (!json_get_i64(req, "x", &x) || !json_get_i64(req, "y", &y)) {
        return build_response_error(raw_id, "scroll requires integer x and y");
    }
    sc_mutex_lock(&ai->frame_mutex);
    struct sc_size sz = ai->video_size;
    sc_mutex_unlock(&ai->frame_mutex);
    if (!sz.width || !sz.height) {
        return build_response_error(raw_id,
                                    "scroll requires active video stream");
    }
    double hscroll = json_get_double(req, "hscroll", 0.0);
    double vscroll = json_get_double(req, "vscroll", -3.0);

    struct sc_control_msg msg = {
        .type = SC_CONTROL_MSG_TYPE_INJECT_SCROLL_EVENT,
        .inject_scroll_event = {
            .position = {
                .screen_size = sz,
                .point = {(int32_t) x, (int32_t) y},
            },
            .hscroll = (float) hscroll,
            .vscroll = (float) vscroll,
            .buttons = 0,
        },
    };
    if (!sc_controller_push_msg(ai->controller, &msg)) {
        return build_response_error(raw_id, "Failed to push scroll message");
    }
    return build_response_result_raw(raw_id, true, "{\"scrolled\":true}");
}

static char *
handle_request_line(struct sc_ai_ipc *ai, const char *line) {
    struct json_obj req;
    if (!parse_json_object(line, &req)) {
        return build_response_error(NULL, "Invalid JSON request");
    }

    const struct json_kv *id_kv = json_get(&req, "id");
    const char *raw_id = id_kv ? id_kv->raw : "null";
    const char *cmd = json_get_str(&req, "cmd", NULL);
    if (!cmd) {
        char *r = build_response_error(raw_id, "Missing 'cmd' field");
        json_obj_destroy(&req);
        return r;
    }

    int64_t timeout_ms_64 = SC_AI_DEFAULT_TIMEOUT_MS;
    json_get_i64(&req, "timeout_ms", &timeout_ms_64);
    int timeout_ms = (int) CLAMP(timeout_ms_64, 100, 120000);

    char *resp = NULL;

    if (!strcmp(cmd, "ping")) {
        resp = build_response_result_raw(raw_id, true, "{\"pong\":true}");
    } else if (!strcmp(cmd, "info")) {
        resp = handle_info(ai, raw_id);
    } else if (!strcmp(cmd, "screenshot")) {
        const char *fmt = json_get_str(&req, "format", "jpeg");
        const char *out_path = json_get_str(&req, "out_path", NULL);
        int64_t max_dim = 1024;
        int64_t quality = 80;
        json_get_i64(&req, "max_dim", &max_dim);
        json_get_i64(&req, "quality", &quality);
        resp = encode_screenshot(ai, raw_id, fmt, (int) max_dim, (int) quality,
                                 out_path);
    } else if (!strcmp(cmd, "ui_tree")) {
        bool all_win = json_get_bool(&req, "all_windows", false);
        bool inc_unimp = json_get_bool(&req, "include_not_important", false);
        struct sc_control_msg msg = {
            .type = SC_CONTROL_MSG_TYPE_AI_GET_UI_TREE,
            .ai_get_ui_tree = {
                .flags = (all_win ? 1 : 0) | (inc_unimp ? 2 : 0),
            },
        };
        resp = send_and_wait_device(ai, raw_id, &msg,
                                    &msg.ai_get_ui_tree.request_id, timeout_ms);
    } else if (!strcmp(cmd, "node_action")) {
        const char *act_str = json_get_str(&req, "action", NULL);
        int act = parse_node_action(act_str);
        if (act < 0) {
            resp = build_response_error(raw_id, "Invalid node_action 'action'");
        } else {
            int64_t node_id = -1;
            if (act < 9 && !json_get_i64(&req, "node_id", &node_id)) {
                resp = build_response_error(raw_id,
                                            "node_action requires 'node_id'");
            } else {
                const char *text = json_get_str(&req, "text", "");
                char *copy = strdup(text);
                if (!copy) {
                    resp = build_response_error(raw_id, "Out of memory");
                } else {
                    struct sc_control_msg msg = {
                        .type = SC_CONTROL_MSG_TYPE_AI_NODE_ACTION,
                        .ai_node_action = {
                            .node_id = (int32_t) node_id,
                            .action = (uint8_t) act,
                            .text = copy,
                        },
                    };
                    resp = send_and_wait_device(ai, raw_id, &msg,
                                                &msg.ai_node_action.request_id,
                                                timeout_ms);
                }
            }
        }
    } else if (!strcmp(cmd, "tap") || !strcmp(cmd, "long_press")) {
        int64_t x = 0;
        int64_t y = 0;
        if (!json_get_i64(&req, "x", &x) || !json_get_i64(&req, "y", &y)) {
            resp = build_response_error(raw_id, "Missing integer x or y");
        } else {
            const char *space_str = json_get_str(&req, "space", "display");
            bool is_video = !strcasecmp(space_str, "video");
            int64_t dur = !strcmp(cmd, "long_press") ? 600 : 35;
            json_get_i64(&req, "duration_ms", &dur);
            sc_mutex_lock(&ai->frame_mutex);
            struct sc_size vsz = ai->video_size;
            sc_mutex_unlock(&ai->frame_mutex);
            if (is_video && (!vsz.width || !vsz.height)) {
                resp = build_response_error(
                    raw_id, "space='video' requires active video stream");
            } else {
                struct sc_control_msg msg = {
                    .type = SC_CONTROL_MSG_TYPE_AI_GESTURE,
                    .ai_gesture = {
                        .kind = !strcmp(cmd, "long_press") ? 1 : 0,
                        .space = is_video ? 1 : 0,
                        .x1 = (int32_t) x,
                        .y1 = (int32_t) y,
                        .x2 = (int32_t) x,
                        .y2 = (int32_t) y,
                        .width = vsz.width,
                        .height = vsz.height,
                        .duration_ms = (uint16_t) CLAMP(dur, 1, 30000),
                    },
                };
                resp = send_and_wait_device(ai, raw_id, &msg,
                                            &msg.ai_gesture.request_id,
                                            timeout_ms);
            }
        }
    } else if (!strcmp(cmd, "swipe")) {
        int64_t x1 = 0, y1 = 0, x2 = 0, y2 = 0;
        if (!json_get_i64(&req, "x1", &x1) || !json_get_i64(&req, "y1", &y1)
                || !json_get_i64(&req, "x2", &x2)
                || !json_get_i64(&req, "y2", &y2)) {
            resp = build_response_error(raw_id,
                                        "swipe requires x1, y1, x2, y2");
        } else {
            const char *space_str = json_get_str(&req, "space", "display");
            bool is_video = !strcasecmp(space_str, "video");
            int64_t dur = 300;
            json_get_i64(&req, "duration_ms", &dur);
            sc_mutex_lock(&ai->frame_mutex);
            struct sc_size vsz = ai->video_size;
            sc_mutex_unlock(&ai->frame_mutex);
            if (is_video && (!vsz.width || !vsz.height)) {
                resp = build_response_error(
                    raw_id, "space='video' requires active video stream");
            } else {
                struct sc_control_msg msg = {
                    .type = SC_CONTROL_MSG_TYPE_AI_GESTURE,
                    .ai_gesture = {
                        .kind = 2,
                        .space = is_video ? 1 : 0,
                        .x1 = (int32_t) x1,
                        .y1 = (int32_t) y1,
                        .x2 = (int32_t) x2,
                        .y2 = (int32_t) y2,
                        .width = vsz.width,
                        .height = vsz.height,
                        .duration_ms = (uint16_t) CLAMP(dur, 10, 30000),
                    },
                };
                int wait_ms = (int) MAX(timeout_ms, dur + 5000);
                resp = send_and_wait_device(ai, raw_id, &msg,
                                            &msg.ai_gesture.request_id,
                                            wait_ms);
            }
        }
    } else if (!strcmp(cmd, "scroll")) {
        resp = handle_scroll(ai, raw_id, &req);
    } else if (!strcmp(cmd, "input_text")) {
        const char *text = json_get_str(&req, "text", NULL);
        if (!text) {
            resp = build_response_error(raw_id, "input_text requires 'text'");
        } else {
            const char *mode_str = json_get_str(&req, "mode", "auto");
            uint8_t mode = 0;
            if (!strcasecmp(mode_str, "paste")) {
                mode = 1;
            } else if (!strcasecmp(mode_str, "key")) {
                mode = 2;
            }
            char *copy = strdup(text);
            if (!copy) {
                resp = build_response_error(raw_id, "Out of memory");
            } else {
                struct sc_control_msg msg = {
                    .type = SC_CONTROL_MSG_TYPE_AI_INPUT_TEXT,
                    .ai_input_text = {
                        .mode = mode,
                        .text = copy,
                    },
                };
                resp = send_and_wait_device(ai, raw_id, &msg,
                                            &msg.ai_input_text.request_id,
                                            timeout_ms);
            }
        }
    } else if (!strcmp(cmd, "key")) {
        int32_t kc = 0;
        bool ok_kc = false;
        const struct json_kv *kcv = json_get(&req, "keycode");
        if (kcv && kcv->type == J_NUMBER) {
            kc = (int32_t) kcv->ival;
            ok_kc = kc >= 0;
        } else if (kcv && kcv->type == J_STRING) {
            ok_kc = parse_keycode_name(kcv->sval, &kc);
        }
        if (!ok_kc) {
            resp = build_response_error(raw_id, "Invalid or missing 'keycode'");
        } else {
            int64_t meta = 0;
            json_get_i64(&req, "metastate", &meta);
            struct sc_control_msg msg = {
                .type = SC_CONTROL_MSG_TYPE_AI_KEYEVENT,
                .ai_keyevent = {
                    .keycode = kc,
                    .metastate = (int32_t) meta,
                },
            };
            resp = send_and_wait_device(ai, raw_id, &msg,
                                        &msg.ai_keyevent.request_id,
                                        timeout_ms);
        }
    } else if (!strcmp(cmd, "start_app")) {
        const char *name = json_get_str(&req, "name", NULL);
        if (!name || !*name) {
            resp = build_response_error(raw_id, "start_app requires 'name'");
        } else {
            bool force_stop = json_get_bool(&req, "force_stop", false);
            char *copy = strdup(name);
            if (!copy) {
                resp = build_response_error(raw_id, "Out of memory");
            } else {
                struct sc_control_msg msg = {
                    .type = SC_CONTROL_MSG_TYPE_AI_START_APP,
                    .ai_start_app = {
                        .force_stop = force_stop,
                        .name = copy,
                    },
                };
                resp = send_and_wait_device(ai, raw_id, &msg,
                                            &msg.ai_start_app.request_id,
                                            timeout_ms);
            }
        }
    } else if (!strcmp(cmd, "list_apps")) {
        bool inc_sys = json_get_bool(&req, "include_system", false);
        struct sc_control_msg msg = {
            .type = SC_CONTROL_MSG_TYPE_AI_LIST_APPS,
            .ai_list_apps = {
                .include_system = inc_sys,
            },
        };
        resp = send_and_wait_device(ai, raw_id, &msg,
                                    &msg.ai_list_apps.request_id, timeout_ms);
    } else if (!strcmp(cmd, "display_power")) {
        if (!ai->has_control || !ai->controller) {
            resp = build_response_error(raw_id, "Control is disabled");
        } else {
            bool on = json_get_bool(&req, "on", true);
            struct sc_control_msg msg = {
                .type = SC_CONTROL_MSG_TYPE_SET_DISPLAY_POWER,
                .set_display_power = {.on = on},
            };
            bool pushed = sc_controller_push_msg(ai->controller, &msg);
            resp = pushed
                ? build_response_result_raw(raw_id, true,
                                            on ? "{\"on\":true}"
                                               : "{\"on\":false}")
                : build_response_error(raw_id, "Failed to push message");
        }
    } else if (!strcmp(cmd, "rotate")) {
        if (!ai->has_control || !ai->controller) {
            resp = build_response_error(raw_id, "Control is disabled");
        } else {
            struct sc_control_msg msg = {
                .type = SC_CONTROL_MSG_TYPE_ROTATE_DEVICE,
            };
            bool pushed = sc_controller_push_msg(ai->controller, &msg);
            resp = pushed
                ? build_response_result_raw(raw_id, true, "{\"rotated\":true}")
                : build_response_error(raw_id, "Failed to push message");
        }
    } else if (!strcmp(cmd, "clipboard_set")) {
        if (!ai->has_control || !ai->controller) {
            resp = build_response_error(raw_id, "Control is disabled");
        } else {
            const char *text = json_get_str(&req, "text", NULL);
            if (!text) {
                resp = build_response_error(raw_id,
                                            "clipboard_set requires 'text'");
            } else {
                bool paste = json_get_bool(&req, "paste", false);
                char *copy = strdup(text);
                if (!copy) {
                    resp = build_response_error(raw_id, "Out of memory");
                } else {
                    struct sc_control_msg msg = {
                        .type = SC_CONTROL_MSG_TYPE_SET_CLIPBOARD,
                        .set_clipboard = {
                            .sequence = 0,
                            .text = copy,
                            .paste = paste,
                        },
                    };
                    if (!sc_controller_push_msg(ai->controller, &msg)) {
                        free(copy);
                        resp = build_response_error(raw_id,
                                                    "Failed to push message");
                    } else {
                        resp = build_response_result_raw(raw_id, true,
                                                         "{\"set\":true}");
                    }
                }
            }
        }
    } else {
        resp = build_response_error(raw_id, "Unknown cmd");
    }

    json_obj_destroy(&req);
    return resp;
}

/* ---- Socket server & poll loop ---- */

struct ai_client {
    int fd;
    char *buf;
    size_t len;
    size_t cap;
};

static bool
set_fd_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFD);
    return flags != -1 && fcntl(fd, F_SETFD, flags | FD_CLOEXEC) != -1;
}

static bool
set_fd_nonblock(int fd) {
    int flags = fcntl(fd, F_GETFL);
    return flags != -1 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1;
}

static void
set_nosigpipe(int fd) {
#ifdef SO_NOSIGPIPE
    int one = 1;
    (void) setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#else
    (void) fd;
#endif
}

static bool
write_all_fd(int fd, const char *data, size_t len) {
    size_t off = 0;
    int flags = 0;
#ifdef MSG_NOSIGNAL
    flags |= MSG_NOSIGNAL;
#endif
    while (off < len) {
        ssize_t w = send(fd, data + off, len - off, flags);
        if (w < 0) {
            if (errno == EINTR) {
                continue;
            }
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                struct pollfd pfd = {.fd = fd, .events = POLLOUT};
                if (poll(&pfd, 1, 2000) <= 0) {
                    return false;
                }
                continue;
            }
            return false;
        }
        if (w == 0) {
            return false;
        }
        off += (size_t) w;
    }
    return true;
}

static void
close_client(struct ai_client *clients, size_t *count, size_t idx) {
    close(clients[idx].fd);
    free(clients[idx].buf);
    if (idx + 1 < *count) {
        clients[idx] = clients[*count - 1];
    }
    --(*count);
}

static bool
handle_client_readable(struct sc_ai_ipc *ai, struct ai_client *c) {
    char tmp[8192];
    for (;;) {
        ssize_t r = recv(c->fd, tmp, sizeof(tmp), 0);
        if (r < 0) {
            if (errno == EINTR) {
                continue;
            }
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                break;
            }
            return false;
        }
        if (r == 0) {
            return false;
        }
        if (c->len + (size_t) r + 1 > SC_AI_MAX_LINE_LEN) {
            char *err = build_response_error(NULL, "Request line too large");
            if (err) {
                (void) write_all_fd(c->fd, err, strlen(err));
                free(err);
            }
            return false;
        }
        if (c->len + (size_t) r + 1 > c->cap) {
            size_t ncap = c->cap ? c->cap * 2 : 16384;
            while (ncap < c->len + (size_t) r + 1) {
                ncap *= 2;
            }
            char *nbuf = realloc(c->buf, ncap);
            if (!nbuf) {
                return false;
            }
            c->buf = nbuf;
            c->cap = ncap;
        }
        memcpy(c->buf + c->len, tmp, (size_t) r);
        c->len += (size_t) r;
        c->buf[c->len] = '\0';

        for (;;) {
            char *nl = memchr(c->buf, '\n', c->len);
            if (!nl) {
                break;
            }
            size_t line_len = (size_t) (nl - c->buf);
            c->buf[line_len] = '\0';
            if (line_len > 0 && c->buf[line_len - 1] == '\r') {
                c->buf[line_len - 1] = '\0';
            }

            if (c->buf[0] != '\0') {
                char *resp = handle_request_line(ai, c->buf);
                if (resp) {
                    bool ok = write_all_fd(c->fd, resp, strlen(resp));
                    free(resp);
                    if (!ok) {
                        return false;
                    }
                }
            }

            size_t consumed = line_len + 1;
            c->len -= consumed;
            if (c->len > 0) {
                memmove(c->buf, c->buf + consumed, c->len);
            }
            c->buf[c->len] = '\0';
        }
    }
    return true;
}

static int
run_ai_ipc(void *data) {
    struct sc_ai_ipc *ai = data;

    struct ai_client clients[SC_AI_MAX_CLIENTS];
    memset(clients, 0, sizeof(clients));
    size_t client_count = 0;

    for (;;) {
        struct pollfd pfds[2 + SC_AI_MAX_CLIENTS];
        pfds[0].fd = ai->listen_fd;
        pfds[0].events = POLLIN;
        pfds[0].revents = 0;

        pfds[1].fd = ai->wake_pipe[0];
        pfds[1].events = POLLIN;
        pfds[1].revents = 0;

        for (size_t i = 0; i < client_count; ++i) {
            pfds[2 + i].fd = clients[i].fd;
            pfds[2 + i].events = POLLIN;
            pfds[2 + i].revents = 0;
        }

        int n = poll(pfds, (nfds_t) (2 + client_count), -1);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            LOGE("AI IPC poll() failed: %s", strerror(errno));
            break;
        }

        if (pfds[1].revents & (POLLIN | POLLHUP | POLLERR)) {
            break;
        }

        if (pfds[0].revents & POLLIN) {
            for (;;) {
                int cfd = accept(ai->listen_fd, NULL, NULL);
                if (cfd < 0) {
                    if (errno == EAGAIN || errno == EWOULDBLOCK) {
                        break;
                    }
                    if (errno == EINTR) {
                        continue;
                    }
                    break;
                }
                if (client_count >= SC_AI_MAX_CLIENTS) {
                    close(cfd);
                    continue;
                }
                (void) set_fd_cloexec(cfd);
                (void) set_fd_nonblock(cfd);
                set_nosigpipe(cfd);
                if (!ai->is_unix) {
                    int one = 1;
                    (void) setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY,
                                      &one, sizeof(one));
                }
                clients[client_count].fd = cfd;
                clients[client_count].buf = NULL;
                clients[client_count].len = 0;
                clients[client_count].cap = 0;
                ++client_count;
            }
        }

        for (size_t i = client_count; i > 0; --i) {
            size_t idx = i - 1;
            short rev = pfds[2 + idx].revents;
            if (!rev) {
                continue;
            }
            if ((rev & (POLLERR | POLLNVAL))
                    || !handle_client_readable(ai, &clients[idx])) {
                close_client(clients, &client_count, idx);
            }
        }
    }

    while (client_count > 0) {
        close_client(clients, &client_count, client_count - 1);
    }

    LOGD("AI IPC thread stopped");
    return 0;
}

bool
sc_ai_ipc_init(struct sc_ai_ipc *ai, const struct sc_ai_ipc_params *params) {
    memset(ai, 0, sizeof(*ai));
    ai->listen_fd = -1;
    ai->wake_pipe[0] = -1;
    ai->wake_pipe[1] = -1;

    ai->endpoint = params->endpoint;
    ai->controller = params->controller;
    ai->device_name = params->device_name;
    ai->serial = params->serial;
    ai->has_video = params->has_video;
    ai->has_control = params->has_control;

    static const struct sc_frame_sink_ops sink_ops = {
        .open = ai_frame_sink_open,
        .close = ai_frame_sink_close,
        .push = ai_frame_sink_push,
        .push_session = ai_frame_sink_push_session,
    };
    ai->frame_sink.ops = &sink_ops;

    if (!sc_mutex_init(&ai->frame_mutex)) {
        return false;
    }
    if (!sc_mutex_init(&ai->pending_mutex)) {
        sc_mutex_destroy(&ai->frame_mutex);
        return false;
    }
    if (!sc_cond_init(&ai->pending_cond)) {
        sc_mutex_destroy(&ai->pending_mutex);
        sc_mutex_destroy(&ai->frame_mutex);
        return false;
    }

    ai->latest_frame = av_frame_alloc();
    if (!ai->latest_frame) {
        LOG_OOM();
        goto err_sync;
    }

    if (pipe(ai->wake_pipe) != 0) {
        LOGE("AI IPC pipe() failed: %s", strerror(errno));
        goto err_sync;
    }
    (void) set_fd_cloexec(ai->wake_pipe[0]);
    (void) set_fd_cloexec(ai->wake_pipe[1]);
    (void) set_fd_nonblock(ai->wake_pipe[0]);
    (void) set_fd_nonblock(ai->wake_pipe[1]);

    char *host_or_path = NULL;
    uint16_t port = 0;
    if (!sc_ai_ipc_parse_endpoint(params->endpoint, &ai->is_unix,
                                  &host_or_path, &port)) {
        goto err_sync;
    }

    if (ai->is_unix) {
        ai->unix_path = host_or_path;
        ai->listen_fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (ai->listen_fd < 0) {
            LOGE("AI IPC socket(AF_UNIX) failed: %s", strerror(errno));
            goto err_sync;
        }
        (void) set_fd_cloexec(ai->listen_fd);
        (void) set_fd_nonblock(ai->listen_fd);

        unlink(ai->unix_path);
        struct sockaddr_un sun;
        memset(&sun, 0, sizeof(sun));
        sun.sun_family = AF_UNIX;
        memcpy(sun.sun_path, ai->unix_path, strlen(ai->unix_path) + 1);

        if (bind(ai->listen_fd, (struct sockaddr *) &sun, sizeof(sun)) != 0) {
            LOGE("AI IPC bind(%s) failed: %s", ai->unix_path, strerror(errno));
            goto err_sync;
        }
        (void) chmod(ai->unix_path, 0600);
        if (listen(ai->listen_fd, 16) != 0) {
            LOGE("AI IPC listen(%s) failed: %s", ai->unix_path, strerror(errno));
            goto err_sync;
        }
    } else {
        ai->listen_fd = socket(AF_INET, SOCK_STREAM, 0);
        if (ai->listen_fd < 0) {
            LOGE("AI IPC socket(AF_INET) failed: %s", strerror(errno));
            free(host_or_path);
            goto err_sync;
        }
        (void) set_fd_cloexec(ai->listen_fd);
        (void) set_fd_nonblock(ai->listen_fd);

        int one = 1;
        (void) setsockopt(ai->listen_fd, SOL_SOCKET, SO_REUSEADDR,
                          &one, sizeof(one));

        struct sockaddr_in sin;
        memset(&sin, 0, sizeof(sin));
        sin.sin_family = AF_INET;
        sin.sin_port = htons(port);
        inet_pton(AF_INET, host_or_path, &sin.sin_addr);
        free(host_or_path);

        if (bind(ai->listen_fd, (struct sockaddr *) &sin, sizeof(sin)) != 0) {
            LOGE("AI IPC bind failed: %s", strerror(errno));
            goto err_sync;
        }
        if (listen(ai->listen_fd, 16) != 0) {
            LOGE("AI IPC listen failed: %s", strerror(errno));
            goto err_sync;
        }
    }

    return true;

err_sync:
    sc_ai_ipc_destroy(ai);
    return false;
}

bool
sc_ai_ipc_start(struct sc_ai_ipc *ai) {
    LOGI("AI IPC listening on %s", ai->endpoint);
    if (!sc_thread_create(&ai->thread, run_ai_ipc, "scrcpy-ai-ipc", ai)) {
        LOGE("Could not start AI IPC thread");
        return false;
    }
    return true;
}

void
sc_ai_ipc_stop(struct sc_ai_ipc *ai) {
    sc_mutex_lock(&ai->pending_mutex);
    ai->stopped = true;
    sc_cond_broadcast(&ai->pending_cond);
    sc_mutex_unlock(&ai->pending_mutex);

    if (ai->wake_pipe[1] >= 0) {
        char b = 1;
        (void) write(ai->wake_pipe[1], &b, 1);
    }
}

void
sc_ai_ipc_join(struct sc_ai_ipc *ai) {
    sc_thread_join(&ai->thread, NULL);
}

void
sc_ai_ipc_destroy(struct sc_ai_ipc *ai) {
    if (ai->listen_fd >= 0) {
        close(ai->listen_fd);
        ai->listen_fd = -1;
    }
    if (ai->unix_path) {
        unlink(ai->unix_path);
        free(ai->unix_path);
        ai->unix_path = NULL;
    }
    if (ai->wake_pipe[0] >= 0) {
        close(ai->wake_pipe[0]);
        ai->wake_pipe[0] = -1;
    }
    if (ai->wake_pipe[1] >= 0) {
        close(ai->wake_pipe[1]);
        ai->wake_pipe[1] = -1;
    }
    for (int i = 0; i < SC_AI_MAX_PENDING; ++i) {
        free(ai->pending[i].json);
        ai->pending[i].json = NULL;
        ai->pending[i].active = false;
    }
    av_frame_free(&ai->latest_frame);
    sc_cond_destroy(&ai->pending_cond);
    sc_mutex_destroy(&ai->pending_mutex);
    sc_mutex_destroy(&ai->frame_mutex);
}

void
sc_ai_ipc_on_device_response(struct sc_ai_ipc *ai, uint32_t request_id,
                             bool ok, char *json) {
    sc_mutex_lock(&ai->pending_mutex);
    bool matched = false;
    for (int i = 0; i < SC_AI_MAX_PENDING; ++i) {
        if (ai->pending[i].active && ai->pending[i].id == request_id) {
            ai->pending[i].done = true;
            ai->pending[i].ok = ok;
            ai->pending[i].json = json;
            matched = true;
            sc_cond_broadcast(&ai->pending_cond);
            break;
        }
    }
    sc_mutex_unlock(&ai->pending_mutex);

    if (!matched) {
        free(json);
    }
}
