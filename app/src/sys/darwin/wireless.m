#include "wireless.h"

#import <Foundation/Foundation.h>

#include <arpa/inet.h>
#include <dns_sd.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include "adb/adb.h"
#include "util/log.h"

#define SERVICE_TYPE "_adb-tls-connect._tcp"
#define SEARCH_DURATION 12.0
// Opened by the companion app while the phone hotspot is on
#define HOTSPOT_PORT 5555
#define HOTSPOT_INTERVAL 2.0

// Set by the server thread, read by the main thread once it is joined
static NSString *connected_serial;
// Copied, because sc_adb_get_executable() is only valid while the server exists
static NSString *adb_path;
// A phone was found on the network, its port is open, but it refused the
// connection
static atomic_bool rejected;

static NSUserDefaults *
prefs(void) {
    return [[NSUserDefaults alloc] initWithSuiteName:@"scrcpy.mirror"];
}

static NSString *
run_task(NSString *path, NSArray<NSString *> *args, NSTimeInterval timeout) {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:path];
    task.arguments = args;
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:NULL]) {
        return @"";
    }
    // "adb connect" may block for a long time if the host does not respond
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, timeout * NSEC_PER_SEC),
                   dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        if (task.running) {
            [task terminate];
        }
    });
    NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    return [[NSString alloc] initWithData:data
                                 encoding:NSUTF8StringEncoding] ?: @"";
}

static NSString *
run_adb(NSArray<NSString *> *args, NSTimeInterval timeout) {
    return run_task(@"/usr/bin/env",
                    [@[adb_path] arrayByAddingObjectsFromArray:args], timeout);
}

static NSArray<NSString *> *
list_ready_devices(void) {
    NSMutableArray *serials = [NSMutableArray array];
    NSString *out = run_adb(@[@"devices"], 5);
    for (NSString *line in [out componentsSeparatedByString:@"\n"]) {
        NSArray *columns = [line componentsSeparatedByString:@"\t"];
        if (columns.count == 2 && [columns[1] isEqualToString:@"device"]) {
            [serials addObject:columns[0]];
        }
    }
    return serials;
}

static BOOL
is_emulator(NSString *serial) {
    return [serial hasPrefix:@"emulator-"];
}

static BOOL
has_physical_device(NSArray<NSString *> *serials) {
    for (NSString *serial in serials) {
        if (!is_emulator(serial)) {
            return YES;
        }
    }
    return NO;
}

// The host of "ip:port" (the port of wireless debugging changes)
static NSString *
host_of(NSString *serial) {
    NSRange colon = [serial rangeOfString:@":" options:NSBackwardsSearch];
    return colon.location == NSNotFound ? nil
                                        : [serial substringToIndex:colon.location];
}

// The device chosen in the settings (or the last one mirrored), else the only
// one. The emulators are ignored, unless chosen explicitly.
static NSString *
choose_device(NSArray<NSString *> *ready) {
    NSString *preferred = [prefs() stringForKey:@"device"];
    if (preferred) {
        if ([ready containsObject:preferred]) {
            return preferred;
        }
        NSString *host = host_of(preferred);
        for (NSString *serial in ready) {
            if (host && [host_of(serial) isEqualToString:host]) {
                return serial;
            }
        }
    }
    NSMutableArray *candidates = [NSMutableArray array];
    for (NSString *serial in ready) {
        if (!is_emulator(serial) || [preferred isEqualToString:serial]) {
            [candidates addObject:serial];
        }
    }
    if (candidates.count == 1) {
        return candidates[0];
    }
    if (!candidates.count && ready.count == 1 && !preferred) {
        // Only an emulator, and no device was ever mirrored
        return ready[0];
    }
    return nil;
}

// Process the results of a DNS-SD request, until done() returns true
static void
process(DNSServiceRef ref, NSTimeInterval duration, BOOL (^done)(void)) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:duration];
    struct pollfd fd = {.fd = DNSServiceRefSockFD(ref), .events = POLLIN};
    while (!done()) {
        NSTimeInterval left = end.timeIntervalSinceNow;
        if (left <= 0) {
            break;
        }
        int r = poll(&fd, 1, MIN(left, 0.2) * 1000);
        if (r < 0 || (r > 0 && DNSServiceProcessResult(ref))) {
            break;
        }
    }
}

