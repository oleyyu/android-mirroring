// Modified for Android Mirroring, see NOTICE.md
package com.genymobile.scrcpy.control;

import com.genymobile.scrcpy.model.Position;

/**
 * Union of all supported event types, identified by their {@code type}.
 */
public final class ControlMessage {

    public static final int TYPE_INJECT_KEYCODE = 0;
    public static final int TYPE_INJECT_TEXT = 1;
    public static final int TYPE_INJECT_TOUCH_EVENT = 2;
    public static final int TYPE_INJECT_SCROLL_EVENT = 3;
    public static final int TYPE_BACK_OR_SCREEN_ON = 4;
    public static final int TYPE_EXPAND_NOTIFICATION_PANEL = 5;
    public static final int TYPE_EXPAND_SETTINGS_PANEL = 6;
    public static final int TYPE_COLLAPSE_PANELS = 7;
    public static final int TYPE_GET_CLIPBOARD = 8;
    public static final int TYPE_SET_CLIPBOARD = 9;
    public static final int TYPE_SET_DISPLAY_POWER = 10;
    public static final int TYPE_ROTATE_DEVICE = 11;
    public static final int TYPE_UHID_CREATE = 12;
    public static final int TYPE_UHID_INPUT = 13;
    public static final int TYPE_UHID_DESTROY = 14;
    public static final int TYPE_OPEN_HARD_KEYBOARD_SETTINGS = 15;
    public static final int TYPE_START_APP = 16;
    public static final int TYPE_RESET_VIDEO = 17;
    public static final int TYPE_CAMERA_SET_TORCH = 18;
    public static final int TYPE_CAMERA_ZOOM_IN = 19;
    public static final int TYPE_CAMERA_ZOOM_OUT = 20;
    public static final int TYPE_RESIZE_DISPLAY = 21;
    public static final int TYPE_SCAN_FILE = 22;
    public static final int TYPE_AI_GET_UI_TREE = 23;
    public static final int TYPE_AI_NODE_ACTION = 24;
    public static final int TYPE_AI_GESTURE = 25;
    public static final int TYPE_AI_INPUT_TEXT = 26;
    public static final int TYPE_AI_KEYEVENT = 27;
    public static final int TYPE_AI_START_APP = 28;
    public static final int TYPE_AI_LIST_APPS = 29;
    public static final int TYPE_SET_COMPOSING_TEXT = 30;
    public static final int TYPE_KEEP_ALIVE = 31;
    public static final int TYPE_SET_VIDEO_SIZE = 32;

    public static final long SEQUENCE_INVALID = 0;

    public static final int COPY_KEY_NONE = 0;
    public static final int COPY_KEY_COPY = 1;
    public static final int COPY_KEY_CUT = 2;

    private int type;
    private String text;
    private int metaState; // KeyEvent.META_*
    private int action; // KeyEvent.ACTION_* or MotionEvent.ACTION_*
    private int keycode; // KeyEvent.KEYCODE_*
    private int actionButton; // MotionEvent.BUTTON_*
    private int buttons; // MotionEvent.BUTTON_*
    private long pointerId;
    private float pressure;
    private Position position;
    private float hScroll;
    private float vScroll;
    private int copyKey;
    private boolean paste;
    private int repeat;
    private long sequence;
    private int id;
    private byte[] data;
    private boolean on;
    private int vendorId;
    private int productId;
    private int width;
    private int height;
    private int requestId;
    private int flags;
    private int nodeId;
    private int gestureKind;
    private int coordSpace;
    private int x1;
    private int y1;
    private int x2;
    private int y2;
    private int durationMs;
    private int time;
    private int maxSize;
    private int bitRate;

    private ControlMessage() {
    }

