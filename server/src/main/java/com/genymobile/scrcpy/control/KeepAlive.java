package com.genymobile.scrcpy.control;

import android.os.SystemClock;

/**
 * Keep the Wi-Fi of the device awake while the client is used.
 * <p>
 * Without traffic, the Wi-Fi chip sleeps and only wakes up periodically to receive the pending packets. While the screen content does not
 * change, there is no traffic, so the beginning of the next gesture would be received late (often by more than 100 ms), and all at once. It
 * stays awake if the device itself sends something regularly. A {@code WifiLock} would be better, but it is ignored for the shell user, which is
 * never in foreground.
 */
final class KeepAlive {

    private static final long PERIOD_MS = 15;
    private static final long DURATION_MS = 60_000;

    private final DeviceMessageSender sender;

    private Thread thread;
    private long deadline;

    KeepAlive(DeviceMessageSender sender) {
        this.sender = sender;
    }

    /**
     * Keep the Wi-Fi awake from now on, for a limited time.
     */
    synchronized void extend() {
        deadline = SystemClock.uptimeMillis() + DURATION_MS;
        if (thread == null) {
            thread = new Thread(this::loop, "keep-alive");
            thread.setDaemon(true);
            thread.start();
        }
    }

    synchronized void stop() {
        if (thread != null) {
            thread.interrupt();
        }
    }

    private synchronized boolean isExpired() {
        if (SystemClock.uptimeMillis() < deadline) {
            return false;
        }
        // The next call to extend() must start a new thread
        thread = null;
        return true;
    }

    private void loop() {
        DeviceMessage msg = DeviceMessage.createKeepAlive();
        try {
            while (!isExpired()) {
                sender.sendIfIdle(msg);
                Thread.sleep(PERIOD_MS);
            }
        } catch (InterruptedException e) {
            // stopped
        }
    }
}
