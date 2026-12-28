#include "mirror_settings.h"

#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>
#import <Security/Security.h>

#include <stdlib.h>
#include <string.h>

#include "awdl.h"
#include "mirror_ui.h"
#include "util/log.h"
#include "options.h"

#define SUITE @"scrcpy.mirror"
#define PROJECT_URL @"https://github.com/oleyyu/android-mirroring"
#define UPSTREAM_URL @"https://github.com/Genymobile/scrcpy"

// The settings which need a new connection (all but "screenOff",
// "alwaysOnTop" and the folders)
static NSArray<NSString *> *
option_keys(void) {
    return @[@"stayAwake", @"powerOffOnClose", @"alwaysOnTop", @"showTouches",
             @"maxSize", @"maxFps", @"videoBitRate", @"videoCodec", @"hwdec",
             @"sound", @"keyboard", @"clipboardSync", @"phoneFolder",
             @"rootMode"];
}

static NSArray<NSString *> *
all_keys(void) {
    return [option_keys() arrayByAddingObjectsFromArray:
               @[@"screenOff", @"macFolder", @"trackpadScroll",
                 @"idleTimeout", @"pauseOnLock", @"unlockPanel",
                 @"unlockAutoTouchId", @"pauseAwdl"]];
}

// The options with another default value than in scrcpy
static NSArray<NSString *> *
mirror_defaults(void) {
    return @[@"powerOffOnClose", @"maxSize", @"maxFps", @"videoBitRate"];
}

static NSString *
tr(NSString *en, NSString *zh) {
    static BOOL chinese;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        chinese = [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"];
    });
    return chinese ? zh : en;
}

NSUserDefaults *
sc_settings_prefs(void) {
    static NSUserDefaults *defaults;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        defaults = [[NSUserDefaults alloc] initWithSuiteName:SUITE];
        // The default values of scrcpy (only displayed, never applied)
        [defaults registerDefaults:@{
            @"screenOff": @NO,
            @"stayAwake": @NO,
            @"powerOffOnClose": @YES,
            @"alwaysOnTop": @NO,
            @"showTouches": @NO,
            // -1 for automatic (see sc_mirror_ui_resolve_video()), 0 for no limit
            @"maxSize": @-1,
            @"maxFps": @-1,
            @"videoBitRate": @-1,
            @"videoCodec": @"h264",
            @"hwdec": @YES,
            @"sound": @"mac",
            @"keyboard": @"sdk",
            @"clipboardSync": @YES,
            @"trackpadScroll": @"swipe",
            // Of the mirror UI (applied, not options of scrcpy)
            @"idleTimeout": @5, // minutes, 0 to never pause
            @"pauseOnLock": @YES,
            @"pauseAwdl": @NO, // it must be approved by the user
            @"rootMode": @NO,
            @"unlockPanel": @YES,
            @"unlockAutoTouchId": @YES,
            @"phoneFolder": @"/sdcard/Download",
        }];
    });
    return defaults;
}

/* ---- Folders ---- */

static NSArray<NSArray *> *
phone_folders(void) {
    return @[
        @[tr(@"Downloads", @"下载"), @"/sdcard/Download"],
        @[tr(@"Documents", @"文档"), @"/sdcard/Documents"],
        @[tr(@"Pictures", @"图片"), @"/sdcard/Pictures"],
        @[tr(@"Movies", @"影片"), @"/sdcard/Movies"],
        @[tr(@"Music", @"音乐"), @"/sdcard/Music"],
    ];
}

NSString *
sc_settings_phone_folder(void) {
    // Only the known folders, so that the path is safe in a shell command
    NSString *folder = [sc_settings_prefs() stringForKey:@"phoneFolder"];
    for (NSArray *f in phone_folders()) {
        if ([f[1] isEqualToString:folder]) {
            return folder;
        }
    }
    return @"/sdcard/Download";
}

NSString *
sc_settings_phone_folder_name(void) {
    NSString *folder = sc_settings_phone_folder();
    for (NSArray *f in phone_folders()) {
        if ([f[1] isEqualToString:folder]) {
            return f[0];
        }
    }
    return folder.lastPathComponent;
}

NSURL *
sc_settings_mac_folder(void) {
    NSString *path = [sc_settings_prefs() stringForKey:@"macFolder"];
    BOOL dir;
    if (path && [NSFileManager.defaultManager fileExistsAtPath:path
                                                  isDirectory:&dir] && dir) {
        return [NSURL fileURLWithPath:path isDirectory:YES];
    }
    return [NSFileManager.defaultManager URLsForDirectory:NSDownloadsDirectory
                                                inDomains:NSUserDomainMask]
        .firstObject;
}

/* ---- Options ---- */

static void
apply(struct scrcpy_options *o, NSString *key, NSUserDefaults *p) {
    if ([key isEqualToString:@"stayAwake"]) {
        o->stay_awake = [p boolForKey:key];
    } else if ([key isEqualToString:@"powerOffOnClose"]) {
        o->power_off_on_close = [p boolForKey:key];
    } else if ([key isEqualToString:@"alwaysOnTop"]) {
        o->always_on_top = [p boolForKey:key];
    } else if ([key isEqualToString:@"showTouches"]) {
        o->show_touches = [p boolForKey:key];
    } else if ([key isEqualToString:@"maxSize"]) {
        NSInteger size = [p integerForKey:key];
        o->max_size = size < 0 ? SC_MIRROR_UI_AUTO_MAX_SIZE
                    : size < UINT16_MAX ? (uint16_t) size : 0;
    } else if ([key isEqualToString:@"maxFps"]) {
        // The options keep a pointer: a static buffer
        static char fps[16];
        NSInteger value = [p integerForKey:key];
        if (value < 0) {
            o->max_fps = SC_MIRROR_UI_AUTO_MAX_FPS;
        } else if (value > 0 && value <= 1000) {
            snprintf(fps, sizeof(fps), "%d", (int) value);
            o->max_fps = fps;
        } else {
            o->max_fps = NULL;
        }
    } else if ([key isEqualToString:@"videoBitRate"]) {
        NSInteger mbps = [p integerForKey:key];
        o->video_bit_rate = mbps < 0 ? SC_MIRROR_UI_AUTO_BIT_RATE
                          : mbps <= 200 ? (uint32_t) mbps * 1000000 : 0;
    } else if ([key isEqualToString:@"videoCodec"]) {
        NSString *codec = [p stringForKey:key];
        o->video_codec = [codec isEqualToString:@"h265"] ? SC_CODEC_H265
                       : [codec isEqualToString:@"av1"] ? SC_CODEC_AV1
                       : SC_CODEC_H264;
    } else if ([key isEqualToString:@"hwdec"]) {
        o->hwdec_mode = [p boolForKey:key] ? SC_HWDEC_MODE_AUTO
                                           : SC_HWDEC_MODE_DISABLED;
    } else if ([key isEqualToString:@"sound"]) {
        // Always a valid combination (see scrcpy_parse_args())
        NSString *sound = [p stringForKey:key];
        o->audio = ![sound isEqualToString:@"off"];
        o->audio_dup = [sound isEqualToString:@"both"];
        o->audio_source = o->audio_dup ? SC_AUDIO_SOURCE_PLAYBACK
                        : [sound isEqualToString:@"mic"] ? SC_AUDIO_SOURCE_MIC
                        : SC_AUDIO_SOURCE_OUTPUT;
    } else if ([key isEqualToString:@"keyboard"]) {
        o->keyboard_input_mode = [[p stringForKey:key] isEqualToString:@"uhid"]
                               ? SC_KEYBOARD_INPUT_MODE_UHID
                               : SC_KEYBOARD_INPUT_MODE_SDK;
    } else if ([key isEqualToString:@"clipboardSync"]) {
        o->clipboard_autosync = [p boolForKey:key];
    } else if ([key isEqualToString:@"rootMode"]) {
        o->root = [p boolForKey:key];
    } else if ([key isEqualToString:@"phoneFolder"]) {
        static char *target;
        free(target);
        target = strdup([sc_settings_phone_folder()
                            stringByAppendingString:@"/"].UTF8String);
        o->push_target = target;
    }
}

void
sc_mirror_settings_apply(struct scrcpy_options *opts, bool changed_only) {
    @autoreleasepool {
        static NSDictionary *applied;
        NSUserDefaults *p = sc_settings_prefs();
        // Only the values set explicitly (not the registered defaults)
        NSDictionary *stored =
            [NSUserDefaults.standardUserDefaults persistentDomainForName:SUITE];
        NSMutableDictionary *current = [NSMutableDictionary dictionary];
        for (NSString *key in option_keys()) {
            id value = stored[key];
            if (value) {
                current[key] = value;
            }
        }

        if (!changed_only || applied) {
            for (NSString *key in option_keys()) {
                id value = current[key];
                if (changed_only) {
                    id old = applied[key];
                    if (value == old || [value isEqual:old]) {
                        continue;
                    }
                    // Reset: the default value is applied
                } else if (!value && ![mirror_defaults() containsObject:key]) {
                    continue;
                }
                apply(opts, key, p);
            }
        }
        if (!changed_only) {
            // Display the frames at a regular pace: they are captured at regular
            // intervals, but over Wi-Fi they are received a few milliseconds
            // early or late, so some of them would be skipped, and others
            // displayed twice
            opts->video_buffer = SC_TICK_FROM_MS(10);
            // By default, there is a key frame every 10 seconds. It is not
            // necessary (nothing is lost over TCP), and it is up to 50 times
            // larger than the other frames, so the next ones are late.
            opts->video_codec_options = "i-frame-interval:int=3600";
        }
        applied = current;
    }
}

/* ---- Keychain (unlock from the Mac) ---- */

#define UNLOCK_SERVICE @"local.scrcpy.mirroring.unlock"

static NSDictionary *
unlock_query(NSString *device) {
    return @{
        (id) kSecClass: (id) kSecClassGenericPassword,
        (id) kSecAttrService: UNLOCK_SERVICE,
        (id) kSecAttrAccount: device,
    };
}

BOOL
sc_unlock_has_password(NSString *device) {
    if (!device.length) {
        return NO;
    }
    NSMutableDictionary *q = [unlock_query(device) mutableCopy];
    q[(id) kSecReturnAttributes] = @YES;
    return SecItemCopyMatching((CFDictionaryRef) q, NULL) == errSecSuccess;
}

NSString *
sc_unlock_load_password(NSString *device) {
    if (!device.length) {
        return nil;
    }
    NSMutableDictionary *q = [unlock_query(device) mutableCopy];
    q[(id) kSecReturnData] = @YES;
    CFTypeRef data = NULL;
    // If the password was saved by an application signed differently, macOS
    // would ask for the password of the keychain: fail instead, the user is
    // asked to type the phone password again
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    SecKeychainSetUserInteractionAllowed(false);
    OSStatus status = SecItemCopyMatching((CFDictionaryRef) q, &data);
    SecKeychainSetUserInteractionAllowed(true);
#pragma clang diagnostic pop
    if (status != errSecSuccess) {
        LOGW("Could not read the saved phone password (%d)", (int) status);
        return nil;
    }
    return [[NSString alloc] initWithData:(__bridge_transfer NSData *) data
                                 encoding:NSUTF8StringEncoding];
}

void
sc_unlock_save_password(NSString *device, NSString *password, NSString *name) {
    if (!device.length || !password.length) {
        return;
    }
    sc_unlock_delete_password(device);
    NSMutableDictionary *q = [unlock_query(device) mutableCopy];
    q[(id) kSecValueData] = [password dataUsingEncoding:NSUTF8StringEncoding];
    q[(id) kSecAttrLabel] = @"Android Mirroring";
    q[(id) kSecAttrDescription] =
        tr(@"Phone lock screen password", @"手机锁屏密码");
    q[(id) kSecAttrComment] = name ?: @"";
    OSStatus status = SecItemAdd((CFDictionaryRef) q, NULL);
    if (status != errSecSuccess) {
        LOGW("Could not save the phone password (%d)", (int) status);
    }
}

void
sc_unlock_delete_password(NSString *device) {
    if (!device.length) {
        return;
    }
    // SecItemDelete() is refused if the item was created by another build of
    // the application, but not this tool
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/security"];
    task.arguments = @[@"delete-generic-password", @"-s", UNLOCK_SERVICE,
                       @"-a", device];
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    task.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    if ([task launchAndReturnError:NULL]) {
        [task waitUntilExit];
    }
}

NSArray<NSDictionary<NSString *, NSString *> *> *
sc_unlock_saved_passwords(void) {
    NSDictionary *q = @{
        (id) kSecClass: (id) kSecClassGenericPassword,
        (id) kSecAttrService: UNLOCK_SERVICE,
        (id) kSecReturnAttributes: @YES,
        (id) kSecMatchLimit: (id) kSecMatchLimitAll,
    };
    CFTypeRef result = NULL;
    NSMutableArray *list = [NSMutableArray array];
    if (SecItemCopyMatching((CFDictionaryRef) q, &result) == errSecSuccess) {
        for (NSDictionary *item in (__bridge_transfer NSArray *) result) {
            NSString *device = item[(id) kSecAttrAccount];
            if (device.length) {
                [list addObject:@{
                    @"device": device,
                    @"name": item[(id) kSecAttrComment] ?: @"",
                }];
            }
        }
    }
    return list;
}

/* ---- adb ---- */

static NSString *
adb_executable(void) {
    // The application adds its adb to the PATH (see sc_mirror_ui_init_bundle())
    const char *env = getenv("ADB");
    return env ? @(env) : @"adb";
}

// Run adb (stdout and stderr), killed after the timeout
static NSString *
adb(NSArray<NSString *> *args, NSTimeInterval timeout) {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/env"];
    task.arguments = [@[adb_executable()] arrayByAddingObjectsFromArray:args];
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:NULL]) {
        return @"";
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t) (timeout * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        if (task.running) {
            [task terminate];
        }
    });
    NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    return [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
        stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
}

static NSString *
shell_quote(NSString *s) {
    return [NSString stringWithFormat:@"'%@'",
        [s stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]];
}

// A device known by adb, or found on the local network
@interface SCDevice : NSObject
@property(nonatomic, copy) NSString *serial; // or "ip:port" if nearby
@property(nonatomic, copy) NSString *state; // "device", "unauthorized"...
@property(nonatomic, copy) NSString *model;
@property(nonatomic) BOOL nearby; // wireless debugging, not connected
@end

@implementation SCDevice
@end

static BOOL
is_wireless(NSString *serial) {
    return [serial containsString:@":"] || [serial containsString:@"._adb-tls"];
}

static NSString *
host_of(NSString *serial) {
    NSRange colon = [serial rangeOfString:@":" options:NSBackwardsSearch];
    return colon.location == NSNotFound ? nil
                                        : [serial substringToIndex:colon.location];
}

static NSArray<SCDevice *> *
list_devices(void) {
    NSMutableArray<SCDevice *> *devices = [NSMutableArray array];
    NSMutableSet *hosts = [NSMutableSet set];
    NSString *out = adb(@[@"devices", @"-l"], 5);
    for (NSString *line in [out componentsSeparatedByString:@"\n"]) {
        NSArray *words = [[line componentsSeparatedByCharactersInSet:
                              NSCharacterSet.whitespaceCharacterSet]
            filteredArrayUsingPredicate:
                [NSPredicate predicateWithFormat:@"length > 0"]];
        if (words.count < 2 || [line hasPrefix:@"List of"]
                || [line hasPrefix:@"*"]) {
            continue;
        }
        SCDevice *d = [[SCDevice alloc] init];
        d.serial = words[0];
        d.state = words[1];
        for (NSString *w in words) {
            if ([w hasPrefix:@"model:"]) {
                d.model = [[w substringFromIndex:6]
                    stringByReplacingOccurrencesOfString:@"_" withString:@" "];
            }
        }
        NSString *host = host_of(d.serial);
        if (host) {
            [hosts addObject:host];
        }
        [devices addObject:d];
    }
    // Wireless debugging, not connected yet (paired before)
    out = adb(@[@"mdns", @"services"], 5);
    for (NSString *line in [out componentsSeparatedByString:@"\n"]) {
        NSArray *cols = [line componentsSeparatedByString:@"\t"];
        if (cols.count < 3 || ![cols[1] containsString:@"tls-connect"]) {
            continue;
        }
        NSString *address = [cols[2] stringByTrimmingCharactersInSet:
                                NSCharacterSet.whitespaceCharacterSet];
        NSString *host = host_of(address);
        BOOL connected = [hosts containsObject:host ?: @""];
        for (SCDevice *d in devices) {
            if ([d.serial hasPrefix:cols[0]]) {
                connected = YES;
            }
        }
        if (connected) {
            continue;
        }
        SCDevice *d = [[SCDevice alloc] init];
        d.serial = address;
        d.state = @"nearby";
        d.nearby = YES;
        // "adb-<serialno>-<random>"
        NSArray *parts = [cols[0] componentsSeparatedByString:@"-"];
        d.model = parts.count >= 3 ? parts[1] : cols[0];
        [hosts addObject:host ?: @""];
        [devices addObject:d];
    }
    return devices;
}

static NSDictionary<NSString *, NSString *> *
query_device_info(NSString *serial) {
    NSString *command =
        @"echo \"market=$(getprop ro.product.marketname)\"; "
         "echo \"vmarket=$(getprop ro.product.vendor.marketname)\"; "
         "echo \"model=$(getprop ro.product.model)\"; "
         "echo \"brand=$(getprop ro.product.brand)\"; "
         "echo \"android=$(getprop ro.build.version.release)\"; "
         "echo \"serialno=$(getprop ro.serialno)\"; "
         "echo \"size=$(wm size | tail -1 | sed 's/.*: //')\"; "
         "dumpsys battery | grep -E 'level:|powered: true'";
    NSString *out = adb(@[@"-s", serial, @"shell", command], 6);
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    for (NSString *raw in [out componentsSeparatedByString:@"\n"]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:
                             NSCharacterSet.whitespaceCharacterSet];
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location != NSNotFound) {
            NSString *value = [line substringFromIndex:eq.location + 1];
            if (value.length) {
                info[[line substringToIndex:eq.location]] = value;
            }
        } else if ([line hasPrefix:@"level:"]) {
            info[@"battery"] = [[line substringFromIndex:6]
                stringByTrimmingCharactersInSet:
                    NSCharacterSet.whitespaceCharacterSet];
        } else if ([line hasSuffix:@"powered: true"]) {
            info[@"charging"] = @"1";
        }
    }
    if (!info[@"market"] && info[@"vmarket"]) {
        info[@"market"] = info[@"vmarket"];
    }
    return info;
}

// "granted <su version>", "denied <su version>" or "none"
static NSString *
query_root(NSString *serial) {
    NSString *command =
        @"command -v su >/dev/null || { echo none; exit; }; "
         "v=$(su -v 2>/dev/null | head -1); "
         "if su -c id 2>/dev/null | grep -q 'uid=0'; then echo \"granted $v\"; "
         "else echo \"denied $v\"; fi";
    NSString *out = adb(@[@"-s", serial, @"shell", command], 20);
    NSString *last = [out componentsSeparatedByString:@"\n"].lastObject;
    if ([last hasPrefix:@"granted"] || [last hasPrefix:@"denied"]
            || [last isEqualToString:@"none"]) {
        return last;
    }
    return nil;
}

static NSImage *
qr_image(NSString *text, CGFloat size) {
    CIFilter *filter = [CIFilter filterWithName:@"CIQRCodeGenerator"];
    [filter setValue:[text dataUsingEncoding:NSUTF8StringEncoding]
              forKey:@"inputMessage"];
    [filter setValue:@"M" forKey:@"inputCorrectionLevel"];
    CIImage *image = filter.outputImage;
    if (!image) {
        return nil;
    }
    CGFloat scale = floor(size * 2 / image.extent.size.width);
    image = [image imageByApplyingTransform:
                CGAffineTransformMakeScale(scale, scale)];
    CIContext *context = [CIContext contextWithOptions:nil];
    CGImageRef cg = [context createCGImage:image fromRect:image.extent];
    if (!cg) {
        return nil;
    }
    NSImage *result = [[NSImage alloc] initWithCGImage:cg
                                                  size:NSMakeSize(size, size)];
    CGImageRelease(cg);
    return result;
}

static NSString *
random_string(NSUInteger length) {
    static const char chars[] = "abcdefghijkmnpqrstuvwxyz23456789";
    NSMutableString *s = [NSMutableString string];
    for (NSUInteger i = 0; i < length; ++i) {
        [s appendFormat:@"%c", chars[arc4random_uniform(sizeof(chars) - 1)]];
    }
    return s;
}

/* ---- Design (Material 3 Expressive, like the Pixel Settings app) ---- */

// Dynamic color: the palette is generated from a seed hue, taken from the
// wallpaper of the phone (the colors of its last mirrored screen)
static CGFloat seed_hue = 0.59;
static CGFloat seed_chroma = 0.7;

typedef NS_ENUM(NSInteger, SCRole) {
    SCRolePrimary,
    SCRoleOnPrimary,
    SCRolePrimaryContainer,
    SCRoleOnPrimaryContainer,
    SCRoleSecondaryContainer,
    SCRoleOnSecondaryContainer,
    SCRoleSurface,
    SCRoleSurfaceContainer,
    SCRoleSurfaceContainerHigh,
    SCRoleSurfaceContainerHighest,
    SCRoleItem,
    SCRoleOnSurface,
    SCRoleOnSurfaceVariant,
    SCRoleOutline,
    SCRoleOutlineVariant,
    SCRoleInverseSurface,
    SCRoleInverseOnSurface,
    SCRoleInversePrimary,
    SCRoleCount,
};

// {saturation, brightness}, before the chroma of the seed is applied
static const CGFloat light_tones[SCRoleCount][2] = {
    {0.62, 0.56}, {0.00, 1.00}, {0.17, 1.00}, {1.00, 0.23}, {0.12, 0.97},
    {0.55, 0.18}, {0.025, 1.00}, {0.035, 0.96}, {0.05, 0.935}, {0.06, 0.91},
    {0.01, 1.00}, {0.20, 0.13}, {0.15, 0.31}, {0.10, 0.50}, {0.06, 0.81},
    {0.15, 0.21}, {0.03, 0.97}, {0.36, 1.00},
};
static const CGFloat dark_tones[SCRoleCount][2] = {
    {0.36, 1.00}, {1.00, 0.36}, {0.85, 0.48}, {0.17, 1.00}, {0.32, 0.35},
    {0.12, 0.97}, {0.20, 0.094}, {0.20, 0.145}, {0.17, 0.185}, {0.13, 0.23},
    {0.18, 0.155}, {0.04, 0.91}, {0.06, 0.81}, {0.08, 0.60}, {0.15, 0.31},
    {0.04, 0.91}, {0.15, 0.21}, {0.67, 0.57},
};