static void DNSSD_API
on_browse(DNSServiceRef ref, DNSServiceFlags flags, uint32_t itf,
          DNSServiceErrorType error, const char *name, const char *type,
          const char *domain, void *userdata) {
    (void) ref;
    (void) itf;
    (void) type;
    (void) domain;
    NSMutableOrderedSet *names = (__bridge NSMutableOrderedSet *) userdata;
    NSString *string = error ? nil : @(name);
    if (string) {
        if (flags & kDNSServiceFlagsAdd) {
            [names addObject:string];
        } else {
            [names removeObject:string];
        }
    }
}

struct resolved {
    char host[kDNSServiceMaxDomainName];
    uint16_t port;
    char ip[INET_ADDRSTRLEN];
};

static void DNSSD_API
on_resolve(DNSServiceRef ref, DNSServiceFlags flags, uint32_t itf,
           DNSServiceErrorType error, const char *fullname, const char *host,
           uint16_t port, uint16_t txt_len, const unsigned char *txt,
           void *userdata) {
    (void) ref;
    (void) flags;
    (void) itf;
    (void) fullname;
    (void) txt_len;
    (void) txt;
    struct resolved *r = userdata;
    if (!error) {
        strlcpy(r->host, host, sizeof(r->host));
        r->port = ntohs(port);
    }
}

static void DNSSD_API
on_address(DNSServiceRef ref, DNSServiceFlags flags, uint32_t itf,
           DNSServiceErrorType error, const char *host,
           const struct sockaddr *addr, uint32_t ttl, void *userdata) {
    (void) ref;
    (void) flags;
    (void) itf;
    (void) host;
    (void) ttl;
    struct resolved *r = userdata;
    if (!error && addr && addr->sa_family == AF_INET) {
        inet_ntop(AF_INET, &((const struct sockaddr_in *) addr)->sin_addr,
                  r->ip, sizeof(r->ip));
    }
}

// Return "ip:port"
static NSString *
resolve(NSString *name) {
    __block struct resolved r = {0};
    struct resolved *data = &r;
    DNSServiceRef ref;
    if (DNSServiceResolve(&ref, 0, 0, name.UTF8String, SERVICE_TYPE, "local.",
                          on_resolve, data)) {
        return nil;
    }
    process(ref, 2, ^BOOL { return data->port != 0; });
    DNSServiceRefDeallocate(ref);
    if (!r.port) {
        return nil;
    }

    if (DNSServiceGetAddrInfo(&ref, 0, 0, kDNSServiceProtocol_IPv4, r.host,
                              on_address, data)) {
        return nil;
    }
    process(ref, 2, ^BOOL { return data->ip[0] != '\0'; });
    DNSServiceRefDeallocate(ref);
    if (!r.ip[0]) {
        return nil;
    }
    return [NSString stringWithFormat:@"%s:%u", r.ip, r.port];
}

static BOOL
is_port_open(NSString *ip, uint16_t port, int timeout_ms);

static BOOL
connect_address(NSString *address) {
    run_adb(@[@"connect", address], 5);
    if (![list_ready_devices() containsObject:address]) {
        NSString *port = [address componentsSeparatedByString:@":"].lastObject;
        rejected = is_port_open(host_of(address), port.intValue, 500);
        LOGW("Could not connect to %s", address.UTF8String);
        // Do not keep retrying in background
        run_adb(@[@"disconnect", address], 2);
        return NO;
    }
    connected_serial = address;
    return YES;
}

// The services are named "adb-<serial>-<random>". The random part may change
// when the phone restarts, so only compare the serial.
static BOOL
is_same_phone(NSString *name, NSString *known) {
    if ([name isEqualToString:known]) {
        return YES;
    }
    NSRange dash = [known rangeOfString:@"-" options:NSBackwardsSearch];
    if (dash.location == NSNotFound || dash.location <= strlen("adb-")
            || ![known hasPrefix:@"adb-"]) {
        return NO;
    }
    NSUInteger prefix = NSMaxRange(dash);
    return [name hasPrefix:[known substringToIndex:prefix]]
        && [name rangeOfString:@"-" options:NSBackwardsSearch].location
               == dash.location;
}

