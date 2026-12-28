package com.genymobile.scrcpy.control;

import com.genymobile.scrcpy.FakeContext;
import com.genymobile.scrcpy.util.Command;
import com.genymobile.scrcpy.util.Ln;
import com.genymobile.scrcpy.util.Settings;

import android.content.ContentProviderClient;
import android.os.Binder;
import android.os.Bundle;
import android.os.IBinder;
import android.os.SystemClock;

import java.io.IOException;

/**
 * Write the text composed by the input method of the computer to the focused text field.
 * <p>
 * While mirroring, the input method of the device is replaced by the one of the companion app (see MacKeyboard.kt), which shows nothing and writes
 * what it receives from here. The companion app selects the previous input method once this process is dead (whatever the reason).
 */
public final class MacIme {

    public enum Result {
        OK, NO_FIELD, UNAVAILABLE
    }

    private static final String AUTHORITY = "local.scrcpy.companion.keyboard";
    private static final String IME_ID = "local.scrcpy.companion/.MacKeyboard";

    // Same values in MacKeyboard.kt
    private static final int RESULT_OK = 0;
    private static final int RESULT_NO_FIELD = 1;
    private static final int RESULT_INACTIVE = 2;

    // Once selected, an input method needs some time to be connected to the text field
    private static final long SELECT_TIMEOUT_MS = 1500;

    // The session is alive as long as this process
    private final IBinder token = new Binder();

    private ContentProviderClient client;
    private boolean unavailable;

    public void start() {
        // It takes some time, do not delay the other events
        new Thread(() -> {
            synchronized (this) {
                select();
            }
        }, "mac-ime").start();
    }

    public synchronized Result commitText(String text) {
        int result = call("commit", text);
        if (result == RESULT_INACTIVE && select()) {
            // Another input method was selected on the device
            long deadline = SystemClock.uptimeMillis() + SELECT_TIMEOUT_MS;
            do {
                SystemClock.sleep(50);
                result = call("commit", text);
            } while (result != RESULT_OK && !unavailable && SystemClock.uptimeMillis() < deadline);
        }
        if (unavailable) {
            return Result.UNAVAILABLE;
        }
        return result == RESULT_OK ? Result.OK : Result.NO_FIELD;
    }

    public synchronized void setComposingText(String text) {
        // If it fails, only the preview is missing
        if (call("compose", text) == RESULT_INACTIVE && !text.isEmpty()) {
            select();
        }
    }

    private boolean select() {
        if (!connect()) {
            return false;
        }
        try {
            Command.exec("ime", "enable", IME_ID);
            Command.exec("ime", "set", IME_ID);
            return true;
        } catch (IOException e) {
            Ln.w("Could not select the input method of the companion app: " + e.getMessage());
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
        return false;
    }

    private boolean connect() {
        if (unavailable) {
            return false;
        }
        try {
            if (client == null) {
                client = FakeContext.get().getContentResolver().acquireContentProviderClient(AUTHORITY);
                if (client == null) {
                    throw new IllegalStateException("provider not found");
                }
            }
            Bundle extras = new Bundle();
            extras.putBinder("token", token);
            String current = Settings.getValue(Settings.TABLE_SECURE, "default_input_method");
            if (current != null && !current.isEmpty() && !current.equals(IME_ID)) {
                extras.putString("previous", current);
                extras.putInt("subtype", getCurrentSubtype());
            }
            client.call("start", null, extras);
            return true;
        } catch (Exception e) {
            Ln.w("Install the companion app to type with the input method of the computer (" + e + ")");
            client = null;
            unavailable = true;
            return false;
        }
    }

    // The language of the current input method
    private static int getCurrentSubtype() {
        try {
            return Integer.parseInt(Settings.getValue(Settings.TABLE_SECURE, "selected_input_method_subtype"));
        } catch (Exception e) {
            return -1;
        }
    }

    private int call(String method, String text) {
        if (unavailable) {
            return RESULT_NO_FIELD;
        }
        if (client == null && !connect()) {
            return RESULT_NO_FIELD;
        }
        try {
            Bundle result = client.call(method, text, null);
            return result != null ? result.getInt("result", RESULT_NO_FIELD) : RESULT_NO_FIELD;
        } catch (Exception e) {
            // The companion app was killed or updated: connect again
            Ln.d("Companion app disconnected: " + e);
            client = null;
            return connect() ? RESULT_INACTIVE : RESULT_NO_FIELD;
        }
    }
}
