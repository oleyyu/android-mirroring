#ifndef SC_MIRROR_UI_H
#define SC_MIRROR_UI_H

#include "common.h"

#include <stdbool.h>
#include <stdint.h>
#include <SDL3/SDL_video.h>
#include <libavutil/frame.h>

#include "coords.h"

struct sc_controller;
struct sc_screen;
struct scrcpy_options;

// Values of the options "max_size", "video_bit_rate" and "max_fps" to adapt the
// video to the window and the screen of the Mac
#define SC_MIRROR_UI_AUTO_MAX_SIZE UINT16_MAX
#define SC_MIRROR_UI_AUTO_BIT_RATE UINT32_MAX
#define SC_MIRROR_UI_AUTO_MAX_FPS "auto"

// "Phone-like" window for macOS (--mirror-ui): borderless rounded window, a
// native "connecting"/"disconnected" screen, and a toolbar revealed on hover.
//
// The state outlives a scrcpy session, so that the device may be reconnected
// without closing the window. All these functions must be called from the main
// thread.

// If the executable is run from its application bundle, configure the
// environment (server path, adb location) and return true.
bool
sc_mirror_ui_init_bundle(void);

// The application has just been opened: show the "Connect" and "Settings"
// buttons, and wait for the user
//
// Return true to connect, false to quit.
bool
sc_mirror_ui_wait_start(const struct scrcpy_options *opts);

// Show the "connecting" screen (SDL video must be initialized)
//
// If title is not NULL, it is displayed instead of the device name.
void
sc_mirror_ui_connecting(const char *title);

// Replace the "auto" values above by the actual ones (before connecting)
//
// The phone sends exactly the pixels which are displayed. More pixels (or more
// frames than the refresh rate of the screen) would not be visible, but the
// frames would be queued on the network whenever the whole screen moves.
void
sc_mirror_ui_resolve_video(struct scrcpy_options *opts);

// Provide the identity of the device once the server is connected
void
sc_mirror_ui_set_device(const char *serial, const char *device_name);

// Style the (still hidden) SDL window
//
// The controller may be NULL (if control is disabled). The screen converts the
// window coordinates to device coordinates.
void
sc_mirror_ui_attach(struct sc_screen *screen, SDL_Window *window,
                    struct sc_controller *controller);

// Position and show the SDL window below the "connecting" screen
void
sc_mirror_ui_show_window(SDL_Window *window, struct sc_size content_size);

// Adapt the window to a new content size (typically on device rotation),
// around its center
void
sc_mirror_ui_resize(struct sc_size content_size);

// Notify that a frame has been rendered (the "connecting" screen fades out on
// the first one)
void
sc_mirror_ui_on_frame(void);

// The session is terminated, the SDL window is about to be hidden
//
// last_frame may be NULL. If keep_open is set, then cover the window with the
// status screen, which stays visible.
void
sc_mirror_ui_detach(const AVFrame *last_frame, bool keep_open);

// Show the "disconnected" or "could not connect" screen, and wait for the user
//
// Return true to connect again, false to quit.
bool
sc_mirror_ui_wait_retry(bool was_connected);

// The device clipboard contains a file (e.g. a copied photo), copied to the
// device by the server: "path\tname\tmime type"
void
sc_mirror_ui_device_clipboard_file(const char *info);

// A file (not an APK) is dropped on the window, at this position on the device
// (screen_size is 0 if unknown)
void
sc_mirror_ui_drop_file(const char *path, struct sc_position position);

// All the files of the drop have been provided by sc_mirror_ui_drop_file()
void
sc_mirror_ui_drop_complete(void);

#endif
