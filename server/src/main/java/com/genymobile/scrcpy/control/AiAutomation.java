package com.genymobile.scrcpy.control;

import com.genymobile.scrcpy.AndroidVersions;
import com.genymobile.scrcpy.FakeContext;
import com.genymobile.scrcpy.device.Device;
import com.genymobile.scrcpy.display.DisplayInfo;
import com.genymobile.scrcpy.model.Point;
import com.genymobile.scrcpy.model.Size;
import com.genymobile.scrcpy.util.Ln;
import com.genymobile.scrcpy.wrappers.ServiceManager;

import android.accessibilityservice.AccessibilityServiceInfo;
import android.annotation.SuppressLint;
import android.app.UiAutomation;
import android.content.Context;
import android.graphics.Rect;
import android.os.Build;
import android.os.Bundle;
import android.os.HandlerThread;
import android.os.Looper;
import android.os.SystemClock;
import android.util.SparseArray;
import android.view.InputDevice;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.lang.reflect.Constructor;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.List;

/**
 * Provides low-latency structured UI hierarchy inspection, accessibility node actions,
 * and interpolated touch gestures for AI control via scrcpy's existing control channel.
 */
public final class AiAutomation {

    public static final int FLAG_ALL_WINDOWS = 1 << 0;
    public static final int FLAG_INCLUDE_NOT_IMPORTANT = 1 << 1;

    public static final int NODE_ACTION_CLICK = 0;
    public static final int NODE_ACTION_LONG_CLICK = 1;
    public static final int NODE_ACTION_FOCUS = 2;
    public static final int NODE_ACTION_SET_TEXT = 3;
    public static final int NODE_ACTION_SCROLL_FORWARD = 4;
    public static final int NODE_ACTION_SCROLL_BACKWARD = 5;
    public static final int NODE_ACTION_CLEAR_FOCUS = 6;
    public static final int NODE_ACTION_COLLAPSE = 7;
    public static final int NODE_ACTION_EXPAND = 8;
    public static final int NODE_ACTION_GLOBAL_BACK = 9;
    public static final int NODE_ACTION_GLOBAL_HOME = 10;
    public static final int NODE_ACTION_GLOBAL_RECENTS = 11;
    public static final int NODE_ACTION_GLOBAL_NOTIFICATIONS = 12;
    public static final int NODE_ACTION_GLOBAL_QUICK_SETTINGS = 13;
    public static final int NODE_ACTION_GLOBAL_COLLAPSE_PANELS = 14;

    public static final int GESTURE_TAP = 0;
    public static final int GESTURE_LONG_PRESS = 1;
    public static final int GESTURE_SWIPE = 2;

    private static final int MAX_NODES = 600;
    private static final int MAX_TEXT_LEN = 300;
    private static final int MAX_JSON_BYTES = DeviceMessageWriter.AI_RESPONSE_MAX_LENGTH - 1024;
    private static final int FLAG_DONT_SUPPRESS_ACCESSIBILITY_SERVICES = 1;

    private HandlerThread handlerThread;
    private UiAutomation uiAutomation;

    private final Object snapshotLock = new Object();
    private final List<AccessibilityNodeInfo> cachedNodes = new ArrayList<>();
    private int cachedDisplayId;

    private final MotionEvent.PointerProperties[] pointerProps = new MotionEvent.PointerProperties[1];
    private final MotionEvent.PointerCoords[] pointerCoords = new MotionEvent.PointerCoords[1];
    private final int[] jsonBytesHolder = new int[1];

    public AiAutomation() {
        MotionEvent.PointerProperties props = new MotionEvent.PointerProperties();
        props.id = 0;
        props.toolType = MotionEvent.TOOL_TYPE_FINGER;
        pointerProps[0] = props;

        MotionEvent.PointerCoords coords = new MotionEvent.PointerCoords();
        coords.orientation = 0;
        coords.size = 0;
        pointerCoords[0] = coords;
    }

