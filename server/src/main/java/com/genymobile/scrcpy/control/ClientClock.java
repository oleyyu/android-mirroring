package com.genymobile.scrcpy.control;

/**
 * Convert the time of the client events to the device clock.
 * <p>
 * The events of a swipe occur at a regular pace on the client, but on a Wi-Fi network they may be received late, then all at once. If they were
 * dated on reception, the device would compute a wrong velocity (often 0, so there would be no fling, and a pager would go back to the same
 * page).
 * <p>
 * The offset between the clocks is given by the messages which were the fastest to arrive.
 */
final class ClientClock {

    // A touch down is not dated further back, otherwise it could immediately be considered as a long press (at least 400 ms)
    static final int MAX_AGE_MS = 300;

    // The offset may only increase by 1 ms during this period, to follow the drift between the clocks
    private static final int DRIFT_PERIOD_MS = 5000;

    // Above this delay, one of the clocks was probably stopped (sleep): restart from scratch
    private static final int MAX_DELAY_MS = 2000;

    private boolean initialized;
    private long lastClientTime;
    private long offset;
    private long lastDrift;

    private long gestureShift;
    private long lastEventTime;

    /**
     * Take into account a message received from the client.
     *
     * @param time the client time (uint32, which may overflow)
     * @param now the current device time
     * @return the device time matching the client time
     */
    long update(int time, long now) {
        // Restore the most significant bits
        long clientTime = lastClientTime + (time - (int) lastClientTime);
        lastClientTime = clientTime;

        long sample = now - clientTime;
        if (!initialized || sample - offset > MAX_DELAY_MS) {
            initialized = true;
            offset = sample;
            lastDrift = now;
        } else {
            long drift = (now - lastDrift) / DRIFT_PERIOD_MS;
            lastDrift += drift * DRIFT_PERIOD_MS;
            offset = Math.min(offset + drift, sample);
        }

        return clientTime + offset;
    }

    /**
     * Return the device time to use for an input event.
     *
     * @param time the client time, or 0 if unknown
     * @param now the current device time
     * @param down {@code true} if the event starts a gesture
     * @return the event time, never in the future, and never before the previous one
     */
    long getEventTime(int time, long now, boolean down) {
        long eventTime = now;
        if (time != 0) {
            eventTime = update(time, now);
            if (down) {
                // Shift the whole gesture, to keep the intervals between its events
                gestureShift = Math.max(0, now - MAX_AGE_MS - eventTime);
            }
            eventTime = Math.min(eventTime + gestureShift, now);
        }
        lastEventTime = Math.max(eventTime, lastEventTime);
        return lastEventTime;
    }
}
