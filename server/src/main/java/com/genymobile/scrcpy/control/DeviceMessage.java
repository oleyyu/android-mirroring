// Modified for Android Mirroring, see NOTICE.md
package com.genymobile.scrcpy.control;

public final class DeviceMessage {

    public static final int TYPE_CLIPBOARD = 0;
    public static final int TYPE_ACK_CLIPBOARD = 1;
    public static final int TYPE_UHID_OUTPUT = 2;
    public static final int TYPE_AI_RESPONSE = 3;
    // "path<TAB>name<TAB>mime type" of a copy of the clipboard content (not text)
    public static final int TYPE_CLIPBOARD_FILE = 4;
    public static final int TYPE_KEEP_ALIVE = 5;

    private int type;
    private String text;
    private long sequence;
    private int id;
    private byte[] data;
    private int requestId;
    private boolean ok;

    private DeviceMessage() {
    }

    public static DeviceMessage createClipboard(String text) {
        DeviceMessage event = new DeviceMessage();
        event.type = TYPE_CLIPBOARD;
        event.text = text;
        return event;
    }

    public static DeviceMessage createClipboardFile(String info) {
        DeviceMessage event = new DeviceMessage();
        event.type = TYPE_CLIPBOARD_FILE;
        event.text = info;
        return event;
    }

    public static DeviceMessage createAckClipboard(long sequence) {
        DeviceMessage event = new DeviceMessage();
        event.type = TYPE_ACK_CLIPBOARD;
        event.sequence = sequence;
        return event;
    }

    public static DeviceMessage createUhidOutput(int id, byte[] data) {
        DeviceMessage event = new DeviceMessage();
        event.type = TYPE_UHID_OUTPUT;
        event.id = id;
        event.data = data;
        return event;
    }

    public static DeviceMessage createAiResponse(int requestId, boolean ok, String json) {
        DeviceMessage event = new DeviceMessage();
        event.type = TYPE_AI_RESPONSE;
        event.requestId = requestId;
        event.ok = ok;
        event.text = json != null ? json : "{}";
        return event;
    }

    public static DeviceMessage createKeepAlive() {
        DeviceMessage event = new DeviceMessage();
        event.type = TYPE_KEEP_ALIVE;
        return event;
    }

    public int getType() {
        return type;
    }

    public String getText() {
        return text;
    }

    public long getSequence() {
        return sequence;
    }

    public int getId() {
        return id;
    }

    public byte[] getData() {
        return data;
    }

    public int getRequestId() {
        return requestId;
    }

    public boolean isOk() {
        return ok;
    }
}
