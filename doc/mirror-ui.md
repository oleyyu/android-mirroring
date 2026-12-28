# Mirror UI (macOS)

`--mirror-ui` replaces the scrcpy window by a phone-like one, similar to iPhone
Mirroring:

```bash
scrcpy --mirror-ui
```

 - borderless window with rounded corners, centered around the same point when
   the device is rotated;
 - the application does not connect when it is opened: its first screen has a
   "Connect" and a "Settings" button (`scrcpy --mirror-ui`, from a terminal,
   connects immediately);
 - native "connecting", "disconnected" and "unable to connect" screens; the last
   two allow to connect again without closing the window;
 - light frame around the screen, with a title bar (close, minimize, zoom on
   the left; screen off, back, home, recent apps on the right); drag the frame
   to move the window;
 - "Settings…" (<kbd>Cmd</kbd>+<kbd>,</kbd>), see below;
 - "Phone" menu: size (<kbd>Cmd</kbd>+<kbd>0</kbd>/<kbd>+</kbd>/<kbd>-</kbd>),
   home (<kbd>Cmd</kbd>+<kbd>1</kbd>), recent apps (<kbd>2</kbd>), back
   (<kbd>3</kbd>) and notifications (<kbd>4</kbd>).

 - files: drop files on an app of the phone (a chat, a mail…) to insert them,
   or anywhere else to save them to `/sdcard/Download/` (APKs are installed);
   "Phone → Send Files to Phone…" (<kbd>Cmd</kbd>+<kbd>O</kbd>) saves files or
   folders to the Downloads; drag something out of the phone screen (a photo
   from the gallery, a file…) to drop it in any Mac app or in the Finder (see
   below).

The texts are in English or Chinese, according to the system language.

## Auto pause

Like iPhone Mirroring, the mirroring is paused when the phone window is not
used for a while (5 minutes by default, setting `idleTimeout` in minutes, 0
to never pause), and when the Mac is locked or its displays sleep
(`pauseOnLock`). Any key, click, scroll or mouse move over the window counts
as a use. The UI pushes `SC_EVENT_PAUSE`, which ends the session like a
disconnection, and the status screen shows "Paused" with a "Continue" button.
If the phone screen was turned off by the mirroring, the phone is put to sleep
first (`KEYCODE_SLEEP`), rather than having its screen turned on again on
cleanup.

## Unlocking from the Mac

The password (or PIN) screen of the keyguard is a secure window, which the
shell cannot capture: it is black in the mirror. While a session is running,
the UI polls `dumpsys window policy` every 2 seconds; when the keyguard is
showing, a panel over the phone asks for the password. To enter it, the phone is
woken up and its password screen is opened (`wm dismiss-keyguard`, and a tap if
the phone shows its fingerprint-only screen instead, which ignores the keys).
Once this screen is reported by `dumpsys`, the password is typed with `input
text …` and Enter, then the keyguard state is checked again.

The password can be remembered in the Keychain (service
`local.scrcpy.mirroring.unlock`, account `ro.serialno` of the phone), then
reading it requires Touch ID (or the Mac password). A saved password which
does not unlock the phone is deleted, so that it is not tried again.

## Settings

The settings window (`mirror_settings.m`) follows Material 3 Expressive, like
the Pixel Settings app on a tablet: a list pane (search, a card of the
connected device, categories with a summary of their values) and a detail
pane of grouped lists, with M3 switches, connected button groups, sliders,
in-window dialogs and a snackbar ("reconnect" when a setting applies on the
next connection). The palette is generated from a seed hue taken from the
wallpaper (the blurred colors of the home screen), in light and dark.

The animations are springs. A parameter used by `drawRect:` (hover, press,
switch…) follows its target (`SCSpring`). Otherwise (pages, dialogs, snackbar,
selected category), only the presentation layer is animated: a view which
appears is immediately in its final state (`animate_from()`), and a view which
disappears is immediately removed, only a picture of it fades out
(`animate_out()`). Nothing is animated if "Reduce motion" is enabled in the
system settings.