static BOOL
is_dark(NSAppearance *appearance) {
    NSAppearanceName name = [appearance bestMatchFromAppearancesWithNames:
        @[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
    return [name isEqualToString:NSAppearanceNameDarkAqua];
}

static NSColor *
M(SCRole role) {
    static NSColor *colors[SCRoleCount];
    if (!colors[role]) {
        colors[role] = [NSColor colorWithName:nil
                              dynamicProvider:^NSColor *(NSAppearance *a) {
            const CGFloat *t = is_dark(a) ? dark_tones[role] : light_tones[role];
            // Light and very dark tints keep some color whatever the chroma
            CGFloat s = MIN(1, t[0] * (0.35 + 0.65 * seed_chroma));
            return [NSColor colorWithHue:seed_hue saturation:s brightness:t[1]
                                   alpha:1];
        }];
    }
    return colors[role];
}

// Tonal pairs of the icons (fixed hues, like the Pixel Settings home page)
static NSColor *
tone(CGFloat hue, BOOL gray, BOOL foreground) {
    return [NSColor colorWithName:nil
                  dynamicProvider:^NSColor *(NSAppearance *a) {
        BOOL dark = is_dark(a);
        CGFloat s, b;
        if (foreground) {
            s = gray ? 0.12 : dark ? 0.15 : 0.85;
            b = dark ? (gray ? 0.92 : 1.0) : (gray ? 0.30 : 0.42);
        } else {
            s = gray ? 0.06 : dark ? 0.70 : 0.17;
            b = dark ? (gray ? 0.30 : 0.45) : (gray ? 0.90 : 1.0);
        }
        return [NSColor colorWithHue:hue saturation:s brightness:b alpha:1];
    }];
}

typedef struct {
    CGFloat hue;
    BOOL gray;
} SCTone;

static const SCTone ToneBlue = {0.59, NO};
static const SCTone ToneGray = {0.62, YES};
static const SCTone ToneViolet = {0.71, NO};
static const SCTone ToneOrange = {0.07, NO};
static const SCTone ToneTeal = {0.49, NO};
static const SCTone ToneGreen = {0.37, NO};
static const SCTone ToneRed = {0.01, NO};
static const SCTone ToneYellow = {0.12, NO};

// The seed of the palette: the dominant saturated hue of the wallpaper
static void
update_seed(NSImage *wallpaper) {
    seed_hue = 0.59;
    seed_chroma = 0.45;
    CGImageRef cg = [wallpaper CGImageForProposedRect:NULL context:nil hints:nil];
    if (!cg) {
        return;
    }
    const int n = 16;
    uint8_t pixels[16 * 16 * 4];
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(pixels, n, n, 8, n * 4, space,
        (CGBitmapInfo) kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!ctx) {
        return;
    }
    CGContextDrawImage(ctx, CGRectMake(0, 0, n, n), cg);
    CGContextRelease(ctx);
    double x = 0, y = 0, weight = 0, saturation = 0;
    for (int i = 0; i < n * n; ++i) {
        NSColor *c = [NSColor colorWithSRGBRed:pixels[i * 4] / 255.0
                                         green:pixels[i * 4 + 1] / 255.0
                                          blue:pixels[i * 4 + 2] / 255.0
                                         alpha:1];
        CGFloat h, s, b, a;
        [c getHue:&h saturation:&s brightness:&b alpha:&a];
        double w = s * (1 - fabs(b - 0.6));
        x += cos(h * 2 * M_PI) * w;
        y += sin(h * 2 * M_PI) * w;
        saturation += s * w;
        weight += w;
    }
    if (weight < 1) {
        return; // grayscale: keep the neutral default
    }
    double h = atan2(y, x) / (2 * M_PI);
    seed_hue = h < 0 ? h + 1 : h;
    seed_chroma = MAX(0.3, MIN(1, saturation / weight * 1.8));
}

static NSFont *
rounded_font(CGFloat size, NSFontWeight weight) {
    NSFont *font = [NSFont systemFontOfSize:size weight:weight];
    NSFontDescriptor *d = [font.fontDescriptor
        fontDescriptorWithDesign:NSFontDescriptorSystemDesignRounded];
    return d ? [NSFont fontWithDescriptor:d size:size] : font;
}

static NSImage *
symbol(NSString *name, NSString *fallback, CGFloat size, NSFontWeight weight) {
    NSImage *image = [NSImage imageWithSystemSymbolName:name
                               accessibilityDescription:nil];
    if (!image && fallback) {
        image = [NSImage imageWithSystemSymbolName:fallback
                          accessibilityDescription:nil];
    }
    NSImageSymbolConfiguration *config =
        [NSImageSymbolConfiguration configurationWithPointSize:size
                                                        weight:weight];
    return [image imageWithSymbolConfiguration:config];
}

static NSTextField *
text_label(NSString *text, NSFont *font, NSColor *color) {
    NSTextField *label = [NSTextField labelWithString:text ?: @""];
    label.font = font;
    label.textColor = color ?: M(SCRoleOnSurface);
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    return label;
}

static NSTextField *
wrapping_label(NSString *text, CGFloat size, NSColor *color, CGFloat width) {
    NSTextField *label = [NSTextField wrappingLabelWithString:text ?: @""];
    label.font = [NSFont systemFontOfSize:size];
    label.textColor = color ?: M(SCRoleOnSurfaceVariant);
    label.preferredMaxLayoutWidth = width;
    label.selectable = NO;
    return label;
}

static void
pin(NSView *view, NSView *container, NSEdgeInsets insets) {
    view.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:view];
    [NSLayoutConstraint activateConstraints:@[
        [view.topAnchor constraintEqualToAnchor:container.topAnchor
                                       constant:insets.top],
        [view.bottomAnchor constraintEqualToAnchor:container.bottomAnchor
                                          constant:-insets.bottom],
        [view.leadingAnchor constraintEqualToAnchor:container.leadingAnchor
                                           constant:insets.left],
        [view.trailingAnchor constraintEqualToAnchor:container.trailingAnchor
                                            constant:-insets.right],
    ]];
}

// Same frame, but not a subview
static void
pin_to(NSView *view, NSView *other) {
    view.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [view.topAnchor constraintEqualToAnchor:other.topAnchor],
        [view.bottomAnchor constraintEqualToAnchor:other.bottomAnchor],
        [view.leadingAnchor constraintEqualToAnchor:other.leadingAnchor],
        [view.trailingAnchor constraintEqualToAnchor:other.trailingAnchor],
    ]];
}

static void
fix_size(NSView *view, CGFloat width, CGFloat height) {
    view.translatesAutoresizingMaskIntoConstraints = NO;
    if (width > 0) {
        [view.widthAnchor constraintEqualToConstant:width].active = YES;
    }
    if (height > 0) {
        [view.heightAnchor constraintEqualToConstant:height].active = YES;
    }
}

// A rounded rectangle with a radius per corner, in flipped coordinates
static NSBezierPath *
corner_path(NSRect r, CGFloat tl, CGFloat tr, CGFloat br, CGFloat bl) {
    CGFloat x0 = NSMinX(r), x1 = NSMaxX(r), y0 = NSMinY(r), y1 = NSMaxY(r);
    CGFloat limit = MIN(r.size.width, r.size.height) / 2;
    tl = MAX(0.01, MIN(tl, limit));
    tr = MAX(0.01, MIN(tr, limit));
    br = MAX(0.01, MIN(br, limit));
    bl = MAX(0.01, MIN(bl, limit));
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(x0 + tl, y0)];
    [p lineToPoint:NSMakePoint(x1 - tr, y0)];
    [p appendBezierPathWithArcFromPoint:NSMakePoint(x1, y0)
                                toPoint:NSMakePoint(x1, y0 + tr) radius:tr];
    [p lineToPoint:NSMakePoint(x1, y1 - br)];
    [p appendBezierPathWithArcFromPoint:NSMakePoint(x1, y1)
                                toPoint:NSMakePoint(x1 - br, y1) radius:br];
    [p lineToPoint:NSMakePoint(x0 + bl, y1)];
    [p appendBezierPathWithArcFromPoint:NSMakePoint(x0, y1)
                                toPoint:NSMakePoint(x0, y1 - bl) radius:bl];
    [p lineToPoint:NSMakePoint(x0, y0 + tl)];
    [p appendBezierPathWithArcFromPoint:NSMakePoint(x0, y0)
                                toPoint:NSMakePoint(x0 + tl, y0) radius:tl];
    [p closePath];
    return p;
}

// Redraw a view tree (the palette has changed)
static void
redraw(NSView *view) {
    view.needsDisplay = YES;
    for (NSView *sub in view.subviews) {
        redraw(sub);
    }
}

/* Motion (M3 Expressive: springs) */

static BOOL
reduce_motion(void) {
    return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
}

static CGFloat
clamp01(CGFloat x) {
    return MIN(1, MAX(0, x));
}

static CGFloat
lerp(CGFloat a, CGFloat b, CGFloat t) {
    return a + (b - a) * t;
}

// Only while drawing: the dynamic colors depend on the current appearance
static NSColor *
mix(NSColor *a, NSColor *b, CGFloat t) {
    t = clamp01(t);
    return t == 0 ? a : t == 1 ? b : [a blendedColorWithFraction:t ofColor:b] ?: b;
}

// For the content drawn over a fill which changes at the same time: it changes
// quickly in the middle, otherwise both would have the same color for a while
static CGFloat
snappy(CGFloat t) {
    return clamp01((t - 0.42) / 0.16);
}

// A drawing parameter which follows its target like a spring: it may be
// retargeted at any time without a jump
@interface SCSpring : NSObject
@property(nonatomic, readonly) CGFloat value;
@property(nonatomic) CGFloat target;
@property(nonatomic) CGFloat stiffness;
@property(nonatomic) CGFloat damping; // ratio, 1 for no overshoot
@property(nonatomic) BOOL resizes; // the intrinsic size depends on the value
- (instancetype)initWithView:(NSView *)view;
- (void)snap:(CGFloat)value;
@end

@implementation SCSpring {
    __weak NSView *_view;
    NSTimer *_timer;
    CGFloat _velocity;
    CFTimeInterval _last;
}

- (instancetype)initWithView:(NSView *)view {
    self = [super init];
    _view = view;
    _stiffness = 500;
    _damping = 1;
    return self;
}

- (void)dealloc {
    [_timer invalidate];
}

- (void)stop {
    [_timer invalidate];
    _timer = nil;
    _velocity = 0;
}

- (void)update {
    if (_resizes) {
        [_view invalidateIntrinsicContentSize];
    }
    _view.needsDisplay = YES;
}

- (void)snap:(CGFloat)value {
    [self stop];
    _target = value;
    if (_value != value) {
        _value = value;
        [self update];
    }
}

- (void)setTarget:(CGFloat)target {
    if (target == _target) {
        return;
    }
    if (!_view.window.visible || reduce_motion()) {
        [self snap:target];
        return;
    }
    _target = target;
    if (_timer) {
        return;
    }
    _last = CACurrentMediaTime();
    __weak SCSpring *weak_self = self;
    _timer = [NSTimer timerWithTimeInterval:1.0 / 120 repeats:YES
                                      block:^(NSTimer *t) {
        (void) t;
        [weak_self step];
    }];
    // Also while a button tracks the mouse
    [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
}

- (void)step {
    CFTimeInterval now = CACurrentMediaTime();
    CGFloat left = MIN(now - _last, 0.05);
    _last = now;
    CGFloat friction = 2 * _damping * sqrt(_stiffness);
    while (left > 0) {
        CGFloat dt = MIN(left, 0.004);
        left -= dt;
        _velocity += (_stiffness * (_target - _value) - friction * _velocity) * dt;
        _value += _velocity * dt;
    }
    if (fabs(_target - _value) < 0.002 && fabs(_velocity) < 0.05) {
        [self stop];
        _value = _target;
    }
    [self update];
}

@end

// Animate a view towards its actual position: only what is displayed changes,
// so the view is always in its final state, even if the animation is
// interrupted. The offset is downwards.
static void
animate_from(NSView *view, CGFloat offset, CGFloat scale, BOOL fade,
             CFTimeInterval delay) {
    if (reduce_motion() || !view) {
        return;
    }
    view.wantsLayer = YES;
    CALayer *layer = view.layer;
    CFTimeInterval begin =
        [layer convertTime:CACurrentMediaTime() fromLayer:nil] + delay;

    // Scaled around the center, wherever the anchor is
    CGPoint anchor = layer.anchorPoint;
    CGFloat cx = view.bounds.size.width * (0.5 - anchor.x);
    CGFloat cy = view.bounds.size.height * (0.5 - anchor.y);
    CGFloat dy = view.superview.isFlipped ? offset : -offset;
    CATransform3D from = CATransform3DMakeTranslation(cx, cy + dy, 0);
    from = CATransform3DScale(from, scale, scale, 1);
    from = CATransform3DTranslate(from, -cx, -cy, 0);

    CASpringAnimation *move = [CASpringAnimation animationWithKeyPath:@"transform"];
    move.fromValue = [NSValue valueWithCATransform3D:from];
    move.toValue = [NSValue valueWithCATransform3D:CATransform3DIdentity];
    move.stiffness = 380;
    move.damping = 32; // a very slight overshoot
    move.duration = move.settlingDuration;
    move.beginTime = begin;
    move.fillMode = kCAFillModeBackwards;
    [layer addAnimation:move forKey:@"sc.move"];
    if (fade) {
        CABasicAnimation *opacity =
            [CABasicAnimation animationWithKeyPath:@"opacity"];
        opacity.fromValue = @0;
        opacity.toValue = @1;
        opacity.duration = 0.17;
        opacity.beginTime = begin;
        opacity.fillMode = kCAFillModeBackwards;
        opacity.timingFunction = [CAMediaTimingFunction
            functionWithName:kCAMediaTimingFunctionEaseOut];
        [layer addAnimation:opacity forKey:@"sc.fade"];
    }
}

// A picture of a view which has just been removed or hidden
@interface SCGhost : NSView
@end

@implementation SCGhost

- (NSView *)hitTest:(NSPoint)point {
    (void) point;
    return nil;
}

- (BOOL)isAccessibilityElement {
    return NO;
}

@end

// Must be called just before the view is removed or hidden: a picture of it
// moves (downwards) and vanishes in its place, so that the view itself does not
// receive any event in the meantime
static void
animate_out(NSView *view, CGFloat offset, CFTimeInterval duration) {
    NSView *parent = view.superview;
    if (reduce_motion() || !parent || !view.window.visible || view.hidden
            || NSIsEmptyRect(view.bounds)) {
        return;
    }
    NSBitmapImageRep *rep = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
    if (!rep) {
        return;
    }
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:rep];

    SCGhost *ghost = [[SCGhost alloc] initWithFrame:view.frame];
    ghost.wantsLayer = YES;
    [parent addSubview:ghost positioned:NSWindowAbove relativeTo:view];
    ghost.layer.contents = (__bridge id) rep.CGImage;
    ghost.layer.opacity = 0;

    CGFloat dy = parent.isFlipped ? offset : -offset;
    CABasicAnimation *move =
        [CABasicAnimation animationWithKeyPath:@"transform.translation.y"];
    move.fromValue = @0;
    move.toValue = @(dy);
    CABasicAnimation *opacity = [CABasicAnimation animationWithKeyPath:@"opacity"];
    opacity.fromValue = @1;
    opacity.toValue = @0;
    CAAnimationGroup *group = [CAAnimationGroup animation];
    group.animations = @[move, opacity];
    group.duration = duration;
    group.timingFunction = [CAMediaTimingFunction
        functionWithName:kCAMediaTimingFunctionEaseOut];
    [ghost.layer addAnimation:group forKey:@"sc.out"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t) (duration * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [ghost removeFromSuperview];
    });
}

// The value was refused
static void
shake(NSView *view) {
    if (reduce_motion() || !view) {
        return;
    }
    view.wantsLayer = YES;
    CAKeyframeAnimation *shake =
        [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.x"];
    shake.values = @[@0, @-9, @8, @-6, @4, @-2, @0];
    shake.duration = 0.42;
    shake.additive = YES;
    [view.layer addAnimation:shake forKey:@"sc.shake"];
}

// Let the sections of a page (see page:subtitle:items:) appear one after the
// other
static void
animate_sections(NSView *page, CGFloat offset, CFTimeInterval delay) {
    if (![page isKindOfClass:NSScrollView.class]) {
        return;
    }
    NSView *document = ((NSScrollView *) page).documentView;
    for (NSView *stack in document.subviews) {
        if (![stack isKindOfClass:NSStackView.class]) {
            continue;
        }
        NSRect visible = document.visibleRect;
        NSUInteger i = 0;
        for (NSView *view in ((NSStackView *) stack).arrangedSubviews) {
            NSRect rect = [view convertRect:view.bounds toView:document];
            if (!NSIntersectsRect(rect, visible)) {
                continue;
            }
            animate_from(view, offset, 1, YES, delay + MIN(i, 8) * 0.024);
            ++i;
        }
    }
}

@interface SCFlippedView : NSView
@end

@implementation SCFlippedView
- (BOOL)isFlipped {
    return YES;
}
@end

// A shape (fill, stroke, a radius per corner, an image), optionally clickable
@interface SCSurface : NSView
@property(nonatomic) NSColor *fill;
@property(nonatomic) NSColor *hoverFill;
@property(nonatomic) NSColor *stroke;
@property(nonatomic) CGFloat strokeWidth;
@property(nonatomic) NSImage *image; // drawn to fill, clipped
@property(nonatomic) CGFloat tl, tr, br, bl;
@property(nonatomic, weak) id target;
@property(nonatomic) SEL action;
@property(nonatomic, copy) NSString *value;
- (void)setRadius:(CGFloat)radius;
@end

@implementation SCSurface {
    SCSpring *_hover;
}

- (BOOL)isFlipped {
    return YES;
}

- (void)setRadius:(CGFloat)radius {
    _tl = _tr = _br = _bl = radius;
    self.needsDisplay = YES;
}

- (void)setFill:(NSColor *)fill {
    _fill = fill;
    self.needsDisplay = YES;
}

- (void)setImage:(NSImage *)image {
    _image = image;
    self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirty {
    (void) dirty;
    NSBezierPath *path = corner_path(self.bounds, _tl, _tr, _br, _bl);
    if (_fill) {
        [_fill setFill];
        [path fill];
    }
    CGFloat hover = clamp01(_hover.value);
    if (_hoverFill && hover > 0) {
        CGFloat alpha = [_hoverFill
            colorUsingColorSpace:NSColorSpace.sRGBColorSpace].alphaComponent;
        [[_hoverFill colorWithAlphaComponent:alpha * hover] setFill];
        [path fill];
    }
    if (_image) {
        [NSGraphicsContext saveGraphicsState];
        [path addClip];
        NSSize size = _image.size;
        NSRect b = self.bounds;
        CGFloat scale = MAX(b.size.width / MAX(1, size.width),
                            b.size.height / MAX(1, size.height));
        NSRect r = NSMakeRect(NSMidX(b) - size.width * scale / 2,
                              NSMidY(b) - size.height * scale / 2,
                              size.width * scale, size.height * scale);
        [_image drawInRect:r fromRect:NSZeroRect
                 operation:NSCompositingOperationSourceOver fraction:1
            respectFlipped:YES hints:nil];
        [NSGraphicsContext restoreGraphicsState];
    }
    if (_stroke) {
        CGFloat w = _strokeWidth ?: 1;
        NSBezierPath *outline = corner_path(NSInsetRect(self.bounds, w / 2, w / 2),
                                            _tl, _tr, _br, _bl);
        outline.lineWidth = w;
        [_stroke setStroke];
        [outline stroke];
    }
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *area in self.trackingAreas.copy) {
        [self removeTrackingArea:area];
    }
    if (_hoverFill || _action) {
        [self addTrackingArea:[[NSTrackingArea alloc]
            initWithRect:self.bounds
                 options:NSTrackingMouseEnteredAndExited
                         | NSTrackingActiveInKeyWindow
                   owner:self
                userInfo:nil]];
    }
    if (_hoverFill && !_hover) {
        _hover = [[SCSpring alloc] initWithView:self];
        // The lists are rebuilt, possibly below the mouse
        NSPoint mouse = [self convertPoint:self.window.mouseLocationOutsideOfEventStream
                                  fromView:nil];
        if (self.window.keyWindow
                && NSPointInRect(mouse, NSIntersectionRect(self.bounds,
                                                           self.visibleRect))) {
            [_hover snap:1];
        }
    }
}

- (void)mouseEntered:(NSEvent *)event {
    (void) event;
    _hover.target = 1;
}

- (void)mouseExited:(NSEvent *)event {
    (void) event;
    _hover.target = 0;
}

- (void)mouseDown:(NSEvent *)event {
    if (_action) {
        [NSApp sendAction:_action to:_target from:self];
    } else {
        [super mouseDown:event];
    }
}

- (BOOL)mouseDownCanMoveWindow {
    return !_action;
}

- (BOOL)accessibilityPerformPress {
    if (_action) {
        [NSApp sendAction:_action to:_target from:self];
        return YES;
    }
    return NO;
}

@end

// M3 switch: a track with a thumb, which grows and shows a check when on
@interface SCSwitch : NSButton
@end

@implementation SCSwitch {
    SCSpring *_progress;
    SCSpring *_press;
    BOOL _drawn;
}

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    [self setButtonType:NSButtonTypeSwitch];
    self.title = @"";
    self.bordered = NO;
    self.imagePosition = NSNoImage;
    _progress = [[SCSpring alloc] initWithView:self];
    _progress.stiffness = 420;
    _progress.damping = 0.72;
    _press = [[SCSpring alloc] initWithView:self];
    _press.stiffness = 700;
    return self;
}

- (NSSize)intrinsicContentSize {
    return NSMakeSize(46, 28);
}

- (BOOL)isFlipped {
    return YES;
}

- (void)drawRect:(NSRect)dirty {
    (void) dirty;
    CGFloat target = self.state == NSControlStateValueOn ? 1 : 0;
    if (!_drawn) {
        [_progress snap:target];
        _drawn = YES;
    }
    _progress.target = target;
    _press.target = self.isHighlighted ? 1 : 0;
    CGFloat p = _progress.value;
    CGFloat on = clamp01(p);
    NSRect b = NSInsetRect(self.bounds, 1, 1);
    CGFloat alpha = self.enabled ? 1 : 0.38;

    NSBezierPath *track = [NSBezierPath bezierPathWithRoundedRect:b
                                                          xRadius:b.size.height / 2
                                                          yRadius:b.size.height / 2];
    [[mix(M(SCRoleSurfaceContainerHighest), M(SCRolePrimary), on)
        colorWithAlphaComponent:alpha] setFill];
    [track fill];
    if (on < 1) {
        NSBezierPath *outline = [NSBezierPath
            bezierPathWithRoundedRect:NSInsetRect(b, 1, 1)
                              xRadius:b.size.height / 2 - 1
                              yRadius:b.size.height / 2 - 1];
        outline.lineWidth = 2;
        [[M(SCRoleOutline) colorWithAlphaComponent:alpha * (1 - on)] setStroke];
        [outline stroke];
    }
    CGFloat d = lerp(13 + 7 * on, 23, clamp01(_press.value));
    CGFloat cx = NSMinX(b) + b.size.height / 2
               + (b.size.width - b.size.height) * p;
    NSRect thumb = NSMakeRect(cx - d / 2, NSMidY(b) - d / 2, d, d);
    [[mix(M(SCRoleOutline), M(SCRoleOnPrimary), snappy(on))
        colorWithAlphaComponent:alpha] setFill];
    [[NSBezierPath bezierPathWithOvalInRect:thumb] fill];
    if (on > 0.5) {
        NSImage *check = symbol(@"checkmark", nil, 9, NSFontWeightBold);
        NSImage *tinted = [NSImage imageWithSize:check.size flipped:NO
                                  drawingHandler:^BOOL(NSRect rect) {
            [check drawInRect:rect];
            [M(SCRolePrimary) set];
            NSRectFillUsingOperation(rect, NSCompositingOperationSourceAtop);
            return YES;
        }];
        NSSize s = tinted.size;
        [tinted drawInRect:NSMakeRect(cx - s.width / 2, NSMidY(b) - s.height / 2,
                                      s.width, s.height)
                  fromRect:NSZeroRect operation:NSCompositingOperationSourceOver
                  fraction:alpha * (2 * on - 1) respectFlipped:YES hints:nil];
    }
}

