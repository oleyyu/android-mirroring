# Notice

Android Mirroring is based on [scrcpy](https://github.com/Genymobile/scrcpy)
5.2, and is not affiliated with its authors, nor with Google or Apple.

    Copyright (C) 2018 Genymobile
    Copyright (C) 2018-2026 Romain Vimont

scrcpy is licensed under the Apache License 2.0, see
[LICENSE-APACHE](LICENSE-APACHE). This still applies to all its code in this
repository.

The new files, and the changes to the files of scrcpy, are licensed under the
MIT License, see [LICENSE-MIT](LICENSE-MIT):

    Copyright (c) 2026 oleyyu

## New files

 - `app/src/ai_ipc*`
 - `app/src/sys/darwin/`
 - `companion/` (except the components listed below)
 - `doc/ai-ipc.md`, `doc/mirror-ui.md`
 - `mcp/`
 - `release/build_macos_app.sh`, `release/macos_app/`
 - in `server/src/main/java/com/genymobile/scrcpy/control/`:
   `AiAutomation.java`, `ClientClock.java`, `ClipboardFile.java`,
   `KeepAlive.java`, `MacIme.java` (and `ClientClockTest.java`)

## Modified files of scrcpy

 - `app/meson.build`
 - `app/src/cli.c`
 - `app/src/control_msg.c`
 - `app/src/control_msg.h`
 - `app/src/controller.c`
 - `app/src/controller.h`
 - `app/src/device_msg.c`
 - `app/src/device_msg.h`
 - `app/src/events.h`
 - `app/src/input_manager.c`
 - `app/src/keyboard_sdk.c`
 - `app/src/keyboard_sdk.h`
 - `app/src/main.c`
 - `app/src/mouse_sdk.c`
 - `app/src/options.c`
 - `app/src/options.h`
 - `app/src/receiver.c`
 - `app/src/receiver.h`
 - `app/src/scrcpy.c`
 - `app/src/screen.c`
 - `app/src/screen.h`
 - `app/src/server.c`
 - `app/src/server.h`
 - `app/src/trait/frame_source.h`
 - `app/src/trait/key_processor.h`
 - `app/tests/test_cli.c`
 - `app/tests/test_control_msg_serialize.c`
 - `app/tests/test_device_msg_deserialize.c`
 - `release/build_linux.sh`
 - `release/build_macos.sh`
 - `release/build_windows.sh`
 - `server/src/main/java/com/genymobile/scrcpy/Options.java`
 - `server/src/main/java/com/genymobile/scrcpy/Server.java`
 - `server/src/main/java/com/genymobile/scrcpy/control/ControlMessage.java`
 - `server/src/main/java/com/genymobile/scrcpy/control/ControlMessageReader.java`
 - `server/src/main/java/com/genymobile/scrcpy/control/Controller.java`
 - `server/src/main/java/com/genymobile/scrcpy/control/DeviceMessage.java`
 - `server/src/main/java/com/genymobile/scrcpy/control/DeviceMessageSender.java`
 - `server/src/main/java/com/genymobile/scrcpy/control/DeviceMessageWriter.java`
 - `server/src/main/java/com/genymobile/scrcpy/video/CaptureControl.java`
 - `server/src/main/java/com/genymobile/scrcpy/video/ScreenCapture.java`
 - `server/src/main/java/com/genymobile/scrcpy/video/SurfaceEncoder.java`
 - `server/src/main/java/com/genymobile/scrcpy/wrappers/ClipboardManager.java`
 - `server/src/main/java/com/genymobile/scrcpy/wrappers/DisplayControl.java`
 - `server/src/test/java/com/genymobile/scrcpy/control/ControlMessageReaderTest.java`

`README.md` and `LICENSE` were renamed to `README.scrcpy.md` and
`LICENSE-APACHE`.

## Other components

 - Google Sans Flex (`companion/app/src/main/res/font/google_sans_flex.ttf`),
   Copyright 2015 Google LLC, SIL Open Font License 1.1, see
   [companion/OFL.txt](companion/OFL.txt)
 - some icons of `companion/app/src/main/res/drawable/`: Material Symbols by
   Google, Apache License 2.0
 - Gradle wrapper, Apache License 2.0