    @SuppressLint("PrivateApi,DiscouragedPrivateApi")
    private synchronized UiAutomation ensureUiAutomation() throws Exception {
        if (uiAutomation != null) {
            return uiAutomation;
        }

        HandlerThread thread = new HandlerThread("ai-uiautomator");
        thread.start();

        try {
            Class<?> connInterface = Class.forName("android.app.IUiAutomationConnection");
            Class<?> connImplClass = Class.forName("android.app.UiAutomationConnection");
            Constructor<?> connCtor = connImplClass.getDeclaredConstructor();
            connCtor.setAccessible(true);
            Object connection = connCtor.newInstance();

            UiAutomation automation;
            try {
                Constructor<UiAutomation> ctor = UiAutomation.class.getDeclaredConstructor(Looper.class, connInterface);
                ctor.setAccessible(true);
                automation = ctor.newInstance(thread.getLooper(), connection);
            } catch (NoSuchMethodException e) {
                Constructor<UiAutomation> ctor = UiAutomation.class.getDeclaredConstructor(Context.class, connInterface);
                ctor.setAccessible(true);
                automation = ctor.newInstance(FakeContext.get(), connection);
            }

            if (Build.VERSION.SDK_INT >= AndroidVersions.API_24_ANDROID_7_0) {
                try {
                    Method connectWithFlags = UiAutomation.class.getDeclaredMethod("connect", int.class);
                    connectWithFlags.setAccessible(true);
                    connectWithFlags.invoke(automation, FLAG_DONT_SUPPRESS_ACCESSIBILITY_SERVICES);
                } catch (NoSuchMethodException e) {
                    Method connect = UiAutomation.class.getDeclaredMethod("connect");
                    connect.setAccessible(true);
                    connect.invoke(automation);
                }
            } else {
                Method connect = UiAutomation.class.getDeclaredMethod("connect");
                connect.setAccessible(true);
                connect.invoke(automation);
            }

            AccessibilityServiceInfo info = automation.getServiceInfo();
            if (info != null) {
                info.flags |= AccessibilityServiceInfo.FLAG_REPORT_VIEW_IDS
                        | AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS;
                automation.setServiceInfo(info);
            }

            handlerThread = thread;
            uiAutomation = automation;
            return uiAutomation;
        } catch (Throwable t) {
            thread.quitSafely();
            if (t instanceof Exception) {
                throw (Exception) t;
            }
            throw new RuntimeException(t);
        }
    }

    @SuppressLint("PrivateApi")
    public synchronized void shutdown() {
        clearCachedNodes();
        if (uiAutomation != null) {
            try {
                Method disconnect = UiAutomation.class.getDeclaredMethod("disconnect");
                disconnect.setAccessible(true);
                disconnect.invoke(uiAutomation);
            } catch (Throwable t) {
                Ln.w("Could not disconnect UiAutomation cleanly: " + t.getMessage());
            }
            uiAutomation = null;
        }
        if (handlerThread != null) {
            handlerThread.quitSafely();
            handlerThread = null;
        }
    }

    private void clearCachedNodes() {
        synchronized (snapshotLock) {
            cachedNodes.clear();
        }
    }