- (void)drawFocusRingMask {
    NSRect b = NSInsetRect(self.bounds, 1, 1);
    [[NSBezierPath bezierPathWithRoundedRect:b xRadius:b.size.height / 2
                                     yRadius:b.size.height / 2] fill];
}

- (NSRect)focusRingMaskBounds {
    return self.bounds;
}

@end

typedef NS_ENUM(NSInteger, SCButtonStyle) {
    SCButtonFilled,
    SCButtonTonal,
    SCButtonOutlined,
    SCButtonText,
    SCButtonDanger,
    SCButtonInverse, // on the snackbar
    SCButtonOnContainer, // filled, on a primary container
    SCButtonOutlinedOnContainer,
};

// M3 buttons: pills
@interface SCPill : NSButton
@property(nonatomic) SCButtonStyle style;
@property(nonatomic) NSImage *icon;
- (void)spin; // turn the icon around once
@end

@implementation SCPill {
    SCSpring *_hover;
    SCSpring *_press;
    SCSpring *_turns;
}

- (instancetype)initWithTitle:(NSString *)title style:(SCButtonStyle)style {
    self = [super initWithFrame:NSZeroRect];
    self.title = title;
    self.bordered = NO;
    _style = style;
    _hover = [[SCSpring alloc] initWithView:self];
    _press = [[SCSpring alloc] initWithView:self];
    _press.stiffness = 800;
    _press.damping = 0.7;
    _turns = [[SCSpring alloc] initWithView:self];
    _turns.stiffness = 60;
    return self;
}

- (void)spin {
    _turns.target += 1;
}

- (BOOL)isFlipped {
    return YES;
}

- (NSFont *)labelFont {
    return [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
}

- (NSSize)intrinsicContentSize {
    CGFloat w = [self.title sizeWithAttributes:@{NSFontAttributeName:
                                                     self.labelFont}].width;
    CGFloat pad = _style == SCButtonText || _style == SCButtonInverse ? 12 : 18;
    if (_icon) {
        w += 22;
    }
    if (!self.title.length) {
        return NSMakeSize(32, 32);
    }
    return NSMakeSize(ceil(w + 2 * pad), 32);
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *area in self.trackingAreas.copy) {
        [self removeTrackingArea:area];
    }
    [self addTrackingArea:[[NSTrackingArea alloc]
        initWithRect:self.bounds
             options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow
               owner:self
            userInfo:nil]];
}

- (void)mouseEntered:(NSEvent *)event {
    (void) event;
    _hover.target = 1;
}

- (void)mouseExited:(NSEvent *)event {
    (void) event;
    _hover.target = 0;
}

- (void)drawRect:(NSRect)dirty {
    (void) dirty;
    NSColor *fill = nil, *stroke = nil, *ink;
    switch (_style) {
        case SCButtonFilled:
            fill = M(SCRolePrimary); ink = M(SCRoleOnPrimary); break;
        case SCButtonTonal:
            fill = M(SCRoleSecondaryContainer);
            ink = M(SCRoleOnSecondaryContainer); break;
        case SCButtonOutlined:
            stroke = M(SCRoleOutline); ink = M(SCRolePrimary); break;
        case SCButtonText:
            ink = M(SCRolePrimary); break;
        case SCButtonDanger:
            stroke = M(SCRoleOutlineVariant); ink = NSColor.systemRedColor; break;
        case SCButtonInverse:
            ink = M(SCRoleInversePrimary); break;
        case SCButtonOnContainer:
            fill = M(SCRoleOnPrimaryContainer); ink = M(SCRolePrimaryContainer);
            break;
        case SCButtonOutlinedOnContainer:
            stroke = [M(SCRoleOnPrimaryContainer) colorWithAlphaComponent:0.4];
            ink = M(SCRoleOnPrimaryContainer); break;
    }
    CGFloat alpha = self.enabled ? 1 : 0.38;
    NSRect b = self.bounds;
    // The corners are less round while pressed
    _press.target = self.isHighlighted && self.enabled ? 1 : 0;
    CGFloat radius = MIN(b.size.height / 2,
                         lerp(b.size.height / 2, 9, _press.value));
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:b
                                                         xRadius:radius
                                                         yRadius:radius];
    if (fill) {
        [[fill colorWithAlphaComponent:alpha] setFill];
        [path fill];
    }
    CGFloat overlay = MAX(0.08 * clamp01(_hover.value),
                          0.16 * clamp01(_press.value));
    if (overlay > 0 && self.enabled) {
        [[ink colorWithAlphaComponent:overlay] setFill];
        [path fill];
    }
    if (stroke) {
        NSBezierPath *outline = [NSBezierPath
            bezierPathWithRoundedRect:NSInsetRect(b, 0.5, 0.5)
                              xRadius:radius - 0.5
                              yRadius:radius - 0.5];
        [[stroke colorWithAlphaComponent:alpha] setStroke];
        [outline stroke];
    }
    NSDictionary *attrs = @{
        NSFontAttributeName: self.labelFont,
        NSForegroundColorAttributeName: [ink colorWithAlphaComponent:alpha],
    };
    NSSize text = [self.title sizeWithAttributes:attrs];
    CGFloat content = text.width + (_icon ? (self.title.length ? 22 : 16) : 0);
    CGFloat x = round(NSMidX(b) - content / 2);
    if (_icon) {
        NSImage *icon = _icon;
        NSImage *tinted = [NSImage imageWithSize:icon.size flipped:NO
                                  drawingHandler:^BOOL(NSRect rect) {
            [icon drawInRect:rect];
            [ink set];
            NSRectFillUsingOperation(rect, NSCompositingOperationSourceAtop);
            return YES;
        }];
        NSSize s = tinted.size;
        NSRect rect = NSMakeRect(x, round(NSMidY(b) - s.height / 2), s.width,
                                 s.height);
        [NSGraphicsContext saveGraphicsState];
        if (_turns.value != _turns.target) {
            NSAffineTransform *turn = [NSAffineTransform transform];
            [turn translateXBy:NSMidX(rect) yBy:NSMidY(rect)];
            [turn rotateByDegrees:360 * _turns.value];
            [turn translateXBy:-NSMidX(rect) yBy:-NSMidY(rect)];
            [turn concat];
        }
        [tinted drawInRect:rect
                  fromRect:NSZeroRect operation:NSCompositingOperationSourceOver
                  fraction:alpha respectFlipped:YES hints:nil];
        [NSGraphicsContext restoreGraphicsState];
        x += 22;
    }
    [self.title drawAtPoint:NSMakePoint(x, round(NSMidY(b) - text.height / 2))
             withAttributes:attrs];
}

@end

// M3 Expressive connected button group (single selection)
@interface SCButtonGroup : NSView
@property(nonatomic) id value;
@property(nonatomic, weak) id target;
@property(nonatomic) SEL action;
- (instancetype)initWithItems:(NSArray *)items; // [[title, value]]
@end

@interface SCGroupButton : NSButton
@property(nonatomic) BOOL first, last, selected;
@end

@implementation SCGroupButton {
    SCSpring *_selection;
    SCSpring *_press;
}

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    _selection = [[SCSpring alloc] initWithView:self];
    _selection.stiffness = 480;
    _selection.damping = 0.8;
    _selection.resizes = YES;
    _press = [[SCSpring alloc] initWithView:self];
    _press.stiffness = 800;
    return self;
}

- (void)setSelected:(BOOL)selected {
    _selected = selected;
    _selection.target = selected ? 1 : 0;
}

- (BOOL)isFlipped {
    return YES;
}

- (NSFont *)labelFont {
    return [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
}

- (NSSize)intrinsicContentSize {
    CGFloat w = [self.title sizeWithAttributes:@{NSFontAttributeName:
                                                     self.labelFont}].width;
    // Not rounded, for a smooth animation
    return NSMakeSize(ceil(w) + 28 + 18 * MAX(0, _selection.value), 34);
}

- (void)drawRect:(NSRect)dirty {
    (void) dirty;
    NSRect b = self.bounds;
    CGFloat p = clamp01(_selection.value);
    _press.target = self.isHighlighted ? 1 : 0;
    CGFloat press = clamp01(_press.value);
    CGFloat big = b.size.height / 2, small = 7;
    CGFloat round_corner = lerp(small, big, p);
    CGFloat l = _first ? big : round_corner;
    CGFloat r = _last ? big : round_corner;
    NSBezierPath *path = corner_path(b, l, r, r, l);
    NSColor *fill = mix(M(SCRoleSurfaceContainerHighest), M(SCRolePrimary), p);
    NSColor *ink = mix(M(SCRoleOnSurfaceVariant), M(SCRoleOnPrimary), snappy(p));
    [fill setFill];
    [path fill];
    if (press > 0) {
        [[ink colorWithAlphaComponent:0.12 * press] setFill];
        [path fill];
    }
    NSDictionary *attrs = @{
        NSFontAttributeName: self.labelFont,
        NSForegroundColorAttributeName: ink,
    };
    NSSize text = [self.title sizeWithAttributes:attrs];
    CGFloat content = text.width + 18 * p;
    CGFloat x = NSMidX(b) - content / 2;
    if (p == 0 || p == 1) {
        x = round(x);
    }
    if (p > 0) {
        NSImage *check = symbol(@"checkmark", nil, 10, NSFontWeightBold);
        NSImage *tinted = [NSImage imageWithSize:check.size flipped:NO
                                  drawingHandler:^BOOL(NSRect rect) {
            [check drawInRect:rect];
            [ink set];
            NSRectFillUsingOperation(rect, NSCompositingOperationSourceAtop);
            return YES;
        }];
        NSSize s = tinted.size;
        [tinted drawInRect:NSMakeRect(x, round(NSMidY(b) - s.height / 2),
                                      s.width, s.height)
                  fromRect:NSZeroRect operation:NSCompositingOperationSourceOver
                  fraction:p * p respectFlipped:YES hints:nil];
        x += 18 * p;
    }
    [self.title drawAtPoint:NSMakePoint(x, round(NSMidY(b) - text.height / 2))
             withAttributes:attrs];
}

@end

@implementation SCButtonGroup {
    NSArray *_items;
    NSMutableArray<SCGroupButton *> *_buttons;
}

- (instancetype)initWithItems:(NSArray *)items {
    self = [super initWithFrame:NSZeroRect];
    _items = items;
    _buttons = [NSMutableArray array];
    NSStackView *stack = [[NSStackView alloc] init];
    stack.spacing = 2;
    for (NSUInteger i = 0; i < items.count; ++i) {
        SCGroupButton *b = [[SCGroupButton alloc] initWithFrame:NSZeroRect];
        b.title = items[i][0];
        b.bordered = NO;
        b.first = i == 0;
        b.last = i == items.count - 1;
        b.tag = (NSInteger) i;
        b.target = self;
        b.action = @selector(clicked:);
        [stack addArrangedSubview:b];
        [_buttons addObject:b];
    }
    pin(stack, self, NSEdgeInsetsMake(0, 0, 0, 0));
    return self;
}

- (void)setValue:(id)value {
    _value = value;
    for (SCGroupButton *b in _buttons) {
        b.selected = [_items[(NSUInteger) b.tag][1] isEqual:value];
        [b invalidateIntrinsicContentSize];
        b.needsDisplay = YES;
    }
}

- (void)clicked:(SCGroupButton *)sender {
    self.value = _items[(NSUInteger) sender.tag][1];
    [NSApp sendAction:_action to:_target from:self];
}

@end

// M3 Expressive slider: a thick track, split around a bar handle
@interface SCSliderCell : NSSliderCell
@end

@implementation SCSliderCell

- (CGFloat)fraction {
    double range = self.maxValue - self.minValue;
    return range > 0 ? (self.doubleValue - self.minValue) / range : 0;
}

- (NSRect)knobRectFlipped:(BOOL)flipped {
    (void) flipped;
    NSRect b = self.controlView.bounds;
    CGFloat x = NSMinX(b) + 2 + (b.size.width - 4 - 4) * self.fraction;
    return NSMakeRect(x, NSMinY(b) + 2, 4, b.size.height - 4);
}

- (void)drawBarInside:(NSRect)rect flipped:(BOOL)flipped {
    (void) rect;
    (void) flipped;
    NSRect b = self.controlView.bounds;
    NSRect knob = [self knobRectFlipped:YES];
    CGFloat h = 14, y = NSMidY(b) - h / 2, gap = 5;
    NSRect active = NSMakeRect(NSMinX(b), y, MAX(0, NSMinX(knob) - gap - NSMinX(b)), h);
    NSRect rest = NSMakeRect(NSMaxX(knob) + gap, y,
                             MAX(0, NSMaxX(b) - NSMaxX(knob) - gap), h);
    [M(SCRolePrimary) setFill];
    [corner_path(active, h / 2, 3, 3, h / 2) fill];
    [M(SCRoleSecondaryContainer) setFill];
    [corner_path(rest, 3, h / 2, h / 2, 3) fill];
}

- (void)drawKnob:(NSRect)knobRect {
    [M(SCRolePrimary) setFill];
    [[NSBezierPath bezierPathWithRoundedRect:[self knobRectFlipped:YES]
                                     xRadius:2 yRadius:2] fill];
    (void) knobRect;
}

- (BOOL)_usesCustomTrackImage {
    return YES;
}

@end

/* ---- Window ---- */

#define WINDOW_WIDTH 920
#define WINDOW_HEIGHT 660
#define LIST_WIDTH 308
#define PAGE_WIDTH 560
#define TEXT_WIDTH 330

typedef NS_ENUM(NSInteger, SCPage) {
    SCPageDevices,
    SCPageGeneral,
    SCPageDisplay,
    SCPageSound,
    SCPageControl,
    SCPageFiles,
    SCPageUnlock,
    SCPageRoot,
    SCPageAbout,
    SCPageCount,
};

@interface SCSettings () <NSTextFieldDelegate>
@end

@implementation SCSettings {
    __weak id<SCSettingsDelegate> _delegate;
    NSWindow *_window;
    NSView *_root;
    NSView *_list;
    NSView *_detail;
    NSStackView *_cats;
    SCSurface *_catIndicator; // behind the selected category
    NSTextField *_search;
    NSMutableDictionary<NSNumber *, NSView *> *_pages;
    SCPage _page;
    NSMutableArray *_controls; // identifier: the key (switches, groups...)
    NSMutableArray<SCSurface *> *_radios; // identifier: key, value: value
    NSImage *_wallpaper;

    // A setting applied on the next connection has changed
    BOOL _pending;
    SCSurface *_snackbar;
    NSTextField *_snackText;
    SCPill *_snackAction;
    NSTimer *_snackTimer;

    // Connected device
    NSDictionary<NSString *, NSString *> *_info;
    NSArray<SCDevice *> *_devices;
    NSString *_rootStatus;
    NSString *_rootSerial;
    BOOL _rootChecking;
    NSUInteger _loadGeneration;
    BOOL _loading;

    // List pane
    SCSurface *_cardArt;
    NSTextField *_cardName;
    NSTextField *_cardStatus;
    SCSurface *_cardDot;

    // Devices page
    SCSurface *_heroPhone;
    NSTextField *_heroClock;
    NSTextField *_heroName;
    NSTextField *_heroModel;
    NSStackView *_heroChips;
    NSStackView *_heroMetrics;
    SCPill *_heroConnect;
    SCPill *_heroDisconnect;
    NSStackView *_deviceList;
    NSTextField *_scanLabel;

    // Display page
    NSTextField *_resLabel;
    SCSurface *_resOut;
    NSLayoutConstraint *_resWidth;
    NSLayoutConstraint *_resHeight;
    NSTextField *_rateLabel;
    NSTextField *_rateCost;
    NSTextField *_awdlSub;
    SCSwitch *_awdlSwitch;

    // Dialog
    NSView *_scrim;
    NSView *_dialog;
    NSTextField *_dialogStatus;
    NSTextField *_dialogAddress;
    NSTextField *_dialogCode;
    NSSecureTextField *_dialogPassword;
    NSTimer *_pairTimer;
    NSString *_pairName;
    NSString *_pairPassword;
    BOOL _pairing;
    void (^_dialogConfirm)(void);

    // Unlock and root pages
    NSStackView *_savedList;
    SCSurface *_lockArt;
    NSTextField *_rootSub;
    NSStackView *_rootEnd;
    SCSwitch *_rootSwitch;
    SCSwitch *_touchIdSwitch;

    NSTextField *_macFolderLabel;
    SCPill *_rootCheck;
    BOOL _rebuildScheduled;
}

- (instancetype)initWithDelegate:(id<SCSettingsDelegate>)delegate {
    self = [super init];
    _delegate = delegate;
    _controls = [NSMutableArray array];
    _radios = [NSMutableArray array];
    _pages = [NSMutableDictionary dictionary];
    // The user may come back from the system settings (see setPauseAwdl:)
    [NSNotificationCenter.defaultCenter
        addObserver:self
           selector:@selector(refresh)
               name:NSApplicationDidBecomeActiveNotification
             object:nil];
    return self;
}

/* Building blocks */

- (NSView *)lead:(NSString *)name tone:(SCTone)t size:(CGFloat)size {
    SCSurface *circle = [[SCSurface alloc] init];
    circle.fill = tone(t.hue, t.gray, NO);
    [circle setRadius:size / 2];
    fix_size(circle, size, size);
    NSImageView *image = [NSImageView imageViewWithImage:
        symbol(name, @"circle.fill", round(size * 0.42), NSFontWeightMedium)];
    image.contentTintColor = tone(t.hue, t.gray, YES);
    image.translatesAutoresizingMaskIntoConstraints = NO;
    [circle addSubview:image];
    [NSLayoutConstraint activateConstraints:@[
        [image.centerXAnchor constraintEqualToAnchor:circle.centerXAnchor],
        [image.centerYAnchor constraintEqualToAnchor:circle.centerYAnchor],
    ]];
    return circle;
}

- (NSView *)lead:(NSString *)name tone:(SCTone)t {
    return [self lead:name tone:t size:36];
}

- (SCSwitch *)switchFor:(NSString *)key {
    SCSwitch *control = [[SCSwitch alloc] initWithFrame:NSZeroRect];
    control.identifier = key;
    control.target = self;
    control.action = @selector(changed:);
    control.accessibilityLabel = key;
    [_controls addObject:control];
    return control;
}

- (SCButtonGroup *)group:(NSString *)key items:(NSArray *)items {
    SCButtonGroup *group = [[SCButtonGroup alloc] initWithItems:items];
    group.identifier = key;
    group.target = self;
    group.action = @selector(changed:);
    [_controls addObject:group];
    return group;
}

- (SCPill *)pill:(NSString *)title
           style:(SCButtonStyle)style
          symbol:(NSString *)name
          action:(SEL)action {
    SCPill *button = [[SCPill alloc] initWithTitle:title style:style];
    if (name) {
        button.icon = symbol(name, nil, 12, NSFontWeightSemibold);
    }
    button.target = self;
    button.action = action;
    [button setContentHuggingPriority:NSLayoutPriorityRequired
                       forOrientation:NSLayoutConstraintOrientationHorizontal];
    [button setContentCompressionResistancePriority:NSLayoutPriorityRequired
        forOrientation:NSLayoutConstraintOrientationHorizontal];
    return button;
}

- (NSView *)textStack:(NSString *)title subtitle:(NSString *)subtitle
                width:(CGFloat)width {
    NSTextField *titleLabel = text_label(title, [NSFont systemFontOfSize:13.5],
                                         nil);
    titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
    titleLabel.maximumNumberOfLines = 2;
    titleLabel.preferredMaxLayoutWidth = width;
    titleLabel.cell.wraps = YES;
    NSMutableArray *views = [NSMutableArray arrayWithObject:titleLabel];
    if (subtitle.length) {
        [views addObject:wrapping_label(subtitle, 11.5, nil, width)];
    }
    NSStackView *stack = [NSStackView stackViewWithViews:views];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 2;
    [stack setContentHuggingPriority:1
                      forOrientation:NSLayoutConstraintOrientationHorizontal];
    [stack setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
        forOrientation:NSLayoutConstraintOrientationHorizontal];
    return stack;
}

- (SCSurface *)itemSurface {
    SCSurface *item = [[SCSurface alloc] init];
    item.fill = M(SCRoleItem);
    return item;
}

// A list item: [lead] title / subtitle [end]
- (SCSurface *)item:(NSView *)lead
              title:(NSString *)title
           subtitle:(NSString *)subtitle
                end:(NSView *)end {
    SCSurface *item = [self itemSurface];
    NSMutableArray *views = [NSMutableArray array];
    if (lead) {
        [views addObject:lead];
    }
    [views addObject:[self textStack:title subtitle:subtitle
                               width:end ? TEXT_WIDTH : 440]];
    if (end) {
        [end setContentHuggingPriority:NSLayoutPriorityRequired
                        forOrientation:NSLayoutConstraintOrientationHorizontal];
        [end setContentCompressionResistancePriority:NSLayoutPriorityRequired
            forOrientation:NSLayoutConstraintOrientationHorizontal];
        [views addObject:end];
    }
    NSStackView *row = [NSStackView stackViewWithViews:views];
    row.spacing = 14;
    row.alignment = NSLayoutAttributeCenterY;
    pin(row, item, NSEdgeInsetsMake(12, 16, 12, 16));
    [item.heightAnchor constraintGreaterThanOrEqualToConstant:58].active = YES;
    return item;
}

// A list item with its control below the text
- (SCSurface *)stackedItem:(NSView *)lead
                     title:(NSString *)title
                  subtitle:(NSString *)subtitle
                   control:(NSView *)control {
    SCSurface *item = [self itemSurface];
    NSMutableArray *top = [NSMutableArray array];
    if (lead) {
        [top addObject:lead];
    }
    [top addObject:[self textStack:title subtitle:subtitle width:440]];
    NSStackView *head = [NSStackView stackViewWithViews:top];
    head.spacing = 14;
    head.alignment = NSLayoutAttributeCenterY;
    NSStackView *stack = [NSStackView stackViewWithViews:@[head, control]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 12;
    pin(stack, item, NSEdgeInsetsMake(14, 16, 14, 16));
    return item;
}

// Grouped list: large outer corners, small inner corners, 2px apart
- (NSStackView *)list:(NSArray<NSView *> *)items {
    NSStackView *list = [[NSStackView alloc] init];
    list.orientation = NSUserInterfaceLayoutOrientationVertical;
    list.alignment = NSLayoutAttributeLeading;
    list.spacing = 2;
    [self setItems:items ofList:list];
    return list;
}

- (void)setItems:(NSArray<NSView *> *)items ofList:(NSStackView *)list {
    for (NSView *view in list.arrangedSubviews.copy) {
        [list removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    for (NSUInteger i = 0; i < items.count; ++i) {
        NSView *view = items[i];
        if ([view isKindOfClass:SCSurface.class]) {
            SCSurface *s = (SCSurface *) view;
            CGFloat top = i == 0 ? 18 : 4;
            CGFloat bottom = i == items.count - 1 ? 18 : 4;
            s.tl = s.tr = top;
            s.bl = s.br = bottom;
        }
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [list addArrangedSubview:view];
        [view.widthAnchor constraintEqualToAnchor:list.widthAnchor].active = YES;
    }
}

- (NSView *)label:(NSString *)text accessory:(NSView *)accessory {
    NSTextField *label = text_label(text, [NSFont systemFontOfSize:12.5
                                                            weight:NSFontWeightSemibold],
                                    M(SCRolePrimary));
    NSMutableArray *views = [NSMutableArray arrayWithObject:label];
    if (accessory) {
        NSView *spacer = [[NSView alloc] init];
        [spacer setContentHuggingPriority:1
                           forOrientation:NSLayoutConstraintOrientationHorizontal];
        [views addObject:spacer];
        [views addObject:accessory];
    }
    NSStackView *stack = [NSStackView stackViewWithViews:views];
    stack.edgeInsets = NSEdgeInsetsMake(12, 18, 0, 8);
    stack.alignment = NSLayoutAttributeCenterY;
    if (accessory) {
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        [stack.widthAnchor constraintEqualToConstant:PAGE_WIDTH].active = YES;
    }
    return stack;
}

- (NSView *)label:(NSString *)text {
    return [self label:text accessory:nil];
}

- (NSView *)footer:(NSString *)text {
    NSImageView *icon = [NSImageView imageViewWithImage:
        symbol(@"info.circle", nil, 13, NSFontWeightRegular)];
    icon.contentTintColor = M(SCRoleOnSurfaceVariant);
    NSStackView *stack = [NSStackView stackViewWithViews:@[
        icon, wrapping_label(text, 11.5, nil, PAGE_WIDTH - 60)]];
    stack.alignment = NSLayoutAttributeTop;
    stack.spacing = 12;
    stack.edgeInsets = NSEdgeInsetsMake(6, 18, 0, 18);
    return stack;
}

- (NSView *)status:(NSString *)text fill:(NSColor *)fill ink:(NSColor *)ink {
    SCSurface *pill = [[SCSurface alloc] init];
    pill.fill = fill;
    [pill setRadius:11];
    NSTextField *label = text_label(text, [NSFont systemFontOfSize:11
                                                            weight:NSFontWeightMedium],
                                    ink);
    pin(label, pill, NSEdgeInsetsMake(4, 10, 4, 10));
    return pill;
}

- (NSView *)chip:(NSString *)text symbol:(NSString *)name {
    SCSurface *chip = [[SCSurface alloc] init];
    chip.stroke = [M(SCRoleOnPrimaryContainer) colorWithAlphaComponent:0.3];
    [chip setRadius:8];
    NSImageView *icon = [NSImageView imageViewWithImage:
        symbol(name, @"circle.fill", 11, NSFontWeightSemibold)];
    icon.contentTintColor = M(SCRoleOnPrimaryContainer);
    NSTextField *label = text_label(text, [NSFont systemFontOfSize:12
                                                            weight:NSFontWeightMedium],
                                    M(SCRoleOnPrimaryContainer));
    NSStackView *stack = [NSStackView stackViewWithViews:@[icon, label]];
    stack.spacing = 5;
    pin(stack, chip, NSEdgeInsetsMake(5, 8, 5, 10));
    return chip;
}

- (NSView *)keycap:(NSString *)text {
    SCSurface *cap = [[SCSurface alloc] init];
    cap.fill = M(SCRoleSurfaceContainerHighest);
    [cap setRadius:7];
    NSTextField *label = text_label(text, [NSFont systemFontOfSize:11.5
                                                            weight:NSFontWeightMedium],
                                    nil);
    label.alignment = NSTextAlignmentCenter;
    pin(label, cap, NSEdgeInsetsMake(3, 8, 3, 8));
    [cap.widthAnchor constraintGreaterThanOrEqualToConstant:26].active = YES;
    return cap;
}

- (NSView *)keys:(NSArray<NSString *> *)keys {
    NSMutableArray *caps = [NSMutableArray array];
    for (NSString *key in keys) {
        [caps addObject:[self keycap:key]];
    }
    NSStackView *stack = [NSStackView stackViewWithViews:caps];
    stack.spacing = 4;
    return stack;
}

// A radio list item: selecting it sets the setting
- (SCSurface *)radio:(NSString *)key
               value:(NSString *)value
               title:(NSString *)title
            subtitle:(NSString *)subtitle {
    SCSurface *dot = [[SCSurface alloc] init];
    [dot setRadius:10];
    dot.strokeWidth = 2;
    fix_size(dot, 20, 20);
    SCSurface *inner = [[SCSurface alloc] init];
    [inner setRadius:5];
    inner.fill = M(SCRolePrimary);
    fix_size(inner, 10, 10);
    [dot addSubview:inner];
    [NSLayoutConstraint activateConstraints:@[
        [inner.centerXAnchor constraintEqualToAnchor:dot.centerXAnchor],
        [inner.centerYAnchor constraintEqualToAnchor:dot.centerYAnchor],
    ]];
    SCSurface *item = [self item:dot title:title subtitle:subtitle end:nil];
    item.hoverFill = [M(SCRoleItem) blendedColorWithFraction:0.05
                                                     ofColor:M(SCRoleOnSurface)];
    item.identifier = key;
    item.value = value;
    item.target = self;
    item.action = @selector(radioClicked:);
    item.accessibilityRole = NSAccessibilityRadioButtonRole;
    item.accessibilityLabel = title;
    [_radios addObject:item];
    return item;
}

- (SCSurface *)clickableItem:(NSView *)lead
                       title:(NSString *)title
                    subtitle:(NSString *)subtitle
                      action:(SEL)action {
    NSImageView *chevron = [NSImageView imageViewWithImage:
        symbol(@"chevron.right", nil, 11, NSFontWeightSemibold)];
    chevron.contentTintColor = M(SCRoleOnSurfaceVariant);
    SCSurface *item = [self item:lead title:title subtitle:subtitle end:chevron];
    item.hoverFill = [M(SCRoleItem) blendedColorWithFraction:0.05
                                                     ofColor:M(SCRoleOnSurface)];
    item.target = self;
    item.action = action;
    item.accessibilityRole = NSAccessibilityButtonRole;
    item.accessibilityLabel = title;
    return item;
}

// A scrollable page, with a large title
- (NSView *)page:(NSString *)title
        subtitle:(NSString *)subtitle
           items:(NSArray<NSView *> *)items {
    NSMutableArray *views = [NSMutableArray array];
    NSTextField *titleLabel = text_label(title, rounded_font(32, NSFontWeightRegular),
                                         nil);
    [views addObject:titleLabel];
    if (subtitle.length) {
        [views addObject:wrapping_label(subtitle, 12.5, nil, PAGE_WIDTH - 10)];
    }
    [views addObjectsFromArray:items];

    NSStackView *stack = [NSStackView stackViewWithViews:views];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 8;
    [stack setCustomSpacing:6 afterView:titleLabel];
    [stack setCustomSpacing:18 afterView:views[subtitle.length ? 1 : 0]];
    for (NSView *view in items) {
        if ([view isKindOfClass:SCSurface.class]
                || ([view isKindOfClass:NSStackView.class]
                    && ((NSStackView *) view).orientation
                        == NSUserInterfaceLayoutOrientationVertical)) {
            [view.widthAnchor constraintEqualToConstant:PAGE_WIDTH].active = YES;
        }
    }
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    SCFlippedView *document = [[SCFlippedView alloc] init];
    document.translatesAutoresizingMaskIntoConstraints = NO;
    [document addSubview:stack];

    NSScrollView *scroll = [[NSScrollView alloc] init];
    scroll.drawsBackground = NO;
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.documentView = document;
    NSClipView *clip = scroll.contentView;
    [NSLayoutConstraint activateConstraints:@[
        [document.topAnchor constraintEqualToAnchor:clip.topAnchor],
        [document.leadingAnchor constraintEqualToAnchor:clip.leadingAnchor],
        [document.widthAnchor constraintEqualToAnchor:clip.widthAnchor],
        [stack.topAnchor constraintEqualToAnchor:document.topAnchor constant:30],
        [stack.bottomAnchor constraintEqualToAnchor:document.bottomAnchor
                                           constant:-90],
        [stack.centerXAnchor constraintEqualToAnchor:document.centerXAnchor],
        [stack.widthAnchor constraintEqualToConstant:PAGE_WIDTH],
    ]];
    return scroll;
}

/* Values */

- (void)changed:(id)control {
    NSString *key = [control identifier];
    id value;
    if ([control isKindOfClass:SCButtonGroup.class]) {
        value = ((SCButtonGroup *) control).value;
    } else {
        value = @(((NSButton *) control).state == NSControlStateValueOn);
    }
    [self setValue:value forSetting:key];
}

- (void)radioClicked:(SCSurface *)item {
    [self setValue:item.value forSetting:item.identifier];
}

- (void)setValue:(id)value forSetting:(NSString *)key {
    if (!value) {
        return;
    }
    if ([key isEqualToString:@"screenOff"]) {
        [_delegate settingsSetScreenOff:[value boolValue]];
        [self refresh];
        return;
    }
    if ([key isEqualToString:@"pauseAwdl"]) {
        [self setPauseAwdl:[value boolValue]];
        [self refresh];
        return;
    }
    [sc_settings_prefs() setObject:value forKey:key];
    [_delegate settingsChanged:key];
    if ([option_keys() containsObject:key] && [_delegate settingsCanReconnect]) {
        _pending = YES;
    }
    [self refresh];
    [self updateSnackbar];
}

- (void)refresh {
    if (!_window) {
        return;
    }
    NSUserDefaults *p = sc_settings_prefs();
    for (id control in _controls) {
        id value = [p objectForKey:[control identifier]];
        if ([control isKindOfClass:SCButtonGroup.class]) {
            ((SCButtonGroup *) control).value = value;
        } else {
            ((NSButton *) control).state = [value boolValue]
                                         ? NSControlStateValueOn
                                         : NSControlStateValueOff;
        }
    }
    for (SCSurface *item in _radios) {
        id value = [p objectForKey:item.identifier];
        BOOL on = [[value description] isEqualToString:item.value];
        SCSurface *dot = (SCSurface *) [self radioDot:item];
        dot.stroke = on ? M(SCRolePrimary) : M(SCRoleOnSurfaceVariant);
        NSView *inner = dot.subviews.firstObject;
        if (on && inner.hidden) {
            animate_from(inner, 0, 0.01, NO, 0);
        }
        inner.hidden = !on;
        dot.needsDisplay = YES;
        item.accessibilityValue = @(on);
    }
    _touchIdSwitch.enabled = [p boolForKey:@"unlockPanel"];
    _macFolderLabel.stringValue =
        [sc_settings_mac_folder().path stringByAbbreviatingWithTildeInPath];
    [self updateResolution];
    [self updateBitRateLabels];
    [self updateAwdl];
    [self updateRoot];
    // The lists are rebuilt later: the clicked control may be one of their
    // items, it must not be removed while it handles the click
    if (!_rebuildScheduled) {
        _rebuildScheduled = YES;
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_rebuildScheduled = NO;
            [self updateDeviceViews];
            [self updateSavedPasswords];
            [self updateCategories];
        });
    }
}

- (NSView *)radioDot:(SCSurface *)item {
    NSStackView *row = item.subviews.firstObject;
    return row.arrangedSubviews.firstObject;
}

- (void)connectionChanged {
    _pending = NO;
    if (!_window) {
        return;
    }
    [self updateSnackbar];
    [self reloadDevices];
    [self refresh];
}

/* Snackbar */

- (void)updateSnackbar {
    if (_pending && [_delegate settingsCanReconnect]) {
        [self snackbar:tr(@"Some settings apply after reconnecting.",
                          @"已更改的设置会在重新连接后生效")
                action:tr(@"Reconnect", @"重新连接")
            persistent:YES];
    } else if (!_snackTimer) {
        [self hideSnackbar];
    }
}

- (void)hideSnackbar {
    if (!_snackbar.hidden) {
        animate_out(_snackbar, 16, 0.14);
        _snackbar.hidden = YES;
    }
}

- (void)snackbar:(NSString *)text action:(NSString *)action persistent:(BOOL)persistent {
    _snackText.stringValue = text;
    _snackAction.hidden = !action;
    if (action) {
        _snackAction.title = action;
        [_snackAction invalidateIntrinsicContentSize];
    }
    if (_snackbar.hidden) {
        _snackbar.hidden = NO;
        [_detail layoutSubtreeIfNeeded];
        animate_from(_snackbar, 40, 0.94, YES, 0);
    }
    [_snackTimer invalidate];
    _snackTimer = nil;
    if (!persistent) {
        __weak SCSettings *weak_self = self;
        _snackTimer = [NSTimer scheduledTimerWithTimeInterval:2.6 repeats:NO
                                                        block:^(NSTimer *t) {
            (void) t;
            SCSettings *strong = weak_self;
            if (strong) {
                strong->_snackTimer = nil;
                [strong updateSnackbar];
            }
        }];
    }
}

- (void)toast:(NSString *)text {
    [self snackbar:text action:nil persistent:NO];
}

- (void)snackbarAction:(id)sender {
    (void) sender;
    if (_pending) {
        _pending = NO;
        [_delegate settingsReconnect];
        [self toast:tr(@"Reconnecting…", @"正在重新连接…")];
    }
}

- (void)snackbarClose:(id)sender {
    (void) sender;
    [_snackTimer invalidate];
    _snackTimer = nil;
    [self hideSnackbar];
}

/* Device state */

- (NSString *)deviceName {
    NSUserDefaults *p = sc_settings_prefs();
    return [p stringForKey:@"name"] ?: [p stringForKey:@"model"] ?: @"Android";
}

- (void)reloadDevices {
    NSString *serial = [_delegate settingsSerial];
    NSUInteger generation = ++_loadGeneration;
    _loading = YES;
    _scanLabel.stringValue = tr(@"Searching…", @"正在查找…");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *info = serial ? query_device_info(serial) : nil;
        NSArray *devices = list_devices();
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self->_loadGeneration) {
                return;
            }
            self->_loading = NO;
            self->_info = info;
            self->_devices = devices;
            if (![serial isEqualToString:self->_rootSerial]) {
                self->_rootStatus = nil;
                self->_rootSerial = nil;
            }
            self->_scanLabel.stringValue = tr(@"Just now", @"刚刚更新");
            [self refresh];
        });
    });
}