The pages:

 - Devices: the connected device (model, Android version, connection, battery,
   root), every device known by adb or found by mDNS (`adb mdns services`) with
   a button to mirror it, and new devices: pairing with a QR code (like Android
   Studio: the phone scans `WIFI:T:ADB;S:<name>;P:<password>;;` then publishes
   a pairing service with that name, and the Mac runs `adb pair`), with a
   pairing code, or with an IP address;
 - General: turn the phone screen off while mirroring (also
   <kbd>Cmd</kbd>+<kbd>L</kbd> or the moon button, applied immediately), keep
   the phone awake while plugged in (`--stay-awake`), turn the phone
   screen off when the session ends, for any reason (`--power-off-on-close`,
   enabled by default), show touches (`--show-touches`),
   keep the window on top (applied immediately), auto pause, restore the
   defaults;
 - Display: maximum size (`--max-size`), frame rate (`--max-fps`), bit rate
   (`--video-bit-rate`), codec (`--video-codec`), hardware decoding
   (`--hwdec`);
 - Sound: play on the Mac, on the Mac and the phone (`--audio-dup`), phone
   microphone (`--audio-source=mic`), or off (`--no-audio`);
 - Control: trackpad scrolling, keyboard (`--keyboard=sdk|uhid`), clipboard
   sharing (`--no-clipboard-autosync`);
 - Files: where the files sent to the phone are saved (`--push-target`, a
   known folder), and where the files dragged out of the phone are saved on the
   Mac;
 - Unlock: unlock from the Mac, Touch ID, the saved passwords (a password is
   checked with `locksettings verify` before it is saved);
 - Root: check the root access (`su -c id`), and the root mode (`--root`);
 - About.

They are stored in the `scrcpy.mirror` user defaults, and applied before each
connection when the application is run from its bundle, before the command
line arguments. On a new connection, only the settings changed in the meantime
are applied, so a command line argument is kept until the same setting is
changed. When such a setting is changed, the snackbar offers to reconnect: it ends
the session (`SC_EVENT_RECONNECT`) and connects again immediately.

The device is chosen by `sc_wireless_find_device()`: the `device` setting (the
last mirrored device, or the one chosen in the settings, matched by its IP
address if the port of wireless debugging has changed), else the only device,
the emulators being ignored unless chosen.

## Root mode

With `--root` (the "Show the secure windows" setting), the server is started
with `su -c` (with KernelSU, with the groups of the shell user, so that
`/dev/uhid` and the storage stay accessible). As in upstream, it then drops its
privileges, but only the effective uid (`setreuid(-1, 2000)`): the capture
thread sets it back to 0 just to create a virtual display with the
`VIRTUAL_DISPLAY_FLAG_SECURE` and `AUTO_MIRROR` flags (which requires
`CAPTURE_SECURE_VIDEO_OUTPUT`), so that the secure windows (the lock screen
password, banking apps…) are captured instead of black. Since the server is not
killed along with `adb shell`, the client kills it explicitly
(`su -c 'pkill -f scid=…'`).

## Trackpad

A two-finger gesture is replayed as a finger swipe (`handleScroll:`), the device
computes the fling. Whether a pager (a photo viewer, the launcher…) changes the
page mostly depends on the velocity when the touch is released, so three things
matter:

 - the touch is not stopped at the edges of the screen, its coordinates may be
   outside (the window is narrow, a large swipe is wider). Otherwise, the
   velocity is 0 at the end of the swipe, and the pager goes back;
 - the touch messages contain the time of the event on the Mac. Over Wi-Fi, they
   may be received late and all at once, so the server must not date them on
   reception: it converts the time to its own clock (`ClientClock.java`);
 - the Wi-Fi chip of the phone sleeps when there is no traffic (nothing is sent
   while the screen content does not change), then the beginning of the next
   gesture is received up to several 100 ms late. While the phone window is used
   (and for one minute), the Mac asks the server to send an empty message every
   15 ms to keep it awake (`KeepAlive.java`, only for wireless connections). A
   `WifiLock` has no effect for the shell user, never in foreground.

## Smoothness over Wi-Fi

