// Keep the AWDL interface (AirDrop, AirPlay…) down while the app is mirroring
//
// Every 524 ms, AWDL makes the Wi-Fi of the Mac leave its channel for some tens
// of milliseconds. During this time, nothing is received from the phone, so the
// animations stutter.
//
// Only root can bring the interface down, so this is a separate launch daemon,
// registered by the app if the user enables it (see awdl.m). It does nothing
// else, and has no parameter: the interface is down as long as at least one app
// is connected. If the app exits or crashes, then the connection is closed and
// the interface is up again.

#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <net/if.h>
#include <net/route.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <syslog.h>
#include <unistd.h>
#include <xpc/xpc.h>

#define SERVICE "local.scrcpy.mirroring.awdl"
#define CLIENT "local.scrcpy.mirroring"
#define INTERFACE "awdl0"

// The system may bring the interface up at any time. It is notified by a routing
// message, the timer is a fallback.
#define CHECK_INTERVAL_NS (2 * NSEC_PER_SEC)
// Do not fight more often than this if the system insists
#define REACTION_DELAY_NS (50 * NSEC_PER_MSEC)
// More than 10 seconds, otherwise launchd delays the next start
#define IDLE_EXIT_NS (15 * NSEC_PER_SEC)

// Everything runs on the main queue
static int ctl_fd;
static unsigned clients;
static dispatch_source_t route_source;
static dispatch_source_t timer;
static bool check_pending;

static int
set_interface_up(bool up) {
    struct ifreq req;
    memset(&req, 0, sizeof(req));
    strlcpy(req.ifr_name, INTERFACE, sizeof(req.ifr_name));
    if (ioctl(ctl_fd, SIOCGIFFLAGS, &req) == -1) {
        return errno;
    }
    if (!!(req.ifr_flags & IFF_UP) == up) {
        return 0;
    }
    req.ifr_flags ^= IFF_UP;
    if (ioctl(ctl_fd, SIOCSIFFLAGS, &req) == -1) {
        int err = errno;
        syslog(LOG_ERR, "Could not bring " INTERFACE " %s: %s",
               up ? "up" : "down", strerror(err));
        return err;
    }
    return 0;
}

static void
check_soon(void) {
    if (check_pending) {
        return;
    }
    check_pending = true;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, REACTION_DELAY_NS),
                   dispatch_get_main_queue(), ^{
        check_pending = false;
        if (clients) {
            set_interface_up(false);
        }
    });
}

static void
watch_interface(void) {
    int fd = socket(PF_ROUTE, SOCK_RAW, 0);
    if (fd != -1) {
        unsigned index = if_nametoindex(INTERFACE);
        route_source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0,
                                              dispatch_get_main_queue());
        dispatch_source_set_event_handler(route_source, ^{
            union {
                struct if_msghdr hdr;
                char data[2048];
            } msg;
            ssize_t r = read(fd, &msg, sizeof(msg));
            if (r >= (ssize_t) sizeof(msg.hdr)
                    && msg.hdr.ifm_type == RTM_IFINFO
                    && msg.hdr.ifm_index == index
                    && (msg.hdr.ifm_flags & IFF_UP)) {
                check_soon();
            }
        });
        dispatch_source_set_cancel_handler(route_source, ^{
            close(fd);
        });
        dispatch_resume(route_source);
    }

    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                   dispatch_get_main_queue());
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, CHECK_INTERVAL_NS,
                              CHECK_INTERVAL_NS / 4);
    dispatch_source_set_event_handler(timer, ^{
        set_interface_up(false);
    });
    dispatch_resume(timer);
}

static void
unwatch_interface(void) {
    if (route_source) {
        dispatch_source_cancel(route_source);
        dispatch_release(route_source);
        route_source = NULL;
    }
    dispatch_source_cancel(timer);
    dispatch_release(timer);
    timer = NULL;
}

static void
exit_if_idle(void) {
    // It will be started again on demand
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, IDLE_EXIT_NS),
                   dispatch_get_main_queue(), ^{
        if (!clients) {
            exit(0);
        }
    });
}