    public String dumpUiTree(int targetDisplayId, int flags) throws Exception {
        UiAutomation automation = ensureUiAutomation();
        boolean allWindows = (flags & FLAG_ALL_WINDOWS) != 0;
        boolean includeNotImportant = (flags & FLAG_INCLUDE_NOT_IMPORTANT) != 0;

        DisplayInfo displayInfo = ServiceManager.getDisplayManager().getDisplayInfo(targetDisplayId);
        int displayWidth = 0;
        int displayHeight = 0;
        int rotation = 0;
        if (displayInfo != null) {
            Size size = displayInfo.getSize();
            displayWidth = size.getWidth();
            displayHeight = size.getHeight();
            rotation = displayInfo.getRotation();
        }

        List<AccessibilityWindowInfo> windows = collectWindows(automation, targetDisplayId);
        List<AccessibilityNodeInfo> roots = new ArrayList<>();
        List<AccessibilityNodeInfo> fallbackRoots = new ArrayList<>();
        String activePackage = null;

        if (!windows.isEmpty()) {
            // Sort highest layer first so foreground dialogs and active apps appear cleanly
            Collections.sort(windows, new Comparator<AccessibilityWindowInfo>() {
                @Override
                public int compare(AccessibilityWindowInfo a, AccessibilityWindowInfo b) {
                    if (a.isFocused() != b.isFocused()) {
                        return a.isFocused() ? -1 : 1;
                    }
                    if (a.isActive() != b.isActive()) {
                        return a.isActive() ? -1 : 1;
                    }
                    return Integer.compare(b.getLayer(), a.getLayer());
                }
            });

            Rect winBounds = new Rect();
            for (AccessibilityWindowInfo win : windows) {
                AccessibilityNodeInfo root = win.getRoot();
                if (root == null) {
                    continue;
                }
                fallbackRoots.add(root);
                String pkg = charSeqToString(root.getPackageName());
                if (!allWindows && "com.android.systemui".equals(pkg)
                        && win.getType() != AccessibilityWindowInfo.TYPE_APPLICATION
                        && win.getType() != AccessibilityWindowInfo.TYPE_INPUT_METHOD
                        && !win.isFocused()) {
                    win.getBoundsInScreen(winBounds);
                    boolean isSmallSystemBar = displayHeight > 0 && winBounds.height() < displayHeight / 4;
                    if (isSmallSystemBar || !win.isActive()) {
                        continue;
                    }
                }
                if (activePackage == null && pkg != null && !pkg.isEmpty() && win.getType() == AccessibilityWindowInfo.TYPE_APPLICATION) {
                    activePackage = pkg;
                }
                roots.add(root);
            }
        }

        if (roots.isEmpty() && !fallbackRoots.isEmpty()) {
            roots.addAll(fallbackRoots);
        }

        if (roots.isEmpty()) {
            AccessibilityNodeInfo activeRoot = automation.getRootInActiveWindow();
            if (activeRoot != null) {
                roots.add(activeRoot);
                activePackage = charSeqToString(activeRoot.getPackageName());
            }
        }

        if (activePackage == null && !roots.isEmpty()) {
            activePackage = charSeqToString(roots.get(0).getPackageName());
        }

        List<AccessibilityNodeInfo> newNodes = new ArrayList<>();
        JSONArray nodesJson = new JSONArray();
        jsonBytesHolder[0] = 0;
        boolean truncated = false;

        for (AccessibilityNodeInfo root : roots) {
            if (traverseNode(root, displayWidth, displayHeight, activePackage, includeNotImportant, newNodes, nodesJson)) {
                truncated = true;
                break;
            }
        }

        if (nodesJson.length() == 0 && !fallbackRoots.isEmpty()) {
            for (AccessibilityNodeInfo root : fallbackRoots) {
                if (roots.contains(root)) {
                    continue;
                }
                if (traverseNode(root, displayWidth, displayHeight, activePackage, includeNotImportant, newNodes, nodesJson)) {
                    truncated = true;
                    break;
                }
            }
        }

        synchronized (snapshotLock) {
            cachedNodes.clear();
            cachedNodes.addAll(newNodes);
            cachedDisplayId = targetDisplayId;
        }

        JSONObject result = new JSONObject();
        result.put("display_id", targetDisplayId);
        result.put("width", displayWidth);
        result.put("height", displayHeight);
        result.put("rotation", rotation);
        if (activePackage != null) {
            result.put("package", activePackage);
        }
        result.put("node_count", nodesJson.length());
        if (truncated) {
            result.put("truncated", true);
        }
        result.put("nodes", nodesJson);
        return result.toString();
    }

