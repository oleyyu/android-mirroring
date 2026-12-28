#include "awdl.h"

#import <Security/Security.h>
#import <ServiceManagement/ServiceManagement.h>

#include <xpc/xpc.h>

#include "util/log.h"

#define SERVICE "local.scrcpy.mirroring.awdl"
#define RETRY_DELAY (3 * NSEC_PER_SEC)

static SMAppService *
service(void) {
    return [SMAppService daemonServiceWithPlistName:@SERVICE ".plist"];
}

// The helper refuses the clients which are not signed by the same team
static BOOL
is_signed_by_team(void) {
    static BOOL result;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SecStaticCodeRef code = NULL;
        CFDictionaryRef info = NULL;
        CFURLRef url = (__bridge CFURLRef) NSBundle.mainBundle.bundleURL;
        if (NSBundle.mainBundle.bundleIdentifier
                && SecStaticCodeCreateWithPath(url, kSecCSDefaultFlags, &code)
                    == errSecSuccess
                && SecCodeCopySigningInformation(code, kSecCSSigningInformation,
                                                 &info) == errSecSuccess) {
            result = CFDictionaryContainsKey(info, kSecCodeInfoTeamIdentifier);
        }
        if (info) {
            CFRelease(info);
        }
        if (code) {
            CFRelease(code);
        }
    });
    return result;
}

SCAwdlStatus
sc_awdl_status(void) {
    if (!is_signed_by_team()) {
        return SCAwdlUnavailable;
    }
    switch (service().status) {
        case SMAppServiceStatusEnabled:
            return SCAwdlEnabled;
        case SMAppServiceStatusRequiresApproval:
            return SCAwdlNeedsApproval;
        default:
            // SMAppServiceStatusNotFound if it has never been registered
            return SCAwdlDisabled;
    }
}

SCAwdlStatus
sc_awdl_enable(void) {
    SCAwdlStatus status = sc_awdl_status();
    if (status != SCAwdlDisabled) {
        return status;
    }
    NSError *error;
    if (![service() registerAndReturnError:&error]) {
        // Also the case if the user must approve it
        LOGD("AWDL helper: %s", error.localizedDescription.UTF8String);
    }
    status = sc_awdl_status();
    if (status == SCAwdlDisabled) {
        LOGW("Could not register the AWDL helper: %s",
             error.localizedDescription.UTF8String);
    }
    return status;
}

void
sc_awdl_disable(void) {
    if (sc_awdl_status() < SCAwdlNeedsApproval) {
        return;
    }
    [service() unregisterWithCompletionHandler:^(NSError *error) {
        if (error) {
            LOGW("Could not unregister the AWDL helper: %s",
                 error.localizedDescription.UTF8String);
        }
    }];
}

void
sc_awdl_open_system_settings(void) {
    [SMAppService openSystemSettingsLoginItems];
}

/* Connection to the helper (on the main thread) */

static BOOL holding;
static xpc_connection_t connection;

static void
connect_to_helper(void);

static void
retry_later(void) {
    static BOOL scheduled;
    if (scheduled) {
        return;
    }
    scheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, RETRY_DELAY),
                   dispatch_get_main_queue(), ^{
        scheduled = NO;
        if (holding && !connection) {
            connect_to_helper();
        }
    });
}

static void
send_hold(xpc_connection_t conn) {
    // The content does not matter
    xpc_object_t msg = xpc_dictionary_create(NULL, NULL, 0);
    xpc_connection_send_message_with_reply(conn, msg, dispatch_get_main_queue(),
                                           ^(xpc_object_t reply) {
        if (xpc_get_type(reply) != XPC_TYPE_DICTIONARY) {
            // Handled by the event handler
            return;
        }
        int64_t err = xpc_dictionary_get_int64(reply, "error");
        if (err) {
            LOGW("Could not pause AWDL: %s", strerror((int) err));
        } else {
            LOGI("AirDrop paused while mirroring");
        }
    });
}

static void
connect_to_helper(void) {
    if (service().status != SMAppServiceStatusEnabled) {
        // Not approved yet
        retry_later();
        return;
    }

    xpc_connection_t conn =
        xpc_connection_create_mach_service(SERVICE, dispatch_get_main_queue(),
                                           XPC_CONNECTION_MACH_SERVICE_PRIVILEGED);
    connection = conn;
    __weak xpc_connection_t weak_conn = conn;
    xpc_connection_set_event_handler(conn, ^(xpc_object_t event) {
        xpc_connection_t strong = weak_conn;
        if (!strong || strong != connection) {
            // Already released
            return;
        }
        if (xpc_get_type(event) == XPC_TYPE_ERROR) {
            // The helper has exited, or has just been disabled by the user
            connection = nil;
            xpc_connection_cancel(strong);
            retry_later();
        }
    });
    xpc_connection_resume(conn);
    send_hold(conn);
}

void
sc_awdl_hold(BOOL hold) {
    if (hold == holding) {
        return;
    }
    holding = hold;
    if (!hold) {
        if (connection) {
            // The helper restores AWDL
            xpc_connection_t conn = connection;
            connection = nil;
            xpc_connection_cancel(conn);
            LOGI("AirDrop available again");
        }
    } else if (sc_awdl_status() != SCAwdlUnavailable) {
        connect_to_helper();
    }
}