- (NSString *)connectionText:(NSString *)serial {
    if (!serial) {
        return tr(@"Not connected", @"未连接");
    }
    if ([serial hasPrefix:@"emulator-"]) {
        return tr(@"Emulator", @"模拟器");
    }
    if ([serial hasSuffix:@":5555"]) {
        return tr(@"Hotspot", @"手机热点");
    }
    return is_wireless(serial) ? @"Wi‑Fi" : @"USB";
}

- (NSString *)phoneFolderName {
    NSString *folder = sc_settings_phone_folder();
    for (NSArray *f in phone_folders()) {
        if ([f[1] isEqualToString:folder]) {
            return f[0];
        }
    }
    return folder.lastPathComponent;
}

- (NSString *)summaryForPage:(SCPage)page {
    NSUserDefaults *p = sc_settings_prefs();
    NSString *serial = [_delegate settingsSerial];
    switch (page) {
        case SCPageDevices:
            return serial ? [NSString stringWithFormat:@"%@ · %@",
                             [self deviceName], [self connectionText:serial]]
                          : tr(@"Not connected", @"未连接");
        case SCPageGeneral: {
            NSInteger idle = [p integerForKey:@"idleTimeout"];
            NSString *screen = [p boolForKey:@"screenOff"]
                ? tr(@"Screen off", @"镜像时熄屏") : tr(@"Screen on", @"保持亮屏");
            NSString *pause = idle > 0
                ? [NSString stringWithFormat:tr(@"pause after %ld min",
                                                @"闲置 %ld 分钟暂停"), (long) idle]
                : tr(@"no auto pause", @"不自动暂停");
            return [NSString stringWithFormat:@"%@ · %@", screen, pause];
        }
        case SCPageDisplay: {
            NSInteger size = [p integerForKey:@"maxSize"];
            NSInteger rate = [p integerForKey:@"videoBitRate"];
            NSString *codec = [[p stringForKey:@"videoCodec"] uppercaseString];
            codec = [codec stringByReplacingOccurrencesOfString:@"H2"
                                                     withString:@"H.2"];
            NSString *res = size < 0 ? tr(@"Automatic", @"自动")
                : size ? [NSString stringWithFormat:@"%ld px", (long) size]
                       : tr(@"Full resolution", @"原始分辨率");
            if (rate < 0) {
                return [NSString stringWithFormat:@"%@ · %@", res, codec];
            }
            return [NSString stringWithFormat:@"%@ · %ld Mbps · %@", res,
                    (long) (rate ?: 8), codec];
        }
        case SCPageSound: {
            NSString *sound = [p stringForKey:@"sound"];
            return [sound isEqualToString:@"both"] ? tr(@"Mac and phone", @"Mac 和手机同时播放")
                 : [sound isEqualToString:@"mic"] ? tr(@"Phone microphone", @"手机麦克风")
                 : [sound isEqualToString:@"off"] ? tr(@"Off", @"关闭")
                 : tr(@"Play on the Mac", @"在 Mac 上播放");
        }
        case SCPageControl:
            return tr(@"Trackpad, keyboard, clipboard", @"触控板、键盘、剪贴板");
        case SCPageFiles:
            return [NSString stringWithFormat:tr(@"Saved to %@", @"存到手机的「%@」"),
                                              [self phoneFolderName]];
        case SCPageUnlock: {
            NSUInteger count = sc_unlock_saved_passwords().count;
            return [NSString stringWithFormat:tr(@"Touch ID · %lu saved",
                                                 @"Touch ID · 已保存 %lu 个密码"),
                                              (unsigned long) count];
        }
        case SCPageRoot:
            if ([_rootStatus hasPrefix:@"granted"]) {
                return [p boolForKey:@"rootMode"]
                    ? tr(@"Granted · Secure windows shown", @"已获取 · 显示安全窗口")
                    : tr(@"Granted · Not used", @"已获取 · 未启用");
            }
            return [p boolForKey:@"rootMode"] ? tr(@"Secure windows shown",
                                                   @"显示安全窗口")
                                              : tr(@"Rooted phones only", @"适用于已 Root 的手机");
        default:
            return [NSString stringWithFormat:tr(@"Version %@ · Based on scrcpy",
                                                 @"版本 %@ · 基于 scrcpy"),
                    [NSBundle.mainBundle objectForInfoDictionaryKey:
                        @"CFBundleShortVersionString"] ?: @SCRCPY_VERSION];
    }
}

/* List pane */

- (NSArray *)pageDefinitions {
    return @[
        @[tr(@"Devices", @"设备"), @"iphone.radiowaves.left.and.right", @(0),
          @"phone connect pair qr wireless usb ip 手机 连接 配对 二维码 无线调试"],
        @[tr(@"General", @"通用"), @"gearshape.fill", @(1),
          @"screen awake top pause reset 熄屏 唤醒 置顶 暂停 闲置 重置"],
        @[tr(@"Display", @"画面"), @"rectangle.on.rectangle", @(2),
          @"resolution fps bit rate codec airdrop stutter 分辨率 帧率 码率 编码 解码 隔空投送 卡顿"],
        @[tr(@"Sound", @"声音"), @"speaker.wave.2.fill", @(3),
          @"audio microphone 音频 麦克风 播放"],
        @[tr(@"Control", @"控制"), @"hand.tap.fill", @(4),
          @"trackpad keyboard clipboard shortcut 触控板 滑动 键盘 剪贴板 快捷键"],
        @[tr(@"Files", @"文件"), @"folder.fill", @(5),
          @"drag drop save download 拖放 保存 下载 发送"],
        @[tr(@"Unlock", @"解锁与密码"), @"touchid", @(6),
          @"password lock touch id keychain pin 密码 锁屏 钥匙串"],
        @[@"Root", @"lock.shield.fill", @(7),
          @"kernelsu magisk secure 安全窗口 黑屏"],
        @[tr(@"About", @"关于"), @"info.circle.fill", @(8),
          @"version license open source 版本 开源 许可证"],
    ];
}

- (SCTone)toneForPage:(SCPage)page {
    static const SCTone tones[] = {
        {0.59, NO}, {0.62, YES}, {0.71, NO}, {0.95, NO}, {0.07, NO},
        {0.49, NO}, {0.37, NO}, {0.01, NO}, {0.62, YES},
    };
    return tones[page];
}

- (void)updateCategories {
    if (!_cats) {
        return;
    }
    NSString *query = _search.stringValue.lowercaseString;
    NSView *selectedCat;
    // Where the indicator is displayed now, even if it is moving
    [_catIndicator.superview layoutSubtreeIfNeeded];
    CGFloat old_y = NSMinY(_catIndicator.frame);
    CALayer *moving = [_catIndicator.layer animationForKey:@"sc.move"]
                    ? _catIndicator.layer.presentationLayer : nil;
    if (moving) {
        old_y += moving.transform.m42;
    }
    BOOL was_visible = !_catIndicator.hidden && _window.visible;
    for (NSView *view in _cats.arrangedSubviews.copy) {
        [_cats removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    NSArray *defs = [self pageDefinitions];
    for (NSInteger i = 0; i < SCPageCount; ++i) {
        NSString *title = defs[i][0];
        NSString *summary = [self summaryForPage:i];
        NSString *haystack = [[NSString stringWithFormat:@"%@ %@ %@", title,
                               summary, defs[i][3]] lowercaseString];
        if (query.length && ![haystack containsString:query]) {
            continue;
        }
        BOOL selected = i == _page;
        SCSurface *cat = [[SCSurface alloc] init];
        [cat setRadius:26];
        if (selected) {
            selectedCat = cat;
        } else {
            cat.hoverFill = [M(SCRoleOnSurface) colorWithAlphaComponent:0.06];
        }
        cat.target = self;
        cat.action = @selector(categoryClicked:);
        cat.value = [@(i) stringValue];
        cat.accessibilityRole = NSAccessibilityButtonRole;
        cat.accessibilityLabel = title;
        NSColor *ink = selected ? M(SCRoleOnSecondaryContainer) : M(SCRoleOnSurface);
        NSTextField *titleLabel = text_label(title,
            [NSFont systemFontOfSize:13.5 weight:NSFontWeightMedium], ink);
        NSTextField *summaryLabel = text_label(summary,
            [NSFont systemFontOfSize:11.5],
            selected ? [M(SCRoleOnSecondaryContainer) colorWithAlphaComponent:0.8]
                     : M(SCRoleOnSurfaceVariant));
        NSStackView *texts = [NSStackView stackViewWithViews:@[titleLabel,
                                                               summaryLabel]];
        texts.orientation = NSUserInterfaceLayoutOrientationVertical;
        texts.alignment = NSLayoutAttributeLeading;
        texts.spacing = 1;
        [texts setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
            forOrientation:NSLayoutConstraintOrientationHorizontal];
        NSStackView *row = [NSStackView stackViewWithViews:@[
            [self lead:defs[i][1] tone:[self toneForPage:i] size:36], texts]];
        row.spacing = 14;
        row.alignment = NSLayoutAttributeCenterY;
        pin(row, cat, NSEdgeInsetsMake(10, 12, 10, 12));
        cat.translatesAutoresizingMaskIntoConstraints = NO;
        [_cats addArrangedSubview:cat];
        [cat.widthAnchor constraintEqualToAnchor:_cats.widthAnchor].active = YES;
    }
    if (!_cats.arrangedSubviews.count) {
        NSTextField *empty = wrapping_label(
            [NSString stringWithFormat:tr(@"No settings for “%@”",
                                          @"没有找到「%@」相关的设置"),
                                       _search.stringValue],
            12, nil, LIST_WIDTH - 40);
        NSStackView *wrap = [NSStackView stackViewWithViews:@[empty]];
        wrap.edgeInsets = NSEdgeInsetsMake(16, 12, 0, 12);
        [_cats addArrangedSubview:wrap];
    }

    _catIndicator.hidden = !selectedCat;
    if (selectedCat) {
        // Removed along with the category
        pin_to(_catIndicator, selectedCat);
        [_catIndicator.superview layoutSubtreeIfNeeded];
        CGFloat offset = old_y - NSMinY(_catIndicator.frame);
        if (was_visible && fabs(offset) > 0.5) {
            animate_from(_catIndicator, offset, 1, NO, 0);
        }
    }
}

- (BOOL)control:(NSControl *)control
               textView:(NSTextView *)textView
    doCommandBySelector:(SEL)command {
    (void) textView;
    if (control == _search) {
        if (command == @selector(cancelOperation:) && _search.stringValue.length) {
            _search.stringValue = @"";
            [self updateCategories];
            return YES;
        }
        return NO;
    }
    if (_scrim && command == @selector(insertNewline:)) {
        [self confirmDialog:nil];
        return YES;
    }
    if (_scrim && command == @selector(cancelOperation:)) {
        [self closeDialog:nil];
        return YES;
    }
    return NO;
}

- (void)controlTextDidChange:(NSNotification *)notification {
    if (notification.object == _search) {
        [self updateCategories];
    }
}

- (void)categoryClicked:(SCSurface *)sender {
    SCPage page = sender.value.integerValue;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self selectPage:page];
    });
}

