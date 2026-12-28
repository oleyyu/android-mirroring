// Modified for Android Mirroring, see NOTICE.md
package com.genymobile.scrcpy.video;

import com.genymobile.scrcpy.AndroidVersions;
import com.genymobile.scrcpy.Options;
import com.genymobile.scrcpy.control.PositionMapper;
import com.genymobile.scrcpy.device.Device;
import com.genymobile.scrcpy.display.DisplayInfo;
import com.genymobile.scrcpy.display.DisplayMonitor;
import com.genymobile.scrcpy.display.DisplayProperties;
import com.genymobile.scrcpy.model.ConfigurationException;
import com.genymobile.scrcpy.model.Orientation;
import com.genymobile.scrcpy.model.Size;
import com.genymobile.scrcpy.opengl.AffineOpenGLFilter;
import com.genymobile.scrcpy.opengl.OpenGLFilter;
import com.genymobile.scrcpy.opengl.OpenGLRunner;
import com.genymobile.scrcpy.util.AffineMatrix;
import com.genymobile.scrcpy.util.Ln;
import com.genymobile.scrcpy.util.LogUtils;
import com.genymobile.scrcpy.wrappers.DisplayControl;
import com.genymobile.scrcpy.wrappers.ServiceManager;
import com.genymobile.scrcpy.wrappers.SurfaceControl;

import android.graphics.Rect;
import android.hardware.display.VirtualDisplay;
import android.os.Build;
import android.os.IBinder;
import android.view.Surface;

import java.io.IOException;
import java.util.Locale;

public class ScreenCapture extends SurfaceCapture {

    private final VirtualDisplayListener vdListener;
    private final int displayId;
    private final Rect crop;
    private Orientation.Lock captureOrientationLock;
    private Orientation captureOrientation;
    private final float angle;
    private final String vdName;

    private VideoConstraints videoConstraints;

    private DisplayInfo displayInfo;
    private Size videoSize;

    private final DisplayMonitor displayMonitor = new DisplayMonitor();

    private IBinder display;
    private VirtualDisplay virtualDisplay;

    private AffineMatrix transform;
    private OpenGLRunner glRunner;

    public ScreenCapture(VirtualDisplayListener vdListener, Options options) {
        this.vdListener = vdListener;
        this.displayId = options.getDisplayId();
        assert displayId != Device.DISPLAY_ID_NONE;
        this.crop = options.getCrop();
        this.captureOrientationLock = options.getCaptureOrientationLock();
        this.captureOrientation = options.getCaptureOrientation();
        assert captureOrientationLock != null;
        assert captureOrientation != null;
        this.angle = options.getAngle();
        this.vdName = options.getVDName();
    }

    @Override
    public void init(VideoConstraints videoConstraints) {
        this.videoConstraints = videoConstraints;
        displayMonitor.start(displayId, (props) -> getCaptureControl().reset(CaptureControl.RESET_REASON_DISPLAY_PROPERTIES_CHANGED));
    }

    @Override
    public void prepare() throws ConfigurationException {
        displayInfo = ServiceManager.getDisplayManager().getDisplayInfo(displayId);
        if (displayInfo == null) {
            Ln.e("Display " + displayId + " not found\n" + LogUtils.buildDisplayListMessage());
            throw new ConfigurationException("Unknown display id: " + displayId);
        }

        if ((displayInfo.getFlags() & DisplayInfo.FLAG_SUPPORTS_PROTECTED_BUFFERS) == 0) {
            Ln.w("Display doesn't have FLAG_SUPPORTS_PROTECTED_BUFFERS flag, mirroring can be restricted");
        }

        Size displaySize = displayInfo.getSize();
        int displayRotation = displayInfo.getRotation();
        displayMonitor.setSessionDisplayProperties(new DisplayProperties(displaySize, displayRotation));

        if (captureOrientationLock == Orientation.Lock.LockedInitial) {
            // The user requested to lock the video orientation to the current orientation
            captureOrientationLock = Orientation.Lock.LockedValue;
            captureOrientation = Orientation.fromRotation(displayRotation);
        }

        VideoFilter filter = new VideoFilter(displaySize);

        if (crop != null) {
            boolean transposed = (displayRotation % 2) != 0;
            filter.addCrop(crop, transposed);
        }

        boolean locked = captureOrientationLock != Orientation.Lock.Unlocked;
        filter.addOrientation(displayRotation, locked, captureOrientation);
        filter.addAngle(angle);

        transform = filter.getInverseTransform();
        videoSize = filter.getOutputSize().constrain(videoConstraints);
    }