When the whole screen moves (e.g. an app is closed), the phone produces a lot of
data in a few hundred milliseconds. If it is more than the network can transfer,
then the frames are queued, and the animation stutters. Measured on a OnePlus 15,
with an effective throughput of about 40 Mbps: up to 80 ms of queue with the
default options of scrcpy, 15 ms with the following ones, which are the default
values of the application (`sc_mirror_ui_resolve_video()`):

 - the maximum size is the size of the window, in pixels of the Mac (1542 instead
   of 2772 for the default window: more would not be visible). When the window is
   resized or moved to another screen, `SET_VIDEO_SIZE` changes it without
   reconnecting;
 - the frame rate is limited to the refresh rate of the screen of the Mac, plus
   10%, because at exactly 60 fps the encoder drops the frames which are a bit
   early (6% of 25 ms intervals, instead of 0.6%);
 - the bit rate depends on this size and this rate (0.07 bit per pixel);
 - there is no periodic key frame (`i-frame-interval`): one of them is as large as
   about 50 other frames.

The frames are displayed at a regular pace thanks to a small buffer
(`--video-buffer=10`). Simulated from the measured reception times on a 60 Hz
screen, 5% of the refreshes show the same frame twice, instead of 17% if every
frame is displayed as soon as it is received.

These values may be replaced in the settings or by the command line arguments.

## AirDrop paused while mirroring

AirDrop and AirPlay use AWDL, a peer-to-peer Wi-Fi protocol. Every 524 ms, the
Wi-Fi of the Mac leaves its channel for some tens of milliseconds to listen to the
other Apple devices, and nothing is received from the phone in the meantime. As a
result, there is a freeze of more than 100 ms in almost every full screen
animation (measured: 14% of the pings to the router were slow, none without AWDL).

Only root can disable the interface (`ifconfig awdl0 down`), and the system enables
it again after a while. "Settings → Display → Pause AirDrop while mirroring"
(disabled by default) registers a launch daemon of the bundle (`awdl_helper.c`)
with `SMAppService`, which must be approved in the system settings. The interface
is kept down as long as the app is connected to the daemon (`awdl.m`), i.e. during
a session over Wi-Fi. It is up again when the connection is closed, even if the app
crashes. The daemon only accepts the app signed by the same team, so it is not
available with an ad-hoc signature.

## Typing with the input method of the Mac

With the "Mac" keyboard (`--keyboard=sdk`, the default), the text is composed by
the input method of the Mac (Pinyin…), the one of the phone is not used. While
the session is running, the server (`MacIme.java`) selects an input method
provided by the companion app (`MacKeyboard.kt`), which shows nothing: it
receives the committed text and the text being composed by a synchronous call to
a provider, and writes them directly to the focused text field (neither the key
events nor the clipboard are used). If nothing is focused, the ASCII text is
injected as key events.

The server passes a binder to the companion app: when it dies (the session is
over, the cable is unplugged…), the previous input method is selected again. It
is also the case if the input method is started without any session (after a
reboot), and on the lock screen, to enter the password on the phone. If another
input method is selected on the phone, typing on the Mac selects this one again.

Without the companion app, the text which cannot be generated by key events is
pasted.

## Drag and drop to the Mac

Long press an item on the mirrored screen, then drag it out of the window. When
the pointer leaves the window while something is dragged on the device (checked
by `dumpsys input`), the companion app (`companion/`, required) starts a
transparent activity (`DropActivity`) and the touch is released over it. Unlike
adb, an activity is granted the right to read the dropped content, whatever the
app it comes from. It copies the items to its external files directory, then the
Mac pulls them and starts its own drag session (the file URLs are provided on
drop, once downloaded). If the mouse is released before the files are known,
they are saved to the Downloads folder. Nothing is left on the device.