    public static ControlMessage createInjectKeycode(int action, int keycode, int repeat, int metaState) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_INJECT_KEYCODE;
        msg.action = action;
        msg.keycode = keycode;
        msg.repeat = repeat;
        msg.metaState = metaState;
        return msg;
    }

    public static ControlMessage createInjectText(String text) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_INJECT_TEXT;
        msg.text = text;
        return msg;
    }

    public static ControlMessage createSetComposingText(String text) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_SET_COMPOSING_TEXT;
        msg.text = text;
        return msg;
    }

    public static ControlMessage createInjectTouchEvent(int action, long pointerId, Position position, float pressure, int actionButton,
            int buttons, int time) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_INJECT_TOUCH_EVENT;
        msg.action = action;
        msg.pointerId = pointerId;
        msg.pressure = pressure;
        msg.position = position;
        msg.actionButton = actionButton;
        msg.buttons = buttons;
        msg.time = time;
        return msg;
    }

    public static ControlMessage createInjectScrollEvent(Position position, float hScroll, float vScroll, int buttons) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_INJECT_SCROLL_EVENT;
        msg.position = position;
        msg.hScroll = hScroll;
        msg.vScroll = vScroll;
        msg.buttons = buttons;
        return msg;
    }

    public static ControlMessage createBackOrScreenOn(int action) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_BACK_OR_SCREEN_ON;
        msg.action = action;
        return msg;
    }

    public static ControlMessage createGetClipboard(int copyKey) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_GET_CLIPBOARD;
        msg.copyKey = copyKey;
        return msg;
    }

    public static ControlMessage createSetClipboard(long sequence, String text, boolean paste) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_SET_CLIPBOARD;
        msg.sequence = sequence;
        msg.text = text;
        msg.paste = paste;
        return msg;
    }

    public static ControlMessage createSetDisplayPower(boolean on) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_SET_DISPLAY_POWER;
        msg.on = on;
        return msg;
    }

    public static ControlMessage createEmpty(int type) {
        ControlMessage msg = new ControlMessage();
        msg.type = type;
        return msg;
    }

    public static ControlMessage createUhidCreate(int id, int vendorId, int productId, String name, byte[] reportDesc) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_UHID_CREATE;
        msg.id = id;
        msg.vendorId = vendorId;
        msg.productId = productId;
        msg.text = name;
        msg.data = reportDesc;
        return msg;
    }

    public static ControlMessage createUhidInput(int id, byte[] data) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_UHID_INPUT;
        msg.id = id;
        msg.data = data;
        return msg;
    }

    public static ControlMessage createUhidDestroy(int id) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_UHID_DESTROY;
        msg.id = id;
        return msg;
    }

    public static ControlMessage createStartApp(String name) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_START_APP;
        msg.text = name;
        return msg;
    }

    public static ControlMessage createCameraSetTorch(boolean on) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_CAMERA_SET_TORCH;
        msg.on = on;
        return msg;
    }

    public static ControlMessage createResizeDisplay(int width, int height) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_RESIZE_DISPLAY;
        msg.width = width;
        msg.height = height;
        return msg;
    }

    public static ControlMessage createScanFile(String path) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_SCAN_FILE;
        msg.text = path;
        return msg;
    }

    public static ControlMessage createKeepAlive(int time) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_KEEP_ALIVE;
        msg.time = time;
        return msg;
    }

    public static ControlMessage createSetVideoSize(int maxSize, int bitRate) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_SET_VIDEO_SIZE;
        msg.maxSize = maxSize;
        msg.bitRate = bitRate;
        return msg;
    }

    public static ControlMessage createAiGetUiTree(int requestId, int flags) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_AI_GET_UI_TREE;
        msg.requestId = requestId;
        msg.flags = flags;
        return msg;
    }

    public static ControlMessage createAiNodeAction(int requestId, int nodeId, int action, String text) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_AI_NODE_ACTION;
        msg.requestId = requestId;
        msg.nodeId = nodeId;
        msg.action = action;
        msg.text = text;
        return msg;
    }

    @SuppressWarnings("checkstyle:ParameterNumber")
    public static ControlMessage createAiGesture(int requestId, int gestureKind, int coordSpace, int x1, int y1, int x2, int y2,
            int videoWidth, int videoHeight, int durationMs) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_AI_GESTURE;
        msg.requestId = requestId;
        msg.gestureKind = gestureKind;
        msg.coordSpace = coordSpace;
        msg.x1 = x1;
        msg.y1 = y1;
        msg.x2 = x2;
        msg.y2 = y2;
        msg.width = videoWidth;
        msg.height = videoHeight;
        msg.durationMs = durationMs;
        return msg;
    }

    public static ControlMessage createAiInputText(int requestId, int mode, String text) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_AI_INPUT_TEXT;
        msg.requestId = requestId;
        msg.action = mode;
        msg.text = text;
        return msg;
    }

    public static ControlMessage createAiKeyevent(int requestId, int keycode, int metaState) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_AI_KEYEVENT;
        msg.requestId = requestId;
        msg.keycode = keycode;
        msg.metaState = metaState;
        return msg;
    }

    public static ControlMessage createAiStartApp(int requestId, boolean forceStop, String name) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_AI_START_APP;
        msg.requestId = requestId;
        msg.on = forceStop;
        msg.text = name;
        return msg;
    }

    public static ControlMessage createAiListApps(int requestId, boolean includeSystem) {
        ControlMessage msg = new ControlMessage();
        msg.type = TYPE_AI_LIST_APPS;
        msg.requestId = requestId;
        msg.on = includeSystem;
        return msg;
    }

    public int getType() {
        return type;
    }

    public String getText() {
        return text;
    }

    public int getMetaState() {
        return metaState;
    }

    public int getAction() {
        return action;
    }

    public int getKeycode() {
        return keycode;
    }

    public int getActionButton() {
        return actionButton;
    }

    public int getButtons() {
        return buttons;
    }

    public long getPointerId() {
        return pointerId;
    }

    public float getPressure() {
        return pressure;
    }

    public Position getPosition() {
        return position;
    }

    public float getHScroll() {
        return hScroll;
    }

    public float getVScroll() {
        return vScroll;
    }

    public int getCopyKey() {
        return copyKey;
    }

    public boolean getPaste() {
        return paste;
    }

    public int getRepeat() {
        return repeat;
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

    public boolean getOn() {
        return on;
    }

    public int getVendorId() {
        return vendorId;
    }

    public int getProductId() {
        return productId;
    }

    public int getWidth() {
        return width;
    }

    public int getHeight() {
        return height;
    }

    public int getRequestId() {
        return requestId;
    }

    public int getFlags() {
        return flags;
    }

    public int getNodeId() {
        return nodeId;
    }

    public int getGestureKind() {
        return gestureKind;
    }

    public int getCoordSpace() {
        return coordSpace;
    }

    public int getX1() {
        return x1;
    }

    public int getY1() {
        return y1;
    }

    public int getX2() {
        return x2;
    }

    public int getY2() {
        return y2;
    }

    public int getDurationMs() {
        return durationMs;
    }

    /**
     * When the event occurred on the client (uint32, in milliseconds from any origin), or 0 if unknown.
     */
    public int getTime() {
        return time;
    }

    public int getMaxSize() {
        return maxSize;
    }

    public int getBitRate() {
        return bitRate;
    }
}