    private static List<AccessibilityWindowInfo> collectWindows(UiAutomation automation, int targetDisplayId) {
        List<AccessibilityWindowInfo> result = new ArrayList<>();
        if (Build.VERSION.SDK_INT >= AndroidVersions.API_30_ANDROID_11) {
            SparseArray<List<AccessibilityWindowInfo>> all = automation.getWindowsOnAllDisplays();
            if (all != null) {
                List<AccessibilityWindowInfo> displayWindows = all.get(targetDisplayId);
                if (displayWindows != null) {
                    result.addAll(displayWindows);
                    return result;
                }
            }
        }
        List<AccessibilityWindowInfo> windows = automation.getWindows();
        if (windows != null) {
            for (AccessibilityWindowInfo win : windows) {
                if (Build.VERSION.SDK_INT >= AndroidVersions.API_30_ANDROID_11) {
                    if (win.getDisplayId() != targetDisplayId) {
                        continue;
                    }
                }
                result.add(win);
            }
        }
        return result;
    }

    private boolean traverseNode(AccessibilityNodeInfo node, int displayWidth, int displayHeight, String defaultPackage,
            boolean includeNotImportant, List<AccessibilityNodeInfo> outNodes, JSONArray outJson) throws JSONException {
        if (node == null) {
            return false;
        }
        if (outNodes.size() >= MAX_NODES || jsonBytesHolder[0] >= MAX_JSON_BYTES) {
            return true;
        }

        boolean visible = node.isVisibleToUser();
        Rect bounds = new Rect();
        node.getBoundsInScreen(bounds);

        if (displayWidth > 0 && displayHeight > 0) {
            bounds.left = Math.max(0, Math.min(bounds.left, displayWidth));
            bounds.top = Math.max(0, Math.min(bounds.top, displayHeight));
            bounds.right = Math.max(0, Math.min(bounds.right, displayWidth));
            bounds.bottom = Math.max(0, Math.min(bounds.bottom, displayHeight));
        }

        boolean hasArea = bounds.width() > 0 && bounds.height() > 0;
        if (visible && hasArea) {
            String text = truncate(charSeqToString(node.getText()), MAX_TEXT_LEN);
            String desc = truncate(charSeqToString(node.getContentDescription()), MAX_TEXT_LEN);
            String hint = Build.VERSION.SDK_INT >= AndroidVersions.API_26_ANDROID_8_0
                    ? truncate(charSeqToString(node.getHintText()), MAX_TEXT_LEN)
                    : null;
            String resId = simplifyResourceId(node.getViewIdResourceName());
            String cls = simplifyClassName(charSeqToString(node.getClassName()));

            boolean clickable = node.isClickable();
            boolean longClickable = node.isLongClickable();
            boolean editable = node.isEditable();
            boolean scrollable = node.isScrollable();
            boolean checkable = node.isCheckable();
            boolean checked = isNodeChecked(node);
            boolean focused = node.isFocused();
            boolean selected = node.isSelected();
            boolean enabled = node.isEnabled();
            boolean password = node.isPassword();

            boolean hasLabel = isNonEmpty(text) || isNonEmpty(desc) || isNonEmpty(hint);
            boolean interactive = clickable || longClickable || editable || scrollable || checkable || focused;
            boolean leafWithId = node.getChildCount() == 0 && isNonEmpty(resId);

            if (includeNotImportant || hasLabel || interactive || leafWithId) {
                int nodeId = outNodes.size();
                JSONObject obj = new JSONObject();
                obj.put("id", nodeId);
                if (isNonEmpty(cls)) {
                    obj.put("cls", cls);
                }
                if (isNonEmpty(text)) {
                    obj.put("txt", text);
                }
                if (isNonEmpty(desc) && !desc.equals(text)) {
                    obj.put("desc", desc);
                }
                if (isNonEmpty(hint) && !hint.equals(text)) {
                    obj.put("hint", hint);
                }
                if (isNonEmpty(resId)) {
                    obj.put("rid", resId);
                }

                String pkg = charSeqToString(node.getPackageName());
                if (isNonEmpty(pkg) && !pkg.equals(defaultPackage)) {
                    obj.put("pkg", pkg);
                }

                JSONArray bArr = new JSONArray();
                bArr.put(bounds.left);
                bArr.put(bounds.top);
                bArr.put(bounds.right);
                bArr.put(bounds.bottom);
                obj.put("b", bArr);

                JSONArray cArr = new JSONArray();
                cArr.put(bounds.centerX());
                cArr.put(bounds.centerY());
                obj.put("c", cArr);

                if (clickable) {
                    obj.put("click", true);
                }
                if (longClickable) {
                    obj.put("lclick", true);
                }
                if (editable) {
                    obj.put("edit", true);
                }
                if (scrollable) {
                    obj.put("scroll", true);
                }
                if (checkable) {
                    obj.put("check", true);
                    if (checked) {
                        obj.put("checked", true);
                    }
                }
                if (focused) {
                    obj.put("focus", true);
                }
                if (selected) {
                    obj.put("sel", true);
                }
                if (!enabled) {
                    obj.put("en", false);
                }
                if (password) {
                    obj.put("pwd", true);
                }

                int estBytes = obj.toString().getBytes(StandardCharsets.UTF_8).length + 2;
                if (jsonBytesHolder[0] + estBytes > MAX_JSON_BYTES) {
                    return true;
                }
                jsonBytesHolder[0] += estBytes;
                outNodes.add(node);
                outJson.put(obj);
            }
        }

        int childCount = node.getChildCount();
        for (int i = 0; i < childCount; ++i) {
            AccessibilityNodeInfo child = node.getChild(i);
            if (child != null) {
                if (traverseNode(child, displayWidth, displayHeight, defaultPackage, includeNotImportant, outNodes, outJson)) {
                    return true;
                }
            }
        }
        return false;
    }