    @Override
    public void start(Surface surface) throws IOException {
        if (display != null) {
            destroyDisplay(display);
            display = null;
        }
        if (virtualDisplay != null) {
            virtualDisplay.release();
            virtualDisplay = null;
        }

        Size inputSize;
        if (transform != null) {
            // If there is a filter, it must receive the full display content
            inputSize = displayInfo.getSize();
            assert glRunner == null;
            OpenGLFilter glFilter = new AffineOpenGLFilter(transform);
            glRunner = new OpenGLRunner(glFilter);
            surface = glRunner.start(inputSize, videoSize, surface);
        } else {
            // If there is no filter, the display must be rendered at target video size directly
            inputSize = videoSize;
        }

        boolean secureDisplay = false;
        if (secureRequested) {
            // Started as root (see prepareSecureDisplay()): a secure virtual display mirroring the device also
            // captures the secure windows (e.g. the lock screen password), which are black otherwise
            try {
                // Root again, only on this thread (the uids are per thread on Linux), only to create the display
                android.system.Os.seteuid(0);
                int flags = 1 /* PUBLIC */ | 4 /* SECURE */ | 16 /* AUTO_MIRROR */;
                virtualDisplay = ServiceManager.getDisplayManager()
                        .createNewVirtualDisplay(vdName != null ? vdName : "scrcpy", inputSize.getWidth(), inputSize.getHeight(),
                                displayInfo.getDpi(), surface, flags);
                Ln.i("Display: secure virtual display (root)");
                secureDisplay = true;
            } catch (Exception e) {
                Ln.w("Could not create a secure display, the secure windows will be black", e);
            } finally {
                try {
                    android.system.Os.seteuid(2000);
                } catch (Exception e) {
                    Ln.e("Could not drop the root privileges", e);
                }
            }
        }

        if (!secureDisplay) {
            try {
                virtualDisplay = ServiceManager.getDisplayManager()
                        .createVirtualDisplay(vdName, inputSize.getWidth(), inputSize.getHeight(), displayId, surface);
                Ln.d("Display: using DisplayManager API");
            } catch (Exception displayManagerException) {
                // Search for "quest " (with a space) to match "quest 2" and "quest 3", but not "quest"
                if (Build.BRAND.equalsIgnoreCase("oculus") && Build.MODEL.toLowerCase(Locale.ROOT).startsWith("quest ")) {
                    // Workaround for buggy createVirtualDisplay on Quest
                    try {
                        virtualDisplay = (VirtualDisplay) VirtualDisplay.class.getDeclaredConstructors()[0].newInstance(null, null, null, surface);
                    } catch (ReflectiveOperationException e) {
                        Ln.e("Could not create VirtualDisplay", e);
                    }
                } else {
                    try {
                        display = createDisplay(false);

                        Size deviceSize = displayInfo.getSize();
                        int layerStack = displayInfo.getLayerStack();
                        setDisplaySurface(display, surface, deviceSize.toRect(), inputSize.toRect(), layerStack);
                        Ln.d("Display: using SurfaceControl API");
                    } catch (Exception surfaceControlException) {
                        Ln.e("Could not create display using DisplayManager", displayManagerException);
                        Ln.e("Could not create display using SurfaceControl", surfaceControlException);
                        throw new AssertionError("Could not create display");
                    }
                }
            }
        }

        if (vdListener != null) {
            int virtualDisplayId;
            PositionMapper positionMapper;
            if (virtualDisplay == null || displayId == 0) {
                // Surface control or main display: send all events to the original display, relative to the device size
                Size deviceSize = displayInfo.getSize();
                positionMapper = PositionMapper.create(videoSize, transform, deviceSize);
                virtualDisplayId = displayId;
            } else {
                // The positions are relative to the virtual display, not the original display (so use inputSize, not deviceSize!)
                positionMapper = PositionMapper.create(videoSize, transform, inputSize);
                virtualDisplayId = virtualDisplay.getDisplay().getDisplayId();
            }
            vdListener.onNewVirtualDisplay(virtualDisplayId, positionMapper);
        }
    }

