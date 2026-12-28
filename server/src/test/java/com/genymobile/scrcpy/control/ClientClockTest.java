package com.genymobile.scrcpy.control;

import org.junit.Assert;
import org.junit.Test;

public class ClientClockTest {

    private static final long DEVICE = 5_000_000; // arbitrary origins
    private static final int CLIENT = 1_000_000;

    // Send an event at the client time t, received after the given delay
    private static long event(ClientClock clock, int t, int delay, boolean down) {
        return clock.getEventTime(CLIENT + t, DEVICE + t + delay, down) - DEVICE;
    }

    @Test
    public void testKeepIntervalsInBurst() {
        ClientClock clock = new ClientClock();
        clock.update(CLIENT, DEVICE + 5); // the shortest delay

        // The events are all received at the same time
        for (int t = 1000; t <= 1080; t += 8) {
            Assert.assertEquals(t + 5, event(clock, t, 1200 - t, t == 1000));
        }
    }

    @Test
    public void testDelayedUp() {
        ClientClock clock = new ClientClock();
        Assert.assertEquals(5, event(clock, 0, 5, true));
        Assert.assertEquals(13, event(clock, 8, 5, false));
        Assert.assertEquals(21, event(clock, 16, 150, false));
    }

    @Test
    public void testOldTouchDown() {
        ClientClock clock = new ClientClock();
        clock.update(CLIENT, DEVICE);

        // Received after 500 ms: not dated more than MAX_AGE_MS back, but the intervals are kept
        Assert.assertEquals(1500 - ClientClock.MAX_AGE_MS, event(clock, 1000, 500, true));
        Assert.assertEquals(1500 - ClientClock.MAX_AGE_MS + 8, event(clock, 1008, 492, false));
        // The next gesture is not shifted
        Assert.assertEquals(3000, event(clock, 3000, 10, true));
    }

    @Test
    public void testNeverInFutureNorBackwards() {
        ClientClock clock = new ClientClock();
        Assert.assertEquals(100, event(clock, 0, 100, true));
        // Better than the first estimation of the offset
        Assert.assertEquals(100, event(clock, 8, 10, false));
        Assert.assertEquals(110, event(clock, 100, 20, false));
        // Unknown client time
        Assert.assertEquals(DEVICE + 200, clock.getEventTime(0, DEVICE + 200, false));
        Assert.assertEquals(200, event(clock, 150, 60, false));
    }

    @Test
    public void testClockDrift() {
        ClientClock clock = new ClientClock();
        // The device clock is 100 ppm faster, for one hour
        for (int t = 0; t < 3_600_000; t += 1000) {
            long now = DEVICE + t + t / 10_000;
            Assert.assertEquals(now, clock.getEventTime(CLIENT + t, now, true), 1);
        }
    }

    @Test
    public void testClientSleep() {
        ClientClock clock = new ClientClock();
        Assert.assertEquals(5, event(clock, 0, 5, true));
        // The client clock was stopped for one hour
        Assert.assertEquals(3_601_000, event(clock, 1000, 3_600_000, true));
        Assert.assertEquals(3_601_008, event(clock, 1008, 3_600_050, false));
    }

    @Test
    public void testOverflow() {
        ClientClock clock = new ClientClock();
        clock.update(-10, DEVICE); // uint32 0xfffffff6
        Assert.assertEquals(DEVICE + 5, clock.getEventTime(-5, DEVICE + 100, true));
        Assert.assertEquals(DEVICE + 15, clock.getEventTime(5, DEVICE + 100, false));
    }
}