Google Photos does not start any drag on a phone (a long press shows "Copy
photo" in the viewer, and selects in the grid). For such apps, use the
clipboard: when the device clipboard contains a URI instead of text, the server
copies its content with the `content` command (the clipboard grants the shell
the right to read it), and the Mac puts it in its clipboard as a file (Finder)
and as an image (other apps, TIFF provided only if requested).

Drag and drop only works with the apps which allow to drag content to other apps (global
drag and drop, as in split screen). In the Files app, the item must be selected
first (long press), then dragged.

Things which do not work (Android 17): the global drag listener of the window
manager only receives the drags started with
`DRAG_FLAG_START_INTENT_SENDER_ON_UNHANDLED_DRAG`, and a process started by
`app_process` (like the scrcpy server) cannot open a window session.

## Drag and drop to the phone

The files dropped on the window are pushed to the external files directory of
the companion app, which starts a transparent activity (`SendActivity`). The
drop is then replayed on the device: a touch where the files were dropped
starts a global drag of the files from the activity (`content://` URIs of
`SendProvider`, readable by the target thanks to `DRAG_FLAG_GLOBAL_URI_READ`),
the activity window becomes untouchable, and the touch is released at the same
place, so the app below receives the drop. If it refuses the files (or without
the companion app, or for folders), they are moved to the Downloads (never
replacing a file, and scanned to appear in the gallery). A message over the
bottom of the phone screen tells where the files went. The files given to an
app are kept until the next drop, since it may read them later.

Note that a plain text field accepts any drop: without a dedicated handler, it
inserts the URI as text.

The window geometry, the device name and the background colors (a 8x16 grid,
never a screenshot) are stored in the `scrcpy.mirror` user defaults. To reset:
`defaults delete scrcpy.mirror`.

The background colors are those of the wallpaper: they are taken once per
session from the mirrored home screen, when it has been the focused window for
two polls in a row (see `checkHome:`). Until this has happened once, the last
mirrored screen is used, if it is colorful. A second instance of the
application shares these user defaults, so a test instance overwrites them.

## Application

`release/build_macos_app.sh` builds `dist/Android Mirroring.app`, which always
uses this UI. It depends on the Homebrew libraries and on `adb`, so it is only
suitable for local use.

The implementation is in `app/src/sys/darwin/mirror_ui.m`.

## Wireless connection

If no device is connected (and none is selected by an option), `--mirror-ui`
searches the local network for a phone with wireless debugging enabled, connects
to it, and disconnects on exit. Once a phone has been used, the others are
ignored. The network must not block mDNS (some public networks do).

The phone is recognized by the serial in its mDNS name (`adb-<serial>-<random>`):
the random part and the port may both change when the phone restarts.

If the connection fails, `sc_wireless_diagnose()` finds out why (wireless
debugging disabled, phone not on the network, not paired anymore…), to tell the
user what to do.

`companion/` contains an Android app (`companion/build_apk.sh` →
`android-mirroring.apk`, Android 11 or higher), which keeps wireless debugging
enabled on the networks chosen by the user. The system disables it whenever the
access point changes, and after a reboot. It depends on the phone:

 - with root access, there is no confirmation dialog;
 - without root, up to Android 16, the permission `WRITE_SECURE_SETTINGS` is
   necessary. The Mac grants it on the first connection (see
   `setup_companion()`), and exempts the app from battery optimizations. The
   system asks the user on each new access point, until they tick "Always allow
   on this network". To avoid unexpected questions, the app only enables wireless
   debugging in the background on the networks where it was accepted once, and
   does not insist if the user refuses. Some vendors block `pm grant` unless an
   additional developer option is enabled;
 - without root, since Android 17, this permission is not sufficient, but the
   system itself enables wireless debugging again on the networks where "Always
   allow on this network" is ticked. The app just explains it.

The app has no running service, it is started by the system on these events:
the setting changes, Wi-Fi is connected, boot, and every 15 minutes. While the
screen is off, it leaves wireless debugging disabled if something else (like a
root module saving power) disabled it.

### Hotspot (root only)

Without any Wi-Fi network (on the go), turn on the phone hotspot and join it
from the Mac. Wireless debugging only works while the phone is a Wi-Fi client,
so the companion app ("Mirror over hotspot", on by default) makes adbd listen
on TCP port 5555 while the hotspot (or USB tethering) is on, and restores the
previous state when it is turned off. The firewall drops the connections to
this port from the other interfaces (cellular, Wi-Fi); as for `adb tcpip`, only
the computers already trusted can connect (otherwise the phone asks). The Mac
app connects to its default gateway on this port if it is open.

There is no hotspot event an app can receive without running, so this part is a
root shell script (`Hotspot.kt`), started by the app, which sleeps until the
network changes (`ip monitor`). It runs outside the cgroup of the app, so that
it survives it, until the feature is disabled or the phone reboots. Its state
is in `/dev/mirroring_hotspot`.

To test it on an emulator without root, see
`companion/app/src/debug/java/local/scrcpy/companion/Su.kt`.