static BOOL
try_connect(NSString *name) {
    NSString *address = resolve(name);
    if (!address) {
        return NO;
    }
    LOGI("Device found on the local network: %s", address.UTF8String);
    if (!connect_address(address)) {
        return NO;
    }
    [prefs() setObject:name forKey:@"service"];
    return YES;
}

// A phone hotspot is the default gateway, with a private IPv4 address
static NSString *
default_gateway(void) {
    NSString *out = run_task(@"/sbin/route", @[@"-n", @"get", @"default"], 2);
    for (NSString *line in [out componentsSeparatedByString:@"\n"]) {
        NSString *trimmed = [line stringByTrimmingCharactersInSet:
                                NSCharacterSet.whitespaceCharacterSet];
        if (![trimmed hasPrefix:@"gateway:"]) {
            continue;
        }
        NSString *ip = [[trimmed substringFromIndex:8]
            stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceCharacterSet];
        struct in_addr addr;
        if (inet_pton(AF_INET, ip.UTF8String, &addr) != 1) {
            return nil;
        }
        uint32_t a = ntohl(addr.s_addr);
        BOOL private = (a >> 24) == 10 || (a >> 20) == 0xAC1
                    || (a >> 16) == 0xC0A8;
        return private ? ip : nil;
    }
    return nil;
}

static BOOL
is_port_open(NSString *ip, uint16_t port, int timeout_ms) {
    struct sockaddr_in addr = {
        .sin_family = AF_INET,
        .sin_port = htons(port),
    };
    if (inet_pton(AF_INET, ip.UTF8String, &addr.sin_addr) != 1) {
        return NO;
    }
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        return NO;
    }
    fcntl(fd, F_SETFL, O_NONBLOCK);
    BOOL open = NO;
    if (!connect(fd, (struct sockaddr *) &addr, sizeof(addr))) {
        open = YES;
    } else if (errno == EINPROGRESS) {
        struct pollfd p = {.fd = fd, .events = POLLOUT};
        if (poll(&p, 1, timeout_ms) == 1) {
            int error = 0;
            socklen_t len = sizeof(error);
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &len);
            open = !error;
        }
    }
    close(fd);
    return open;
}

// Mirroring over the phone hotspot, without Wi-Fi: wireless debugging is
// unavailable, but the companion app makes adbd listen on a fixed port (only
// for the hotspot clients)
static BOOL
try_hotspot(void) {
    NSString *gateway = default_gateway();
    if (!gateway || !is_port_open(gateway, HOTSPOT_PORT, 500)) {
        return NO;
    }
    NSString *address =
        [NSString stringWithFormat:@"%@:%d", gateway, HOTSPOT_PORT];
    LOGI("Phone hotspot found: %s", address.UTF8String);
    return connect_address(address);
}