static int
add_client(void) {
    if (!clients++) {
        watch_interface();
    }
    return set_interface_up(false);
}

static void
remove_client(void) {
    if (!--clients) {
        unwatch_interface();
        // Always, even if it was already down before: it is up by default, and
        // it could have been left down by an instance which was killed
        set_interface_up(true);
        exit_if_idle();
    }
}

// Only accept the app signed by the same team as this helper
static char *
create_client_requirement(void) {
    char *result = NULL;
    SecCodeRef self = NULL;
    SecStaticCodeRef code = NULL;
    CFDictionaryRef info = NULL;
    if (SecCodeCopySelf(kSecCSDefaultFlags, &self) == errSecSuccess
            && SecCodeCopyStaticCode(self, kSecCSDefaultFlags, &code)
                == errSecSuccess
            && SecCodeCopySigningInformation(code, kSecCSSigningInformation,
                                             &info) == errSecSuccess) {
        CFStringRef team = CFDictionaryGetValue(info,
                                                kSecCodeInfoTeamIdentifier);
        char buf[32];
        if (team && CFStringGetCString(team, buf, sizeof(buf),
                                       kCFStringEncodingUTF8)) {
            asprintf(&result,
                     "identifier \"" CLIENT "\" and anchor apple generic "
                     "and certificate leaf[subject.OU] = \"%s\"", buf);
        }
    }
    if (info) {
        CFRelease(info);
    }
    if (code) {
        CFRelease(code);
    }
    if (self) {
        CFRelease(self);
    }
    return result;
}

static void
accept_client(xpc_connection_t peer, const char *requirement) {
    if (xpc_connection_set_peer_code_signing_requirement(peer, requirement)) {
        xpc_connection_cancel(peer);
        return;
    }

    __block bool added = false;
    xpc_connection_set_target_queue(peer, dispatch_get_main_queue());
    xpc_connection_set_event_handler(peer, ^(xpc_object_t event) {
        if (xpc_get_type(event) == XPC_TYPE_DICTIONARY) {
            // Any message (its sender has been checked) means "down, please"
            int err = 0;
            if (!added) {
                added = true;
                err = add_client();
            }
            xpc_object_t reply = xpc_dictionary_create_reply(event);
            if (reply) {
                xpc_dictionary_set_int64(reply, "error", err);
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
            }
        } else if (event == XPC_ERROR_CONNECTION_INVALID) {
            if (added) {
                added = false;
                remove_client();
            }
        } else {
            // Including a peer which does not match the requirement
            xpc_connection_cancel(peer);
        }
    });
    xpc_connection_resume(peer);
}

int
main(void) {
    openlog("awdl-helper", LOG_PID, LOG_DAEMON);

    ctl_fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (ctl_fd == -1) {
        syslog(LOG_ERR, "socket: %s", strerror(errno));
        return 1;
    }

    char *requirement = create_client_requirement();
    if (!requirement) {
        syslog(LOG_ERR, "Not signed by a team, no client could be trusted");
        return 1;
    }

    signal(SIGTERM, SIG_IGN);
    dispatch_source_t term =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0,
                               dispatch_get_main_queue());
    dispatch_source_set_event_handler(term, ^{
        if (clients) {
            set_interface_up(true);
        }
        exit(0);
    });
    dispatch_resume(term);

    xpc_connection_t listener =
        xpc_connection_create_mach_service(SERVICE, dispatch_get_main_queue(),
                                           XPC_CONNECTION_MACH_SERVICE_LISTENER);
    xpc_connection_set_event_handler(listener, ^(xpc_object_t event) {
        if (xpc_get_type(event) == XPC_TYPE_CONNECTION) {
            accept_client(event, requirement);
        } else if (event == XPC_ERROR_CONNECTION_INVALID) {
            syslog(LOG_ERR, "Not started by launchd");
            exit(1);
        }
    });
    xpc_connection_resume(listener);

    exit_if_idle();
    dispatch_main();
}
