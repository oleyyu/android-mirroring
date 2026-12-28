#include "ai_ipc_endpoint.h"

#include <ctype.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef _WIN32
# include <arpa/inet.h>
# include <sys/un.h>
#endif

#include "util/log.h"
#include "util/str.h"

static bool
is_all_digits(const char *s) {
    if (!*s) {
        return false;
    }
    for (const char *p = s; *p; ++p) {
        if (!isdigit((unsigned char) *p)) {
            return false;
        }
    }
    return true;
}

bool
sc_ai_ipc_parse_endpoint(const char *endpoint, bool *is_unix, char **host_or_path,
                           uint16_t *port) {
    if (!endpoint || !*endpoint) {
        LOGE("AI IPC endpoint must not be empty");
        return false;
    }

    if (!strncmp(endpoint, "unix:", 5) || endpoint[0] == '/'
            || !strncmp(endpoint, "./", 2)) {
        const char *path = !strncmp(endpoint, "unix:", 5) ? endpoint + 5
                                                          : endpoint;
        if (!*path) {
            LOGE("Empty Unix socket path in --ai-ipc");
            return false;
        }
#ifndef _WIN32
        struct sockaddr_un dummy;
        if (strlen(path) >= sizeof(dummy.sun_path)) {
            LOGE("Unix socket path too long (max %zu bytes): %s",
                 sizeof(dummy.sun_path) - 1, path);
            return false;
        }
        *is_unix = true;
        *host_or_path = strdup(path);
        if (!*host_or_path) {
            LOG_OOM();
            return false;
        }
        *port = 0;
        return true;
#else
        (void) path;
        LOGE("Unix sockets are not supported on Windows; use host:port");
        return false;
#endif
    }

    const char *colon = strrchr(endpoint, ':');
    const char *host_str = "127.0.0.1";
    const char *port_str = NULL;
    char *host_buf = NULL;

    if (colon) {
        size_t host_len = (size_t) (colon - endpoint);
        if (host_len > 0) {
            host_buf = malloc(host_len + 1);
            if (!host_buf) {
                LOG_OOM();
                return false;
            }
            memcpy(host_buf, endpoint, host_len);
            host_buf[host_len] = '\0';
            if (!strcmp(host_buf, "localhost")) {
                free(host_buf);
                host_buf = strdup("127.0.0.1");
                if (!host_buf) {
                    LOG_OOM();
                    return false;
                }
            }
            host_str = host_buf;
        }
        port_str = colon + 1;
    } else if (is_all_digits(endpoint)) {
        port_str = endpoint;
    } else {
        LOGE("Invalid --ai-ipc endpoint '%s' (expected /path.sock, "
             "unix:/path.sock, or 127.0.0.1:port)", endpoint);
        return false;
    }

    long parsed_port = 0;
    if (!sc_str_parse_integer(port_str, &parsed_port)
            || parsed_port <= 0 || parsed_port > 65535) {
        LOGE("Invalid TCP port in --ai-ipc: %s", port_str);
        free(host_buf);
        return false;
    }

#ifndef _WIN32
    struct in_addr addr;
    if (inet_pton(AF_INET, host_str, &addr) != 1) {
        LOGE("Invalid IPv4 host in --ai-ipc: %s", host_str);
        free(host_buf);
        return false;
    }
#endif

    *is_unix = false;
    *host_or_path = host_buf ? host_buf : strdup(host_str);
    if (!*host_or_path) {
        LOG_OOM();
        return false;
    }
    *port = (uint16_t) parsed_port;
    return true;
}
