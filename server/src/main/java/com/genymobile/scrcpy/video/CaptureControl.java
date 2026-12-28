// Modified for Android Mirroring, see NOTICE.md
package com.genymobile.scrcpy.video;

import android.media.MediaCodec;

public class CaptureControl {

    public static final int RESET_REASON_TERMINATED = 1;
    public static final int RESET_REASON_DISPLAY_PROPERTIES_CHANGED = 1 << 1;
    public static final int RESET_REASON_CLIENT_RESET = 1 << 2;
    public static final int RESET_REASON_CLIENT_RESIZED = 1 << 3;

    /**
     * New encoding parameters requested by the client.
     */
    public static final class VideoSize {
        final int maxSize;
        final int bitRate;

        VideoSize(int maxSize, int bitRate) {
            this.maxSize = maxSize;
            this.bitRate = bitRate;
        }
    }

    private int reset = 0;
    private VideoSize requestedVideoSize;

    // Current instance of MediaCodec to "interrupt" on reset
    private MediaCodec runningMediaCodec;

    public synchronized boolean isResetRequested() {
        return reset != 0;
    }

    public synchronized int consumeReset() {
        int value = reset;
        reset = 0;
        return value;
    }

    public synchronized void reset(int reason) {
        assert reason != 0;
        reset |= reason;
        if (runningMediaCodec != null) {
            try {
                runningMediaCodec.signalEndOfInputStream();
            } catch (IllegalStateException e) {
                // ignore
            }
        }
    }

    public synchronized void resetWithVideoSize(int maxSize, int bitRate) {
        requestedVideoSize = new VideoSize(maxSize, bitRate);
        reset(RESET_REASON_CLIENT_RESET);
    }

    /**
     * Return the video size requested since the last call, or {@code null}.
     */
    public synchronized VideoSize consumeVideoSize() {
        VideoSize value = requestedVideoSize;
        requestedVideoSize = null;
        return value;
    }

    public synchronized void setRunningMediaCodec(MediaCodec runningMediaCodec) {
        this.runningMediaCodec = runningMediaCodec;
    }
}