- (void)showDevicesPage:(id)sender {
    (void) sender;
    [self selectPage:SCPageDevices];
}

- (NSView *)makeListPane {
    NSTextField *title = text_label(tr(@"Settings", @"设置"),
                                    rounded_font(30, NSFontWeightMedium), nil);

    SCSurface *search = [[SCSurface alloc] init];
    search.fill = M(SCRoleSurfaceContainerHighest);
    [search setRadius:21];
    fix_size(search, 0, 42);
    NSImageView *glass = [NSImageView imageViewWithImage:
        symbol(@"magnifyingglass", nil, 13, NSFontWeightMedium)];
    glass.contentTintColor = M(SCRoleOnSurfaceVariant);
    _search = [[NSTextField alloc] init];
    _search.bordered = NO;
    _search.drawsBackground = NO;
    _search.focusRingType = NSFocusRingTypeNone;
    _search.font = [NSFont systemFontOfSize:13.5];
    _search.placeholderString = tr(@"Search settings", @"搜索设置");
    _search.delegate = self;
    NSStackView *searchStack = [NSStackView stackViewWithViews:@[glass, _search]];
    searchStack.spacing = 10;
    searchStack.translatesAutoresizingMaskIntoConstraints = NO;
    [search addSubview:searchStack];
    [NSLayoutConstraint activateConstraints:@[
        [searchStack.leadingAnchor constraintEqualToAnchor:search.leadingAnchor
                                                  constant:16],
        [searchStack.trailingAnchor constraintEqualToAnchor:search.trailingAnchor
                                                   constant:-16],
        [searchStack.centerYAnchor constraintEqualToAnchor:search.centerYAnchor],
    ]];

    // Device card
    SCSurface *card = [[SCSurface alloc] init];
    card.fill = M(SCRolePrimaryContainer);
    [card setRadius:24];
    card.target = self;
    card.action = @selector(showDevicesPage:);
    card.accessibilityRole = NSAccessibilityButtonRole;
    _cardArt = [[SCSurface alloc] init];
    [_cardArt setRadius:8];
    _cardArt.stroke = M(SCRoleOnPrimaryContainer);
    _cardArt.strokeWidth = 2.5;
    fix_size(_cardArt, 30, 52);
    _cardName = text_label(@"", rounded_font(16, NSFontWeightMedium),
                           M(SCRoleOnPrimaryContainer));
    _cardDot = [[SCSurface alloc] init];
    [_cardDot setRadius:4];
    fix_size(_cardDot, 8, 8);
    _cardStatus = text_label(@"", [NSFont systemFontOfSize:12],
                             [M(SCRoleOnPrimaryContainer) colorWithAlphaComponent:0.85]);
    NSStackView *statusLine = [NSStackView stackViewWithViews:@[_cardDot,
                                                                _cardStatus]];
    statusLine.spacing = 6;
    NSStackView *texts = [NSStackView stackViewWithViews:@[_cardName, statusLine]];
    texts.orientation = NSUserInterfaceLayoutOrientationVertical;
    texts.alignment = NSLayoutAttributeLeading;
    texts.spacing = 3;
    [texts setContentHuggingPriority:1
                      forOrientation:NSLayoutConstraintOrientationHorizontal];
    SCSurface *go = [[SCSurface alloc] init];
    go.fill = M(SCRoleOnPrimaryContainer);
    [go setRadius:17];
    fix_size(go, 34, 34);
    NSImageView *goIcon = [NSImageView imageViewWithImage:
        symbol(@"arrow.right", nil, 13, NSFontWeightSemibold)];
    goIcon.contentTintColor = M(SCRolePrimaryContainer);
    goIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [go addSubview:goIcon];
    [NSLayoutConstraint activateConstraints:@[
        [goIcon.centerXAnchor constraintEqualToAnchor:go.centerXAnchor],
        [goIcon.centerYAnchor constraintEqualToAnchor:go.centerYAnchor],
    ]];
    NSStackView *cardRow = [NSStackView stackViewWithViews:@[_cardArt, texts, go]];
    cardRow.spacing = 14;
    cardRow.alignment = NSLayoutAttributeCenterY;
    pin(cardRow, card, NSEdgeInsetsMake(12, 16, 12, 12));

    _cats = [[NSStackView alloc] init];
    _cats.orientation = NSUserInterfaceLayoutOrientationVertical;
    _cats.alignment = NSLayoutAttributeLeading;
    _cats.spacing = 2;

    NSStackView *stack = [NSStackView stackViewWithViews:@[title, search, card,
                                                           _cats]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 14;
    [stack setCustomSpacing:12 afterView:title];
    for (NSView *view in @[search, card, _cats]) {
        [view.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
    }
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    SCFlippedView *document = [[SCFlippedView alloc] init];
    document.translatesAutoresizingMaskIntoConstraints = NO;
    _catIndicator = [[SCSurface alloc] init];
    _catIndicator.fill = M(SCRoleSecondaryContainer);
    [_catIndicator setRadius:26];
    _catIndicator.hidden = YES;
    [document addSubview:_catIndicator];
    [document addSubview:stack];
    NSScrollView *scroll = [[NSScrollView alloc] init];
    scroll.drawsBackground = NO;
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.documentView = document;
    NSClipView *clip = scroll.contentView;
    [NSLayoutConstraint activateConstraints:@[
        [document.topAnchor constraintEqualToAnchor:clip.topAnchor],
        [document.leadingAnchor constraintEqualToAnchor:clip.leadingAnchor],
        [document.widthAnchor constraintEqualToAnchor:clip.widthAnchor],
        [stack.topAnchor constraintEqualToAnchor:document.topAnchor constant:44],
        [stack.bottomAnchor constraintEqualToAnchor:document.bottomAnchor
                                           constant:-16],
        [stack.leadingAnchor constraintEqualToAnchor:document.leadingAnchor
                                            constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:document.trailingAnchor
                                             constant:-12],
    ]];
    return scroll;
}

/* Devices page */

- (NSView *)devicesPage {
    SCSurface *hero = [[SCSurface alloc] init];
    hero.fill = M(SCRolePrimaryContainer);
    [hero setRadius:26];
    NSColor *ink = M(SCRoleOnPrimaryContainer);

    _heroPhone = [[SCSurface alloc] init];
    [_heroPhone setRadius:20];
    _heroPhone.stroke = ink;
    _heroPhone.strokeWidth = 3.5;
    fix_size(_heroPhone, 92, 190);
    _heroClock = text_label(@"", rounded_font(30, NSFontWeightMedium),
                            NSColor.whiteColor);
    _heroClock.translatesAutoresizingMaskIntoConstraints = NO;
    [_heroPhone addSubview:_heroClock];
    [NSLayoutConstraint activateConstraints:@[
        [_heroClock.centerXAnchor constraintEqualToAnchor:_heroPhone.centerXAnchor],
        [_heroClock.topAnchor constraintEqualToAnchor:_heroPhone.topAnchor
                                             constant:30],
    ]];

    _heroName = text_label(@"", rounded_font(26, NSFontWeightMedium), ink);
    _heroModel = text_label(@"", [NSFont systemFontOfSize:12.5],
                            [ink colorWithAlphaComponent:0.8]);
    NSStackView *names = [NSStackView stackViewWithViews:@[_heroName, _heroModel]];
    names.orientation = NSUserInterfaceLayoutOrientationVertical;
    names.alignment = NSLayoutAttributeLeading;
    names.spacing = 2;
    _heroChips = [[NSStackView alloc] init];
    _heroChips.spacing = 6;
    _heroMetrics = [[NSStackView alloc] init];
    _heroMetrics.spacing = 6;
    _heroMetrics.distribution = NSStackViewDistributionFillEqually;
    _heroConnect = [self pill:tr(@"Reconnect", @"重新连接")
                        style:SCButtonOnContainer
                       symbol:@"arrow.triangle.2.circlepath"
                       action:@selector(reconnectDevice:)];
    _heroDisconnect = [self pill:tr(@"Disconnect", @"断开")
                           style:SCButtonOutlinedOnContainer
                          symbol:nil
                          action:@selector(disconnectDevice:)];
    NSStackView *actions = [NSStackView stackViewWithViews:@[_heroConnect,
                                                             _heroDisconnect]];
    actions.spacing = 8;
    NSStackView *body = [NSStackView stackViewWithViews:@[names, _heroChips,
                                                          _heroMetrics, actions]];
    body.orientation = NSUserInterfaceLayoutOrientationVertical;
    body.alignment = NSLayoutAttributeLeading;
    body.spacing = 12;
    [_heroMetrics.widthAnchor constraintEqualToAnchor:body.widthAnchor].active = YES;
    NSStackView *heroRow = [NSStackView stackViewWithViews:@[_heroPhone, body]];
    heroRow.spacing = 22;
    heroRow.alignment = NSLayoutAttributeCenterY;
    pin(heroRow, hero, NSEdgeInsetsMake(20, 20, 20, 20));

    // Device list
    _deviceList = [self list:@[]];
    _scanLabel = text_label(@"", [NSFont systemFontOfSize:11.5],
                            M(SCRoleOnSurfaceVariant));
    SCPill *refresh = [self pill:@"" style:SCButtonText
                          symbol:@"arrow.clockwise" action:@selector(refreshDevices:)];
    refresh.toolTip = tr(@"Refresh", @"刷新");
    NSStackView *tools = [NSStackView stackViewWithViews:@[_scanLabel, refresh]];
    tools.spacing = 2;

    // Add a device
    NSView *qr = [self addTile:tr(@"QR Code", @"扫码配对")
                       detail:tr(@"Wireless debugging › Pair device with QR code",
                                 @"无线调试 › 使用二维码配对设备")
                       symbol:@"qrcode" tone:ToneBlue action:@selector(pairWithQRCode:)];
    NSView *code = [self addTile:tr(@"Pairing Code", @"配对码")
                         detail:tr(@"Enter the address and the 6-digit code",
                                   @"输入手机显示的地址和六位配对码")
                         symbol:@"number" tone:ToneViolet action:@selector(pairWithCode:)];
    NSView *ip = [self addTile:tr(@"IP Address", @"IP 地址")
                       detail:tr(@"Paired before, or with adb tcpip",
                                 @"已配对过，或开启了 adb tcpip")
                       symbol:@"network" tone:ToneTeal action:@selector(connectWithAddress:)];
    NSStackView *tiles = [NSStackView stackViewWithViews:@[qr, code, ip]];
    tiles.spacing = 8;
    tiles.distribution = NSStackViewDistributionFillEqually;
    tiles.alignment = NSLayoutAttributeTop;

    NSView *page = [self page:tr(@"Devices", @"设备")
                     subtitle:tr(@"The phone being mirrored, and the others you "
                                  "can switch to.",
                                 @"正在镜像的手机，以及随时可以切换的其他设备。")
                        items:@[
        hero,
        [self label:tr(@"All devices", @"所有设备") accessory:tools], _deviceList,
        [self label:tr(@"Add a device", @"添加新设备")], tiles,
        [self footer:tr(
            @"With USB, allow USB debugging on the phone: it appears in the list. "
             "Wireless debugging requires Android 11, and the Mac and the phone on "
             "the same network. “Connect” on the first screen uses the last "
             "mirrored device.",
            @"用数据线连接时，在手机上允许 USB 调试，它就会出现在列表里。无线调试需要 "
             "Android 11 及以上，Mac 和手机要在同一网络。打开 App 后点「连接」，会连接上次镜像的设备。")],
    ]];
    [tiles.widthAnchor constraintEqualToConstant:PAGE_WIDTH].active = YES;
    return page;
}

- (NSView *)addTile:(NSString *)title
             detail:(NSString *)detail
             symbol:(NSString *)name
               tone:(SCTone)t
             action:(SEL)action {
    SCSurface *tile = [[SCSurface alloc] init];
    tile.fill = M(SCRoleItem);
    tile.hoverFill = M(SCRoleSecondaryContainer);
    [tile setRadius:20];
    tile.target = self;
    tile.action = action;
    tile.accessibilityRole = NSAccessibilityButtonRole;
    tile.accessibilityLabel = title;
    SCSurface *icon = (SCSurface *) [self lead:name tone:t size:44];
    [icon setRadius:14];
    NSTextField *titleLabel = text_label(title, rounded_font(15, NSFontWeightMedium),
                                         nil);
    NSTextField *detailLabel = wrapping_label(detail, 11.5, nil, 140);
    NSStackView *stack = [NSStackView stackViewWithViews:@[icon, titleLabel,
                                                           detailLabel]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 4;
    [stack setCustomSpacing:14 afterView:icon];
    pin(stack, tile, NSEdgeInsetsMake(16, 16, 16, 12));
    [tile.heightAnchor constraintGreaterThanOrEqualToConstant:138].active = YES;
    return tile;
}

- (NSView *)metric:(NSString *)key value:(NSString *)value unit:(NSString *)unit {
    SCSurface *box = [[SCSurface alloc] init];
    box.fill = [M(SCRoleSurface) colorWithAlphaComponent:0.55];
    [box setRadius:14];
    NSColor *ink = M(SCRoleOnPrimaryContainer);
    NSTextField *k = text_label(key, [NSFont systemFontOfSize:10.5],
                                [ink colorWithAlphaComponent:0.75]);
    NSMutableAttributedString *v = [[NSMutableAttributedString alloc]
        initWithString:value
            attributes:@{NSFontAttributeName: rounded_font(16, NSFontWeightMedium),
                         NSForegroundColorAttributeName: ink}];
    if (unit.length) {
        [v appendAttributedString:[[NSAttributedString alloc]
            initWithString:[@" " stringByAppendingString:unit]
                attributes:@{NSFontAttributeName: [NSFont systemFontOfSize:10.5],
                             NSForegroundColorAttributeName:
                                 [ink colorWithAlphaComponent:0.75]}]];
    }
    NSTextField *valueLabel = [NSTextField labelWithAttributedString:v];
    valueLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    NSStackView *stack = [NSStackView stackViewWithViews:@[k, valueLabel]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 2;
    pin(stack, box, NSEdgeInsetsMake(8, 10, 8, 8));
    return box;
}


- (NSView *)deviceItem:(SCDevice *)d current:(NSString *)current {
    BOOL emulator = [d.serial hasPrefix:@"emulator-"];
    NSString *icon = d.nearby ? @"antenna.radiowaves.left.and.right"
                   : emulator ? @"desktopcomputer"
                   : is_wireless(d.serial) ? @"wifi" : @"cable.connector";
    SCTone t = d.nearby ? ToneTeal : emulator ? ToneViolet
             : is_wireless(d.serial) ? ToneBlue : ToneGray;
    NSString *state;
    NSView *end = nil;
    if ([d.serial isEqualToString:current]) {
        state = [self connectionText:d.serial];
        end = [self status:tr(@"Mirroring", @"正在镜像")
                      fill:M(SCRolePrimaryContainer)
                       ink:M(SCRoleOnPrimaryContainer)];
    } else if (d.nearby) {
        state = tr(@"Nearby · Wireless debugging", @"附近 · 无线调试");
        SCPill *button = [self pill:tr(@"Connect", @"连接") style:SCButtonOutlined
                             symbol:nil action:@selector(connectDevice:)];
        button.identifier = d.serial;
        end = button;
    } else if ([d.state isEqualToString:@"device"]) {
        state = [self connectionText:d.serial];
        SCPill *button = [self pill:tr(@"Mirror", @"镜像") style:SCButtonTonal
                             symbol:nil action:@selector(mirrorDevice:)];
        button.identifier = d.serial;
        end = button;
    } else if ([d.state isEqualToString:@"unauthorized"]) {
        state = tr(@"Allow USB debugging on the phone", @"请在手机上点「允许 USB 调试」");
        end = [self status:tr(@"Waiting", @"等待授权")
                      fill:[NSColor.systemOrangeColor colorWithAlphaComponent:0.16]
                       ink:NSColor.systemOrangeColor];
    } else {
        state = tr(@"Offline", @"离线");
    }
    return [self item:[self lead:icon tone:t] title:d.model ?: d.serial
             subtitle:[NSString stringWithFormat:@"%@ · %@", state, d.serial]
                  end:end];
}

- (void)updateDeviceViews {
    NSString *serial = [_delegate settingsSerial];
    NSString *name = [self deviceName];

    _cardArt.image = _wallpaper;
    _cardArt.fill = M(SCRolePrimary);
    _cardName.stringValue = serial || [sc_settings_prefs() stringForKey:@"model"]
                          ? name : tr(@"No Device", @"没有设备");
    _cardStatus.stringValue = serial
        ? [NSString stringWithFormat:tr(@"Mirroring · %@", @"正在镜像 · %@"),
                                     [self connectionText:serial]]
        : tr(@"Not connected", @"未连接");
    _cardDot.fill = serial ? NSColor.systemGreenColor
                           : [M(SCRoleOnPrimaryContainer) colorWithAlphaComponent:0.4];

    if (!_heroName) {
        return;
    }
    _heroPhone.image = _wallpaper;
    _heroPhone.fill = M(SCRolePrimary);
    NSDateFormatter *clock = [[NSDateFormatter alloc] init];
    clock.dateFormat = @"HH:mm";
    _heroClock.stringValue = [clock stringFromDate:NSDate.date];
    _heroName.stringValue = name;
    NSMutableArray *details = [NSMutableArray array];
    NSString *brand = _info[@"brand"];
    NSString *model = _info[@"market"] ?: _info[@"model"];
    if (model) {
        BOOL has_brand = brand && [model.lowercaseString
                                      hasPrefix:brand.lowercaseString];
        [details addObject:brand && !has_brand
            ? [NSString stringWithFormat:@"%@ %@", brand.capitalizedString, model]
            : model];
    }
    if (_info[@"android"]) {
        [details addObject:[@"Android " stringByAppendingString:_info[@"android"]]];
    }
    _heroModel.stringValue = details.count ? [details componentsJoinedByString:@" · "]
        : serial ? serial : tr(@"Connect a phone to mirror it.",
                               @"连接一台手机即可开始镜像。");

    for (NSView *view in _heroChips.arrangedSubviews.copy) {
        [_heroChips removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    for (NSView *view in _heroMetrics.arrangedSubviews.copy) {
        [_heroMetrics removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    _heroMetrics.hidden = !serial;
    _heroDisconnect.hidden = !serial;
    _heroConnect.title = serial ? tr(@"Reconnect", @"重新连接")
                                : tr(@"Connect", @"连接");
    [_heroConnect invalidateIntrinsicContentSize];
    if (serial) {
        [_heroChips addArrangedSubview:
            [self chip:[self connectionText:serial]
                symbol:is_wireless(serial) ? @"wifi" : @"cable.connector"]];
        NSString *battery = _info[@"battery"];
        if (battery) {
            [_heroChips addArrangedSubview:
                [self chip:[battery stringByAppendingString:@"%"]
                    symbol:_info[@"charging"] ? @"battery.100percent.bolt"
                                              : @"battery.75percent"]];
        }
        if ([_rootStatus hasPrefix:@"granted"]) {
            [_heroChips addArrangedSubview:[self chip:@"Root"
                                               symbol:@"lock.shield.fill"]];
        }
        NSArray *size = [_info[@"size"] componentsSeparatedByString:@"x"];
        [_heroMetrics addArrangedSubview:
            [self metric:tr(@"Screen", @"画面")
                   value:size.count == 2 ? size[0] : @"—"
                    unit:size.count == 2 ? [@"×" stringByAppendingString:size[1]]
                                         : nil]];
        [_heroMetrics addArrangedSubview:
            [self metric:tr(@"Battery", @"电量") value:battery ?: @"—"
                    unit:battery ? @"%" : nil]];
        [_heroMetrics addArrangedSubview:
            [self metric:tr(@"System", @"系统") value:_info[@"android"] ?: @"—"
                    unit:_info[@"android"] ? @"Android" : nil]];
        [_heroMetrics addArrangedSubview:
            [self metric:tr(@"Link", @"连接") value:[self connectionText:serial]
                    unit:nil]];
    } else {
        [_heroChips addArrangedSubview:[self chip:tr(@"Not connected", @"未连接")
                                           symbol:@"bolt.horizontal.circle"]];
    }

    NSMutableArray *rows = [NSMutableArray array];
    for (SCDevice *d in _devices) {
        [rows addObject:[self deviceItem:d current:serial]];
    }
    if (!rows.count) {
        [rows addObject:[self item:[self lead:@"magnifyingglass" tone:ToneGray]
                             title:_loading ? tr(@"Searching…", @"正在查找…")
                                            : tr(@"No device found", @"没有找到设备")
                          subtitle:tr(@"Plug in a phone with USB debugging, or pair "
                                       "it below.",
                                      @"用数据线连接已开启 USB 调试的手机，或在下方配对。")
                               end:nil]];
    }
    [self setItems:rows ofList:_deviceList];
}

- (void)mirrorDevice:(NSButton *)sender {
    [sc_settings_prefs() setObject:sender.identifier forKey:@"device"];
    [_delegate settingsConnect];
    [self toast:tr(@"Switching…", @"正在切换设备…")];
}

- (void)connectDevice:(NSButton *)sender {
    NSString *address = sender.identifier;
    sender.enabled = NO;
    [self toast:tr(@"Connecting…", @"正在连接…")];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *out = adb(@[@"connect", address], 8);
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([out containsString:@"connected to"]) {
                [sc_settings_prefs() setObject:address forKey:@"device"];
                [self->_delegate settingsConnect];
            } else {
                [self toast:tr(@"Could not connect. Check that wireless "
                                "debugging is on.",
                               @"无法连接，请确认手机已开启无线调试。")];
            }
            [self reloadDevices];
        });
    });
}

- (void)reconnectDevice:(id)sender {
    (void) sender;
    _pending = NO;
    [_delegate settingsConnect];
    [self toast:tr(@"Reconnecting…", @"正在重新连接…")];
}

- (void)disconnectDevice:(id)sender {
    (void) sender;
    [_delegate settingsDisconnect];
    [self toast:tr(@"Disconnected. Click Continue in the window to come back.",
                   @"已断开。在镜像窗口点「继续」即可回来。")];
}

- (void)refreshDevices:(id)sender {
    if ([sender isKindOfClass:SCPill.class]) {
        [(SCPill *) sender spin];
    }
    [self reloadDevices];
}

/* Other pages */

- (NSView *)generalPage {
    NSArray *idle = @[
        @[tr(@"5 min", @"5 分钟"), @5], @[tr(@"15 min", @"15 分钟"), @15],
        @[tr(@"30 min", @"30 分钟"), @30], @[tr(@"1 hour", @"1 小时"), @60],
        @[tr(@"Never", @"永不"), @0],
    ];
    return [self page:tr(@"General", @"通用") subtitle:nil items:@[
        [self label:tr(@"Phone", @"手机")],
        [self list:@[
            [self item:[self lead:@"moon.fill" tone:ToneViolet]
                 title:tr(@"Turn off the phone screen", @"镜像时关闭手机屏幕")
              subtitle:tr(@"Saves battery, the phone stays controllable from the "
                           "Mac. Also with Cmd+L.",
                          @"更省电，手机仍可在 Mac 上操作。也可以按 ⌘L。")
                   end:[self switchFor:@"screenOff"]],
            [self item:[self lead:@"bolt.fill" tone:ToneGreen]
                 title:tr(@"Keep awake while charging", @"充电时保持唤醒")
              subtitle:nil end:[self switchFor:@"stayAwake"]],
            [self item:[self lead:@"lock.fill" tone:ToneGray]
                 title:tr(@"Turn the phone screen off at the end",
                          @"结束操控后手机自动熄屏")
              subtitle:tr(@"When the app is closed, paused or disconnected. "
                           "It also locks the phone.",
                          @"退出、暂停或断开连接时熄屏，并锁定手机")
                   end:[self switchFor:@"powerOffOnClose"]],
            [self item:[self lead:@"hand.point.up.left.fill" tone:ToneOrange]
                 title:tr(@"Show touches", @"显示触摸位置")
              subtitle:tr(@"On the phone screen.", @"在手机屏幕上显示每次点按的位置")
                   end:[self switchFor:@"showTouches"]],
        ]],
        [self label:tr(@"Window", @"窗口")],
        [self list:@[
            [self item:[self lead:@"pin.fill" tone:ToneRed]
                 title:tr(@"Keep on top", @"始终置顶")
              subtitle:tr(@"Above the other windows.", @"镜像窗口显示在其他窗口之上")
                   end:[self switchFor:@"alwaysOnTop"]],
        ]],
        [self label:tr(@"Auto pause", @"自动暂停")],
        [self list:@[
            [self stackedItem:[self lead:@"pause.circle.fill" tone:ToneTeal]
                        title:tr(@"Pause when idle", @"闲置后暂停镜像")
                     subtitle:tr(@"When the phone is not used from the Mac, to save "
                                  "battery. Click Continue to come back.",
                                 @"一段时间不在 Mac 上操作手机时自动断开，省电也省流量。"
                                  "点「继续」即可回来。")
                      control:[self group:@"idleTimeout" items:idle]],
            [self item:[self lead:@"lock.display" tone:ToneBlue]
                 title:tr(@"Pause when the Mac is locked", @"Mac 锁屏时暂停")
              subtitle:tr(@"Or when its display sleeps.", @"显示器休眠时也会暂停")
                   end:[self switchFor:@"pauseOnLock"]],
        ]],
        [self label:tr(@"Reset", @"重置")],
        [self list:@[
            [self clickableItem:[self lead:@"arrow.counterclockwise" tone:ToneGray]
                          title:tr(@"Restore the default settings", @"恢复默认设置")
                       subtitle:tr(@"The window position, the device and the saved "
                                    "passwords are kept.",
                                   @"窗口位置、设备和已保存的密码会保留")
                         action:@selector(restoreDefaults:)],
        ]],
    ]];
}

- (NSSize)screenSize {
    NSArray *size = [_info[@"size"] componentsSeparatedByString:@"x"];
    if (size.count == 2 && [size[0] intValue] > 0 && [size[1] intValue] > 0) {
        return NSMakeSize([size[0] intValue], [size[1] intValue]);
    }
    return NSMakeSize(1080, 2400);
}

- (void)updateResolution {
    if (!_resLabel) {
        return;
    }
    NSSize screen = [self screenSize];
    CGFloat longest = MAX(screen.width, screen.height);
    NSInteger max = [sc_settings_prefs() integerForKey:@"maxSize"];
    if (max < 0) {
        max = [_delegate settingsVisibleMaxSize];
    }
    CGFloat scale = max > 0 && max < longest ? max / longest : 1;
    int w = (int) (round(screen.width * scale / 8) * 8);
    int h = (int) round(screen.height * scale);
    _resLabel.stringValue = [NSString stringWithFormat:@"%d × %d", w, h];
    CGFloat width = round(64 * scale);
    CGFloat height = round(64 * scale * screen.height / screen.width);
    if (width != _resWidth.constant || height != _resHeight.constant) {
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = _resOut.window.visible && !reduce_motion() ? 0.3 : 0;
            context.timingFunction =
                [CAMediaTimingFunction functionWithControlPoints:0.2 :0 :0 :1];
            self->_resWidth.animator.constant = width;
            self->_resHeight.animator.constant = height;
        }];
    }
    _resOut.image = _wallpaper;
}

- (void)updateBitRateLabels {
    if (!_rateLabel) {
        return;
    }
    NSInteger rate = [sc_settings_prefs() integerForKey:@"videoBitRate"] ?: 8;
    if (rate < 0) {
        _rateLabel.stringValue = tr(@"Automatic", @"自动");
        _rateCost.stringValue = tr(@"according to the resolution",
                                   @"按分辨率计算");
        return;
    }
    _rateLabel.stringValue = [NSString stringWithFormat:@"%ld Mbps", (long) rate];
    _rateCost.stringValue = [NSString stringWithFormat:
        tr(@"about %.1f GB per hour", @"约 %.1f GB/小时"), rate * 0.45];
}

- (void)bitRateChanged:(NSSlider *)slider {
    // Automatic at the left end
    NSInteger rate = slider.doubleValue < 3
                   ? -1 : (NSInteger) (round(slider.doubleValue / 2) * 2);
    NSUserDefaults *p = sc_settings_prefs();
    if (rate != [p integerForKey:@"videoBitRate"]) {
        [p setInteger:rate forKey:@"videoBitRate"];
        if ([_delegate settingsCanReconnect]) {
            _pending = YES;
        }
        [self updateBitRateLabels];
        [self updateCategories];
        [self updateSnackbar];
    }
}

/* AirDrop paused while mirroring (see awdl.h) */

- (void)setPauseAwdl:(BOOL)pause {
    [sc_settings_prefs() setBool:pause forKey:@"pauseAwdl"];
    if (!pause) {
        [_delegate settingsChanged:@"pauseAwdl"];
        sc_awdl_disable();
        return;
    }

    SCAwdlStatus status = sc_awdl_enable();
    if (status < SCAwdlNeedsApproval) {
        [sc_settings_prefs() setBool:NO forKey:@"pauseAwdl"];
        [self toast:tr(@"Could not install the helper",
                       @"无法安装后台组件")];
        return;
    }
    [_delegate settingsChanged:@"pauseAwdl"];
    if (status == SCAwdlNeedsApproval) {
        __weak SCSettings *weak_self = self;
        [self showDialog:@"checkmark.shield.fill"
                   title:tr(@"One More Step", @"还差一步")
                 message:tr(@"macOS asks for your approval, because pausing "
                             "AirDrop requires a background helper. Allow "
                             "Android Mirroring in System Settings → General → "
                             "Login Items & Extensions.",
                            @"暂停隔空投送需要一个后台组件，macOS 要你亲自批准：在「系统设置 → 通用 → 登录项与扩展」里允许 Android Mirroring。")
                 content:@[] confirm:tr(@"Open System Settings", @"打开系统设置")
                 handler:^{
            [weak_self closeDialog:nil];
            sc_awdl_open_system_settings();
        }];
    }
}

- (void)updateAwdl {
    if (!_awdlSub) {
        return;
    }
    SCAwdlStatus status = sc_awdl_status();
    BOOL on = [sc_settings_prefs() boolForKey:@"pauseAwdl"];
    NSString *text;
    if (status == SCAwdlUnavailable) {
        text = tr(@"Only available if the application is signed by a developer.",
                  @"只有经过开发者签名的 App 才能使用");
    } else if (on && status != SCAwdlEnabled) {
        text = tr(@"Waiting for your approval in System Settings → General → "
                   "Login Items & Extensions.",
                  @"等待批准：请在「系统设置 → 通用 → 登录项与扩展」里允许 Android Mirroring");
    } else {
        text = tr(@"AirDrop interrupts the Wi-Fi of the Mac twice per second, "
                   "so the animations stutter. While mirroring over Wi-Fi, "
                   "AirDrop is not available on this Mac. Applied immediately.",
                  @"隔空投送会让 Mac 的 Wi-Fi 每半秒中断一下，动画因此卡顿。开启后，无线镜像期间这台 Mac 不能用隔空投送，断开后自动恢复。立即生效。");
    }
    _awdlSub.stringValue = text;
    _awdlSwitch.enabled = on || status != SCAwdlUnavailable;
}

- (NSView *)awdlItem {
    _awdlSub = wrapping_label(@"", 11.5, nil, TEXT_WIDTH);
    NSTextField *title = text_label(tr(@"Pause AirDrop while mirroring",
                                       @"镜像时暂停隔空投送"),
                                    [NSFont systemFontOfSize:13.5], nil);
    NSStackView *texts = [NSStackView stackViewWithViews:@[title, _awdlSub]];
    texts.orientation = NSUserInterfaceLayoutOrientationVertical;
    texts.alignment = NSLayoutAttributeLeading;
    texts.spacing = 2;
    [texts setContentHuggingPriority:1
                      forOrientation:NSLayoutConstraintOrientationHorizontal];
    _awdlSwitch = [self switchFor:@"pauseAwdl"];
    NSStackView *row = [NSStackView stackViewWithViews:@[
        [self lead:@"wifi" tone:ToneBlue], texts, _awdlSwitch]];
    row.spacing = 14;
    row.alignment = NSLayoutAttributeCenterY;
    SCSurface *item = [self itemSurface];
    pin(row, item, NSEdgeInsetsMake(12, 16, 12, 16));
    return item;
}

- (NSView *)displayPage {
    // Resolution: the phone screen, and the size sent to the Mac (to scale)
    SCSurface *source = [[SCSurface alloc] init];
    [source setRadius:14];
    source.stroke = M(SCRoleOutlineVariant);
    source.strokeWidth = 2;
    _resOut = [[SCSurface alloc] init];
    [_resOut setRadius:14];
    _resOut.fill = M(SCRolePrimary);
    _resOut.stroke = M(SCRolePrimary);
    _resOut.strokeWidth = 3;
    NSView *art = [[NSView alloc] init];
    fix_size(art, 110, 150);
    for (SCSurface *s in @[source, _resOut]) {
        s.translatesAutoresizingMaskIntoConstraints = NO;
        [art addSubview:s];
    }
    NSSize screen = [self screenSize];
    CGFloat full_h = round(64 * screen.height / screen.width);
    _resWidth = [_resOut.widthAnchor constraintEqualToConstant:64];
    _resHeight = [_resOut.heightAnchor constraintEqualToConstant:full_h];
    [NSLayoutConstraint activateConstraints:@[
        [source.widthAnchor constraintEqualToConstant:64],
        [source.heightAnchor constraintEqualToConstant:MIN(146, full_h)],
        [source.centerXAnchor constraintEqualToAnchor:art.centerXAnchor],
        [source.bottomAnchor constraintEqualToAnchor:art.bottomAnchor],
        _resWidth, _resHeight,
        [_resOut.centerXAnchor constraintEqualToAnchor:art.centerXAnchor],
        [_resOut.bottomAnchor constraintEqualToAnchor:art.bottomAnchor],
    ]];
    _resLabel = text_label(@"", rounded_font(28, NSFontWeightMedium), nil);
    NSArray *sizes = @[
        @[tr(@"Auto", @"自动"), @-1], @[tr(@"Full", @"原始"), @0],
        @[@"1920", @1920], @[@"1600", @1600], @[@"1280", @1280],
    ];
    NSStackView *read = [NSStackView stackViewWithViews:@[
        text_label(tr(@"Sent to the Mac", @"传到 Mac 的画面"),
                   [NSFont systemFontOfSize:12], M(SCRoleOnSurfaceVariant)),
        _resLabel,
        wrapping_label(tr(@"Automatic: exactly the pixels of the window, "
                           "the smoothest. More pixels would not be visible.",
                          @"自动：正好等于窗口的像素，最流畅。更高的分辨率在窗口里看不出来。"),
                       12, nil, 300),
        [self group:@"maxSize" items:sizes],
    ]];
    read.orientation = NSUserInterfaceLayoutOrientationVertical;
    read.alignment = NSLayoutAttributeLeading;
    read.spacing = 6;
    [read setCustomSpacing:12 afterView:read.arrangedSubviews[2]];
    SCSurface *res = [self itemSurface];
    NSStackView *resRow = [NSStackView stackViewWithViews:@[art, read]];
    resRow.spacing = 18;
    resRow.alignment = NSLayoutAttributeCenterY;
    pin(resRow, res, NSEdgeInsetsMake(16, 16, 16, 16));

    // Bit rate
    NSSlider *slider = [[NSSlider alloc] init];
    slider.cell = [[SCSliderCell alloc] init];
    slider.minValue = 2;
    slider.maxValue = 50;
    slider.doubleValue = [sc_settings_prefs() integerForKey:@"videoBitRate"] ?: 8;
    slider.continuous = YES;
    slider.target = self;
    slider.action = @selector(bitRateChanged:);
    fix_size(slider, PAGE_WIDTH - 32, 36);
    _rateLabel = text_label(@"", rounded_font(22, NSFontWeightMedium), nil);
    _rateCost = text_label(@"", [NSFont systemFontOfSize:12],
                           M(SCRoleOnSurfaceVariant));
    NSView *spacer = [[NSView alloc] init];
    [spacer setContentHuggingPriority:1
                       forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *rateHead = [NSStackView stackViewWithViews:@[
        text_label(tr(@"Bit rate", @"码率"), [NSFont systemFontOfSize:13.5], nil),
        spacer, _rateLabel, _rateCost]];
    rateHead.alignment = NSLayoutAttributeFirstBaseline;
    rateHead.spacing = 8;
    NSTextField *ticks = text_label(tr(@"Auto        8                16                24                32                                     50",
                                       @"自动        8                16                24                32                                     50"),
                                    [NSFont monospacedDigitSystemFontOfSize:10
                                                                     weight:NSFontWeightRegular],
                                    M(SCRoleOnSurfaceVariant));
    NSStackView *rateStack = [NSStackView stackViewWithViews:@[rateHead, slider,
                                                               ticks]];
    rateStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    rateStack.alignment = NSLayoutAttributeLeading;
    rateStack.spacing = 6;
    [rateHead.widthAnchor constraintEqualToAnchor:rateStack.widthAnchor].active = YES;
    SCSurface *rate = [self itemSurface];
    pin(rateStack, rate, NSEdgeInsetsMake(14, 16, 12, 16));

    return [self page:tr(@"Display", @"画面")
             subtitle:tr(@"Applied on the next connection.", @"这些设置在重新连接后生效。")
                items:@[
        [self label:tr(@"Resolution", @"分辨率")], [self list:@[res]],
        [self label:tr(@"Smoothness", @"流畅度")],
        [self list:@[
            [self stackedItem:[self lead:@"speedometer" tone:ToneOrange]
                        title:tr(@"Frame rate", @"帧率上限")
                     subtitle:tr(@"Automatic: the refresh rate of the screen of "
                                  "the Mac.",
                                 @"自动：和 Mac 屏幕的刷新率一致")
                      control:[self group:@"maxFps" items:@[
                          @[tr(@"Auto", @"自动"), @-1],
                          @[tr(@"Unlimited", @"不限"), @0], @[@"120", @120],
                          @[@"60", @60], @[@"30", @30]]]],
            rate,
            [self awdlItem],
        ]],
        [self label:tr(@"Encoding", @"编解码")],
        [self list:@[
            [self stackedItem:[self lead:@"film.fill" tone:ToneViolet]
                        title:tr(@"Codec", @"视频编码")
                     subtitle:tr(@"H.265 looks better, AV1 uses less data. The "
                                  "connection fails if the phone has no such "
                                  "encoder.",
                                 @"H.265 画质更好，AV1 更省流量。手机没有对应编码器时会连接失败。")
                      control:[self group:@"videoCodec" items:@[
                          @[@"H.264", @"h264"], @[@"H.265", @"h265"],
                          @[@"AV1", @"av1"]]]],
            [self item:[self lead:@"cpu.fill" tone:ToneGray]
                 title:tr(@"Hardware decoding", @"硬件解码")
              subtitle:tr(@"With VideoToolbox, more efficient.",
                          @"使用 VideoToolbox，Mac 更省电")
                   end:[self switchFor:@"hwdec"]],
        ]],
    ]];
}

- (NSView *)soundPage {
    return [self page:tr(@"Sound", @"声音")
             subtitle:tr(@"Where the sound of the phone is played. Applied on the "
                          "next connection.",
                         @"手机的声音在哪里播放。重新连接后生效。")
                items:@[
        [self list:@[
            [self radio:@"sound" value:@"mac" title:tr(@"Play on the Mac", @"在 Mac 上播放")
               subtitle:tr(@"Requires Android 11", @"需要 Android 11 及以上")],
            [self radio:@"sound" value:@"both"
                  title:tr(@"Play on the Mac and the phone", @"Mac 和手机同时播放")
               subtitle:tr(@"Requires Android 13", @"需要 Android 13 及以上")],
            [self radio:@"sound" value:@"mic" title:tr(@"Phone microphone", @"手机麦克风")
               subtitle:tr(@"The sound of the phone microphone, on the Mac",
                           @"把手机麦克风的声音传到 Mac")],
            [self radio:@"sound" value:@"off" title:tr(@"Off", @"关闭")
               subtitle:tr(@"Uses the least data", @"最省流量")],
        ]],
        [self footer:tr(@"Some music and video apps do not allow their sound to "
                         "be captured.",
                        @"部分音乐和视频 App 不允许录制它们的声音，这时 Mac 上会没有声音。")],
    ]];
}

- (NSView *)controlPage {
    return [self page:tr(@"Control", @"控制") subtitle:nil items:@[
        [self label:tr(@"Trackpad", @"触控板")],
        [self list:@[
            [self stackedItem:[self lead:@"hand.draw.fill" tone:ToneBlue]
                        title:tr(@"Two-finger swipe", @"双指滑动")
                     subtitle:tr(@"Like a finger: one home screen page at a time, "
                                  "with the fling of the phone. Applied immediately.",
                                 @"像手指一样：桌面一次翻一页，惯性由手机计算。立即生效。")
                      control:[self group:@"trackpadScroll" items:@[
                          @[tr(@"Like a finger", @"像手指"), @"swipe"],
                          @[tr(@"Like a wheel", @"像滚轮"), @"scroll"]]]],
        ]],
        [self label:tr(@"Keyboard and clipboard", @"键盘与剪贴板")],
        [self list:@[
            [self stackedItem:[self lead:@"keyboard.fill" tone:ToneGray]
                        title:tr(@"Keyboard", @"键盘")
                     subtitle:tr(@"Type with the input method of the Mac, the one "
                                  "of the phone is not used. A physical keyboard "
                                  "sends the keys to the phone, for games.",
                                 @"直接用 Mac 的输入法打字，不经过手机的输入法。实体键盘模式把按键原样发给手机，适合游戏。")
                      control:[self group:@"keyboard" items:@[
                          @[tr(@"Mac", @"Mac 输入法"), @"sdk"],
                          @[tr(@"Physical", @"实体键盘"), @"uhid"]]]],
            [self item:[self lead:@"doc.on.clipboard.fill" tone:ToneOrange]
                 title:tr(@"Share the clipboard", @"与手机共享剪贴板")
              subtitle:tr(@"Copy on one side, paste on the other. A photo copied on "
                           "the phone is pasted on the Mac as an image.",
                          @"在一端复制，在另一端粘贴。手机上复制的照片可以在 Mac 上粘贴为图片。")
                   end:[self switchFor:@"clipboardSync"]],
        ]],
        [self label:tr(@"Keyboard shortcuts", @"快捷键")],
        [self list:@[
            [self item:nil title:tr(@"Phone screen off / on", @"手机熄屏 / 点亮")
              subtitle:nil end:[self keys:@[@"⌘", @"L"]]],
            [self item:nil title:tr(@"Send files to the phone", @"发送文件到手机")
              subtitle:nil end:[self keys:@[@"⌘", @"O"]]],
            [self item:nil title:tr(@"Back", @"返回") subtitle:nil
                   end:[self keys:@[@"⌘", @"["]]],
            [self item:nil title:tr(@"Settings", @"设置") subtitle:nil
                   end:[self keys:@[@"⌘", @","]]],
        ]],
    ]];
}

- (NSView *)filesPage {
    NSMutableArray *folders = [NSMutableArray array];
    for (NSArray *f in phone_folders()) {
        [folders addObject:[self radio:@"phoneFolder" value:f[1] title:f[0]
                              subtitle:f[1]]];
    }
    _macFolderLabel = text_label(@"", [NSFont systemFontOfSize:11.5],
                                 M(SCRoleOnSurfaceVariant));
    _macFolderLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    SCSurface *mac = [self item:[self lead:@"folder.fill" tone:ToneTeal]
                          title:tr(@"Files dragged out of the phone",
                                   @"从手机拖出的文件")
                       subtitle:tr(@"Released before they were ready.",
                                   @"还没准备好就松开时，存到这里：")
                            end:[self pill:tr(@"Change", @"更改")
                                     style:SCButtonOutlined symbol:nil
                                    action:@selector(chooseMacFolder:)]];
    NSStackView *texts = ((NSStackView *) mac.subviews.firstObject).arrangedSubviews[1];
    [texts addArrangedSubview:_macFolderLabel];
    return [self page:tr(@"Files", @"文件")
             subtitle:tr(@"Drag files between the Mac and the phone.",
                         @"在 Mac 和手机之间直接拖放文件。")
                items:@[
        [self label:tr(@"Saved on the phone to", @"手机上的保存位置")],
        [self list:folders],
        [self footer:tr(@"For the files dropped on the window, not on an app, and "
                         "sent with Cmd+O. APKs are installed. Dropped on an app "
                         "(e.g. a chat), a file is given to that app.",
                        @"没拖到 App 上的文件，以及用 ⌘O 发送的文件，会存到这里。APK 会直接"
                         "安装。拖到某个 App 上（比如聊天输入框），文件会直接交给那个 App。")],
        [self label:tr(@"Saved on the Mac to", @"Mac 上的保存位置")],
        [self list:@[mac]],
    ]];
}

- (NSView *)unlockPage {
    // Preview of the lock screen of the window
    _lockArt = [[SCSurface alloc] init];
    [_lockArt setRadius:24];
    _lockArt.fill = M(SCRolePrimary);
    fix_size(_lockArt, 132, 230);
    NSImageView *lock = [NSImageView imageViewWithImage:
        symbol(@"lock.fill", nil, 34, NSFontWeightMedium)];
    lock.contentTintColor = [NSColor colorWithWhite:1 alpha:0.8];
    SCSurface *fp = [[SCSurface alloc] init];
    fp.fill = NSColor.systemRedColor;
    [fp setRadius:11];
    fix_size(fp, 22, 22);
    NSImageView *fpIcon = [NSImageView imageViewWithImage:
        symbol(@"touchid", nil, 12, NSFontWeightMedium)];
    fpIcon.contentTintColor = NSColor.whiteColor;
    fpIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [fp addSubview:fpIcon];
    NSTextField *lt = text_label([NSString stringWithFormat:tr(@"“%@” Is Locked",
                                                               @"「%@」已锁定"),
                                                            [self deviceName]],
                                 [NSFont systemFontOfSize:11 weight:NSFontWeightBold],
                                 NSColor.whiteColor);
    NSTextField *ls = wrapping_label(tr(@"Use Touch ID or enter the phone password.",
                                        @"使用 Touch ID 或输入手机锁屏密码来解锁。"),
                                     8.5, [NSColor colorWithWhite:1 alpha:0.85], 100);
    ls.alignment = NSTextAlignmentCenter;
    SCSurface *field = [[SCSurface alloc] init];
    field.fill = [NSColor colorWithWhite:1 alpha:0.22];
    field.stroke = [NSColor colorWithSRGBRed:0.6 green:0.73 blue:1 alpha:0.95];
    field.strokeWidth = 1.5;
    [field setRadius:9];
    fix_size(field, 96, 18);
    NSStackView *lockStack = [NSStackView stackViewWithViews:@[lock, lt, ls, field]];
    lockStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    lockStack.alignment = NSLayoutAttributeCenterX;
    lockStack.spacing = 6;
    lockStack.translatesAutoresizingMaskIntoConstraints = NO;
    [_lockArt addSubview:lockStack];
    fp.translatesAutoresizingMaskIntoConstraints = NO;
    [_lockArt addSubview:fp];
    [NSLayoutConstraint activateConstraints:@[
        [lockStack.centerXAnchor constraintEqualToAnchor:_lockArt.centerXAnchor],
        [lockStack.centerYAnchor constraintEqualToAnchor:_lockArt.centerYAnchor],
        [fp.leadingAnchor constraintEqualToAnchor:lock.trailingAnchor constant:-10],
        [fp.topAnchor constraintEqualToAnchor:lock.bottomAnchor constant:-12],
        [fpIcon.centerXAnchor constraintEqualToAnchor:fp.centerXAnchor],
        [fpIcon.centerYAnchor constraintEqualToAnchor:fp.centerYAnchor],
    ]];
    NSStackView *copy = [NSStackView stackViewWithViews:@[
        text_label(tr(@"Unlock the phone from the Mac", @"在 Mac 上解锁手机"),
                   rounded_font(20, NSFontWeightMedium), nil),
        wrapping_label(tr(@"The password screen of the phone is black in the mirror "
                           "(except in root mode). When the phone is locked, the "
                           "window shows this lock screen, and the password is "
                           "entered on the phone.",
                          @"手机的密码页在镜像里显示为黑色（Root 模式除外）。手机锁定时，"
                           "窗口会换成左边这个解锁界面，输入的密码会自动填到手机上。"),
                       12.5, nil, 330),
    ]];
    copy.orientation = NSUserInterfaceLayoutOrientationVertical;
    copy.alignment = NSLayoutAttributeLeading;
    copy.spacing = 8;
    SCSurface *hero = [self itemSurface];
    [hero setRadius:26];
    NSStackView *heroRow = [NSStackView stackViewWithViews:@[_lockArt, copy]];
    heroRow.spacing = 22;
    heroRow.alignment = NSLayoutAttributeCenterY;
    pin(heroRow, hero, NSEdgeInsetsMake(18, 18, 18, 18));

    _touchIdSwitch = [self switchFor:@"unlockAutoTouchId"];
    _savedList = [self list:@[]];
    NSView *page = [self page:tr(@"Unlock", @"解锁与密码") subtitle:nil items:@[
        hero,
        [self label:tr(@"Lock screen", @"锁屏")],
        [self list:@[
            [self item:[self lead:@"lock.open.fill" tone:ToneBlue]
                 title:tr(@"Unlock from the Mac", @"手机锁定时在 Mac 上解锁")
              subtitle:nil end:[self switchFor:@"unlockPanel"]],
            [self item:[self lead:@"touchid" tone:ToneRed]
                 title:tr(@"Ask for Touch ID right away", @"自动请求 Touch ID")
              subtitle:tr(@"When the password is saved.",
                          @"已保存密码时，出现解锁界面就立即请求")
                   end:_touchIdSwitch],
        ]],
        [self label:tr(@"Saved passwords", @"已保存的密码")],
        _savedList,
        [self footer:tr(@"The passwords are stored only in the Keychain of this "
                         "Mac, and reading them requires Touch ID or your Mac "
                         "password. A saved password which fails is deleted, so "
                         "that the phone does not lock out the attempts. Pattern "
                         "locks are not supported.",
                        @"密码只存在这台 Mac 的钥匙串里，读取时需要 Touch ID 或 Mac 登录密码。"
                         "保存的密码解锁失败时会自动删除，避免手机因为多次输错而暂停输入。"
                         "暂不支持图案锁。")],
    ]];
    return page;
}

- (void)updateSavedPasswords {
    if (!_savedList) {
        return;
    }
    _lockArt.image = _wallpaper;
    NSString *current = [_delegate settingsDeviceId] ?: _info[@"serialno"];
    NSMutableArray *rows = [NSMutableArray array];
    BOOL current_saved = NO;
    for (NSDictionary *item in sc_unlock_saved_passwords()) {
        NSString *device = item[@"device"];
        BOOL is_current = [device isEqualToString:current];
        current_saved |= is_current;
        NSString *name = [item[@"name"] length] ? item[@"name"] : device;
        NSString *subtitle = is_current
            ? [NSString stringWithFormat:tr(@"This phone · Touch ID · %@",
                                            @"当前手机 · 可用 Touch ID 解锁 · %@"),
                                         device]
            : [NSString stringWithFormat:tr(@"Serial number %@", @"序列号 %@"), device];
        SCPill *remove = [self pill:tr(@"Delete", @"删除") style:SCButtonDanger
                             symbol:@"trash" action:@selector(deletePassword:)];
        remove.identifier = device;
        [rows addObject:[self item:[self lead:@"key.fill" tone:ToneYellow]
                             title:name subtitle:subtitle end:remove]];
    }
    if (current && !current_saved && [_delegate settingsSerial]) {
        [rows insertObject:[self clickableItem:[self lead:@"plus" tone:ToneGreen]
                                         title:[NSString stringWithFormat:
                                                   tr(@"Save the password of “%@”",
                                                      @"保存「%@」的锁屏密码"),
                                                   [self deviceName]]
                                      subtitle:tr(@"It is checked on the phone first.",
                                                  @"保存前会先在手机上验证密码是否正确")
                                        action:@selector(savePassword:)]
                   atIndex:0];
    }
    if (!rows.count) {
        [rows addObject:[self item:[self lead:@"key" tone:ToneGray]
                             title:tr(@"No saved password", @"没有保存的密码")
                          subtitle:tr(@"Check “Remember” on the lock screen of the "
                                       "window, or connect a phone to save its "
                                       "password here.",
                                      @"在窗口的解锁界面勾选「记住密码」，或连接手机后在这里保存。")
                               end:nil]];
    }
    [self setItems:rows ofList:_savedList];
}

- (NSView *)rootPage {
    _rootSub = wrapping_label(@"", 11.5, nil, TEXT_WIDTH - 40);
    _rootEnd = [[NSStackView alloc] init];
    _rootEnd.spacing = 8;
    NSTextField *title = text_label(tr(@"Root access", @"Root 权限"),
                                    [NSFont systemFontOfSize:13.5], nil);
    NSStackView *texts = [NSStackView stackViewWithViews:@[title, _rootSub]];
    texts.orientation = NSUserInterfaceLayoutOrientationVertical;
    texts.alignment = NSLayoutAttributeLeading;
    texts.spacing = 2;
    [texts setContentHuggingPriority:1
                      forOrientation:NSLayoutConstraintOrientationHorizontal];
    SCSurface *status = [self itemSurface];
    NSStackView *statusRow = [NSStackView stackViewWithViews:@[
        [self lead:@"lock.shield.fill" tone:ToneRed], texts, _rootEnd]];
    _rootCheck = [self pill:tr(@"Check", @"检测") style:SCButtonOutlined
                     symbol:nil action:@selector(checkRoot:)];
    [_rootEnd addArrangedSubview:_rootCheck];
    statusRow.spacing = 14;
    statusRow.alignment = NSLayoutAttributeCenterY;
    pin(statusRow, status, NSEdgeInsetsMake(12, 16, 12, 16));
    [status.heightAnchor constraintGreaterThanOrEqualToConstant:58].active = YES;

    _rootSwitch = [self switchFor:@"rootMode"];

    // Before / after
    SCSurface *black = [[SCSurface alloc] init];
    black.fill = NSColor.blackColor;
    black.stroke = M(SCRoleOutlineVariant);
    black.strokeWidth = 3;
    [black setRadius:18];
    fix_size(black, 92, 164);
    NSTextField *hidden = text_label(tr(@"Protected screen", @"受保护的画面"),
                                     [NSFont systemFontOfSize:9.5],
                                     [NSColor colorWithWhite:0.45 alpha:1]);
    hidden.translatesAutoresizingMaskIntoConstraints = NO;
    [black addSubview:hidden];
    [NSLayoutConstraint activateConstraints:@[
        [hidden.centerXAnchor constraintEqualToAnchor:black.centerXAnchor],
        [hidden.centerYAnchor constraintEqualToAnchor:black.centerYAnchor],
    ]];
    SCSurface *pinpad = [[SCSurface alloc] init];
    pinpad.fill = M(SCRolePrimary);
    pinpad.image = _wallpaper;
    pinpad.stroke = M(SCRoleOutlineVariant);
    pinpad.strokeWidth = 3;
    [pinpad setRadius:18];
    fix_size(pinpad, 92, 164);
    NSMutableArray *keyRows = [NSMutableArray array];
    for (int r = 0; r < 3; ++r) {
        NSMutableArray *keys = [NSMutableArray array];
        for (int c = 0; c < 3; ++c) {
            SCSurface *key = [[SCSurface alloc] init];
            key.fill = [NSColor colorWithWhite:1 alpha:0.22];
            [key setRadius:9];
            fix_size(key, 18, 18);
            NSTextField *digit = text_label([@(r * 3 + c + 1) stringValue],
                                            [NSFont systemFontOfSize:8.5
                                                              weight:NSFontWeightMedium],
                                            NSColor.whiteColor);
            digit.translatesAutoresizingMaskIntoConstraints = NO;
            [key addSubview:digit];
            [NSLayoutConstraint activateConstraints:@[
                [digit.centerXAnchor constraintEqualToAnchor:key.centerXAnchor],
                [digit.centerYAnchor constraintEqualToAnchor:key.centerYAnchor],
            ]];
            [keys addObject:key];
        }
        NSStackView *row = [NSStackView stackViewWithViews:keys];
        row.spacing = 6;
        [keyRows addObject:row];
    }
    NSStackView *pad = [NSStackView stackViewWithViews:keyRows];
    pad.orientation = NSUserInterfaceLayoutOrientationVertical;
    pad.spacing = 6;
    pad.translatesAutoresizingMaskIntoConstraints = NO;
    [pinpad addSubview:pad];
    [NSLayoutConstraint activateConstraints:@[
        [pad.centerXAnchor constraintEqualToAnchor:pinpad.centerXAnchor],
        [pad.centerYAnchor constraintEqualToAnchor:pinpad.centerYAnchor],
    ]];
    NSStackView *(^figure)(NSView *, NSString *) = ^(NSView *screen, NSString *caption) {
        NSTextField *label = wrapping_label(caption, 11.5, nil, 200);
        label.alignment = NSTextAlignmentCenter;
        NSStackView *f = [NSStackView stackViewWithViews:@[screen, label]];
        f.orientation = NSUserInterfaceLayoutOrientationVertical;
        f.alignment = NSLayoutAttributeCenterX;
        f.spacing = 8;
        return f;
    };
    NSStackView *compare = [NSStackView stackViewWithViews:@[
        figure(black, tr(@"Off: black", @"关闭时显示为黑色")),
        figure(pinpad, tr(@"On: enter the PIN in the mirror",
                          @"开启后可以直接在镜像里输入"))]];
    compare.distribution = NSStackViewDistributionFillEqually;
    SCSurface *compareItem = [self itemSurface];
    pin(compare, compareItem, NSEdgeInsetsMake(16, 16, 16, 16));

    NSView *page = [self page:@"Root"
                     subtitle:tr(@"For rooted phones (KernelSU, Magisk…): mirror the "
                                  "protected screens too.",
                                 @"适用于已 Root 的手机（KernelSU、Magisk 等），让受保护的画面"
                                  "也能镜像。")
                        items:@[
        [self label:tr(@"Status", @"状态")], [self list:@[status]],
        [self label:tr(@"Features", @"功能")],
        [self list:@[
            [self item:[self lead:@"eye.fill" tone:ToneViolet]
                 title:tr(@"Show the secure windows", @"在镜像中显示安全窗口")
              subtitle:tr(@"The lock screen password, banking apps… are mirrored "
                           "instead of black. Applied on the next connection.",
                          @"密码页、银行 App 等受保护的画面也能正常显示。重新连接后生效。")
                   end:_rootSwitch],
            compareItem,
        ]],
        [self footer:tr(@"Root must be allowed for “Shell” in KernelSU or Magisk "
                         "(Magisk may ask on the phone when checking). The "
                         "mirroring service drops the root privileges right after "
                         "starting, and uses them only to create its display.",
                        @"需要在 KernelSU 或 Magisk 中允许「Shell」获取 Root；使用 Magisk "
                         "时，检测可能会在手机上弹出授权请求。镜像服务启动后会立即降为普通"
                         "权限，只在创建画面时短暂使用 Root。")],
    ]];
    return page;
}

- (void)updateRoot {
    if (!_rootSub) {
        return;
    }
    NSString *serial = [_delegate settingsSerial];
    for (NSView *view in _rootEnd.arrangedSubviews.copy) {
        if (view != _rootCheck) {
            [_rootEnd removeArrangedSubview:view];
            [view removeFromSuperview];
        }
    }
    NSString *text;
    if (_rootChecking) {
        text = tr(@"Checking…", @"正在检测…");
    } else if (!serial) {
        text = tr(@"Connect a phone to check.", @"连接手机后才能检测");
    } else if (!_rootStatus) {
        text = tr(@"Not checked yet.", @"尚未检测");
    } else if ([_rootStatus hasPrefix:@"granted"]) {
        text = tr(@"Root is allowed for Shell.", @"Shell 已获得 Root 授权");
        NSString *version = [[_rootStatus substringFromIndex:7]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        [_rootEnd insertArrangedSubview:
            [self status:version.length ? version : tr(@"Granted", @"已获取")
                    fill:[NSColor.systemGreenColor colorWithAlphaComponent:0.16]
                     ink:NSColor.systemGreenColor] atIndex:0];
    } else if ([_rootStatus hasPrefix:@"denied"]) {
        text = tr(@"Rooted, but root is not allowed for Shell.",
                  @"手机已 Root，但没有允许 Shell 获取 Root");
    } else {
        text = tr(@"The phone is not rooted.", @"手机没有 Root");
    }
    _rootSub.stringValue = text;
    _rootCheck.enabled = serial && !_rootChecking;
    BOOL on = [sc_settings_prefs() boolForKey:@"rootMode"];
    _rootSwitch.enabled = on || [_rootStatus hasPrefix:@"granted"];
}

- (void)checkRoot:(id)sender {
    (void) sender;
    NSString *serial = [_delegate settingsSerial];
    if (!serial || _rootChecking) {
        return;
    }
    _rootChecking = YES;
    [self updateRoot];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *status = query_root(serial);
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_rootChecking = NO;
            self->_rootStatus = status ?: @"none";
            self->_rootSerial = serial;
            [self refresh];
        });
    });
}

