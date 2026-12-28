#ifndef SC_WIRELESS_H
#define SC_WIRELESS_H

#include "common.h"

#include <stdbool.h>

// Find a device to mirror, and connect to it over Wi-Fi if necessary
//
// The port of the Android wireless debugging changes every time it is enabled,
// but it is published on the local network (mDNS).
//
// If a single device is already connected, return its serial. Otherwise, wait
// some time for a device to be published, or for the phone to open its adb
// port, if the computer is connected to the phone hotspot (the gateway). Only a device which already trusts
// this computer accepts the connection.
//
// This function blocks, it must not be called from the main thread. It returns
// earlier if is_interrupted() returns true.
//
// Return the serial (to be freed), or NULL if it could not be determined.
char *
sc_wireless_find_device(bool (*is_interrupted)(void *userdata), void *userdata);

enum sc_wireless_problem {
    SC_WIRELESS_PROBLEM_UNKNOWN,
    // The phone waits for the user to accept the key of this computer
    SC_WIRELESS_PROBLEM_UNAUTHORIZED,
    // Several devices, none of them chosen
    SC_WIRELESS_PROBLEM_SEVERAL_DEVICES,
    // No device has ever been mirrored, and none was found
    SC_WIRELESS_PROBLEM_NO_DEVICE,
    // The computer is not connected to any network
    SC_WIRELESS_PROBLEM_OFFLINE,
    // The phone rejects this computer, it must be paired
    SC_WIRELESS_PROBLEM_NOT_PAIRED,
    // The phone responds, but wireless debugging is disabled
    SC_WIRELESS_PROBLEM_DEBUGGING_DISABLED,
    // Nothing responds at the last address of the phone
    SC_WIRELESS_PROBLEM_PHONE_UNREACHABLE,
};

// Find out why sc_wireless_find_device() returned NULL
//
// This function blocks for a few seconds, it must not be called from the main
// thread, nor before sc_wireless_find_device() returned.
enum sc_wireless_problem
sc_wireless_diagnose(void);

// Close the connection opened by sc_wireless_find_device(), if any
//
// An idle adb connection wakes up the device every second.
void
sc_wireless_disconnect(void);

#endif