    @Override
    public void stop() {
        if (glRunner != null) {
            glRunner.stopAndRelease();
            glRunner = null;
        }
    }

    @Override
    public void release() {
        displayMonitor.stopAndRelease();

        if (display != null) {
            destroyDisplay(display);
            display = null;
        }
        if (virtualDisplay != null) {
            virtualDisplay.release();
            virtualDisplay = null;
        }
    }

    @Override
    public Size getSize() {
        return videoSize;
    }

    @Override
    protected boolean applyNewVideoConstraints(VideoConstraints videoConstraints) {
        this.videoConstraints = videoConstraints;
        return true;
    }


    // Started as root on purpose (see Server)
    private static boolean secureRequested;

    public static void prepareSecureDisplay() {
        secureRequested = true;
    }

    private static IBinder createDisplay(boolean forceSecure) throws Exception {
        // Since Android 12 (preview), secure displays could not be created with shell permissions anymore.
        // On Android 12 preview, SDK_INT is still R (not S), but CODENAME is "S".
        boolean secure = forceSecure || Build.VERSION.SDK_INT < AndroidVersions.API_30_ANDROID_11
                || (Build.VERSION.SDK_INT == AndroidVersions.API_30_ANDROID_11 && !"S".equals(Build.VERSION.CODENAME));
        try {
            return SurfaceControl.createDisplay("scrcpy", secure);
        } catch (Exception e) {
            if (Build.VERSION.SDK_INT < AndroidVersions.API_34_ANDROID_14) {
                throw e;
            }
            // Moved to DisplayControl since Android 14
            return DisplayControl.createDisplay("scrcpy", secure);
        }
    }

    private static void destroyDisplay(IBinder display) {
        try {
            SurfaceControl.destroyDisplay(display);
        } catch (AssertionError e) {
            try {
                DisplayControl.destroyDisplay(display);
            } catch (ReflectiveOperationException e2) {
                Ln.w("Could not destroy the display", e2);
            }
        }
    }

    private static void setDisplaySurface(IBinder display, Surface surface, Rect deviceRect, Rect displayRect, int layerStack) {
        if (Build.VERSION.SDK_INT >= AndroidVersions.API_29_ANDROID_10) {
            // The static methods have been removed (Android 17): use a Transaction object when possible
            try {
                setDisplaySurfaceWithTransaction(display, surface, deviceRect, displayRect, layerStack);
                return;
            } catch (AssertionError e) {
                Ln.d("Could not use a Transaction object, use the static methods");
            }
        }
        SurfaceControl.openTransaction();
        try {
            SurfaceControl.setDisplaySurface(display, surface);
            SurfaceControl.setDisplayProjection(display, 0, deviceRect, displayRect);
            SurfaceControl.setDisplayLayerStack(display, layerStack);
        } finally {
            SurfaceControl.closeTransaction();
        }
    }

    private static void setDisplaySurfaceWithTransaction(IBinder display, Surface surface, Rect deviceRect, Rect displayRect, int layerStack) {
        try {
            Class<?> cls = Class.forName("android.view.SurfaceControl$Transaction");
            Object t = cls.getConstructor().newInstance();
            cls.getMethod("setDisplaySurface", IBinder.class, Surface.class).invoke(t, display, surface);
            cls.getMethod("setDisplayProjection", IBinder.class, int.class, Rect.class, Rect.class).invoke(t, display, 0, deviceRect, displayRect);
            cls.getMethod("setDisplayLayerStack", IBinder.class, int.class).invoke(t, display, layerStack);
            try {
                // Without a size, the display created by DisplayControl is not composed
                cls.getMethod("setDisplaySize", IBinder.class, int.class, int.class).invoke(t, display, displayRect.width(), displayRect.height());
            } catch (NoSuchMethodException e) {
                // ignore
            }
            cls.getMethod("apply").invoke(t);
        } catch (ReflectiveOperationException e) {
            throw new AssertionError(e);
        }
    }
}