- (NSView *)aboutPage {
    SCSurface *iconCircle = [[SCSurface alloc] init];
    iconCircle.fill = M(SCRolePrimaryContainer);
    [iconCircle setRadius:52];
    fix_size(iconCircle, 104, 104);
    NSImageView *icon = [NSImageView imageViewWithImage:NSApp.applicationIconImage];
    fix_size(icon, 84, 84);
    [iconCircle addSubview:icon];
    [NSLayoutConstraint activateConstraints:@[
        [icon.centerXAnchor constraintEqualToAnchor:iconCircle.centerXAnchor],
        [icon.centerYAnchor constraintEqualToAnchor:iconCircle.centerYAnchor],
    ]];
    NSString *name = [NSBundle.mainBundle
        objectForInfoDictionaryKey:@"CFBundleDisplayName"] ?: @"Android Mirroring";
    NSString *version = [NSBundle.mainBundle
        objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @SCRCPY_VERSION;
    NSTextField *text = wrapping_label(tr(
        @"Mirror and control your Android phone from your Mac: drag files, share "
         "the clipboard, unlock with Touch ID.",
        @"在 Mac 上镜像并操控你的 Android 手机：拖放文件、共享剪贴板、用 Touch ID 解锁。"),
        12.5, nil, 360);
    text.alignment = NSTextAlignmentCenter;
    NSStackView *stack = [NSStackView stackViewWithViews:@[
        iconCircle, text_label(name, rounded_font(24, NSFontWeightMedium), nil),
        text_label([NSString stringWithFormat:tr(@"Version %@", @"版本 %@"), version],
                   [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular],
                   M(SCRoleOnSurfaceVariant)),
        text]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.spacing = 4;
    [stack setCustomSpacing:14 afterView:iconCircle];
    [stack setCustomSpacing:12 afterView:stack.arrangedSubviews[2]];
    SCSurface *hero = [self itemSurface];
    [hero setRadius:26];
    pin(stack, hero, NSEdgeInsetsMake(28, 20, 28, 20));

    return [self page:tr(@"About", @"关于") subtitle:nil items:@[
        hero,
        [self label:tr(@"Open source", @"开源")],
        [self list:@[
            [self item:[self lead:@"chevron.left.forwardslash.chevron.right"
                             tone:ToneBlue]
                 title:name
              subtitle:tr(@"Source code, MIT License.", @"源代码，MIT 许可证")
                   end:[self pill:@"GitHub" style:SCButtonOutlined symbol:nil
                           action:@selector(openProject:)]],
            [self item:[self lead:@"shippingbox.fill" tone:ToneGray]
                 title:@"scrcpy " SCRCPY_VERSION
              subtitle:tr(@"By Genymobile and Romain Vimont, the mirroring engine "
                           "of this app. Apache License 2.0.",
                          @"由 Genymobile 和 Romain Vimont 开发，本应用的镜像引擎，"
                           "Apache License 2.0")
                   end:[self pill:@"GitHub" style:SCButtonOutlined symbol:nil
                           action:@selector(openUpstream:)]],
        ]],
    ]];
}

/* Dialogs (M3: inside the window, over a scrim) */

- (NSTextField *)dialogField:(NSString *)label
                 placeholder:(NSString *)placeholder
                      secure:(BOOL)secure
                   container:(NSView **)container {
    NSTextField *field = secure ? [[NSSecureTextField alloc] init]
                                : [[NSTextField alloc] init];
    field.bordered = NO;
    field.drawsBackground = NO;
    field.focusRingType = NSFocusRingTypeNone;
    field.font = [NSFont monospacedSystemFontOfSize:13.5 weight:NSFontWeightRegular];
    field.placeholderString = placeholder;
    field.delegate = self;
    SCSurface *box = [[SCSurface alloc] init];
    box.fill = M(SCRoleSurfaceContainerHighest);
    [box setRadius:12];
    fix_size(box, 0, 44);
    field.translatesAutoresizingMaskIntoConstraints = NO;
    [box addSubview:field];
    [NSLayoutConstraint activateConstraints:@[
        [field.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:14],
        [field.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-14],
        [field.centerYAnchor constraintEqualToAnchor:box.centerYAnchor],
    ]];
    NSTextField *title = text_label(label, [NSFont systemFontOfSize:11.5
                                                             weight:NSFontWeightMedium],
                                    M(SCRolePrimary));
    NSStackView *stack = [NSStackView stackViewWithViews:@[title, box]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 4;
    stack.edgeInsets = NSEdgeInsetsMake(0, 0, 0, 0);
    [box.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
    *container = stack;
    return field;
}

- (void)showDialog:(NSString *)symbolName
             title:(NSString *)title
           message:(NSString *)message
           content:(NSArray<NSView *> *)content
           confirm:(NSString *)confirm
           handler:(void (^)(void))handler {
    [self closeDialog:nil];
    _dialogConfirm = handler;

    NSImageView *icon = [NSImageView imageViewWithImage:
        symbol(symbolName, @"circle", 22, NSFontWeightMedium)];
    icon.contentTintColor = M(SCRolePrimary);
    NSTextField *titleLabel = text_label(title, rounded_font(22, NSFontWeightRegular),
                                         nil);
    NSMutableArray *views = [NSMutableArray arrayWithObjects:icon, titleLabel, nil];
    if (message.length) {
        NSTextField *m = wrapping_label(message, 12.5, nil, 300);
        m.alignment = NSTextAlignmentCenter;
        [views addObject:m];
    }
    NSStackView *headStack = [NSStackView stackViewWithViews:views];
    headStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    headStack.alignment = NSLayoutAttributeCenterX;
    headStack.spacing = 10;

    _dialogStatus = wrapping_label(@"", 11.5, nil, 300);
    _dialogStatus.alignment = NSTextAlignmentCenter;
    _dialogStatus.hidden = YES;

    SCPill *cancel = [self pill:tr(@"Cancel", @"取消") style:SCButtonText symbol:nil
                         action:@selector(cancelDialog:)];
    cancel.keyEquivalent = @"\e";
    NSMutableArray *buttons = [NSMutableArray arrayWithObject:cancel];
    if (confirm) {
        SCPill *ok = [self pill:confirm style:SCButtonFilled symbol:nil
                         action:@selector(confirmDialog:)];
        ok.keyEquivalent = @"\r";
        [buttons addObject:ok];
    }
    NSView *spacer = [[NSView alloc] init];
    [spacer setContentHuggingPriority:1
                       forOrientation:NSLayoutConstraintOrientationHorizontal];
    [buttons insertObject:spacer atIndex:0];
    NSStackView *actions = [NSStackView stackViewWithViews:buttons];
    actions.spacing = 8;

    NSMutableArray *all = [NSMutableArray arrayWithObject:headStack];
    [all addObjectsFromArray:content];
    [all addObject:_dialogStatus];
    [all addObject:actions];
    NSStackView *stack = [NSStackView stackViewWithViews:all];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.spacing = 16;
    for (NSView *view in content) {
        if (![view isKindOfClass:SCSurface.class]) {
            [view.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
        }
    }
    [actions.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;

    SCSurface *dialog = [[SCSurface alloc] init];
    dialog.fill = M(SCRoleSurfaceContainerHigh);
    [dialog setRadius:28];
    pin(stack, dialog, NSEdgeInsetsMake(24, 24, 20, 24));
    [dialog.widthAnchor constraintEqualToConstant:360].active = YES;

    SCSurface *scrim = [[SCSurface alloc] init];
    scrim.fill = [NSColor colorWithWhite:0 alpha:0.32];
    scrim.target = self;
    scrim.action = @selector(scrimClicked:);
    pin(scrim, _root, NSEdgeInsetsMake(0, 0, 0, 0));
    dialog.translatesAutoresizingMaskIntoConstraints = NO;
    [scrim addSubview:dialog];
    [NSLayoutConstraint activateConstraints:@[
        [dialog.centerXAnchor constraintEqualToAnchor:scrim.centerXAnchor],
        [dialog.centerYAnchor constraintEqualToAnchor:scrim.centerYAnchor],
    ]];
    _scrim = scrim;
    _dialog = dialog;
    [_root layoutSubtreeIfNeeded];
    animate_from(scrim, 0, 1, YES, 0);
    animate_from(dialog, 24, 0.9, NO, 0);
    for (NSView *view in content) {
        NSTextField *field = [self firstField:view];
        if (field) {
            [_window makeFirstResponder:field];
            break;
        }
    }
}

- (NSTextField *)firstField:(NSView *)view {
    if ([view isKindOfClass:NSTextField.class] && ((NSTextField *) view).editable) {
        return (NSTextField *) view;
    }
    for (NSView *sub in view.subviews) {
        NSTextField *found = [self firstField:sub];
        if (found) {
            return found;
        }
    }
    return nil;
}

- (void)scrimClicked:(id)sender {
    (void) sender;
    // A click outside of the dialog does nothing (like a modal sheet)
}

// After the click: the handler may remove the dialog, with the clicked button
- (void)confirmDialog:(id)sender {
    (void) sender;
    void (^handler)(void) = _dialogConfirm;
    NSView *scrim = _scrim;
    if (handler) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_scrim == scrim) {
                handler();
            }
        });
    }
}

- (void)cancelDialog:(id)sender {
    (void) sender;
    NSView *scrim = _scrim;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_scrim == scrim) {
            [self closeDialog:nil];
        }
    });
}

