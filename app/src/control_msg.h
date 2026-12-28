// Modified for Android Mirroring, see NOTICE.md
#ifndef SC_CONTROLMSG_H
#define SC_CONTROLMSG_H

#include "common.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "android/input.h"
#include "android/keycodes.h"
#include "coords.h"
#include "hid/hid_event.h"

#define SC_CONTROL_MSG_MAX_SIZE (1 << 18) // 256k

#define SC_CONTROL_MSG_INJECT_TEXT_MAX_LENGTH 300
// type: 1 byte; sequence: 8 bytes; paste flag: 1 byte; length: 4 bytes
#define SC_CONTROL_MSG_CLIPBOARD_TEXT_MAX_LENGTH (SC_CONTROL_MSG_MAX_SIZE - 14)

#define SC_CONTROL_MSG_SCAN_FILE_PATH_MAX_LENGTH 256
#define SC_CONTROL_MSG_AI_TEXT_MAX_LENGTH (SC_CONTROL_MSG_MAX_SIZE - 16)

#define SC_POINTER_ID_MOUSE UINT64_C(-1)
#define SC_POINTER_ID_GENERIC_FINGER UINT64_C(-2)

// Used for injecting an additional virtual pointer for pinch-to-zoom
#define SC_POINTER_ID_VIRTUAL_FINGER UINT64_C(-3)

enum sc_control_msg_type {
    SC_CONTROL_MSG_TYPE_INJECT_KEYCODE,
    SC_CONTROL_MSG_TYPE_INJECT_TEXT,
    SC_CONTROL_MSG_TYPE_INJECT_TOUCH_EVENT,
    SC_CONTROL_MSG_TYPE_INJECT_SCROLL_EVENT,
    SC_CONTROL_MSG_TYPE_BACK_OR_SCREEN_ON,
    SC_CONTROL_MSG_TYPE_EXPAND_NOTIFICATION_PANEL,
    SC_CONTROL_MSG_TYPE_EXPAND_SETTINGS_PANEL,
    SC_CONTROL_MSG_TYPE_COLLAPSE_PANELS,
    SC_CONTROL_MSG_TYPE_GET_CLIPBOARD,
    SC_CONTROL_MSG_TYPE_SET_CLIPBOARD,
    SC_CONTROL_MSG_TYPE_SET_DISPLAY_POWER,
    SC_CONTROL_MSG_TYPE_ROTATE_DEVICE,
    SC_CONTROL_MSG_TYPE_UHID_CREATE,
    SC_CONTROL_MSG_TYPE_UHID_INPUT,
    SC_CONTROL_MSG_TYPE_UHID_DESTROY,
    SC_CONTROL_MSG_TYPE_OPEN_HARD_KEYBOARD_SETTINGS,
    SC_CONTROL_MSG_TYPE_START_APP,
    SC_CONTROL_MSG_TYPE_RESET_VIDEO,
    SC_CONTROL_MSG_TYPE_CAMERA_SET_TORCH,
    SC_CONTROL_MSG_TYPE_CAMERA_ZOOM_IN,
    SC_CONTROL_MSG_TYPE_CAMERA_ZOOM_OUT,
    SC_CONTROL_MSG_TYPE_RESIZE_DISPLAY,
    SC_CONTROL_MSG_TYPE_SCAN_FILE,
    SC_CONTROL_MSG_TYPE_AI_GET_UI_TREE,
    SC_CONTROL_MSG_TYPE_AI_NODE_ACTION,
    SC_CONTROL_MSG_TYPE_AI_GESTURE,
    SC_CONTROL_MSG_TYPE_AI_INPUT_TEXT,
    SC_CONTROL_MSG_TYPE_AI_KEYEVENT,
    SC_CONTROL_MSG_TYPE_AI_START_APP,
    SC_CONTROL_MSG_TYPE_AI_LIST_APPS,
    SC_CONTROL_MSG_TYPE_SET_COMPOSING_TEXT,
    SC_CONTROL_MSG_TYPE_KEEP_ALIVE,
    SC_CONTROL_MSG_TYPE_SET_VIDEO_SIZE,
};

