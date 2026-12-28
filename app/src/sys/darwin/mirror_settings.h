#ifndef SC_MIRROR_SETTINGS_H
#define SC_MIRROR_SETTINGS_H

#include "common.h"

#include <stdbool.h>

struct scrcpy_options;

// Settings of the mirror UI (the "Settings…" window), stored in the
// "scrcpy.mirror" user defaults.
//
// Apply the settings to the options (before connecting). If changed_only is
// set, only the settings changed since the previous call are applied, so that
// the command line arguments are kept until the user changes the same setting
// (the first call with changed_only only records the current settings).
void
sc_mirror_settings_apply(struct scrcpy_options *opts, bool changed_only);

#ifdef __OBJC__
#import <Cocoa/Cocoa.h>

// Implemented by the mirror UI
@protocol SCSettingsDelegate <NSObject>
// "screenOff" is applied (and stored) by the mirror UI
- (void)settingsSetScreenOff:(BOOL)off;
// A setting applied immediately has changed (e.g. "alwaysOnTop")
- (void)settingsChanged:(NSString *)key;
// Whether a device is connected (to apply the other settings now)
- (BOOL)settingsCanReconnect;
- (void)settingsReconnect;
// The adb serial of the connected device, if any
- (NSString *)settingsSerial;
// Its "ro.serialno" (the key of its saved password), if known
- (NSString *)settingsDeviceId;
// The longest side of the video with the automatic resolution
- (NSInteger)settingsVisibleMaxSize;
// The blurred colors of the last mirrored screen (the wallpaper), if known
- (NSImage *)settingsWallpaper;
// End the session, the window shows "Paused"
- (void)settingsDisconnect;
// Connect now to the device stored in the "device" setting: reconnect if a
// device is connected, or stop waiting for the user
- (void)settingsConnect;
@end

@interface SCSettings : NSObject
- (instancetype)initWithDelegate:(id<SCSettingsDelegate>)delegate;
- (void)show;
// Update the controls (the settings or the connection state have changed)
- (void)refresh;
// A device has been connected or disconnected
- (void)connectionChanged;
@end

NSUserDefaults *
sc_settings_prefs(void);

// Where the files sent to the phone are saved, if not dropped on an app (no
// trailing slash, safe to use in a shell command)
NSString *
sc_settings_phone_folder(void);

// Its name, for the messages
NSString *
sc_settings_phone_folder_name(void);

// Where the files dragged from the phone are saved, if not dropped in an app
NSURL *
sc_settings_mac_folder(void);

// The lock screen passwords of the phones, in the Keychain (the account is the
// "ro.serialno" of the phone), to unlock them from the Mac
BOOL
sc_unlock_has_password(NSString *device);

NSString *
sc_unlock_load_password(NSString *device);

void
sc_unlock_save_password(NSString *device, NSString *password, NSString *name);

void
sc_unlock_delete_password(NSString *device);

// [{"device": ro.serialno, "name": phone name}]
NSArray<NSDictionary<NSString *, NSString *> *> *
sc_unlock_saved_passwords(void);
#endif

#endif