- (void)closeDialog:(id)sender {
    (void) sender;
    [_pairTimer invalidate];
    _pairTimer = nil;
    _pairing = NO;
    _pairName = nil;
    _dialogConfirm = nil;
    animate_out(_scrim, 0, 0.15);
    [_scrim removeFromSuperview];
    _scrim = nil;
    _dialog = nil;
    _dialogAddress = nil;
    _dialogCode = nil;
    _dialogPassword = nil;
}

- (void)dialogBusy:(NSString *)text {
    _dialogStatus.hidden = NO;
    _dialogStatus.textColor = M(SCRoleOnSurfaceVariant);
    _dialogStatus.stringValue = text;
}

- (void)dialogError:(NSString *)text {
    _dialogStatus.hidden = NO;
    _dialogStatus.textColor = NSColor.systemRedColor;
    _dialogStatus.stringValue = text;
    shake(_dialog);
}

- (void)pairWithQRCode:(id)sender {
    (void) sender;
    // Like Android Studio: the phone scans "WIFI:T:ADB;S:<name>;P:<password>;;"
    // then publishes a pairing service with that name
    NSString *name = [@"mirroring-" stringByAppendingString:random_string(6)];
    NSString *password = random_string(10);
    NSString *text = [NSString stringWithFormat:@"WIFI:T:ADB;S:%@;P:%@;;", name,
                                                password];
    NSImageView *qr = [NSImageView imageViewWithImage:qr_image(text, 168)];
    fix_size(qr, 168, 168);
    SCSurface *frame = [[SCSurface alloc] init];
    frame.fill = NSColor.whiteColor;
    [frame setRadius:24];
    pin(qr, frame, NSEdgeInsetsMake(16, 16, 16, 16));
    NSTextField *steps = wrapping_label(tr(
        @"1. Open Developer options › Wireless debugging\n2. Tap “Pair device with "
         "QR code”\n3. Scan this code",
        @"1. 手机打开 开发者选项 › 无线调试\n2. 点「使用二维码配对设备」\n3. 扫描这个二维码"),
        12.5, nil, 300);
    [self showDialog:@"qrcode" title:tr(@"Pair with QR Code", @"扫码配对")
             message:nil content:@[steps, frame] confirm:nil handler:nil];
    [self dialogBusy:tr(@"Waiting for the phone… The Mac and the phone must be on "
                         "the same network.",
                        @"正在等待手机扫码… Mac 和手机需要在同一网络")];
    _pairName = name;
    _pairPassword = password;
    _pairing = YES;
    [self schedulePairPoll];
}