    public boolean performNodeAction(int nodeId, int action, String text, int currentDisplayId, String[] outDetail) throws Exception {
        switch (action) {
            case NODE_ACTION_GLOBAL_BACK:
                outDetail[0] = "back";
                return Device.pressReleaseKeycode(KeyEvent.KEYCODE_BACK, currentDisplayId, Device.INJECT_MODE_WAIT_FOR_FINISH);
            case NODE_ACTION_GLOBAL_HOME:
                outDetail[0] = "home";
                return Device.pressReleaseKeycode(KeyEvent.KEYCODE_HOME, currentDisplayId, Device.INJECT_MODE_WAIT_FOR_FINISH);
            case NODE_ACTION_GLOBAL_RECENTS:
                outDetail[0] = "recents";
                return Device.pressReleaseKeycode(KeyEvent.KEYCODE_APP_SWITCH, currentDisplayId, Device.INJECT_MODE_WAIT_FOR_FINISH);
            case NODE_ACTION_GLOBAL_NOTIFICATIONS:
                outDetail[0] = "notifications";
                Device.expandNotificationPanel();
                return true;
            case NODE_ACTION_GLOBAL_QUICK_SETTINGS:
                outDetail[0] = "quick_settings";
                Device.expandSettingsPanel();
                return true;
            case NODE_ACTION_GLOBAL_COLLAPSE_PANELS:
                outDetail[0] = "collapse_panels";
                Device.collapsePanels();
                return true;
            default:
                break;
        }

        AccessibilityNodeInfo node;
        int targetDisplayId;
        synchronized (snapshotLock) {
            if (nodeId < 0 || nodeId >= cachedNodes.size()) {
                outDetail[0] = "node_id out of range (call ui_tree first)";
                return false;
            }
            node = cachedNodes.get(nodeId);
            targetDisplayId = cachedDisplayId;
        }
        if (targetDisplayId == Device.DISPLAY_ID_NONE) {
            targetDisplayId = currentDisplayId;
        }

        Rect bounds = new Rect();
        node.getBoundsInScreen(bounds);

        switch (action) {
            case NODE_ACTION_CLICK:
                outDetail[0] = "click";
                if (node.performAction(AccessibilityNodeInfo.ACTION_CLICK)) {
                    return true;
                }
                if (bounds.width() > 0 && bounds.height() > 0) {
                    outDetail[0] = "click_fallback_tap";
                    return performGesture(GESTURE_TAP, bounds.centerX(), bounds.centerY(), bounds.centerX(), bounds.centerY(), 40, targetDisplayId);
                }
                return false;
            case NODE_ACTION_LONG_CLICK:
                outDetail[0] = "long_click";
                if (node.performAction(AccessibilityNodeInfo.ACTION_LONG_CLICK)) {
                    return true;
                }
                if (bounds.width() > 0 && bounds.height() > 0) {
                    outDetail[0] = "long_click_fallback_press";
                    return performGesture(GESTURE_LONG_PRESS, bounds.centerX(), bounds.centerY(), bounds.centerX(), bounds.centerY(), 600,
                            targetDisplayId);
                }
                return false;
            case NODE_ACTION_FOCUS:
                outDetail[0] = "focus";
                return node.performAction(AccessibilityNodeInfo.ACTION_FOCUS);
            case NODE_ACTION_SET_TEXT:
                outDetail[0] = "set_text";
                return performSetText(node, bounds, text, targetDisplayId, outDetail);
            case NODE_ACTION_SCROLL_FORWARD:
                outDetail[0] = "scroll_forward";
                return node.performAction(AccessibilityNodeInfo.ACTION_SCROLL_FORWARD);
            case NODE_ACTION_SCROLL_BACKWARD:
                outDetail[0] = "scroll_backward";
                return node.performAction(AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD);
            case NODE_ACTION_CLEAR_FOCUS:
                outDetail[0] = "clear_focus";
                return node.performAction(AccessibilityNodeInfo.ACTION_CLEAR_FOCUS);
            case NODE_ACTION_COLLAPSE:
                outDetail[0] = "collapse";
                return node.performAction(AccessibilityNodeInfo.ACTION_COLLAPSE);
            case NODE_ACTION_EXPAND:
                outDetail[0] = "expand";
                return node.performAction(AccessibilityNodeInfo.ACTION_EXPAND);
            default:
                outDetail[0] = "unsupported node action: " + action;
                return false;
        }
    }