enum sc_copy_key {
    SC_COPY_KEY_NONE,
    SC_COPY_KEY_COPY,
    SC_COPY_KEY_CUT,
};

struct sc_control_msg {
    enum sc_control_msg_type type;
    union {
        struct {
            enum android_keyevent_action action;
            enum android_keycode keycode;
            uint32_t repeat;
            enum android_metastate metastate;
        } inject_keycode;
        struct {
            char *text; // owned, to be freed by free()
        } inject_text; // also for SET_COMPOSING_TEXT
        struct {
            enum android_motionevent_action action;
            enum android_motionevent_buttons action_button;
            enum android_motionevent_buttons buttons;
            uint64_t pointer_id;
            struct sc_position position;
            float pressure;
            // When the event occurred, in milliseconds (from any origin), so
            // that the velocity does not depend on the network delays. 0 to use
            // the time of reception.
            uint32_t time;
        } inject_touch_event;
        struct {
            struct sc_position position;
            float hscroll;
            float vscroll;
            enum android_motionevent_buttons buttons;
        } inject_scroll_event;
        struct {
            enum android_keyevent_action action; // action for the BACK key
            // screen may only be turned on on ACTION_DOWN
        } back_or_screen_on;
        struct {
            enum sc_copy_key copy_key;
        } get_clipboard;
        struct {
            uint64_t sequence;
            char *text; // owned, to be freed by free()
            bool paste;
        } set_clipboard;
        struct {
            bool on;
        } set_display_power;
        struct {
            uint16_t id;
            uint16_t vendor_id;
            uint16_t product_id;
            const char *name; // pointer to static data
            uint16_t report_desc_size;
            const uint8_t *report_desc; // pointer to static data
        } uhid_create;
        struct {
            uint16_t id;
            uint16_t size;
            uint8_t data[SC_HID_MAX_SIZE];
        } uhid_input;
        struct {
            uint16_t id;
        } uhid_destroy;
        struct {
            char *name;
        } start_app;
        struct {
            bool on;
        } camera_set_torch;
        struct {
            uint16_t width;
            uint16_t height;
        } resize_display;
        struct {
            char *path; // owned, to be freed by free()
        } scan_file;
        struct {
            uint32_t request_id;
            uint8_t flags;
        } ai_get_ui_tree;
        struct {
            uint32_t request_id;
            int32_t node_id;
            uint8_t action;
            char *text; // owned, to be freed by free()
        } ai_node_action;
        struct {
            uint32_t request_id;
            uint8_t kind;
            uint8_t space;
            int32_t x1;
            int32_t y1;
            int32_t x2;
            int32_t y2;
            uint16_t width;
            uint16_t height;
            uint16_t duration_ms;
        } ai_gesture;
        struct {
            uint32_t request_id;
            uint8_t mode;
            char *text; // owned, to be freed by free()
        } ai_input_text;
        struct {
            uint32_t request_id;
            int32_t keycode;
            int32_t metastate;
        } ai_keyevent;
        struct {
            uint32_t request_id;
            bool force_stop;
            char *name; // owned, to be freed by free()
        } ai_start_app;
        struct {
            uint32_t request_id;
            bool include_system;
        } ai_list_apps;
        struct {
            uint32_t time; // same clock as inject_touch_event.time
        } keep_alive;
        struct {
            uint16_t max_size;
            uint32_t bit_rate;
        } set_video_size;
    };
};

// buf size must be at least CONTROL_MSG_MAX_SIZE
// return the number of bytes written
size_t
sc_control_msg_serialize(const struct sc_control_msg *msg, uint8_t *buf);

void
sc_control_msg_log(const struct sc_control_msg *msg);

// Even when the buffer is "full", some messages must absolutely not be dropped
// to avoid inconsistencies.
bool
sc_control_msg_is_droppable(const struct sc_control_msg *msg);

void
sc_control_msg_destroy(struct sc_control_msg *msg);

#endif