- (void)schedulePairPoll {
    __weak SCSettings *weak_self = self;
    _pairTimer = [NSTimer scheduledTimerWithTimeInterval:1.5 repeats:NO
                                                   block:^(NSTimer *t) {
        (void) t;
        [weak_self pollQRPairing];
    }];
}

- (void)pollQRPairing {
    _pairTimer = nil;
    NSString *name = _pairName;
    NSString *password = _pairPassword;
    if (!name) {
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *address = nil;
        NSString *out = adb(@[@"mdns", @"services"], 4);
        for (NSString *line in [out componentsSeparatedByString:@"\n"]) {
            NSArray *cols = [line componentsSeparatedByString:@"\t"];
            if (cols.count >= 3 && [cols[0] isEqualToString:name]
                    && [cols[1] containsString:@"pairing"]) {
                address = cols[2];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self->_pairName isEqualToString:name]) {
                return; // cancelled
            }
            if (!address) {
                [self schedulePairPoll];
                return;
            }
            [self pairAt:address code:password];
        });
    });
}

- (void)pairWithCode:(id)sender {
    (void) sender;
    NSView *addressBox, *codeBox;
    _dialogAddress = [self dialogField:tr(@"IP address and port", @"IP 地址和端口")
                           placeholder:@"192.168.1.5:37123" secure:NO
                             container:&addressBox];
    _dialogCode = [self dialogField:tr(@"Pairing code", @"配对码")
                        placeholder:tr(@"6 digits", @"六位数字") secure:NO
                          container:&codeBox];
    __weak SCSettings *weak_self = self;
    [self showDialog:@"number" title:tr(@"Pair with Pairing Code", @"使用配对码配对")
             message:tr(@"On the phone: Wireless debugging › Pair device with "
                         "pairing code. Enter the address and the code shown.",
                        @"手机打开 无线调试 › 使用配对码配对设备，输入它显示的地址和配对码。")
             content:@[addressBox, codeBox]
             confirm:tr(@"Pair", @"配对")
             handler:^{
        SCSettings *strong = weak_self;
        NSString *address = [strong->_dialogAddress.stringValue
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        NSString *code = [strong->_dialogCode.stringValue
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (!address.length || !code.length) {
            [strong dialogError:tr(@"Enter the address and the code.",
                                   @"请输入地址和配对码。")];
            return;
        }
        [strong pairAt:address code:code];
    }];
    // Fill the address if the phone is found on the network
    NSTextField *field = _dialogAddress;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *out = adb(@[@"mdns", @"services"], 4);
        NSString *found = nil;
        for (NSString *line in [out componentsSeparatedByString:@"\n"]) {
            NSArray *cols = [line componentsSeparatedByString:@"\t"];
            if (cols.count >= 3 && [cols[1] containsString:@"pairing"]) {
                found = cols[2];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (found && field == self->_dialogAddress
                    && !field.stringValue.length) {
                field.stringValue = found;
                [self dialogBusy:tr(@"The phone was found on the network.",
                                    @"已在网络上找到这台手机，地址已自动填好。")];
                [self->_window makeFirstResponder:self->_dialogCode];
            }
        });
    });
}

// Pair, then connect to the same phone, then mirror it
- (void)pairAt:(NSString *)address code:(NSString *)code {
    if (_pairing && !_pairName) {
        return; // already pairing with a code
    }
    _pairing = YES;
    _pairName = nil; // stop polling
    [self dialogBusy:tr(@"Pairing…", @"正在配对…")];
    NSString *host = host_of(address) ?: address;
    NSView *scrim = _scrim;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *out = adb(@[@"pair", address, code], 15);
        BOOL paired = [out containsString:@"Successfully paired"];
        NSString *serial = nil;
        if (paired) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self dialogBusy:tr(@"Paired. Connecting…", @"配对成功，正在连接…")];
            });
            for (int i = 0; i < 10 && !serial; ++i) {
                NSString *services = adb(@[@"mdns", @"services"], 4);
                for (NSString *line in [services componentsSeparatedByString:@"\n"]) {
                    NSArray *cols = [line componentsSeparatedByString:@"\t"];
                    if (cols.count >= 3 && [cols[1] containsString:@"tls-connect"]
                            && [host_of(cols[2]) isEqualToString:host]) {
                        NSString *connect = adb(@[@"connect", cols[2]], 8);
                        if ([connect containsString:@"connected to"]) {
                            serial = cols[2];
                        }
                    }
                }
                if (!serial) {
                    [NSThread sleepForTimeInterval:1];
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_pairing = NO;
            if (self->_scrim != scrim) {
                return; // cancelled
            }
            if (!paired) {
                [self dialogError:out.length ? out
                                             : tr(@"Pairing failed.", @"配对失败。")];
                return;
            }
            if (!serial) {
                [self dialogError:tr(@"Paired, but the phone could not be "
                                      "connected. Check that wireless debugging "
                                      "is on.",
                                     @"已配对，但无法连接手机。请确认无线调试已开启。")];
                return;
            }
            [self closeDialog:nil];
            [sc_settings_prefs() setObject:serial forKey:@"device"];
            [self->_delegate settingsConnect];
            [self toast:tr(@"Paired. Connecting…", @"配对成功，正在连接…")];
            [self reloadDevices];
        });
    });
}

- (void)connectWithAddress:(id)sender {
    (void) sender;
    NSView *box;
    _dialogAddress = [self dialogField:tr(@"IP address and port", @"IP 地址和端口")
                           placeholder:@"192.168.1.5:5555" secure:NO container:&box];
    __weak SCSettings *weak_self = self;
    [self showDialog:@"network" title:tr(@"Connect with IP Address", @"通过 IP 地址连接")
             message:tr(@"The address shown in Wireless debugging (for a phone "
                         "paired before), or the port opened by adb tcpip.",
                        @"输入无线调试页面上的地址和端口（需要已配对过），或 adb tcpip "
                         "打开的端口。")
             content:@[box] confirm:tr(@"Connect", @"连接") handler:^{
        [weak_self connectWithAddressConfirmed];
    }];
}

- (void)connectWithAddressConfirmed {
    NSString *address = [_dialogAddress.stringValue
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (!address.length) {
        return;
    }
    if (![address containsString:@":"]) {
        address = [address stringByAppendingString:@":5555"];
    }
    [self dialogBusy:tr(@"Connecting…", @"正在连接…")];
    NSView *scrim = _scrim;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *out = adb(@[@"connect", address], 10);
        BOOL ok = [out containsString:@"connected to"];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_scrim != scrim) {
                return;
            }
            if (!ok) {
                [self dialogError:out.length ? out
                                             : tr(@"Could not connect.", @"无法连接。")];
                return;
            }
            [self closeDialog:nil];
            [sc_settings_prefs() setObject:address forKey:@"device"];
            [self->_delegate settingsConnect];
            [self reloadDevices];
        });
    });
}

- (void)savePassword:(id)sender {
    (void) sender;
    NSView *box;
    _dialogPassword = (NSSecureTextField *) [self dialogField:tr(@"Lock screen password",
                                                                 @"锁屏密码或 PIN")
                                                  placeholder:@"" secure:YES
                                                    container:&box];
    __weak SCSettings *weak_self = self;
    [self showDialog:@"key.fill" title:tr(@"Save the Password", @"保存锁屏密码")
             message:tr(@"It is checked on the phone, then saved in the Keychain of "
                         "this Mac.",
                        @"密码会先在手机上验证，然后存到这台 Mac 的钥匙串里。")
             content:@[box] confirm:tr(@"Check and Save", @"验证并保存") handler:^{
        [weak_self checkAndSavePassword];
    }];
}

- (void)checkAndSavePassword {
    NSString *password = _dialogPassword.stringValue;
    NSString *serial = [_delegate settingsSerial];
    NSString *device = [_delegate settingsDeviceId] ?: _info[@"serialno"];
    if (!password.length || !serial || !device) {
        return;
    }
    [self dialogBusy:tr(@"Checking…", @"正在验证…")];
    NSString *name = [self deviceName];
    NSView *scrim = _scrim;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *command = [@"locksettings verify --old "
                                stringByAppendingString:shell_quote(password)];
        NSString *out = adb(@[@"-s", serial, @"shell", command], 10);
        BOOL ok = [out.lowercaseString containsString:@"success"];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_scrim != scrim) {
                return;
            }
            if (ok) {
                sc_unlock_save_password(device, password, name);
                [self closeDialog:nil];
                [self refresh];
                [self toast:tr(@"Checked and saved in the Keychain",
                               @"密码已验证，保存到钥匙串")];
            } else {
                [self dialogError:tr(@"Wrong password.", @"密码不正确。")];
            }
        });
    });
}

- (void)deletePassword:(NSButton *)sender {
    NSString *device = sender.identifier;
    __weak SCSettings *weak_self = self;
    [self showDialog:@"trash" title:tr(@"Delete the Password?", @"删除保存的密码？")
             message:tr(@"The phone will have to be unlocked by typing its password.",
                        @"之后需要手动输入密码才能解锁这台手机。")
             content:@[] confirm:tr(@"Delete", @"删除") handler:^{
        sc_unlock_delete_password(device);
        [weak_self closeDialog:nil];
        [weak_self refresh];
        [weak_self toast:tr(@"Password deleted", @"已删除保存的密码")];
    }];
}

- (void)restoreDefaults:(id)sender {
    (void) sender;
    __weak SCSettings *weak_self = self;
    [self showDialog:@"arrow.counterclockwise"
               title:tr(@"Restore the Defaults?", @"恢复默认设置？")
             message:tr(@"The window position, the device and the saved passwords "
                         "are kept.",
                        @"窗口位置、设备和已保存的密码会保留。")
             content:@[] confirm:tr(@"Restore", @"恢复") handler:^{
        SCSettings *strong = weak_self;
        if (!strong) {
            return;
        }
        NSUserDefaults *p = sc_settings_prefs();
        BOOL connected = [strong->_delegate settingsCanReconnect];
        NSDictionary *stored = [p persistentDomainForName:SUITE];
        for (NSString *key in all_keys()) {
            if ([key isEqualToString:@"screenOff"]) {
                continue;
            }
            if (connected && [option_keys() containsObject:key] && stored[key]) {
                strong->_pending = YES;
            }
            [p removeObjectForKey:key];
        }
        [strong->_delegate settingsSetScreenOff:NO];
        [strong->_delegate settingsChanged:@"alwaysOnTop"];
        [strong setPauseAwdl:NO];
        [strong closeDialog:nil];
        [strong refresh];
        [strong toast:tr(@"Default settings restored", @"已恢复默认设置")];
        [strong updateSnackbar];
    }];
}

/* Actions */

- (void)openProject:(id)sender {
    (void) sender;
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:PROJECT_URL]];
}

- (void)openUpstream:(id)sender {
    (void) sender;
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:UPSTREAM_URL]];
}

- (void)chooseMacFolder:(id)sender {
    (void) sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.canCreateDirectories = YES;
    panel.prompt = tr(@"Choose", @"选择");
    panel.directoryURL = sc_settings_mac_folder();
    [panel beginSheetModalForWindow:_window
                  completionHandler:^(NSModalResponse result) {
        if (result == NSModalResponseOK && panel.URL) {
            [sc_settings_prefs() setObject:panel.URL.path forKey:@"macFolder"];
            [self refresh];
        }
    }];
}

/* Window */

- (NSView *)makePage:(SCPage)page {
    switch (page) {
        case SCPageDevices: return [self devicesPage];
        case SCPageGeneral: return [self generalPage];
        case SCPageDisplay: return [self displayPage];
        case SCPageSound: return [self soundPage];
        case SCPageControl: return [self controlPage];
        case SCPageFiles: return [self filesPage];
        case SCPageUnlock: return [self unlockPage];
        case SCPageRoot: return [self rootPage];
        default: return [self aboutPage];
    }
}

- (void)selectPage:(SCPage)page {
    // The new page comes from the side of its category in the list
    CGFloat direction = page < _page ? -1 : 1;
    _page = page;
    NSView *view = _pages[@(page)];
    if (!view) {
        view = [self makePage:page];
        _pages[@(page)] = view;
    }
    BOOL animated = view.superview != _detail && _window.visible;
    for (NSView *old in _detail.subviews.copy) {
        if (old != _snackbar) {
            if (animated && ![old isKindOfClass:SCGhost.class]) {
                animate_out(old, -10 * direction, 0.09);
            }
            [old removeFromSuperview];
        }
    }
    view.translatesAutoresizingMaskIntoConstraints = NO;
    [_detail addSubview:view positioned:NSWindowBelow relativeTo:_snackbar];
    [NSLayoutConstraint activateConstraints:@[
        [view.topAnchor constraintEqualToAnchor:_detail.topAnchor],
        [view.bottomAnchor constraintEqualToAnchor:_detail.bottomAnchor],
        [view.leadingAnchor constraintEqualToAnchor:_detail.leadingAnchor],
        [view.trailingAnchor constraintEqualToAnchor:_detail.trailingAnchor],
    ]];
    [self refresh];
    if (animated) {
        [_detail layoutSubtreeIfNeeded];
        // Once the previous page has almost vanished
        animate_sections(view, 26 * direction, 0.03);
    }
    if (page == SCPageDevices || page == SCPageUnlock || page == SCPageRoot
            || page == SCPageDisplay) {
        [self reloadDevices];
    }
}

- (SCSurface *)makeSnackbar {
    SCSurface *bar = [[SCSurface alloc] init];
    bar.fill = M(SCRoleInverseSurface);
    [bar setRadius:12];
    bar.shadow = [[NSShadow alloc] init];
    bar.wantsLayer = YES;
    bar.layer.shadowOpacity = 0.25;
    bar.layer.shadowRadius = 10;
    bar.layer.shadowOffset = CGSizeMake(0, -3);
    _snackText = text_label(@"", [NSFont systemFontOfSize:12.5],
                            M(SCRoleInverseOnSurface));
    [_snackText setContentHuggingPriority:1
                           forOrientation:NSLayoutConstraintOrientationHorizontal];
    _snackAction = [self pill:@"" style:SCButtonInverse symbol:nil
                       action:@selector(snackbarAction:)];
    SCPill *close = [[SCPill alloc] initWithTitle:@"" style:SCButtonInverse];
    close.icon = symbol(@"xmark", nil, 11, NSFontWeightSemibold);
    close.target = self;
    close.action = @selector(snackbarClose:);
    close.toolTip = tr(@"Close", @"关闭");
    NSStackView *stack = [NSStackView stackViewWithViews:@[_snackText, _snackAction,
                                                           close]];
    stack.spacing = 6;
    stack.alignment = NSLayoutAttributeCenterY;
    pin(stack, bar, NSEdgeInsetsMake(6, 16, 6, 6));
    [bar.heightAnchor constraintGreaterThanOrEqualToConstant:46].active = YES;
    bar.hidden = YES;
    return bar;
}

- (void)show {
    _wallpaper = [_delegate settingsWallpaper];
    update_seed(_wallpaper);
    BOOL opening = !_window.visible;
    if (!_window) {
        NSWindow *w = [[NSWindow alloc]
            initWithContentRect:NSMakeRect(0, 0, WINDOW_WIDTH, WINDOW_HEIGHT)
                      styleMask:NSWindowStyleMaskTitled
                                | NSWindowStyleMaskClosable
                                | NSWindowStyleMaskMiniaturizable
                                | NSWindowStyleMaskFullSizeContentView
                        backing:NSBackingStoreBuffered
                          defer:NO];
        w.title = tr(@"Settings", @"设置");
        w.titlebarAppearsTransparent = YES;
        w.titleVisibility = NSWindowTitleHidden;
        w.releasedWhenClosed = NO;
        w.movableByWindowBackground = YES;
        w.backgroundColor = M(SCRoleSurfaceContainer);

        SCSurface *root = [[SCSurface alloc] init];
        root.fill = M(SCRoleSurfaceContainer);
        _root = root;
        NSView *list = [self makeListPane];
        _list = list;
        SCSurface *detail = [[SCSurface alloc] init];
        detail.fill = M(SCRoleSurface);
        detail.tl = 26;
        _detail = detail;
        _snackbar = [self makeSnackbar];
        for (NSView *view in @[list, detail]) {
            view.translatesAutoresizingMaskIntoConstraints = NO;
            [root addSubview:view];
        }
        _snackbar.translatesAutoresizingMaskIntoConstraints = NO;
        [detail addSubview:_snackbar];
        [NSLayoutConstraint activateConstraints:@[
            [list.topAnchor constraintEqualToAnchor:root.topAnchor],
            [list.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
            [list.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
            [list.widthAnchor constraintEqualToConstant:LIST_WIDTH],
            [detail.topAnchor constraintEqualToAnchor:root.topAnchor constant:10],
            [detail.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
            [detail.leadingAnchor constraintEqualToAnchor:list.trailingAnchor],
            [detail.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
            [_snackbar.centerXAnchor constraintEqualToAnchor:detail.centerXAnchor],
            [_snackbar.bottomAnchor constraintEqualToAnchor:detail.bottomAnchor
                                                   constant:-18],
            [_snackbar.widthAnchor constraintLessThanOrEqualToConstant:PAGE_WIDTH],
            [_snackbar.widthAnchor constraintGreaterThanOrEqualToConstant:320],
        ]];
        root.wantsLayer = YES;
        w.contentView = root;
        [w setContentSize:NSMakeSize(WINDOW_WIDTH, WINDOW_HEIGHT)];
        [w center];
        _window = w;
        [self selectPage:SCPageDevices];
    } else {
        redraw(_root);
    }
    [self reloadDevices];
    [self refresh];
    [self updateSnackbar];
    [NSApp activateIgnoringOtherApps:YES];
    [_window makeKeyAndOrderFront:nil];
    if (opening) {
        [_root layoutSubtreeIfNeeded];
        animate_sections(_list, 18, 0);
        animate_sections(_pages[@(_page)], 26, 0);
    }
}

@end
