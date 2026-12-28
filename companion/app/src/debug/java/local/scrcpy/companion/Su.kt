package local.scrcpy.companion

/**
 * To test on an emulator without root, the commands are sent to a shell started by adb:
 * `adb shell "toybox nc -s 127.0.0.1 -p 5599 -L sh"`
 */
fun suCommand(command: String) =
    listOf("sh", "-c", "printf '%s\\nexit\\n' \"$1\" | toybox nc 127.0.0.1 5599", "sh", command)
