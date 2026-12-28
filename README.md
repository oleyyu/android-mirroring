<div align="center">

<img src="assets/logo.png" width="160" height="160" alt="Logo" />

# Android Mirroring

**🚧 Under Development**

<a href="README.zh-CN.md">简体中文</a>

</div>

Mirror and control your Android phone from your Mac, in a native window similar
to iPhone Mirroring. Based on [scrcpy](https://github.com/Genymobile/scrcpy).

Version 0.1: an early release, mostly tested with one phone (OnePlus 15,
Android 17).

## Features

 - Phone-like window, with a toolbar, and settings in the style of Material 3
 - Wi-Fi or USB. The phone is found again on the network, even if its address or
   port changes
 - Trackpad: scroll, swipe and fling, as on the phone
 - Type with the input method of the Mac (Pinyin…), in any app of the phone
 - Drag files, photos and text in both directions, shared clipboard
 - Unlock the phone from the Mac, with Touch ID (the password is saved in the
   Keychain)
 - Pauses when it is not used, to save the battery of the phone
 - Optional: pause AirDrop while mirroring, for smooth animations over Wi-Fi
 - English and Chinese

Root is not required. On a rooted phone, the protected screens (lock screen,
banking apps…) may also be mirrored, and mirroring works over the phone hotspot.

## Requirements

 - macOS 13 or later
 - Android 11 or later for Wi-Fi and the companion app
 - USB debugging or wireless debugging, in the developer options of the phone

## Build

There is no download yet: the application uses the libraries of Homebrew, so it
only runs on the Mac where it was built.

```bash
brew install sdl3 ffmpeg libusb pkg-config meson openjdk@17
brew install --cask android-platform-tools android-commandlinetools
export JAVA_HOME="$(brew --prefix)/opt/openjdk@17"
export ANDROID_HOME="$(brew --prefix)/share/android-commandlinetools"
sdkmanager --licenses

meson setup build
ninja -C build
release/build_macos_app.sh
```

The result is `dist/Android Mirroring.app`. Copy it to `/Applications`.

It is signed with your "Developer ID Application" or "Apple Development"
certificate if there is one. With an ad-hoc signature, "Pause AirDrop" is not
available, and the saved passwords must be entered again after each build.

### Companion app (optional)

It turns on wireless debugging by itself, and is necessary to type with the input
method of the Mac and to drop files into the apps:

```bash
companion/build_apk.sh
adb install companion/android-mirroring.apk
```

## First connection

 - USB: enable USB debugging, plug in the phone, and click "Connect".
 - Wi-Fi: enable wireless debugging, then pair the phone in "Settings › Devices"
   (QR code or pairing code).

## Documentation

 - [How it works](doc/mirror-ui.md)
 - [Control by an AI agent](doc/ai-ipc.md) (`--ai-ipc`, MCP server)
 - [README of scrcpy](README.scrcpy.md): all its command line options are
   available

## License

The code specific to this project is under the [MIT License](LICENSE-MIT). The
code of scrcpy, Copyright (C) 2018 Genymobile, Copyright (C) 2018-2026 Romain
Vimont, remains under the [Apache License 2.0](LICENSE-APACHE). See
[NOTICE.md](NOTICE.md) for the details.

This project is not affiliated with the authors of scrcpy, Google or Apple.
Please do not report its issues to scrcpy.