    public boolean performGesture(int kind, int x1, int y1, int x2, int y2, int durationMs, int targetDisplayId) {
        if (targetDisplayId == Device.DISPLAY_ID_NONE) {
            return false;
        }

        Point p1 = new Point(x1, y1);
        Point p2 = new Point(x2, y2);
        long downTime = SystemClock.uptimeMillis();

        if (!injectTouch(downTime, downTime, MotionEvent.ACTION_DOWN, p1.getX(), p1.getY(), 1.0f, targetDisplayId)) {
            return false;
        }

        if (kind == GESTURE_TAP) {
            int hold = durationMs > 0 ? Math.min(durationMs, 500) : 35;
            SystemClock.sleep(hold);
            long upTime = SystemClock.uptimeMillis();
            return injectTouch(downTime, upTime, MotionEvent.ACTION_UP, p1.getX(), p1.getY(), 0.0f, targetDisplayId);
        }

        if (kind == GESTURE_LONG_PRESS) {
            int hold = durationMs >= 400 ? durationMs : 600;
            SystemClock.sleep(hold);
            long upTime = SystemClock.uptimeMillis();
            return injectTouch(downTime, upTime, MotionEvent.ACTION_UP, p1.getX(), p1.getY(), 0.0f, targetDisplayId);
        }

        int totalMs = durationMs > 0 ? durationMs : 300;
        int steps = Math.max(2, Math.min(120, totalMs / 10));
        long stepDelay = Math.max(1L, totalMs / steps);

        for (int i = 1; i <= steps; ++i) {
            SystemClock.sleep(stepDelay);
            float t = (float) i / steps;
            float cx = p1.getX() + (p2.getX() - p1.getX()) * t;
            float cy = p1.getY() + (p2.getY() - p1.getY()) * t;
            long eventTime = SystemClock.uptimeMillis();
            if (!injectTouch(downTime, eventTime, MotionEvent.ACTION_MOVE, cx, cy, 1.0f, targetDisplayId)) {
                return false;
            }
        }

        long upTime = SystemClock.uptimeMillis();
        return injectTouch(downTime, upTime, MotionEvent.ACTION_UP, p2.getX(), p2.getY(), 0.0f, targetDisplayId);
    }

