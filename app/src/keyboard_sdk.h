// Modified for Android Mirroring, see NOTICE.md
#ifndef SC_KEYBOARD_SDK_H
#define SC_KEYBOARD_SDK_H

#include "common.h"

#include <stdbool.h>

#include "android/keycodes.h"
#include "controller.h"
#include "options.h"
#include "trait/key_processor.h"

struct sc_keyboard_sdk {
    struct sc_key_processor key_processor; // key processor trait

    struct sc_controller *controller;

    // SDL reports repeated events as a boolean, but Android expects the actual
    // number of repetitions. This variable keeps track of the count.
    unsigned repeat;

    enum sc_key_inject_mode key_inject_mode;
    bool forward_key_repeat;

    // Use the input method of the computer (see MacIme.java)
    bool host_ime;
    // The keys pressed on the device:
    // the release of a key consumed by the input method must not be forwarded
    enum android_keycode pressed[16];
    unsigned pressed_count;
};

void
sc_keyboard_sdk_init(struct sc_keyboard_sdk *kb,
                     struct sc_controller *controller,
                     enum sc_key_inject_mode key_inject_mode,
                     bool forward_key_repeat, bool host_ime);

#endif