char *
sc_wireless_find_device(bool (*is_interrupted)(void *userdata),
                        void *userdata) {
    @autoreleasepool {
        if (!adb_path) {
            // Once: sc_wireless_diagnose() may be running
            adb_path = @(sc_adb_get_executable());
        }
        rejected = NO;
        NSArray *ready = list_ready_devices();
        NSString *chosen = choose_device(ready);
        if (chosen) {
            return strdup(chosen.UTF8String);
        }
        if (has_physical_device(ready)) {
            // Several devices, none of them chosen: the user must select one
            // (in the settings)
            return NULL;
        }

        if (try_hotspot()) {
            return strdup(connected_serial.UTF8String);
        }

        NSMutableOrderedSet<NSString *> *names = [NSMutableOrderedSet orderedSet];
        DNSServiceRef ref;
        DNSServiceErrorType error =
            DNSServiceBrowse(&ref, 0, 0, SERVICE_TYPE, "local.", on_browse,
                             (__bridge void *) names);
        if (error) {
            LOGW("Could not search devices on the local network: %d",
                 (int) error);
            return NULL;
        }

        LOGI("Searching the device on the local network...");
        // Once a device is known, do not try to connect to the others
        NSString *known = [prefs() stringForKey:@"service"];
        NSMutableSet *failed = [NSMutableSet set];
        __block NSString *candidate;
        NSDate *end = [NSDate dateWithTimeIntervalSinceNow:SEARCH_DURATION];
        while (!connected_serial && end.timeIntervalSinceNow > 0
                && !is_interrupted(userdata)) {
            candidate = nil;
            // The phone may open its hotspot port in the meantime
            NSTimeInterval wait =
                MIN(end.timeIntervalSinceNow, HOTSPOT_INTERVAL);
            process(ref, wait, ^BOOL {
                for (NSString *name in names) {
                    if (![failed containsObject:name]
                            && (!known || is_same_phone(name, known))) {
                        candidate = name;
                        break;
                    }
                }
                return candidate || is_interrupted(userdata);
            });
            if (candidate && !is_interrupted(userdata)
                    && !try_connect(candidate)) {
                if (known) {
                    // The published port may be outdated, or this may be the
                    // previous name of the phone, still in the mDNS cache: try
                    // the others first
                    if ([names containsObject:candidate]) {
                        [names removeObject:candidate];
                        [names addObject:candidate];
                    }
                    [NSThread sleepForTimeInterval:1];
                } else {
                    [failed addObject:candidate];
                }
            } else if (!candidate && !is_interrupted(userdata)) {
                try_hotspot();
            }
        }
        DNSServiceRefDeallocate(ref);

        return connected_serial ? strdup(connected_serial.UTF8String) : NULL;
    }
}

// To the last address of the phone
static BOOL
is_reachable(NSString *ip) {
    // Several requests: the phone may be sleeping
    NSString *out = run_task(@"/sbin/ping", @[@"-c", @"4", @"-i", @"0.5",
                                              @"-t", @"3", @"-o", ip], 4);
    return [out containsString:@"bytes from"];
}

enum sc_wireless_problem
sc_wireless_diagnose(void) {
    @autoreleasepool {
        if (!adb_path) {
            return SC_WIRELESS_PROBLEM_UNKNOWN;
        }
        NSString *preferred = [prefs() stringForKey:@"device"];
        NSString *out = run_adb(@[@"devices"], 5);
        NSArray *ready = list_ready_devices();
        if (choose_device(ready)) {
            // The connection failed for another reason
            return SC_WIRELESS_PROBLEM_UNKNOWN;
        }
        if (has_physical_device(ready)) {
            return SC_WIRELESS_PROBLEM_SEVERAL_DEVICES;
        }
        if ([out containsString:@"\tunauthorized"]) {
            return SC_WIRELESS_PROBLEM_UNAUTHORIZED;
        }
        if (rejected) {
            return SC_WIRELESS_PROBLEM_NOT_PAIRED;
        }
        if (!preferred) {
            return SC_WIRELESS_PROBLEM_NO_DEVICE;
        }
        NSString *ip = host_of(preferred);
        struct in_addr addr;
        if (!ip || inet_pton(AF_INET, ip.UTF8String, &addr) != 1) {
            // Mirrored over USB
            return SC_WIRELESS_PROBLEM_UNKNOWN;
        }
        if (is_reachable(ip)) {
            return SC_WIRELESS_PROBLEM_DEBUGGING_DISABLED;
        }
        NSString *route = run_task(@"/sbin/route", @[@"-n", @"get", @"default"],
                                   2);
        if (![route containsString:@"interface:"]) {
            return SC_WIRELESS_PROBLEM_OFFLINE;
        }
        return SC_WIRELESS_PROBLEM_PHONE_UNREACHABLE;
    }
}

void
sc_wireless_disconnect(void) {
    @autoreleasepool {
        if (connected_serial) {
            run_adb(@[@"disconnect", connected_serial], 2);
            connected_serial = nil;
        }
    }
}