    public boolean inputTextViaPaste(String text, int targetDisplayId) {
        if (targetDisplayId == Device.DISPLAY_ID_NONE) {
            return false;
        }
        String value = text != null ? text : "";
        boolean changed = Device.setClipboardText(value);
        if (!changed) {
            String current = Device.getClipboardText();
            if (current == null || !current.equals(value)) {
                return false;
            }
        }
        SystemClock.sleep(20);
        boolean ok = Device.pressReleaseKeycode(KeyEvent.KEYCODE_PASTE, targetDisplayId, Device.INJECT_MODE_WAIT_FOR_FINISH);
        SystemClock.sleep(40);
        return ok;
    }

    private boolean injectTouch(long downTime, long eventTime, int action, float x, float y, float pressure, int targetDisplayId) {
        pointerCoords[0].x = x;
        pointerCoords[0].y = y;
        pointerCoords[0].pressure = pressure;
        MotionEvent event = MotionEvent.obtain(downTime, eventTime, action, 1, pointerProps, pointerCoords, 0, 0, 1.0f, 1.0f, 0, 0,
                InputDevice.SOURCE_TOUCHSCREEN, 0);
        try {
            if (Device.injectEvent(event, targetDisplayId, Device.INJECT_MODE_WAIT_FOR_FINISH)) {
                return true;
            }
            if (targetDisplayId == 0 && uiAutomation != null) {
                return uiAutomation.injectInputEvent(event, true);
            }
            return false;
        } finally {
            event.recycle();
        }
    }

    private boolean performSetText(AccessibilityNodeInfo node, Rect bounds, String text, int targetDisplayId, String[] outDetail) {
        String value = text != null ? text : "";
        Bundle args = new Bundle();
        args.putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, value);
        if (node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)) {
            return true;
        }
        if (bounds.width() > 0 && bounds.height() > 0) {
            outDetail[0] = "set_text_fallback_paste";
            if (!performGesture(GESTURE_TAP, bounds.centerX(), bounds.centerY(), bounds.centerX(), bounds.centerY(), 40, targetDisplayId)) {
                return false;
            }
            SystemClock.sleep(80);
            return inputTextViaPaste(value, targetDisplayId);
        }
        return false;
    }

    @SuppressWarnings("deprecation")
    private static boolean isNodeChecked(AccessibilityNodeInfo node) {
        if (Build.VERSION.SDK_INT >= 36) {
            return node.getChecked() == AccessibilityNodeInfo.CHECKED_STATE_TRUE;
        }
        return node.isChecked();
    }

    private static String charSeqToString(CharSequence cs) {
        return cs != null ? cs.toString() : null;
    }

    private static boolean isNonEmpty(String s) {
        return s != null && !s.isEmpty();
    }

    private static String truncate(String s, int maxLen) {
        if (s == null || s.length() <= maxLen) {
            return s;
        }
        return s.substring(0, maxLen) + "...";
    }

    private static String simplifyClassName(String cls) {
        if (cls == null) {
            return null;
        }
        int idx = cls.lastIndexOf('.');
        return idx >= 0 && idx + 1 < cls.length() ? cls.substring(idx + 1) : cls;
    }

    private static String simplifyResourceId(String rid) {
        if (rid == null) {
            return null;
        }
        int idx = rid.indexOf(":id/");
        if (idx >= 0) {
            return rid.substring(idx + 4);
        }
        return rid;
    }
}
