#include "mirror_ui.h"
#include "mirror_settings.h"

#import <Cocoa/Cocoa.h>
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>
#import <LocalAuthentication/LocalAuthentication.h>
#import <QuartzCore/QuartzCore.h>
#import <Security/Security.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <inttypes.h>
#include <math.h>
#include <stdlib.h>
#include <SDL3/SDL.h>

#include "adb/adb.h"
#include "awdl.h"
#include "android/input.h"
#include "android/keycodes.h"
#include "controller.h"
#include "events.h"
#include "hid/hid_keyboard.h"
#include "options.h"
#include "screen.h"
#include "sdl_hints.h"
#include "util/log.h"
#include "util/tick.h"
#include "wireless.h"

// Corner radius, relative to the smallest dimension of the window
// Small enough not to cut the status bar (Android draws it up to the corners)
#define CORNER_RATIO 0.07

#define DEFAULT_ASPECT (9 / 19.5)
#define DEFAULT_HEIGHT 720.0
#define MIN_HEIGHT 360.0
#define SCREEN_MARGIN 24.0

#define TOOLBAR_HEIGHT 44.0
// Light frame around the device screen, with a title bar (like iPhone
// Mirroring)
#define FRAME_SIDE 8.0
#define FRAME_TOP 37.0
#define FRAME_TOP_RADIUS 20.0
#define FRAME_TOOL_SPACING 46.0
#define TOOL_ICON_SIZE 11.5
#define TOOLBAR_GAP 8.0
// Height of the area which reveals the toolbar, at the top of the window
#define TOOLBAR_REVEAL_HEIGHT 26.0
#define TOOLBAR_HIDE_DELAY 0.45

// Automatic bit rate: with H.264, enough for a sharp text while scrolling
#define BITS_PER_PIXEL 0.07
#define DEFAULT_BIT_RATE 8000000

// The background of the status screen is generated from a tiny grid of colors.
// It is so small that nothing displayed on the device can be recognized, so it
// can be stored.
#define GRID_W 8
#define GRID_H 16
#define GRID_SIZE (GRID_W * GRID_H * 3)

static NSString *
tr(NSString *en, NSString *zh) {
    static BOOL chinese;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        chinese = [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"];
    });
    return chinese ? zh : en;
}

static NSUserDefaults *
prefs(void) {
    // Not the bundle identifier, so that the application and the command line
    // share the same state ("scrcpy.mirror")
    return sc_settings_prefs();
}

static BOOL
reduce_motion(void) {
    return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
}

static CGFloat
corner_radius(NSSize size) {
    return round(MIN(size.width, size.height) * CORNER_RATIO);
}

// Run the event loop for a short time, to let an animation complete
static void
run_for(NSTimeInterval duration) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:duration];
    while (end.timeIntervalSinceNow > 0) {
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:end];
    }
}

/* ---- Geometry ---- */

// Fit in the given area, keeping the aspect ratio
static NSSize
fit_size(CGFloat aspect, CGFloat length, NSRect area) {
    // "length" is the longest dimension of the window, so that the scale is
    // preserved on device rotation
    CGFloat h = aspect <= 1 ? length : length / aspect;
    CGFloat max_h = area.size.height - 2 * SCREEN_MARGIN - FRAME_TOP;
    CGFloat max_w = area.size.width - 2 * SCREEN_MARGIN - 2 * FRAME_SIDE;
    h = MIN(h, MIN(max_h, max_w / aspect));
    return NSMakeSize(round(h * aspect), round(h));
}

static CGFloat
saved_aspect(void) {
    CGFloat aspect = [prefs() doubleForKey:@"aspect"];
    return aspect > 0.2 && aspect < 5 ? aspect : DEFAULT_ASPECT;
}

static CGFloat
preferred_length(void) {
    CGFloat length = [prefs() doubleForKey:@"length"];
    return length >= MIN_HEIGHT ? length : DEFAULT_HEIGHT;
}

// Where the window was the last time
static NSScreen *
preferred_screen(NSPoint *center) {
    NSString *center_string = [prefs() stringForKey:@"center"];
    if (center_string) {
        *center = NSPointFromString(center_string);
        for (NSScreen *screen in NSScreen.screens) {
            if (NSPointInRect(*center, screen.visibleFrame)) {
                return screen;
            }
        }
    }
    NSRect area = NSScreen.mainScreen.visibleFrame;
    *center = NSMakePoint(NSMidX(area), NSMidY(area));
    return NSScreen.mainScreen;
}

/* ---- Automatic parameters of the video ---- */

static uint16_t auto_max_size; // last requested value, 0 if not automatic
static bool auto_bit_rate;
static uint32_t fixed_bit_rate;

// The longest side of the phone screen, in pixels of the Mac
static uint16_t
visible_max_size(NSSize size, CGFloat aspect, CGFloat scale) {
    // In fullscreen, there are black bars
    CGFloat h = MIN(size.height, size.width / aspect);
    CGFloat longest = MAX(h, h * aspect) * scale;
    // Even: the encoder may not support odd sizes
    return (uint16_t) MAX(640, MIN(4096, round(longest / 2) * 2));
}

static uint16_t
saved_max_size(void) {
    NSPoint center;
    NSScreen *screen = preferred_screen(&center);
    CGFloat aspect = saved_aspect();
    NSSize size = fit_size(aspect, preferred_length(), screen.visibleFrame);
    return visible_max_size(size, aspect, screen.backingScaleFactor);
}

static NSInteger
refresh_rate(void) {
    NSPoint center;
    NSInteger rate = preferred_screen(&center).maximumFramesPerSecond;
    return rate > 0 ? rate : 60;
}

static uint32_t
bit_rate_for(uint16_t max_size, CGFloat aspect) {
    CGFloat shortest = max_size * MIN(aspect, 1 / aspect);
    CGFloat rate = max_size * shortest * refresh_rate() * BITS_PER_PIXEL;
    return (uint32_t) MAX(4e6, MIN(16e6, rate));
}

/* ---- Background ---- */

// Soft folds, used until the colors of the device are known
static CGImageRef
create_default_pattern(void) CF_RETURNS_RETAINED {
    enum { W = 90, H = 196 };
    static const float palette[][3] = {
        {0.13f, 0.17f, 0.26f}, {0.27f, 0.33f, 0.44f}, {0.60f, 0.61f, 0.66f},
        {0.88f, 0.85f, 0.80f}, {0.80f, 0.66f, 0.48f}, {0.47f, 0.36f, 0.30f},
        {0.83f, 0.79f, 0.74f},
    };
    const int count = sizeof(palette) / sizeof(palette[0]);

    uint8_t *data = malloc(W * H * 4);
    if (!data) {
        return NULL;
    }
    for (int j = 0; j < H; ++j) {
        for (int i = 0; i < W; ++i) {
            float x = (float) i / W;
            float y = 1 - (float) j / H;
            // Bend the bands to get folds
            float t = y * 0.95f + 0.16f * sinf(3.1f * x + 4.2f * y)
                    + 0.09f * sinf(7.0f * y - 2.6f * x + 1.3f);
            t = MIN(MAX(t, 0), 0.999f) * (count - 1);
            int k = (int) t;
            float f = t - k;
            f = f * f * (3 - 2 * f);
            uint8_t *p = &data[(j * W + i) * 4];
            for (int c = 0; c < 3; ++c) {
                p[c] = 255 * (palette[k][c] * (1 - f) + palette[k + 1][c] * f);
            }
            p[3] = 255;
        }
    }

    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx =
        CGBitmapContextCreate(data, W, H, 8, W * 4, cs,
                              (CGBitmapInfo) kCGImageAlphaNoneSkipLast);
    CGImageRef image = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
    free(data);
    return image;
}

static CGImageRef
create_grid_pattern(NSData *grid) CF_RETURNS_RETAINED {
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGDataProviderRef provider =
        CGDataProviderCreateWithCFData((__bridge CFDataRef) grid);
    CGImageRef image =
        CGImageCreate(GRID_W, GRID_H, 8, 24, GRID_W * 3, cs,
                      (CGBitmapInfo) kCGImageAlphaNone, provider, NULL, true,
                      kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(cs);
    return image;
}

static CGImageRef
create_background(NSData *grid) CF_RETURNS_RETAINED {
    CGImageRef pattern = grid ? create_grid_pattern(grid)
                              : create_default_pattern();
    if (!pattern) {
        return NULL;
    }

    const size_t w = 200;
    const size_t h = 434;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx =
        CGBitmapContextCreate(NULL, w, h, 8, 0, cs,
                              (CGBitmapInfo) kCGImageAlphaNoneSkipLast);
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), pattern);
    CGImageRef scaled = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
    CGImageRelease(pattern);

    CIImage *input = [CIImage imageWithCGImage:scaled];
    CIImage *output =
        [[input imageByClampingToExtent]
            imageByApplyingGaussianBlurWithSigma:grid ? 13 : 5];
    CGImageRef result = [[CIContext context] createCGImage:output
                                                  fromRect:input.extent];
    CGImageRelease(scaled);
    return result;
}

// Perceived brightness (0 to 1) of the area where the text is displayed
static CGFloat
center_brightness(CGImageRef image) {
    uint8_t px[4] = {0};
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx =
        CGBitmapContextCreate(px, 1, 1, 8, 4, cs,
                              (CGBitmapInfo) kCGImageAlphaNoneSkipLast);
    size_t w = CGImageGetWidth(image);
    size_t h = CGImageGetHeight(image);
    CGImageRef center =
        CGImageCreateWithImageInRect(image, CGRectMake(w * 0.1, h * 0.42,
                                                       w * 0.8, h * 0.2));
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, 1, 1), center);
    CGImageRelease(center);
    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
    return (0.299 * px[0] + 0.587 * px[1] + 0.114 * px[2]) / 255;
}

static uint8_t
clamp_u8(float v) {
    return v < 0 ? 0 : v > 255 ? 255 : (uint8_t) (v + 0.5f);
}

// Reduce a frame to a tiny grid of average colors
static NSData *
grid_from_frame(const AVFrame *frame) {
    if (!frame || frame->width < GRID_W * 2 || frame->height < GRID_H * 2) {
        return nil;
    }

    const uint8_t *planes[3];
    size_t strides[3];
    size_t uv_step;
    BOOL full_range = frame->color_range == AVCOL_RANGE_JPEG;
    CVPixelBufferRef locked = NULL;

    if (frame->format == AV_PIX_FMT_VIDEOTOOLBOX) {
        CVPixelBufferRef buffer = (CVPixelBufferRef) frame->data[3];
        OSType type = CVPixelBufferGetPixelFormatType(buffer);
        if (type == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
            full_range = YES;
        } else if (type != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
            return nil;
        }
        if (CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly)) {
            return nil;
        }
        locked = buffer;
        planes[0] = CVPixelBufferGetBaseAddressOfPlane(buffer, 0);
        planes[1] = CVPixelBufferGetBaseAddressOfPlane(buffer, 1);
        planes[2] = planes[1] + 1;
        strides[0] = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0);
        strides[1] = strides[2] = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1);
        uv_step = 2;
    } else if (frame->format == AV_PIX_FMT_YUV420P) {
        for (int i = 0; i < 3; ++i) {
            planes[i] = frame->data[i];
            strides[i] = frame->linesize[i];
        }
        uv_step = 1;
    } else {
        return nil;
    }

    NSMutableData *grid = [NSMutableData dataWithLength:GRID_SIZE];
    uint8_t *out = grid.mutableBytes;
    // chroma dimensions
    size_t cw = frame->width / 2;
    size_t ch = frame->height / 2;
    for (size_t j = 0; j < GRID_H; ++j) {
        for (size_t i = 0; i < GRID_W; ++i) {
            uint64_t y = 0, u = 0, v = 0, n = 0;
            for (size_t cy = j * ch / GRID_H; cy < (j + 1) * ch / GRID_H;
                    cy += 2) {
                for (size_t cx = i * cw / GRID_W; cx < (i + 1) * cw / GRID_W;
                        cx += 2) {
                    y += planes[0][cy * 2 * strides[0] + cx * 2];
                    u += planes[1][cy * strides[1] + cx * uv_step];
                    v += planes[2][cy * strides[2] + cx * uv_step];
                    ++n;
                }
            }
            if (!n) {
                continue;
            }
            float fy = (float) y / n;
            float fu = (float) u / n - 128;
            float fv = (float) v / n - 128;
            if (!full_range) {
                fy = (fy - 16) * 255 / 219;
                fu = fu * 255 / 224;
                fv = fv * 255 / 224;
            }
            // BT.709
            uint8_t *px = &out[(j * GRID_W + i) * 3];
            px[0] = clamp_u8(fy + 1.5748f * fv);
            px[1] = clamp_u8(fy - 0.1873f * fu - 0.4681f * fv);
            px[2] = clamp_u8(fy + 1.8556f * fu);
        }
    }

    if (locked) {
        CVPixelBufferUnlockBaseAddress(locked, kCVPixelBufferLock_ReadOnly);
    }
    return grid;
}

// A white settings page or a black screen makes a dull background: do not
// replace the stored colors by them
static BOOL
is_colorful(NSData *grid) {
    const uint8_t *px = grid.bytes;
    unsigned sum = 0;
    for (int i = 0; i < GRID_W * GRID_H; ++i, px += 3) {
        int hi = MAX(px[0], MAX(px[1], px[2]));
        int lo = MIN(px[0], MIN(px[1], px[2]));
        sum += hi - lo;
    }
    return sum / (GRID_W * GRID_H) >= 20;
}

/* ---- Views ---- */

typedef NS_ENUM(NSInteger, SCStatus) {
    SCStatusReady, // the application has just been opened
    SCStatusConnecting,
    SCStatusLost,
    SCStatusFailed,
    SCStatusPaused, // see pauseMirroring:
};

// Capsule button of the status screen
@interface SCPillButton : NSButton
@property(nonatomic) BOOL onDark;
@property(nonatomic) BOOL secondary; // translucent
@end

@implementation SCPillButton {
    BOOL _hovered;
}

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    self.bordered = NO;
    self.font = [NSFont systemFontOfSize:14 weight:NSFontWeightSemibold];
    self.wantsLayer = YES;
    self.focusRingType = NSFocusRingTypeExterior;
    [self addTrackingArea:[[NSTrackingArea alloc]
        initWithRect:NSZeroRect
             options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways
                     | NSTrackingInVisibleRect
               owner:self
            userInfo:nil]];
    return self;
}

- (NSSize)intrinsicContentSize {
    CGFloat w = [self.title sizeWithAttributes:@{NSFontAttributeName: self.font}]
                    .width;
    return NSMakeSize(ceil(w) + 40, 36);
}

- (void)mouseEntered:(NSEvent *)event {
    (void) event;
    _hovered = YES;
    self.needsDisplay = YES;
}

- (void)mouseExited:(NSEvent *)event {
    (void) event;
    _hovered = NO;
    self.needsDisplay = YES;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void) event;
    return YES;
}

- (void)drawFocusRingMask {
    CGFloat r = self.bounds.size.height / 2;
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds
                                     xRadius:r
                                     yRadius:r] fill];
}

- (void)drawRect:(NSRect)rect {
    (void) rect;
    CGFloat alpha = self.highlighted ? 0.7 : _hovered ? 1 : 0.9;
    NSColor *fill = [NSColor colorWithWhite:self.onDark ? 1 : 0.08
                                      alpha:alpha];
    NSColor *text = [NSColor colorWithWhite:self.onDark ? 0.08 : 1 alpha:1];
    if (self.secondary) {
        text = [NSColor colorWithWhite:self.onDark ? 1 : 0.08 alpha:1];
        fill = [text colorWithAlphaComponent:self.highlighted ? 0.26
                                             : _hovered ? 0.2 : 0.13];
    }
    [fill set];
    CGFloat r = self.bounds.size.height / 2;
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds
                                     xRadius:r
                                     yRadius:r] fill];
    NSDictionary *attrs = @{
        NSFontAttributeName: self.font,
        NSForegroundColorAttributeName: text,
    };
    NSSize size = [self.title sizeWithAttributes:attrs];
    [self.title drawAtPoint:NSMakePoint((self.bounds.size.width - size.width) / 2,
                                        (self.bounds.size.height - size.height) / 2)
             withAttributes:attrs];
}

@end

static NSTextField *
make_label(NSFontWeight weight) {
    NSTextField *label = [NSTextField labelWithString:@""];
    label.font = [NSFont systemFontOfSize:15 weight:weight];
    label.alignment = NSTextAlignmentCenter;
    label.wantsLayer = YES;
    return label;
}

static NSString *
failure_hint(enum sc_wireless_problem problem) {
    switch (problem) {
        case SC_WIRELESS_PROBLEM_UNAUTHORIZED:
            return tr(@"Unlock your phone, and allow debugging from this Mac.",
                      @"请解锁手机，并在弹窗中允许这台 Mac 调试。");
        case SC_WIRELESS_PROBLEM_SEVERAL_DEVICES:
            return tr(@"Several devices are connected. Choose one in Settings › "
                       "Devices.",
                      @"连接了多台设备，请在「设置 › 设备」里选择一台。");
        case SC_WIRELESS_PROBLEM_NO_DEVICE:
            return tr(@"Plug in your phone with USB debugging enabled, or pair "
                       "it in Settings › Devices.",
                      @"请打开手机的 USB 调试并插上数据线，或在「设置 › 设备」里配对。");
        case SC_WIRELESS_PROBLEM_OFFLINE:
            return tr(@"This Mac is not connected to any network. Join the same "
                       "Wi-Fi as your phone, or its hotspot.",
                      @"这台 Mac 没有联网。请连接手机所在的 Wi-Fi，或手机的热点。");
        case SC_WIRELESS_PROBLEM_NOT_PAIRED:
            return tr(@"Your phone no longer recognizes this Mac. Pair it again "
                       "in Settings › Devices.",
                      @"手机不认识这台 Mac 了，请在「设置 › 设备」里重新配对。");
        case SC_WIRELESS_PROBLEM_DEBUGGING_DISABLED:
            return tr(@"Your phone is on the network, but wireless debugging "
                       "looks off. Turn it on in Developer options, and tick "
                       "“Always allow on this network”.",
                      @"手机在线，但无线调试似乎没有打开。请在开发者选项里打开"
                       "「无线调试」，并勾选「始终允许使用此网络」。");
        case SC_WIRELESS_PROBLEM_PHONE_UNREACHABLE:
            return tr(@"Your phone was not found. Wake it up, and check that it "
                       "is on the same Wi-Fi as this Mac.",
                      @"没有找到手机。请点亮手机，并确认它和这台 Mac 在同一个 Wi-Fi。");
        case SC_WIRELESS_PROBLEM_UNKNOWN:
            break;
    }
    return nil;
}

// Without root, the companion app needs a permission to enable wireless
// debugging, which only adb can grant. Nothing to do since Android 17 (API 37):
// this permission is not sufficient anymore, and the system does it itself.
#define COMPANION_NAME "local.scrcpy.companion"
#define SETUP_COMPANION_COMMAND \
    @"[ $(getprop ro.build.version.sdk) -lt 37 ] " \
     "&& pm path " COMPANION_NAME " >/dev/null " \
     "&& ! dumpsys package " COMPANION_NAME \
     " | grep -q 'WRITE_SECURE_SETTINGS: granted=true' " \
     "&& pm grant " COMPANION_NAME " android.permission.WRITE_SECURE_SETTINGS " \
     "&& cmd deviceidle whitelist +" COMPANION_NAME " >/dev/null " \
     "&& echo done"

static NSString *
run_adb(NSString *adb, NSArray<NSString *> *args);

static void
setup_companion(NSString *serial) {
    NSString *adb = @(sc_adb_get_executable());
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *out = run_adb(adb, @[@"-s", serial, @"shell",
                                       SETUP_COMPANION_COMMAND]);
        if ([out isEqualToString:@"done"]) {
            LOGI("The companion app may now enable wireless debugging");
        }
    });
}

// The "connecting"/"disconnected" screen
@interface SCStatusView : NSView
@property(nonatomic) SCStatus status;
@property(nonatomic, copy) NSString *deviceName;
@property(nonatomic) NSData *grid;
@property(nonatomic, copy) NSString *pausedHint;
@property(nonatomic, copy) NSString *failedHint; // nil if the reason is unknown
@property(nonatomic, readonly) SCPillButton *button;
@property(nonatomic, readonly) SCPillButton *settingsButton;
- (void)refresh;
@end

@implementation SCStatusView {
    CALayer *_background;
    NSTextField *_caption;
    // The name is displayed twice: dimmed, and revealed by an animated mask
    NSTextField *_name;
    NSTextField *_nameFill;
    CAGradientLayer *_mask;
    NSTextField *_hint;
}

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    self.wantsLayer = YES;
    self.layer.masksToBounds = YES;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.borderWidth = 0.5;
    self.layer.borderColor = [NSColor colorWithWhite:0.5 alpha:0.6].CGColor;

    _background = [CALayer layer];
    _background.contentsGravity = kCAGravityResize;
    [self.layer addSublayer:_background];

    _caption = make_label(NSFontWeightRegular);
    _name = make_label(NSFontWeightBold);
    _nameFill = make_label(NSFontWeightBold);
    _nameFill.accessibilityElement = NO;
    _hint = make_label(NSFontWeightRegular);
    _hint.maximumNumberOfLines = 0;
    _hint.lineBreakMode = NSLineBreakByWordWrapping;
    _hint.cell.wraps = YES;
    _button = [[SCPillButton alloc] initWithFrame:NSZeroRect];
    _settingsButton = [[SCPillButton alloc] initWithFrame:NSZeroRect];
    _settingsButton.secondary = YES;
    _settingsButton.title = tr(@"Settings", @"设置");
    for (NSView *view in @[_caption, _name, _nameFill, _hint, _button,
                           _settingsButton]) {
        [self addSubview:view];
    }

    _mask = [CAGradientLayer layer];
    _mask.startPoint = CGPointMake(0.5, 0);
    _mask.endPoint = CGPointMake(0.5, 1);
    id on = (id) NSColor.blackColor.CGColor;
    id off = (id) NSColor.clearColor.CGColor;
    _mask.colors = @[off, on, on, off];
    return self;
}

// Drag the window from anywhere
- (BOOL)mouseDownCanMoveWindow {
    return YES;
}

- (void)refresh {
    BOOL connecting = _status == SCStatusConnecting;

    CGImageRef image = create_background(_grid);
    BOOL dark = NO;
    if (image) {
        dark = center_brightness(image) < 0.5;
        _background.contents = (__bridge id) image;
        CGImageRelease(image);
    }

    NSColor *color = [NSColor colorWithWhite:dark ? 1 : 0.06 alpha:1];
    _caption.textColor = [color colorWithAlphaComponent:0.62];
    _hint.textColor = [color colorWithAlphaComponent:0.7];
    _name.textColor = [color colorWithAlphaComponent:connecting ? 0.42 : 1];
    _nameFill.textColor = color;
    _nameFill.hidden = !connecting;

    _name.stringValue = _nameFill.stringValue = _deviceName ?: @"Android";
    switch (_status) {
        case SCStatusReady:
            _caption.stringValue = tr(@"Ready to connect to", @"准备连接");
            _button.title = tr(@"Connect", @"连接");
            break;
        case SCStatusConnecting:
            _caption.stringValue = tr(@"Connecting to", @"正在连接");
            break;
        case SCStatusLost:
            _caption.stringValue = tr(@"Disconnected from", @"连接已断开");
            _button.title = tr(@"Reconnect", @"重新连接");
            break;
        case SCStatusFailed:
            _caption.stringValue = tr(@"Unable to connect to", @"无法连接到");
            _hint.stringValue = _failedHint ?:
                tr(@"Wake up your phone, and check that it is plugged in or "
                    "that wireless debugging is connected.",
                   @"请点亮手机，并确认已插好数据线，或无线调试已连接。");
            _button.title = tr(@"Try Again", @"重试");
            break;
        case SCStatusPaused:
            _caption.stringValue = tr(@"Paused", @"已暂停");
            _hint.stringValue = _pausedHint ?: @"";
            _button.title = tr(@"Continue", @"继续");
            break;
    }
    _hint.hidden = _status != SCStatusFailed && _status != SCStatusPaused;
    _button.hidden = connecting;
    _button.onDark = dark;
    _button.needsDisplay = YES;
    // Return triggers the button only when it is visible
    _button.keyEquivalent = connecting ? @"" : @"\r";
    // To pair or choose a device
    _settingsButton.hidden = _status != SCStatusReady && _status != SCStatusFailed;
    _settingsButton.onDark = dark;
    _settingsButton.needsDisplay = YES;

    self.needsLayout = YES;
}

- (void)layout {
    [super layout];

    NSSize size = self.bounds.size;
    [CATransaction begin];
    CATransaction.disableActions = YES;

    self.layer.cornerRadius = corner_radius(size);
    _background.frame = self.bounds;

    CGFloat margin = 20;
    CGFloat width = size.width - 2 * margin;
    CGFloat unit = MIN(size.width, size.height) / 313;

    _caption.font = [NSFont systemFontOfSize:round(16 * unit)];
    // Reduce the font size of long names to make them fit
    CGFloat name_size = round(31 * unit);
    NSFont *font = [NSFont systemFontOfSize:name_size weight:NSFontWeightBold];
    CGFloat w = [_name.stringValue
        sizeWithAttributes:@{NSFontAttributeName: font}].width + 6;
    if (w > width) {
        name_size = MAX(13, floor(name_size * width / w));
        font = [NSFont systemFontOfSize:name_size weight:NSFontWeightBold];
    }
    _name.font = _nameFill.font = font;

    CGFloat name_h = _name.intrinsicContentSize.height;
    CGFloat caption_h = _caption.intrinsicContentSize.height;
    CGFloat name_y = round(size.height * 0.485 - name_h / 2);
    _name.frame = _nameFill.frame = NSMakeRect(margin, name_y, width, name_h);
    _caption.frame = NSMakeRect(margin, name_y + name_h + 1, width, caption_h);

    CGFloat y = name_y;
    if (!_hint.hidden) {
        _hint.font = [NSFont systemFontOfSize:13];
        CGFloat hint_w = MIN(width, 280);
        _hint.preferredMaxLayoutWidth = hint_w;
        CGFloat hint_h = [_hint.cell
            cellSizeForBounds:NSMakeRect(0, 0, hint_w, 200)].height;
        y -= hint_h + 10;
        _hint.frame = NSMakeRect((size.width - hint_w) / 2, y, hint_w, hint_h);
    }

    NSSize button = _button.intrinsicContentSize;
    if (!_settingsButton.hidden) {
        // The same width for both
        button.width = MAX(MAX(button.width, 132),
                           _settingsButton.intrinsicContentSize.width);
    }
    _button.frame = NSMakeRect(round((size.width - button.width) / 2),
                               round(y - button.height - 22),
                               button.width, button.height);
    _settingsButton.frame = NSOffsetRect(_button.frame, 0, -button.height - 10);

    _mask.frame = _nameFill.layer.bounds;
    _nameFill.layer.mask = _mask;
    [self animateFill];

    [CATransaction commit];
}

// The name fills up from the bottom, then the fill leaves by the top
- (void)animateFill {
    [_mask removeAllAnimations];
    if (_status != SCStatusConnecting) {
        return;
    }

    if (reduce_motion()) {
        _mask.locations = @[@-1, @-0.9, @1.9, @2];
        CABasicAnimation *pulse =
            [CABasicAnimation animationWithKeyPath:@"opacity"];
        pulse.fromValue = @1;
        pulse.toValue = @0.2;
        pulse.duration = 1.2;
        pulse.autoreverses = YES;
        pulse.repeatCount = HUGE_VALF;
        [_mask addAnimation:pulse forKey:@"fill"];
        return;
    }

    // The locations increase from the bottom to the top on macOS
    NSArray *empty = @[@-0.2, @-0.18, @-0.02, @0];
    NSArray *full = @[@-0.2, @-0.18, @1.0, @1.04];
    NSArray *gone = @[@1.0, @1.04, @1.1, @1.14];
    _mask.locations = empty;
    CAKeyframeAnimation *fill =
        [CAKeyframeAnimation animationWithKeyPath:@"locations"];
    fill.values = @[empty, full, full, gone, gone];
    fill.keyTimes = @[@0, @0.42, @0.5, @0.88, @1];
    CAMediaTimingFunction *ease = [CAMediaTimingFunction
        functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    fill.timingFunctions = @[ease, ease, ease, ease];
    fill.duration = 2.6;
    fill.repeatCount = HUGE_VALF;
    [_mask addAnimation:fill forKey:@"fill"];
}

@end

@interface SCStatusWindow : NSWindow
@end

@implementation SCStatusWindow

// A borderless window refuses the focus by default
- (BOOL)canBecomeKeyWindow {
    return YES;
}

- (BOOL)canBecomeMainWindow {
    return YES;
}

@end

/* ---- Toolbar ---- */

// Close/minimize/zoom buttons
//
// The standard ones are greyed when their window is not the key window, which
// is always the case for the toolbar.
@interface SCTrafficLight : NSButton
@property(nonatomic) NSColor *color;
@property(nonatomic, copy) NSString *symbol;
@end

@implementation SCTrafficLight

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void) event;
    return YES;
}

- (BOOL)mouseDownCanMoveWindow {
    return NO;
}

- (void)drawRect:(NSRect)rect {
    (void) rect;
    NSColor *color = self.color;
    if (self.highlighted) {
        color = [color blendedColorWithFraction:0.25 ofColor:NSColor.blackColor];
    }
    [color set];
    NSRect circle = NSInsetRect(self.bounds, 3, 3);
    [[NSBezierPath bezierPathWithOvalInRect:circle] fill];

    NSPoint mouse = [self.superview
        convertPoint:self.window.mouseLocationOutsideOfEventStream
            fromView:nil];
    // Like the system, the symbols of the 3 buttons appear together
    if (mouse.x > 80) {
        return;
    }
    NSImageSymbolConfiguration *config = [NSImageSymbolConfiguration
        configurationWithPointSize:8 weight:NSFontWeightBlack];
    config = [config configurationByApplyingConfiguration:
        [NSImageSymbolConfiguration configurationWithHierarchicalColor:
            [NSColor colorWithWhite:0 alpha:0.55]]];
    NSImage *image = [[NSImage imageWithSystemSymbolName:self.symbol
                                accessibilityDescription:nil]
        imageWithSymbolConfiguration:config];
    NSSize size = image.size;
    [image drawInRect:NSMakeRect(NSMidX(circle) - size.width / 2,
                                 NSMidY(circle) - size.height / 2,
                                 size.width, size.height)];
}

@end

@interface SCToolButton : NSButton
@end

@implementation SCToolButton {
    BOOL _hovered;
}

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    self.bordered = NO;
    self.imagePosition = NSImageOnly;
    self.wantsLayer = YES;
    self.layer.cornerRadius = frame.size.height / 2;
    [self addTrackingArea:[[NSTrackingArea alloc]
        initWithRect:NSZeroRect
             options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways
                     | NSTrackingInVisibleRect
               owner:self
            userInfo:nil]];
    return self;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void) event;
    return YES;
}

- (BOOL)mouseDownCanMoveWindow {
    return NO;
}

- (BOOL)wantsUpdateLayer {
    return NO;
}

- (void)updateHighlight {
    CGFloat alpha = _hovered && self.enabled ? 0.1 : 0;
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        self.layer.backgroundColor =
            [NSColor.labelColor colorWithAlphaComponent:alpha].CGColor;
    }];
}

- (void)mouseEntered:(NSEvent *)event {
    (void) event;
    _hovered = YES;
    [self updateHighlight];
}

- (void)mouseExited:(NSEvent *)event {
    (void) event;
    _hovered = NO;
    [self updateHighlight];
}

@end

// Content of the toolbar, which is also the handle to move the phone window
@interface SCToolbarView : NSView
@property(nonatomic, weak) NSWindow *host;
@property(nonatomic) CGFloat bottomRadius;
@end

@implementation SCToolbarView

static NSColor *
frame_color(void) {
    return [NSColor colorWithName:nil
                  dynamicProvider:^NSColor *(NSAppearance *appearance) {
        BOOL dark = [appearance bestMatchFromAppearancesWithNames:@[
            NSAppearanceNameAqua, NSAppearanceNameDarkAqua,
        ]] == NSAppearanceNameDarkAqua;
        return dark ? [NSColor colorWithSRGBRed:0.17 green:0.17 blue:0.18
                                          alpha:1]
                    : [NSColor colorWithSRGBRed:0.945 green:0.945 blue:0.95
                                          alpha:1];
    }];
}

- (BOOL)isOpaque {
    return NO;
}

- (void)drawRect:(NSRect)dirty {
    (void) dirty;
    NSRect r = NSInsetRect(self.bounds, 0.25, 0.25);
    CGFloat t = MIN(FRAME_TOP_RADIUS, r.size.width / 2);
    CGFloat b = MIN(self.bottomRadius, r.size.width / 2);
    NSBezierPath *path = [NSBezierPath bezierPath];
    [path moveToPoint:NSMakePoint(NSMinX(r) + b, NSMinY(r))];
    [path lineToPoint:NSMakePoint(NSMaxX(r) - b, NSMinY(r))];
    [path curveToPoint:NSMakePoint(NSMaxX(r), NSMinY(r) + b)
         controlPoint1:NSMakePoint(NSMaxX(r) - b * 0.45, NSMinY(r))
         controlPoint2:NSMakePoint(NSMaxX(r), NSMinY(r) + b * 0.45)];
    [path lineToPoint:NSMakePoint(NSMaxX(r), NSMaxY(r) - t)];
    [path curveToPoint:NSMakePoint(NSMaxX(r) - t, NSMaxY(r))
         controlPoint1:NSMakePoint(NSMaxX(r), NSMaxY(r) - t * 0.45)
         controlPoint2:NSMakePoint(NSMaxX(r) - t * 0.45, NSMaxY(r))];
    [path lineToPoint:NSMakePoint(NSMinX(r) + t, NSMaxY(r))];
    [path curveToPoint:NSMakePoint(NSMinX(r), NSMaxY(r) - t)
         controlPoint1:NSMakePoint(NSMinX(r) + t * 0.45, NSMaxY(r))
         controlPoint2:NSMakePoint(NSMinX(r), NSMaxY(r) - t * 0.45)];
    [path lineToPoint:NSMakePoint(NSMinX(r), NSMinY(r) + b)];
    [path curveToPoint:NSMakePoint(NSMinX(r) + b, NSMinY(r))
         controlPoint1:NSMakePoint(NSMinX(r), NSMinY(r) + b * 0.45)
         controlPoint2:NSMakePoint(NSMinX(r) + b * 0.45, NSMinY(r))];
    [path closePath];
    [frame_color() setFill];
    [path fill];
    [[NSColor colorWithWhite:0.5 alpha:0.35] setStroke];
    path.lineWidth = 0.5;
    [path stroke];
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void) event;
    return YES;
}

- (void)mouseDown:(NSEvent *)event {
    (void) event;
    NSWindow *host = self.host;
    NSPoint start = NSEvent.mouseLocation;
    NSPoint origin = host.frame.origin;
    for (;;) {
        NSEvent *next = [self.window
            nextEventMatchingMask:NSEventMaskLeftMouseDragged
                                  | NSEventMaskLeftMouseUp];
        if (next.type == NSEventTypeLeftMouseUp) {
            break;
        }
        NSPoint p = NSEvent.mouseLocation;
        // The toolbar follows, since it is a child window
        [host setFrameOrigin:NSMakePoint(origin.x + p.x - start.x,
                                         origin.y + p.y - start.y)];
    }
}

@end

/* ---- Drag and drop from the device ---- */

// Written by the companion app (see DropActivity.kt)
#define DROP_DIR "/sdcard/Android/data/local.scrcpy.companion/files/drop"
#define DROP_ACTIVITY "local.scrcpy.companion/.DropActivity"
// Files sent to the device (see SendActivity.kt)
#define SEND_DIR "/sdcard/Android/data/local.scrcpy.companion/files/send"
#define SEND_ACTIVITY "local.scrcpy.companion/.SendActivity"
// Without the companion app, the files are moved to their folder from there
#define SEND_DIR_NO_APP "/sdcard/Download/.mirroring-send"

typedef NS_ENUM(NSInteger, SCDragOut) {
    SCDragOutNone,
    // The pointer left the window during a press: is something dragged?
    SCDragOutChecking,
    // Dropped on the companion activity, waiting for the files
    SCDragOutDropped,
    // The drag session of the Mac is running
    SCDragOutDragging,
    // Nothing is dragged on the device, behave as usual until the release
    SCDragOutPassThrough,
    // Ignore the events until the release (the touch is already released)
    SCDragOutIgnore,
};

// Run adb synchronously, return its output (nil on error)
static NSString *
run_adb(NSString *adb, NSArray<NSString *> *args) {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/env"];
    task.arguments = [@[adb] arrayByAddingObjectsFromArray:args];
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:NULL]) {
        return nil;
    }
    NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    if (task.terminationStatus) {
        return nil;
    }
    return [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
        stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// A file which is still being downloaded from the device: its URL is provided
// only once requested (on drop), when it is complete
@interface SCPromisedFile : NSObject <NSPasteboardWriting>
@property(nonatomic) NSString *name;
@property(nonatomic) UTType *type;
@property(nonatomic) NSURL *url;
@property(nonatomic) dispatch_group_t ready;
@end

@implementation SCPromisedFile

- (NSArray<NSPasteboardType> *)writableTypesForPasteboard:
        (NSPasteboard *)pasteboard {
    (void) pasteboard;
    return @[NSPasteboardTypeFileURL];
}

- (NSPasteboardWritingOptions)writingOptionsForType:(NSPasteboardType)type
                                         pasteboard:(NSPasteboard *)pasteboard {
    (void) type;
    (void) pasteboard;
    return NSPasteboardWritingPromised;
}

- (id)pasteboardPropertyListForType:(NSPasteboardType)type {
    dispatch_group_wait(_ready,
                        dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_SEC));
    return [_url pasteboardPropertyListForType:type];
}

@end

// Provides a TIFF representation of an image file only if requested (many
// apps only paste images in this format), the conversion is expensive
@interface SCImageProvider : NSObject <NSPasteboardItemDataProvider>
@property(nonatomic) NSURL *url;
@end

@implementation SCImageProvider

- (void)pasteboard:(NSPasteboard *)pasteboard
                  item:(NSPasteboardItem *)item
    provideDataForType:(NSPasteboardType)type {
    (void) pasteboard;
    NSImage *image = [[NSImage alloc] initWithContentsOfURL:_url];
    NSData *tiff = image.TIFFRepresentation;
    if (tiff) {
        [item setData:tiff forType:type];
    }
}

@end

/* ---- Controller ---- */

// The "phone locked" screen, over the mirror (like iPhone Mirroring)
@interface SCLockView : NSView
@property(nonatomic, copy) NSString *deviceName;
@property(nonatomic) NSData *grid;
@property(nonatomic) BOOL saved; // a password is saved (Touch ID)
@property(nonatomic) BOOL biometry; // Touch ID is available
@property(nonatomic, copy) NSString *message; // progress or error
@property(nonatomic) BOOL busy;
@property(nonatomic, readonly) NSButton *lockButton;
@property(nonatomic, readonly) NSSecureTextField *field;
@property(nonatomic, readonly) NSButton *remember;
- (void)refresh;
@end

@implementation SCLockView {
    CALayer *_background;
    NSView *_badge;
    NSImageView *_badgeIcon;
    NSTextField *_title;
    NSTextField *_subtitle;
    BOOL _dark;
}

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    self.wantsLayer = YES;
    self.layer.masksToBounds = YES;
    self.layer.cornerCurve = kCACornerCurveContinuous;

    _background = [CALayer layer];
    _background.contentsGravity = kCAGravityResize;
    [self.layer addSublayer:_background];

    _lockButton = [[NSButton alloc] initWithFrame:NSZeroRect];
    _lockButton.bordered = NO;
    _lockButton.title = @"";
    _lockButton.imagePosition = NSImageOnly;
    _lockButton.imageScaling = NSImageScaleProportionallyUpOrDown;
    _lockButton.focusRingType = NSFocusRingTypeNone;
    _lockButton.refusesFirstResponder = YES;

    _badge = [[NSView alloc] initWithFrame:NSZeroRect];
    _badge.wantsLayer = YES;
    _badge.layer.backgroundColor = NSColor.systemRedColor.CGColor;
    _badgeIcon = [[NSImageView alloc] initWithFrame:NSZeroRect];
    _badgeIcon.contentTintColor = NSColor.whiteColor;
    _badgeIcon.imageScaling = NSImageScaleProportionallyUpOrDown;
    [_badge addSubview:_badgeIcon];

    _title = [NSTextField labelWithString:@""];
    _title.alignment = NSTextAlignmentCenter;
    _title.lineBreakMode = NSLineBreakByTruncatingMiddle;
    _subtitle = [NSTextField wrappingLabelWithString:@""];
    _subtitle.alignment = NSTextAlignmentCenter;

    _field = [[NSSecureTextField alloc] initWithFrame:NSZeroRect];
    _field.bezelStyle = NSTextFieldRoundedBezel;
    _field.alignment = NSTextAlignmentCenter;
    _field.font = [NSFont systemFontOfSize:13];
    _field.placeholderString = tr(@"Enter Password", @"输入密码");
    _field.cell.scrollable = YES;

    _remember = [NSButton checkboxWithTitle:@"" target:nil action:nil];
    _remember.font = [NSFont systemFontOfSize:11];
    _remember.state = NSControlStateValueOn;

    for (NSView *view in @[_lockButton, _badge, _title, _subtitle, _field,
                           _remember]) {
        [self addSubview:view];
    }
    return self;
}

- (BOOL)isFlipped {
    return YES;
}

// The window is moved from anywhere (the panel is a child of the phone window)
- (void)mouseDown:(NSEvent *)event {
    NSWindow *parent = self.window.parentWindow;
    if (parent) {
        [parent performWindowDragWithEvent:event];
    }
}

- (void)refresh {
    CGImageRef image = create_background(_grid);
    _dark = NO;
    if (image) {
        _dark = center_brightness(image) < 0.5;
        _background.contents = (__bridge id) image;
        CGImageRelease(image);
    } else {
        _background.contents = nil;
        _background.backgroundColor =
            [NSColor colorWithWhite:0.85 alpha:1].CGColor;
    }
    NSColor *color = [NSColor colorWithWhite:_dark ? 1 : 0.06 alpha:1];
    _title.textColor = color;
    _subtitle.textColor = [color colorWithAlphaComponent:0.75];
    _lockButton.contentTintColor = [color colorWithAlphaComponent:0.5];

    NSString *name = _deviceName ?: @"Android";
    _title.stringValue = [NSString stringWithFormat:
        tr(@"“%@” Is Locked", @"「%@」已锁定"), name];
    NSString *touch_id = _biometry ? @"Touch ID"
                                   : tr(@"your Mac password", @"Mac 登录密码");
    if (_message) {
        _subtitle.stringValue = _message;
    } else if (_saved) {
        _subtitle.stringValue = [NSString stringWithFormat:tr(
            @"Use %@ or enter the phone password to unlock.",
            @"使用 %@ 或输入手机锁屏密码来解锁。"), touch_id];
    } else {
        _subtitle.stringValue = tr(
            @"Enter the phone lock screen password to unlock.",
            @"输入手机锁屏密码来解锁。");
    }
    _badge.hidden = !_saved;
    _lockButton.enabled = _saved && !_busy;
    _lockButton.toolTip = _saved
        ? [NSString stringWithFormat:tr(@"Unlock with %@", @"用 %@ 解锁"),
                                     touch_id]
        : nil;
    _remember.hidden = _saved;
    NSString *remember = _biometry
        ? tr(@"Remember, then unlock with Touch ID",
             @"记住密码，以后用 Touch ID 解锁")
        : tr(@"Remember in the Keychain", @"记住密码（存入钥匙串）");
    _remember.attributedTitle = [[NSAttributedString alloc]
        initWithString:remember
            attributes:@{
                NSForegroundColorAttributeName:
                    [color colorWithAlphaComponent:0.75],
                NSFontAttributeName: [NSFont systemFontOfSize:11],
            }];
    _field.enabled = !_busy;
    self.needsLayout = YES;
}

- (void)layout {
    [super layout];
    NSSize size = self.bounds.size;
    [CATransaction begin];
    CATransaction.disableActions = YES;

    self.layer.cornerRadius = corner_radius(size);
    _background.frame = self.bounds;

    CGFloat unit = MAX(0.7, MIN(size.width, size.height) / 313);
    CGFloat lock = round(76 * unit);
    NSImageSymbolConfiguration *config = [NSImageSymbolConfiguration
        configurationWithPointSize:lock weight:NSFontWeightMedium];
    _lockButton.image = [[NSImage imageWithSystemSymbolName:@"lock.fill"
                                    accessibilityDescription:nil]
        imageWithSymbolConfiguration:config];
    _lockButton.image.accessibilityDescription =
        tr(@"Unlock", @"解锁");

    CGFloat width = MIN(size.width - 40, 290);
    _title.font = [NSFont systemFontOfSize:round(17 * unit)
                                    weight:NSFontWeightBold];
    _subtitle.font = [NSFont systemFontOfSize:round(13 * unit)];
    _subtitle.preferredMaxLayoutWidth = width;
    CGFloat title_h = _title.intrinsicContentSize.height;
    CGFloat subtitle_h = [_subtitle.cell
        cellSizeForBounds:NSMakeRect(0, 0, width, 400)].height;
    CGFloat field_w = MIN(size.width - 60, round(190 * unit));
    _field.font = [NSFont systemFontOfSize:round(MAX(13, 14 * unit))];
    // Not higher: the text being edited would not be vertically centered
    CGFloat field_h = _field.intrinsicContentSize.height;
    CGFloat remember_h = _remember.hidden ? 0
                       : _remember.intrinsicContentSize.height + 10;

    CGFloat gap = round(16 * unit);
    CGFloat total = lock + gap + title_h + 6 + subtitle_h + 2 * gap + field_h
                  + remember_h;
    CGFloat y = round((size.height - total) * 0.47);

    _lockButton.frame = NSMakeRect(round((size.width - lock) / 2), y,
                                   lock, lock);
    CGFloat badge = round(lock * 0.46);
    _badge.frame = NSMakeRect(round(size.width / 2 + lock * 0.22),
                              round(y + lock * 0.62), badge, badge);
    _badge.layer.cornerRadius = badge / 2;
    NSImageSymbolConfiguration *badge_config = [NSImageSymbolConfiguration
        configurationWithPointSize:round(badge * 0.62)
                            weight:NSFontWeightMedium];
    _badgeIcon.image = [[NSImage imageWithSystemSymbolName:@"touchid"
                                  accessibilityDescription:nil]
        imageWithSymbolConfiguration:badge_config];
    CGFloat inset = round(badge * 0.16);
    _badgeIcon.frame = NSInsetRect(_badge.bounds, inset, inset);
    y += lock + gap;

    _title.frame = NSMakeRect(20, y, size.width - 40, title_h);
    y += title_h + 6;
    _subtitle.frame = NSMakeRect(round((size.width - width) / 2), y,
                                 width, subtitle_h);
    y += subtitle_h + 2 * gap;
    _field.frame = NSMakeRect(round((size.width - field_w) / 2), y,
                              field_w, field_h);
    y += field_h + 10;
    if (!_remember.hidden) {
        NSSize s = _remember.intrinsicContentSize;
        _remember.frame = NSMakeRect(round((size.width - s.width) / 2), y,
                                     s.width, s.height);
    }

    [CATransaction commit];
}

@end

// A borderless panel which accepts the keyboard (see the unlock panel)
@interface SCKeyPanel : NSPanel
@end

@implementation SCKeyPanel
- (BOOL)canBecomeKeyWindow {
    return YES;
}
@end

// For a single-quoted argument of the device shell, for "input text" (which
// reads "%s" as a space)
static NSString *
input_text_arg(NSString *text) {
    text = [text stringByReplacingOccurrencesOfString:@" " withString:@"%s"];
    text = [text stringByReplacingOccurrencesOfString:@"'"
                                           withString:@"'\\''"];
    return [NSString stringWithFormat:@"'%@'", text];
}

@interface SCMirrorUI : NSObject <NSDraggingSource, SCSettingsDelegate>
@end

@implementation SCMirrorUI {
@public
    SCStatusWindow *_statusWindow;
    SCStatusView *_statusView;

    // The current session, if any
    SDL_Window *_sdlWindow;
    struct sc_screen *_screen;
    NSWindow *_phoneWindow;
    struct sc_controller *_controller;
    BOOL _windowShown;
    BOOL _hasFrame;

    NSPanel *_toolbar;
    SCToolbarView *_toolbarView;
    NSArray<SCTrafficLight *> *_lights;
    NSArray<SCToolButton *> *_tools;
    BOOL _toolbarVisible;
    NSTimer *_hideTimer;
    SCToolButton *_screenTool;
    SCSettings *_settings;
    BOOL _reconnectNow; // reconnect without waiting for the user
    // Auto pause (see pauseMirroring:)
    BOOL _paused;
    NSString *_pauseHint;
    NSTimeInterval _lastActivity;
    sc_tick _lastKeepAlive;

    // Unlock from the Mac (see checkLocked): the password screen of the
    // phone is a secure window, which is captured black
    NSTimer *_lockTimer;
    BOOL _lockPolling;
    BOOL _locked;
    BOOL _unlocking;
    NSString *_deviceId; // ro.serialno, the key of the saved password
    SCKeyPanel *_unlockPanel;
    SCLockView *_lockView;
    BOOL _savedUnreadable; // the saved password must be typed again
    BOOL _screenOff; // keep the device screen off while mirroring
    BOOL _imeKeyboard; // the fake keyboard hiding the IME is created

    // Drag and drop from the device (see checkDragOut)
    SCDragOut _dragOut;
    BOOL _pressInside;
    NSPoint _lastInside; // window coordinates
    NSEvent *_lastDrag;
    BOOL _syntheticUp;

    // Trackpad scrolling replayed as a finger swipe (see handleScroll:)
    BOOL _swiping;
    NSPoint _swipePoint; // SDL window coordinates (top-left origin)
    struct sc_point _swipeOffset; // moved away from the edges of the screen
    struct sc_point _swipeLast; // device coordinates
    sc_tick _swipeTime; // of the last move

    // Drag and drop to the device (see sendFiles:)
    NSMutableArray<NSString *> *_dropFiles;
    struct sc_position _dropPosition;
    dispatch_queue_t _sendQueue;
    NSPanel *_toast;
    NSTextField *_toastLabel;
    NSTimer *_toastTimer;

    NSString *_customTitle;
    NSString *_serial;
    NSData *_lastGrid; // the last screen (or the wallpaper, on start)
    NSData *_wallpaperGrid; // stored
    // To find the home screen, where the wallpaper is visible
    NSString *_homePackage;
    BOOL _onHome;
    BOOL _wallpaperUpdated; // in this session
    CGFloat _aspect; // width / height
    BOOL _retry;
    BOOL _quit;
    NSUInteger _failure; // incremented on each connection and failure
}

- (instancetype)init {
    self = [super init];

    NSUserDefaults *p = prefs();
    _screenOff = [p boolForKey:@"screenOff"];
    _aspect = saved_aspect();
    NSData *grid = [p dataForKey:@"colors"];
    if (grid.length == GRID_SIZE) {
        _lastGrid = grid;
        _wallpaperGrid = grid;
    }

    _sendQueue = dispatch_queue_create("scrcpy.mirror.send", DISPATCH_QUEUE_SERIAL);

    [self createStatusWindow];
    [self createToolbar];
    [self createMenus];

    // Mouse events are watched globally, because the toolbar is revealed by an
    // area which is partly outside the window
    __weak SCMirrorUI *weak_self = self;
    NSEventMask mask = NSEventMaskMouseMoved | NSEventMaskLeftMouseDragged;
    [NSEvent addGlobalMonitorForEventsMatchingMask:mask
                                           handler:^(NSEvent *event) {
        (void) event;
        [weak_self mouseMoved];
    }];
    [NSEvent addLocalMonitorForEventsMatchingMask:mask
                                          handler:^NSEvent *(NSEvent *event) {
        [weak_self mouseMoved];
        return event;
    }];
    NSEventMask press = NSEventMaskLeftMouseDown | NSEventMaskLeftMouseDragged
                      | NSEventMaskLeftMouseUp;
    [NSEvent addLocalMonitorForEventsMatchingMask:press
                                          handler:^NSEvent *(NSEvent *event) {
        SCMirrorUI *strong = weak_self;
        return strong ? [strong handlePress:event] : event;
    }];
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskScrollWheel
                                          handler:^NSEvent *(NSEvent *event) {
        SCMirrorUI *strong = weak_self;
        return strong ? [strong handleScroll:event] : event;
    }];

    // Auto pause: any use of the phone window postpones it
    NSEventMask use = NSEventMaskKeyDown | NSEventMaskFlagsChanged
                    | NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown
                    | NSEventMaskOtherMouseDown | NSEventMaskLeftMouseDragged
                    | NSEventMaskScrollWheel;
    [NSEvent addLocalMonitorForEventsMatchingMask:use
                                          handler:^NSEvent *(NSEvent *event) {
        SCMirrorUI *strong = weak_self;
        if (strong && event.window
                && (event.window == strong->_phoneWindow
                    || event.window == strong->_toolbar
                    || event.window == strong->_unlockPanel)) {
            [strong noteActivity];
        }
        return event;
    }];
    NSTimer *idle = [NSTimer scheduledTimerWithTimeInterval:15
                                                    repeats:YES
                                                      block:^(NSTimer *t) {
        (void) t;
        [weak_self checkIdle];
    }];
    idle.tolerance = 5;
    // Also when the Mac is locked, or its displays sleep
    [NSDistributedNotificationCenter.defaultCenter
        addObserver:self
           selector:@selector(macLocked:)
               name:@"com.apple.screenIsLocked"
             object:nil];
    [NSWorkspace.sharedWorkspace.notificationCenter
        addObserver:self
           selector:@selector(macLocked:)
               name:NSWorkspaceScreensDidSleepNotification
             object:nil];

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[NSWindowDidResizeNotification,
                                      NSWindowDidMoveNotification,
                                      NSWindowDidEndLiveResizeNotification]) {
        [center addObserver:self
                   selector:@selector(windowChanged:)
                       name:name
                     object:nil];
    }
    return self;
}

- (NSWindow *)host {
    return _windowShown && _hasFrame ? _phoneWindow : _statusWindow;
}

/* Geometry */

- (NSRect)visibleFrame {
    NSScreen *screen = self.host.screen ?: NSScreen.mainScreen;
    return screen.visibleFrame;
}

/* Resolution of the video (see sc_mirror_ui_resolve_video()) */

- (uint16_t)visibleMaxSize {
    if (_hasFrame && _phoneWindow) {
        return visible_max_size(_phoneWindow.contentView.bounds.size, _aspect,
                                _phoneWindow.backingScaleFactor);
    }
    return saved_max_size();
}

// The window has been resized, or moved to another screen
- (void)updateVideoSize {
    if (!auto_max_size || !_hasFrame || !_controller
            || _phoneWindow.miniaturized) {
        return;
    }
    uint16_t size = self.visibleMaxSize;
    if (abs(size - auto_max_size) * 20 < auto_max_size) {
        // Less than 5%: not worth restarting the encoder
        return;
    }
    auto_max_size = size;
    struct sc_control_msg msg = {
        .type = SC_CONTROL_MSG_TYPE_SET_VIDEO_SIZE,
        .set_video_size = {
            .max_size = size,
            .bit_rate = auto_bit_rate ? bit_rate_for(size, _aspect)
                                     : fixed_bit_rate,
        },
    };
    sc_controller_push_msg(_controller, &msg);
}

- (void)scheduleVideoSizeUpdate {
    if (!auto_max_size || !_hasFrame) {
        return;
    }
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                             selector:@selector(updateVideoSize)
                                               object:nil];
    [self performSelector:@selector(updateVideoSize) withObject:nil
               afterDelay:0.4];
}

- (NSRect)initialFrame {
    NSPoint center;
    NSRect area = preferred_screen(&center).visibleFrame;
    NSSize size = fit_size(_aspect, preferred_length(), area);
    return [self constrain:NSMakeRect(round(center.x - size.width / 2),
                                      round(center.y - size.height / 2),
                                      size.width, size.height)
                      into:area];
}

- (NSRect)constrain:(NSRect)rect into:(NSRect)area {
    // Keep the frame on the screen
    area = NSMakeRect(NSMinX(area) + FRAME_SIDE, NSMinY(area) + FRAME_SIDE,
                      area.size.width - 2 * FRAME_SIDE,
                      area.size.height - FRAME_SIDE - FRAME_TOP);
    rect.origin.x = MAX(NSMinX(area),
                        MIN(rect.origin.x, NSMaxX(area) - rect.size.width));
    rect.origin.y = MAX(NSMinY(area),
                        MIN(rect.origin.y, NSMaxY(area) - rect.size.height));
    return rect;
}

- (void)saveGeometry {
    NSWindow *host = self.host;
    if (host.styleMask & NSWindowStyleMaskFullScreen) {
        return;
    }
    NSRect rect = host.frame;
    NSUserDefaults *p = prefs();
    [p setDouble:MAX(rect.size.width, rect.size.height) forKey:@"length"];
    [p setObject:NSStringFromPoint(NSMakePoint(NSMidX(rect), NSMidY(rect)))
          forKey:@"center"];
    [p setDouble:_aspect forKey:@"aspect"];
}

- (void)setPhoneFrame:(NSRect)rect {
    // Go through SDL, so that it knows the new geometry
    CGFloat primary_h = NSMaxY(NSScreen.screens.firstObject.frame);
    SDL_SetWindowSize(_sdlWindow, rect.size.width, rect.size.height);
    SDL_SetWindowPosition(_sdlWindow, rect.origin.x,
                          primary_h - NSMaxY(rect));
}

// Resize around the center of the top edge
- (void)resizeTo:(CGFloat)length {
    NSWindow *host = self.host;
    if (host.styleMask & NSWindowStyleMaskFullScreen) {
        return;
    }
    NSRect old = host.frame;
    NSRect area = self.visibleFrame;
    NSSize size = fit_size(old.size.width / old.size.height,
                           MAX(length, MIN_HEIGHT), area);
    NSRect rect = NSMakeRect(round(NSMidX(old) - size.width / 2),
                             NSMaxY(old) - size.height, size.width, size.height);
    rect = [self constrain:rect into:area];
    if (host == _phoneWindow) {
        [self setPhoneFrame:rect];
    } else {
        [host setFrame:rect display:YES];
    }
    [self saveGeometry];
}

- (CGFloat)currentLength {
    NSSize size = self.host.frame.size;
    return MAX(size.width, size.height);
}

- (void)larger:(id)sender {
    (void) sender;
    [self resizeTo:self.currentLength * 1.15];
}

- (void)smaller:(id)sender {
    (void) sender;
    [self resizeTo:self.currentLength / 1.15];
}

- (void)actualSize:(id)sender {
    (void) sender;
    [self resizeTo:DEFAULT_HEIGHT];
}

- (void)windowChanged:(NSNotification *)notification {
    NSWindow *window = notification.object;
    if (window != self.host) {
        return;
    }
    if (window == _phoneWindow) {
        [self scheduleVideoSizeUpdate];
        [self updatePhoneCorners];
        if (_unlockPanel.visible) {
            [self layoutUnlockPanel];
        }
    }
    if (_toolbarVisible) {
        [self layoutToolbar];
    }
    if (notification.name == NSWindowDidEndLiveResizeNotification) {
        [window invalidateShadow];
        [self saveGeometry];
    }
}

- (void)updatePhoneCorners {
    BOOL fullscreen =
        (_phoneWindow.styleMask & NSWindowStyleMaskFullScreen)
        || (SDL_GetWindowFlags(_sdlWindow) & SDL_WINDOW_FULLSCREEN);
    CALayer *layer = _phoneWindow.contentView.layer;
    [CATransaction begin];
    CATransaction.disableActions = YES;
    layer.cornerRadius =
        fullscreen ? 0 : corner_radius(_phoneWindow.frame.size);
    layer.borderWidth = fullscreen ? 0 : 0.5;
    [CATransaction commit];
    [_phoneWindow invalidateShadow];
    if (fullscreen) {
        [self hideToolbar];
    }
}

/* Status screen */

- (void)createStatusWindow {
    NSRect rect = [self initialFrame];
    _statusWindow = [[SCStatusWindow alloc]
        initWithContentRect:rect
                  styleMask:NSWindowStyleMaskBorderless
                            | NSWindowStyleMaskMiniaturizable
                    backing:NSBackingStoreBuffered
                      defer:NO];
    _statusWindow.releasedWhenClosed = NO;
    _statusWindow.opaque = NO;
    _statusWindow.backgroundColor = NSColor.clearColor;
    _statusWindow.hasShadow = NO;
    _statusWindow.movableByWindowBackground = YES;
    _statusWindow.animationBehavior = NSWindowAnimationBehaviorNone;

    _statusView = [[SCStatusView alloc]
        initWithFrame:NSMakeRect(0, 0, rect.size.width, rect.size.height)];
    _statusView.button.target = self;
    _statusView.button.action = @selector(retry:);
    _statusView.settingsButton.target = self;
    _statusView.settingsButton.action = @selector(showSettings:);
    _statusWindow.contentView = _statusView;
}

- (void)showStatus:(SCStatus)status {
    NSString *name = _customTitle ?: [prefs() stringForKey:@"name"];
    if (_paused && status != SCStatusConnecting) {
        // The session ended because of the pause
        status = SCStatusPaused;
    }
    _statusView.status = status;
    _statusView.pausedHint = _pauseHint;
    _statusView.deviceName = name;
    _statusView.grid = _lastGrid;
    [_statusView refresh];
    [_statusView layoutSubtreeIfNeeded];
    _statusWindow.title = name ?: @"Android";
    for (SCToolButton *tool in _tools) {
        tool.enabled = NO;
    }

    NSAccessibilityPostNotificationWithUserInfo(
        _statusWindow, NSAccessibilityAnnouncementRequestedNotification, @{
            NSAccessibilityAnnouncementKey: _statusView.accessibilityLabel ?: @"",
        });
}

- (void)retry:(id)sender {
    (void) sender;
    _paused = NO;
    _retry = YES;
}

// Explain what to do, once the reason of the failure is known
- (void)diagnoseFailure {
    NSUInteger generation = ++_failure;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *hint = failure_hint(sc_wireless_diagnose());
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!hint || generation != self->_failure
                    || self->_statusView.status != SCStatusFailed) {
                return;
            }
            if (!reduce_motion()) {
                CATransition *fade = [CATransition animation];
                fade.duration = 0.25;
                [self->_statusView.layer addAnimation:fade forKey:@"hint"];
            }
            self->_statusView.failedHint = hint;
            [self->_statusView refresh];
            NSAccessibilityPostNotificationWithUserInfo(
                self->_statusWindow,
                NSAccessibilityAnnouncementRequestedNotification, @{
                    NSAccessibilityAnnouncementKey: hint,
                });
        });
    });
}

/* Auto pause */

- (void)noteActivity {
    _lastActivity = NSDate.timeIntervalSinceReferenceDate;
    [self keepAlive];
}

- (BOOL)isWireless {
    // "ip:port", or the name of a mDNS service
    return [_serial containsString:@":"] || [_serial containsString:@"._adb"];
}

// AirDrop makes the Wi-Fi of the Mac stutter
- (void)updateAwdl {
    sc_awdl_hold(_hasFrame && [self isWireless]
                 && [prefs() boolForKey:@"pauseAwdl"]);
}

// Over Wi-Fi, ask the device to keep its network awake for the next minute (see
// KeepAlive.java), otherwise the next gesture would be received late
- (void)keepAlive {
    sc_tick now = sc_tick_now();
    if (!_controller || !_hasFrame
            || now - _lastKeepAlive < SC_TICK_FROM_SEC(5)) {
        return;
    }
    if (![self isWireless]) {
        return;
    }
    _lastKeepAlive = now;
    struct sc_control_msg msg = {
        .type = SC_CONTROL_MSG_TYPE_KEEP_ALIVE,
        .keep_alive = {
            .time = SC_TICK_TO_MS(now),
        },
    };
    sc_controller_push_msg(_controller, &msg);
}

// Like iPhone Mirroring: the mirroring is paused when it is not used for a
// while, to save the battery of the phone (and the network, and the Mac).
// The session ends as on a disconnection, and the status screen asks to
// continue.
- (void)pauseMirroring:(NSString *)hint {
    if (_paused || !_controller || !_hasFrame) {
        return;
    }
    LOGI("Pausing the mirroring");
    _paused = YES;
    _pauseHint = hint;
    if (_screenOff) {
        // The phone was awake with its screen off: put it to sleep, rather
        // than turning its screen on again (see CleanUp on the server)
        [self pressKey:AKEYCODE_SLEEP];
    }
    // Let the controller send the key
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        if (self->_paused && self->_controller) {
            sc_push_event(SC_EVENT_PAUSE);
        }
    });
}

- (void)checkIdle {
    NSInteger minutes = [prefs() integerForKey:@"idleTimeout"];
    if (minutes <= 0 || !_controller || !_hasFrame || _paused) {
        return;
    }
    // A file is being sent
    if (_toast.visible && !_toastTimer) {
        [self noteActivity];
        return;
    }
    NSTimeInterval idle = NSDate.timeIntervalSinceReferenceDate - _lastActivity;
    if (idle >= minutes * 60) {
        NSString *hint = minutes == 1
            ? tr(@"Paused after 1 minute without use, to save battery.",
                 @"已闲置 1 分钟，为节省电量已暂停镜像。")
            : [NSString stringWithFormat:tr(
                @"Paused after %ld minutes without use, to save battery.",
                @"已闲置 %ld 分钟，为节省电量已暂停镜像。"), (long) minutes];
        [self pauseMirroring:hint];
    }
}

- (void)macLocked:(NSNotification *)notification {
    (void) notification;
    if (![prefs() boolForKey:@"pauseOnLock"]) {
        return;
    }
    [self pauseMirroring:tr(@"Paused while the Mac was locked.",
                            @"Mac 锁定期间已暂停镜像。")];
}

/* Unlock from the Mac */

// The password (or PIN) screen of the keyguard is a secure window: it is black
// in the mirror. While the phone is locked, a panel asks for the password, and
// enters it on the phone.
- (void)startLockWatch {
    [_lockTimer invalidate];
    __weak SCMirrorUI *weak_self = self;
    _lockTimer = [NSTimer scheduledTimerWithTimeInterval:2
                                                 repeats:YES
                                                   block:^(NSTimer *t) {
        (void) t;
        [weak_self checkLocked];
    }];
    _lockTimer.tolerance = 0.5;
    [self checkLocked];
}

- (void)stopLockWatch {
    [_lockTimer invalidate];
    _lockTimer = nil;
    _locked = NO;
    _unlocking = NO;
    [self hideUnlockPanel];
}

#define HOME_COMMAND \
    @"cmd package resolve-activity --brief -a android.intent.action.MAIN " \
     "-c android.intent.category.HOME | tail -1"

// Take the colors of the wallpaper from the home screen, once per session.
// "focus" is the "mCurrentFocus" line of dumpsys.
- (void)checkHome:(NSString *)focus {
    BOOL home = _homePackage.length && !_locked
        && [focus containsString:[_homePackage stringByAppendingString:@"/"]];
    // Not on the first time: the previous app may still be closing
    if (home && _onHome && _screen) {
        NSData *grid = grid_from_frame(_screen->frame);
        if (grid) {
            _wallpaperGrid = grid;
            [prefs() setObject:grid forKey:@"colors"];
            [prefs() setBool:YES forKey:@"colorsFromHome"];
        }
        _wallpaperUpdated = YES;
    }
    _onHome = home;
}

- (void)checkLocked {
    if (_lockPolling || _unlocking || !_hasFrame || !_serial
            || _phoneWindow.miniaturized) {
        return;
    }
    _lockPolling = YES;
    NSString *adb = @(sc_adb_get_executable());
    NSString *serial = _serial;
    BOOL need_id = _deviceId == nil;
    BOOL need_wallpaper = !_wallpaperUpdated;
    BOOL need_home = need_wallpaper && !_homePackage;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *out = run_adb(adb, @[@"-s", serial, @"shell",
                                       @"dumpsys window policy"]);
        NSString *focus = need_wallpaper
            ? run_adb(adb, @[@"-s", serial, @"shell",
                             @"dumpsys window displays | grep mCurrentFocus"])
            : nil;
        NSString *home = need_home
            ? run_adb(adb, @[@"-s", serial, @"shell", HOME_COMMAND]) : nil;
        NSString *device_id = need_id
            ? run_adb(adb, @[@"-s", serial, @"shell", @"getprop ro.serialno"])
            : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_lockPolling = NO;
            if (!self->_hasFrame || ![serial isEqualToString:self->_serial]) {
                return;
            }
            if (device_id.length) {
                self->_deviceId = device_id;
            }
            if (!out) {
                return;
            }
            // In the "KeyguardServiceDelegate" section
            BOOL locked = [out rangeOfString:@"showing=true"].location
                       != NSNotFound;
            // In root mode, the password screen is visible in the mirror
            BOOL panel = [prefs() boolForKey:@"unlockPanel"]
                      && ![prefs() boolForKey:@"rootMode"];
            if (locked && !panel) {
                locked = NO;
            }
            if (locked != self->_locked && !self->_unlocking) {
                self->_locked = locked;
                if (locked) {
                    [self showUnlockPanel];
                } else {
                    [self hideUnlockPanel];
                }
            }
            if (home.length) {
                // package/activity
                self->_homePackage =
                    [home componentsSeparatedByString:@"/"].firstObject;
            }
            if (need_wallpaper) {
                [self checkHome:focus];
            }
        });
    });
}

- (NSString *)deviceKey {
    return _deviceId ?: _serial;
}

- (void)createUnlockPanel {
    _unlockPanel = [[SCKeyPanel alloc]
        initWithContentRect:NSMakeRect(0, 0, 300, 600)
                  styleMask:NSWindowStyleMaskBorderless
                    backing:NSBackingStoreBuffered
                      defer:YES];
    _unlockPanel.releasedWhenClosed = NO;
    _unlockPanel.opaque = NO;
    _unlockPanel.backgroundColor = NSColor.clearColor;
    _unlockPanel.hasShadow = NO;
    _unlockPanel.hidesOnDeactivate = NO;
    _unlockPanel.movable = NO;

    _lockView = [[SCLockView alloc] initWithFrame:NSMakeRect(0, 0, 300, 600)];
    _lockView.field.target = self;
    _lockView.field.action = @selector(unlockWithField:);
    _lockView.lockButton.target = self;
    _lockView.lockButton.action = @selector(unlockWithSaved:);
    _unlockPanel.contentView = _lockView;
}

- (void)layoutUnlockPanel {
    NSWindow *phone = _phoneWindow;
    if (!phone || !_unlockPanel) {
        return;
    }
    // Cover the phone screen
    [_unlockPanel setFrame:phone.frame display:YES];
}

- (void)updateUnlockPanel:(NSString *)message {
    BOOL biometry = [[[LAContext alloc] init]
        canEvaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics
                    error:NULL];
    _lockView.deviceName = _customTitle ?: [prefs() stringForKey:@"name"];
    _lockView.grid = _wallpaperGrid ?: _lastGrid;
    _lockView.saved = !_savedUnreadable
                   && sc_unlock_has_password(self.deviceKey);
    _lockView.biometry = biometry;
    _lockView.message = message;
    _lockView.busy = _unlocking;
    [_lockView refresh];
}

- (void)showUnlockPanel {
    NSWindow *phone = _phoneWindow;
    if (!phone || !_windowShown) {
        return;
    }
    if (!_unlockPanel) {
        [self createUnlockPanel];
    }
    _lockView.field.stringValue = @"";
    [self updateUnlockPanel:nil];
    [self layoutUnlockPanel];
    if (_unlockPanel.parentWindow != phone) {
        [_unlockPanel.parentWindow removeChildWindow:_unlockPanel];
        [phone addChildWindow:_unlockPanel ordered:NSWindowAbove];
    }
    _unlockPanel.alphaValue = 0;
    [_unlockPanel orderFront:nil];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = reduce_motion() ? 0 : 0.25;
        self->_unlockPanel.animator.alphaValue = 1;
    }];
    // Type the password directly, if the phone window was used
    BOOL focused = NSApp.active && (phone.keyWindow || _toolbar.keyWindow);
    if (focused) {
        [_unlockPanel makeKeyWindow];
        [_unlockPanel makeFirstResponder:_lockView.field];
    }
    // Like iPhone Mirroring, ask for Touch ID right away
    if (focused && _lockView.saved
            && [prefs() boolForKey:@"unlockAutoTouchId"]) {
        [self unlockWithSaved:nil];
    }
}

- (void)hideUnlockPanel {
    if (!_unlockPanel.visible) {
        return;
    }
    BOOL was_key = _unlockPanel.keyWindow;
    NSPanel *panel = _unlockPanel;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = reduce_motion() ? 0 : 0.25;
        panel.animator.alphaValue = 0;
    } completionHandler:^{
        // It may have been shown again in the meantime
        if (panel.alphaValue == 0) {
            [panel.parentWindow removeChildWindow:panel];
            [panel orderOut:nil];
        }
    }];
    if (was_key && _phoneWindow) {
        [_phoneWindow makeKeyWindow];
    }
}

- (void)unlockWithField:(id)sender {
    (void) sender;
    NSString *password = _lockView.field.stringValue;
    if (!password.length || _unlocking) {
        return;
    }
    BOOL remember = !_lockView.remember.hidden
                 && _lockView.remember.state == NSControlStateValueOn;
    [self unlockWith:password remember:remember fromKeychain:NO];
}

- (void)unlockWithSaved:(id)sender {
    (void) sender;
    if (_unlocking) {
        return;
    }
    LAContext *context = [[LAContext alloc] init];
    NSString *reason = tr(@"unlock your phone", @"解锁你的手机");
    __weak SCMirrorUI *weak_self = self;
    [context evaluatePolicy:LAPolicyDeviceOwnerAuthentication
            localizedReason:reason
                      reply:^(BOOL success, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SCMirrorUI *strong = weak_self;
            if (!strong || !strong->_locked) {
                return;
            }
            if (!success) {
                if (error.code != LAErrorUserCancel
                        && error.code != LAErrorAppCancel
                        && error.code != LAErrorSystemCancel) {
                    LOGW("Touch ID failed: %s",
                         error.localizedDescription.UTF8String);
                    [strong updateUnlockPanel:error.localizedDescription];
                }
                return;
            }
            NSString *password = sc_unlock_load_password(strong.deviceKey);
            if (password.length) {
                [strong unlockWith:password remember:NO fromKeychain:YES];
            } else {
                strong->_savedUnreadable = YES;
                [strong updateUnlockPanel:tr(
                    @"The saved password cannot be read. Enter it once more to "
                     "use Touch ID again.",
                    @"无法读取保存的密码，请重新输入一次，之后即可使用 Touch ID。")];
                [strong->_unlockPanel
                    makeFirstResponder:strong->_lockView.field];
            }
        });
    }];
}

- (void)unlockWith:(NSString *)password
          remember:(BOOL)remember
      fromKeychain:(BOOL)from_keychain {
    if (!_serial) {
        return;
    }
    [self noteActivity];
    _unlocking = YES;
    [self updateUnlockPanel:tr(@"Unlocking…", @"正在解锁…")];
    NSString *adb = @(sc_adb_get_executable());
    NSString *serial = _serial;
    NSString *device = self.deviceKey;
    NSString *name = _customTitle ?: [prefs() stringForKey:@"name"];
    // Wake up the phone, show the password screen, and type the password.
    //
    // If the screen was already on, dismiss-keyguard shows the "alternate
    // bouncer" instead (which only waits for a fingerprint, and ignores the
    // keys): a tap on it opens the password screen. So type only once the
    // password screen is actually there, and never if the phone was unlocked
    // in the meantime (the password would be typed in an app).
    NSString *command = [NSString stringWithFormat:
        @"size=$(wm size | tail -n 1); size=${size##* }; "
         "x=$((${size%%x*} / 2)); y=$((${size#*x} / 10)); "
         "input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard; "
         "state=blocked; i=0; "
         "while [ $i -lt 25 ]; do i=$((i + 1)); sleep 0.15; "
         "if ! dumpsys window policy | grep -q showing=true; then "
         "state=unlocked; break; fi; "
         "s=$(dumpsys activity service "
         "com.android.systemui/.SystemUIService KeyguardUpdateMonitor "
         "2>/dev/null); "
         "case \"$s\" in "
         "*isPrimaryBouncerShowingOrWillBeShowing=true*) "
         "state=typed; break;; "
         "*isAlternateBouncerShowing=true*) input tap $x $y;; "
         "*isPrimaryBouncerShowingOrWillBeShowing=*) wm dismiss-keyguard;; "
         // Unknown to this version of Android
         "*) state=typed; break;; "
         "esac; done; "
         "if [ $state = typed ]; then "
         // The keys are ignored during the animation
         "sleep 0.6; input keyevent 67 67 67 67 67 67 67 67; "
         "input text %@ && input keyevent KEYCODE_ENTER; fi; "
         "echo state=$state",
        input_text_arg(password)];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *result = run_adb(adb, @[@"-s", serial, @"shell", command]);
        BOOL typed = [result hasSuffix:@"state=typed"];
        // Wait for the keyguard to go away
        BOOL locked = YES;
        for (int i = 0; i < 12 && locked; ++i) {
            usleep(250000);
            NSString *out = run_adb(adb, @[@"-s", serial, @"shell",
                                           @"dumpsys window policy"]);
            locked = !out
                  || [out rangeOfString:@"showing=true"].location != NSNotFound;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_unlocking = NO;
            if (![serial isEqualToString:self->_serial] || !self->_hasFrame) {
                return;
            }
            if (!locked) {
                if (remember && typed) {
                    sc_unlock_save_password(device, password, name);
                    self->_savedUnreadable = NO;
                }
                self->_locked = NO;
                [self hideUnlockPanel];
                return;
            }
            if (!typed) {
                LOGW("Could not open the password screen of the phone");
                [self updateUnlockPanel:tr(@"Could not open the password "
                                            "screen of the phone. Try again.",
                                           @"没能打开手机的密码页面，请重试。")];
                return;
            }
            if (from_keychain) {
                // Do not try a wrong saved password again (the phone would
                // lock out the attempts)
                sc_unlock_delete_password(device);
            }
            self->_lockView.field.stringValue = @"";
            [self updateUnlockPanel:tr(@"Wrong password, or the phone did not "
                                        "unlock. Try again.",
                                       @"密码不正确，或手机没有解锁，请重试。")];
            if (self->_unlockPanel.keyWindow) {
                [self->_unlockPanel makeFirstResponder:self->_lockView.field];
            }
        });
    });
}

/* Toolbar */

- (SCTrafficLight *)lightAt:(CGFloat)x
                      color:(NSColor *)color
                     symbol:(NSString *)symbol
                      label:(NSString *)label
                     action:(SEL)action {
    // Larger than the circle, to be easier to click
    SCTrafficLight *light = [[SCTrafficLight alloc]
        initWithFrame:NSMakeRect(x, (TOOLBAR_HEIGHT - 20) / 2, 20, 20)];
    light.bordered = NO;
    light.title = @"";
    light.color = color;
    light.symbol = symbol;
    light.accessibilityLabel = label;
    light.target = self;
    light.action = action;
    [_toolbarView addSubview:light];
    return light;
}

- (SCToolButton *)toolWithSymbol:(NSString *)symbol
                           label:(NSString *)label
                          action:(SEL)action {
    SCToolButton *tool =
        [[SCToolButton alloc] initWithFrame:NSMakeRect(0, 0, 32, 32)];
    NSImageSymbolConfiguration *config = [NSImageSymbolConfiguration
        configurationWithPointSize:TOOL_ICON_SIZE weight:NSFontWeightRegular];
    tool.image = [[NSImage imageWithSystemSymbolName:symbol
                            accessibilityDescription:label]
        imageWithSymbolConfiguration:config];
    tool.contentTintColor = NSColor.secondaryLabelColor;
    tool.toolTip = label;
    tool.accessibilityLabel = label;
    tool.target = self;
    tool.action = action;
    tool.enabled = NO;
    [_toolbarView addSubview:tool];
    return tool;
}

- (void)createToolbar {
    NSRect rect = NSMakeRect(0, 0, 320, TOOLBAR_HEIGHT);
    _toolbar = [[NSPanel alloc]
        initWithContentRect:rect
                  styleMask:NSWindowStyleMaskBorderless
                            | NSWindowStyleMaskNonactivatingPanel
                    backing:NSBackingStoreBuffered
                      defer:NO];
    _toolbar.releasedWhenClosed = NO;
    _toolbar.opaque = NO;
    _toolbar.backgroundColor = NSColor.clearColor;
    _toolbar.hasShadow = YES;
    _toolbar.hidesOnDeactivate = NO;
    _toolbar.animationBehavior = NSWindowAnimationBehaviorNone;
    _toolbar.alphaValue = 0;

    _toolbarView = [[SCToolbarView alloc] initWithFrame:rect];
    _toolbarView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _toolbar.contentView = _toolbarView;

    _lights = @[
        [self lightAt:13
                color:[NSColor colorWithSRGBRed:1 green:0.37 blue:0.34 alpha:1]
               symbol:@"xmark"
                label:tr(@"Close", @"关闭")
               action:@selector(close:)],
        [self lightAt:33
                color:[NSColor colorWithSRGBRed:1 green:0.74 blue:0.18 alpha:1]
               symbol:@"minus"
                label:tr(@"Minimize", @"最小化")
               action:@selector(minimize:)],
        [self lightAt:53
                color:[NSColor colorWithWhite:0.8 alpha:1]
               symbol:@"plus"
                label:tr(@"Zoom", @"缩放")
               action:@selector(zoom:)],
    ];
    // From left to right
    _tools = @[
        [self toolWithSymbol:@"moon"
                       label:tr(@"Phone Screen Off", @"手机熄屏")
                      action:@selector(toggleScreenOff:)],
        [self toolWithSymbol:@"chevron.backward"
                       label:tr(@"Back", @"返回")
                      action:@selector(goBack:)],
        [self toolWithSymbol:@"square.grid.3x3.fill"
                       label:tr(@"Home Screen", @"主屏幕")
                      action:@selector(goHome:)],
        [self toolWithSymbol:@"rectangle.portrait.on.rectangle.portrait"
                       label:tr(@"Recent Apps", @"最近任务")
                      action:@selector(showRecents:)],
    ];
    // The card behind is on the left
    SCToolButton *recents = _tools.lastObject;
    NSImage *stack = recents.image;
    recents.image = [NSImage imageWithSize:stack.size
                                   flipped:NO
                            drawingHandler:^BOOL(NSRect dst) {
        NSAffineTransform *flip = [NSAffineTransform transform];
        [flip translateXBy:dst.size.width yBy:0];
        [flip scaleXBy:-1 yBy:1];
        [flip concat];
        [stack drawInRect:dst];
        return YES;
    }];
    recents.image.template = YES;
    _screenTool = _tools.firstObject;
    [self updateScreenTool];
}

// The frame surrounds the host window
- (NSRect)toolbarFrame {
    NSRect host = self.host.frame;
    return NSMakeRect(NSMinX(host) - FRAME_SIDE, NSMinY(host) - FRAME_SIDE,
                      host.size.width + 2 * FRAME_SIDE,
                      host.size.height + FRAME_SIDE + FRAME_TOP);
}

- (void)layoutToolbar {
    NSRect rect = self.toolbarFrame;
    _toolbarView.bottomRadius =
        corner_radius(self.host.frame.size) + FRAME_SIDE;
    [_toolbar setFrame:rect display:NO];
    CGFloat bar_y = rect.size.height - FRAME_TOP / 2;
    for (SCTrafficLight *light in _lights) {
        NSRect f = light.frame;
        f.origin.y = round(bar_y - f.size.height / 2);
        light.frame = f;
    }
    // Icons centered at 30pt from the right edge, then every 50pt (less if the
    // window is narrow)
    NSUInteger n = _tools.count;
    CGFloat room = rect.size.width - 30 - 90;
    CGFloat spacing = n > 1 ? MIN(FRAME_TOOL_SPACING, room / (n - 1))
                            : FRAME_TOOL_SPACING;
    for (NSUInteger i = 0; i < n; ++i) {
        CGFloat cx = rect.size.width - 30 - spacing * (n - 1 - i);
        _tools[i].frame = NSMakeRect(round(cx - 16), round(bar_y - 16), 32, 32);
    }
    _toolbarView.needsDisplay = YES;
    [_toolbarView displayIfNeeded];
    [_toolbar invalidateShadow];
}

- (void)showToolbar {
    [_hideTimer invalidate];
    _hideTimer = nil;
    NSWindow *host = self.host;
    if (_toolbarVisible && _toolbar.parentWindow == host) {
        return;
    }
    if (!host.visible || host.miniaturized
            || (SDL_GetWindowFlags(_sdlWindow) & SDL_WINDOW_FULLSCREEN)) {
        return;
    }

    [_toolbar.parentWindow removeChildWindow:_toolbar];
    _toolbarView.host = host;
    _toolbarVisible = YES;
    // The frame casts the shadow
    host.hasShadow = NO;
    [self layoutToolbar];
    [host addChildWindow:_toolbar ordered:NSWindowBelow];
    _toolbar.alphaValue = 1;
}

- (void)hideToolbar {
    [_hideTimer invalidate];
    _hideTimer = nil;
    if (!_toolbarVisible) {
        return;
    }
    _toolbarVisible = NO;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = reduce_motion() ? 0 : 0.2;
        self->_toolbar.animator.alphaValue = 0;
    } completionHandler:^{
        if (!self->_toolbarVisible) {
            [self->_toolbar.parentWindow removeChildWindow:self->_toolbar];
            [self->_toolbar orderOut:nil];
        }
    }];
}

- (void)mouseMoved {
    if (_hasFrame && NSPointInRect(NSEvent.mouseLocation, _phoneWindow.frame)) {
        [self noteActivity];
    }
    // The traffic lights show their symbols on hover
    for (SCTrafficLight *light in _lights) {
        light.needsDisplay = YES;
    }
    // The frame is always visible: reattach it if the host changed (or was
    // deminiaturized)
    if (!_toolbarVisible || _toolbar.parentWindow != self.host) {
        [self showToolbar];
    }
}

/* Actions */

- (void)close:(id)sender {
    (void) sender;
    SDL_Event event = {.type = SDL_EVENT_QUIT};
    SDL_PushEvent(&event);
    _quit = YES;
}

- (void)minimize:(id)sender {
    (void) sender;
    NSWindow *host = self.host;
    _toolbarVisible = NO;
    _toolbar.alphaValue = 0;
    [_toolbar.parentWindow removeChildWindow:_toolbar];
    [_toolbar orderOut:nil];
    [host miniaturize:nil];
}

- (void)zoom:(id)sender {
    (void) sender;
    // Toggle between the default size and the largest one
    CGFloat max = self.visibleFrame.size.height - 2 * SCREEN_MARGIN - FRAME_TOP;
    BOOL is_max = self.host.frame.size.height >= max - 2;
    [self resizeTo:is_max ? DEFAULT_HEIGHT : 1e5];
}

- (void)pressKey:(enum android_keycode)keycode {
    if (!_controller) {
        return;
    }
    static const enum android_keyevent_action actions[] = {
        AKEY_EVENT_ACTION_DOWN, AKEY_EVENT_ACTION_UP,
    };
    for (int i = 0; i < 2; ++i) {
        struct sc_control_msg msg = {
            .type = SC_CONTROL_MSG_TYPE_INJECT_KEYCODE,
            .inject_keycode = {
                .action = actions[i],
                .keycode = keycode,
            },
        };
        if (!sc_controller_push_msg(_controller, &msg)) {
            LOGW("Could not inject keycode %d", (int) keycode);
        }
    }
}

- (void)goBack:(id)sender {
    (void) sender;
    [self pressKey:AKEYCODE_BACK];
}

- (void)goHome:(id)sender {
    (void) sender;
    [self pressKey:AKEYCODE_HOME];
}

- (void)showRecents:(id)sender {
    (void) sender;
    [self pressKey:AKEYCODE_APP_SWITCH];
}

- (void)showNotifications:(id)sender {
    (void) sender;
    if (_controller) {
        struct sc_control_msg msg = {
            .type = SC_CONTROL_MSG_TYPE_EXPAND_NOTIFICATION_PANEL,
        };
        sc_controller_push_msg(_controller, &msg);
    }
}

// While the device screen is off, the text is typed from the Mac: hide the
// on-screen keyboard, which would cover half of the screen.
//
// Android hides it when a physical keyboard is connected, so create a UHID
// keyboard which never sends anything (the keys are still injected as before).
// It disappears with the server, so nothing remains if the client is killed.
#define SC_HID_ID_IME_HIDER 100

- (void)setHideIme:(BOOL)hide {
    if (!_controller || hide == _imeKeyboard) {
        return;
    }
    struct sc_control_msg msg;
    if (hide) {
        struct sc_hid_open hid_open;
        sc_hid_keyboard_generate_open(&hid_open);
        msg.type = SC_CONTROL_MSG_TYPE_UHID_CREATE;
        msg.uhid_create.id = SC_HID_ID_IME_HIDER;
        msg.uhid_create.vendor_id = 0;
        msg.uhid_create.product_id = 0;
        msg.uhid_create.name = "Android Mirroring";
        msg.uhid_create.report_desc = hid_open.report_desc;
        msg.uhid_create.report_desc_size = hid_open.report_desc_size;
    } else {
        msg.type = SC_CONTROL_MSG_TYPE_UHID_DESTROY;
        msg.uhid_destroy.id = SC_HID_ID_IME_HIDER;
    }
    if (sc_controller_push_msg(_controller, &msg)) {
        _imeKeyboard = hide;
        if (hide) {
            [self disableImeWithHardKeyboard];
        } else {
            [self restoreImeSetting];
        }
    } else {
        LOGW("Could not %s the IME hider keyboard",
             hide ? "create" : "destroy");
    }
}

// Run a shell command on the device, return its output (nil on error)
- (NSString *)adbShell:(NSString *)command {
    if (!_serial) {
        return nil;
    }
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/env"];
    task.arguments = @[@(sc_adb_get_executable()), @"-s", _serial, @"shell",
                       command];
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    NSError *error;
    if (![task launchAndReturnError:&error]) {
        return nil;
    }
    NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    if (task.terminationStatus) {
        return nil;
    }
    return [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
        stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

/* Drag and drop from the device to the Mac
 *
 * When the pointer leaves the window while something is dragged on the device
 * (a photo in the gallery…), the companion app starts a transparent activity,
 * and the touch is released over it: the activity receives the drop, and copies
 * the content (it is allowed to read it, unlike adb). The files are then pulled
 * and dragged on the Mac, as if they came from the device. */

- (NSEvent *)handlePress:(NSEvent *)event {
    NSWindow *phone = _phoneWindow;
    if (event.type == NSEventTypeLeftMouseUp && _syntheticUp) {
        _syntheticUp = NO;
        return event;
    }
    if (!phone || !_hasFrame || !_controller || !_serial) {
        return event;
    }
    switch (event.type) {
        case NSEventTypeLeftMouseDown:
            _pressInside = event.window == phone;
            _dragOut = SCDragOutNone;
            _lastInside = event.locationInWindow;
            return event;
        case NSEventTypeLeftMouseDragged: {
            if (!_pressInside || _dragOut == SCDragOutPassThrough) {
                return event;
            }
            if (_dragOut != SCDragOutNone) {
                _lastDrag = event;
                return nil;
            }
            NSPoint p = event.window == phone
                      ? event.locationInWindow
                      : [phone convertPointFromScreen:NSEvent.mouseLocation];
            if (NSPointInRect(p, phone.contentView.frame)) {
                _lastInside = p;
                return event;
            }
            // Keep the device pointer at the edge of the screen
            _lastDrag = event;
            [self checkDragOut];
            return nil;
        }
        case NSEventTypeLeftMouseUp: {
            if (!_pressInside) {
                return event;
            }
            _pressInside = NO;
            SCDragOut state = _dragOut;
            if (state == SCDragOutPassThrough || state == SCDragOutIgnore) {
                _dragOut = SCDragOutNone;
            }
            // While checking or dropping, the touch is released by postUp
            return state == SCDragOutNone || state == SCDragOutPassThrough
                 ? event : nil;
        }
        default:
            return event;
    }
}

// Release the touch where the pointer left the window (as seen by SDL)
- (void)postUp {
    NSWindow *phone = _phoneWindow;
    if (!phone) {
        return;
    }
    NSEvent *up = [NSEvent
        mouseEventWithType:NSEventTypeLeftMouseUp
                  location:_lastInside
             modifierFlags:0
                 timestamp:NSProcessInfo.processInfo.systemUptime
              windowNumber:phone.windowNumber
                   context:nil
               eventNumber:0
                clickCount:1
                  pressure:0];
    _syntheticUp = YES;
    [NSApp postEvent:up atStart:YES];
}

- (void)checkDragOut {
    _dragOut = SCDragOutChecking;
    NSString *adb = @(sc_adb_get_executable());
    NSString *serial = _serial;
    // The activity must be ready to receive the drop
    NSString *command =
        @"dumpsys input | grep -q 'DragState:' || exit 0; "
         "am start -W -n " DROP_ACTIVITY " >/dev/null 2>&1 "
         "&& sleep 0.15 && echo started || echo drag";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *out = run_adb(adb, @[@"-s", serial, @"shell", command]);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self dragOutChecked:out adb:adb serial:serial];
        });
    });
}

- (void)dragOutChecked:(NSString *)out adb:(NSString *)adb
                serial:(NSString *)serial {
    if (_dragOut != SCDragOutChecking) {
        return;
    }
    BOOL pressed = NSEvent.pressedMouseButtons & 1;
    if ([out isEqualToString:@"started"]) {
        _dragOut = SCDragOutDropped;
        [self postUp];
        [self waitDroppedFilesWithAdb:adb serial:serial];
    } else if ([out isEqualToString:@"drag"]) {
        LOGW("Install the companion app to drag files to the Mac");
        _dragOut = pressed ? SCDragOutIgnore : SCDragOutNone;
        [self postUp];
    } else if (pressed) {
        // Nothing dragged on the device
        _dragOut = SCDragOutPassThrough;
    } else {
        _dragOut = SCDragOutNone;
        [self postUp];
    }
}

- (void)waitDroppedFilesWithAdb:(NSString *)adb serial:(NSString *)serial {
    NSString *command =
        @"d=" DROP_DIR "; for i in $(seq 80); do "
         "if [ -f $d/.done ]; then cat $d/.done; exit; fi; "
         "[ -f $d/.canceled ] && exit; sleep 0.1; done";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *out = run_adb(adb, @[@"-s", serial, @"shell", command]);
        NSMutableArray<SCPromisedFile *> *files = [NSMutableArray array];
        for (NSString *line in [out componentsSeparatedByString:@"\n"]) {
            NSArray *columns = [line componentsSeparatedByString:@"\t"];
            if (columns.count < 2 || ![columns[0] length]) {
                continue;
            }
            SCPromisedFile *file = [[SCPromisedFile alloc] init];
            file.name = [columns[0] lastPathComponent];
            file.type = [UTType typeWithMIMEType:columns[1]]
                     ?: [UTType typeWithFilenameExtension:file.name.pathExtension]
                     ?: UTTypeData;
            [files addObject:file];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self dropped:files adb:adb serial:serial];
        });
    });
}

- (void)dropped:(NSArray<SCPromisedFile *> *)files adb:(NSString *)adb
         serial:(NSString *)serial {
    if (_dragOut != SCDragOutDropped) {
        return;
    }
    BOOL pressed = NSEvent.pressedMouseButtons & 1;
    if (!files.count) {
        _dragOut = pressed ? SCDragOutIgnore : SCDragOutNone;
        return;
    }

    // Only the files of the last drag are kept
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *caches = [fm URLsForDirectory:NSCachesDirectory
                               inDomains:NSUserDomainMask].firstObject;
    NSURL *root = [caches URLByAppendingPathComponent:
                      @"local.scrcpy.mirroring/Drop" isDirectory:YES];
    [fm removeItemAtURL:root error:NULL];
    NSURL *dir = [root URLByAppendingPathComponent:NSUUID.UUID.UUIDString
                                       isDirectory:YES];
    [fm createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil
                       error:NULL];
    for (SCPromisedFile *file in files) {
        file.url = [dir URLByAppendingPathComponent:file.name];
        file.ready = dispatch_group_create();
        dispatch_group_enter(file.ready);
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (SCPromisedFile *file in files) {
            NSString *remote = [@DROP_DIR "/" stringByAppendingString:file.name];
            if (!run_adb(adb, @[@"-s", serial, @"pull", remote,
                                file.url.path])) {
                LOGW("Could not pull %s", remote.UTF8String);
            }
            dispatch_group_leave(file.ready);
        }
        // Do not leave a copy on the device
        run_adb(adb, @[@"-s", serial, @"shell", @"rm -rf " DROP_DIR]);
    });

    if (!pressed) {
        // Released before the files were known: save them
        _dragOut = SCDragOutNone;
        [self saveToDownloads:files];
        return;
    }

    NSView *view = _phoneWindow.contentView;
    NSPoint location = [view convertPoint:
                           _phoneWindow.mouseLocationOutsideOfEventStream
                                 fromView:nil];
    NSMutableArray<NSDraggingItem *> *items = [NSMutableArray array];
    CGFloat size = 64;
    for (SCPromisedFile *file in files) {
        NSDraggingItem *item =
            [[NSDraggingItem alloc] initWithPasteboardWriter:file];
        NSImage *icon = [NSWorkspace.sharedWorkspace iconForContentType:file.type];
        icon.size = NSMakeSize(size, size);
        [item setDraggingFrame:NSMakeRect(location.x - size / 2,
                                          location.y - size / 2, size, size)
                      contents:icon];
        [items addObject:item];
    }
    _dragOut = SCDragOutDragging;
    NSDraggingSession *session =
        [view beginDraggingSessionWithItems:items event:_lastDrag source:self];
    session.animatesToStartingPositionsOnCancelOrFail = NO;
    session.draggingFormation = NSDraggingFormationStack;
}

- (void)saveToDownloads:(NSArray<SCPromisedFile *> *)files {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *downloads = sc_settings_mac_folder();
        NSMutableArray<NSURL *> *saved = [NSMutableArray array];
        for (SCPromisedFile *file in files) {
            dispatch_group_wait(file.ready, DISPATCH_TIME_FOREVER);
            NSString *base = file.name.stringByDeletingPathExtension;
            NSString *ext = file.name.pathExtension;
            NSURL *target = [downloads URLByAppendingPathComponent:file.name];
            for (int n = 2; [fm fileExistsAtPath:target.path]; ++n) {
                NSString *name = [NSString stringWithFormat:@"%@ %d", base, n];
                if (ext.length) {
                    name = [name stringByAppendingPathExtension:ext];
                }
                target = [downloads URLByAppendingPathComponent:name];
            }
            if ([fm moveItemAtURL:file.url toURL:target error:NULL]) {
                [saved addObject:target];
            }
        }
        if (saved.count) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [NSWorkspace.sharedWorkspace
                    activateFileViewerSelectingURLs:saved];
            });
        }
    });
}

- (NSDragOperation)draggingSession:(NSDraggingSession *)session
    sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
    (void) session;
    // Dropping back on the device would push the files again
    return context == NSDraggingContextOutsideApplication ? NSDragOperationCopy
                                                          : NSDragOperationNone;
}

- (void)draggingSession:(NSDraggingSession *)session
           endedAtPoint:(NSPoint)point
              operation:(NSDragOperation)operation {
    (void) session;
    (void) point;
    (void) operation;
    _dragOut = SCDragOutNone;
    _pressInside = NO;
}

/* Trackpad scrolling
 *
 * Scroll events are injected as such on the device, where many views handle
 * them poorly: e.g. the launcher changes the page on every event, so a light
 * two-finger swipe (dozens of events, plus the momentum) skips several pages.
 * Like iPhone Mirroring, a trackpad gesture is replayed as a finger swipe
 * instead: the touch follows the fingers, and the device computes the fling
 * itself (the momentum events of macOS are ignored). Mouse wheels are not
 * concerned.
 *
 * The device decides what to do from the velocity when the touch is released
 * (e.g. a photo viewer goes back to the same photo if it is too low), so:
 *  - the touch may leave the screen, as if the screen were larger. If it stopped
 *    at the edge, its velocity would be 0 at the end of a large swipe;
 *  - the events are sent with the time given by the trackpad, since they may be
 *    received at irregular intervals (see ClientClock.java). */

// If the touch does not move during 40 ms before it is released, then Android
// considers that it was stopped. The end of a gesture may be notified late, so
// ignore the delay unless the fingers really rested on the trackpad.
#define SWIPE_REST_DELAY SC_TICK_FROM_MS(80)
// Typical interval between two events of the trackpad
#define SWIPE_INTERVAL SC_TICK_FROM_MS(8)

- (struct sc_point)swipeDevicePoint {
    struct sc_screen *screen = _screen;
    struct sc_point p = sc_screen_convert_window_to_frame_coords(
        screen, _swipePoint.x, _swipePoint.y);
    p.x += _swipeOffset.x;
    p.y += _swipeOffset.y;
    return p;
}

- (void)injectSwipe:(enum android_motionevent_action)action
               time:(sc_tick)time {
    struct sc_position position = {
        .screen_size = _screen->frame_size,
        .point = _swipeLast,
    };
    [self injectTouch:action
                   at:position
                 time:time
           controller:_controller];
}

- (void)endSwipeAt:(sc_tick)time {
    if (_swiping) {
        _swiping = NO;
        if (_controller) {
            if (time - _swipeTime < SWIPE_REST_DELAY) {
                time = MIN(time, _swipeTime + SWIPE_INTERVAL);
            }
            [self injectSwipe:AMOTION_EVENT_ACTION_UP time:time];
        }
    }
}

- (NSEvent *)handleScroll:(NSEvent *)event {
    NSWindow *phone = _phoneWindow;
    if (!phone || event.window != phone || !_hasFrame || !_controller
            || !_screen || !event.hasPreciseScrollingDeltas
            || ![[prefs() stringForKey:@"trackpadScroll"]
                    isEqualToString:@"swipe"]) {
        [self endSwipeAt:sc_tick_now()];
        return event;
    }
    // Including when the fingers are just resting on the trackpad, before the
    // gesture
    [self noteActivity];

    // Convert the event timestamp (the system uptime) to sc_tick
    NSTimeInterval age =
        NSProcessInfo.processInfo.systemUptime - event.timestamp;
    sc_tick time = sc_tick_now() - (sc_tick) (MAX(0, age) * SC_TICK_FREQ);

    NSEventPhase phase = event.phase;
    if (event.momentumPhase != NSEventPhaseNone) {
        // The device computes its own fling
        return nil;
    }
    if (phase == NSEventPhaseNone) {
        // Not a gesture (e.g. some mice with precise deltas)
        return event;
    }

    if (phase & NSEventPhaseBegan) {
        [self endSwipeAt:time];
        NSView *view = phone.contentView;
        NSPoint p = [view convertPoint:event.locationInWindow fromView:nil];
        if (!view.isFlipped) {
            p.y = NSHeight(view.bounds) - p.y;
        }
        _swipePoint = p;
        _swipeOffset = (struct sc_point) {0, 0};
        // Not from an edge, which would be a system gesture (back, home…)
        struct sc_point start = [self swipeDevicePoint];
        struct sc_size size = _screen->frame_size;
        int32_t mx = size.width / 10;
        int32_t my = size.height / 16;
        _swipeOffset.x = MAX(mx, MIN(start.x, (int32_t) size.width - mx))
                       - start.x;
        _swipeOffset.y = MAX(my, MIN(start.y, (int32_t) size.height - my))
                       - start.y;
        _swipeLast = [self swipeDevicePoint];
        _swiping = YES;
        // The first event already contains a move
        _swipeTime = time - SWIPE_INTERVAL;
        [self injectSwipe:AMOTION_EVENT_ACTION_DOWN time:_swipeTime];
    }

    if (!_swiping) {
        // e.g. NSEventPhaseMayBegin (fingers resting on the trackpad)
        return nil;
    }

    if (event.scrollingDeltaX || event.scrollingDeltaY) {
        // The content follows the scroll direction (natural or not)
        _swipePoint.x += event.scrollingDeltaX;
        _swipePoint.y += event.scrollingDeltaY;
        _swipeTime = time;
        struct sc_point p = [self swipeDevicePoint];
        if (p.x != _swipeLast.x || p.y != _swipeLast.y) {
            _swipeLast = p;
            [self injectSwipe:AMOTION_EVENT_ACTION_MOVE time:time];
        }
    }

    if (phase & (NSEventPhaseEnded | NSEventPhaseCancelled)) {
        [self endSwipeAt:time];
    }
    return nil;
}

/* Drag and drop from the Mac to the device
 *
 * The files dropped on the window are pushed to the companion app, which starts
 * a transparent activity; the drop is then replayed on the device: a touch where
 * the files were dropped starts a global drag of the files (from the activity),
 * which is released immediately, so the app below receives them (a chat, a
 * mail…). If it refuses them (or without the companion app), the files are moved
 * to the Downloads. */

- (void)hideToast {
    [_toastTimer invalidate];
    _toastTimer = nil;
    [_toast.parentWindow removeChildWindow:_toast];
    [_toast orderOut:nil];
}

// A short message over the bottom of the phone screen
- (void)showToast:(NSString *)text sticky:(BOOL)sticky {
    NSWindow *phone = _phoneWindow;
    if (!phone || !_windowShown) {
        return;
    }
    CGFloat height = 34;
    if (!_toast) {
        _toast = [[NSPanel alloc]
            initWithContentRect:NSMakeRect(0, 0, 100, height)
                      styleMask:NSWindowStyleMaskBorderless
                              | NSWindowStyleMaskNonactivatingPanel
                        backing:NSBackingStoreBuffered
                          defer:YES];
        _toast.releasedWhenClosed = NO;
        _toast.opaque = NO;
        _toast.backgroundColor = NSColor.clearColor;
        _toast.hasShadow = YES;
        _toast.ignoresMouseEvents = YES;

        NSVisualEffectView *effect = [[NSVisualEffectView alloc] init];
        effect.material = NSVisualEffectMaterialHUDWindow;
        effect.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        effect.state = NSVisualEffectStateActive;
        CGFloat r = height / 2;
        NSImage *mask = [NSImage imageWithSize:NSMakeSize(2 * r + 1, 2 * r + 1)
                                       flipped:NO
                                drawingHandler:^BOOL(NSRect rect) {
            [NSColor.blackColor setFill];
            [[NSBezierPath bezierPathWithRoundedRect:rect xRadius:r yRadius:r] fill];
            return YES;
        }];
        mask.capInsets = NSEdgeInsetsMake(r, r, r, r);
        mask.resizingMode = NSImageResizingModeStretch;
        effect.maskImage = mask;

        _toastLabel = [NSTextField labelWithString:@""];
        _toastLabel.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
        _toastLabel.textColor = NSColor.labelColor;
        _toastLabel.alignment = NSTextAlignmentCenter;
        _toastLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [effect addSubview:_toastLabel];
        _toast.contentView = effect;
    }

    _toastLabel.stringValue = text;
    NSSize size = _toastLabel.intrinsicContentSize;
    NSRect frame = phone.frame;
    CGFloat width = MIN(ceil(size.width) + 36, NSWidth(frame) - 24);
    _toastLabel.frame = NSMakeRect(18, round((height - size.height) / 2),
                                   width - 36, ceil(size.height));
    [_toast setFrame:NSMakeRect(round(NSMidX(frame) - width / 2),
                                NSMinY(frame) + round(NSHeight(frame) * 0.06),
                                width, height)
             display:YES];
    if (_toast.parentWindow != phone) {
        [_toast.parentWindow removeChildWindow:_toast];
        [phone addChildWindow:_toast ordered:NSWindowAbove];
    }
    _toast.alphaValue = 1;
    [_toast orderFront:nil];

    [_toastTimer invalidate];
    _toastTimer = nil;
    if (!sticky) {
        __weak SCMirrorUI *weak_self = self;
        _toastTimer = [NSTimer scheduledTimerWithTimeInterval:2.5
                                                      repeats:NO
                                                        block:^(NSTimer *t) {
            (void) t;
            SCMirrorUI *strong = weak_self;
            if (!strong) {
                return;
            }
            NSPanel *toast = strong->_toast;
            [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
                ctx.duration = reduce_motion() ? 0 : 0.3;
                toast.animator.alphaValue = 0;
            } completionHandler:^{
                if (toast.alphaValue == 0) {
                    [strong hideToast];
                }
            }];
        }];
    }
}

static NSString *
files_label(NSArray<NSString *> *paths) {
    if (paths.count == 1) {
        return [NSString stringWithFormat:@"“%@”", paths[0].lastPathComponent];
    }
    return [NSString stringWithFormat:tr(@"%lu files", @"%lu 个文件"),
                                      (unsigned long) paths.count];
}

// The time may be 0 to use the time of reception
- (BOOL)injectTouch:(enum android_motionevent_action)action
                 at:(struct sc_position)position
               time:(sc_tick)time
         controller:(struct sc_controller *)controller {
    if (!controller || controller != _controller) {
        // The session is over
        return NO;
    }
    struct sc_control_msg msg;
    msg.type = SC_CONTROL_MSG_TYPE_INJECT_TOUCH_EVENT;
    msg.inject_touch_event.action = action;
    msg.inject_touch_event.action_button = 0;
    msg.inject_touch_event.buttons = 0;
    msg.inject_touch_event.pointer_id = SC_POINTER_ID_GENERIC_FINGER;
    msg.inject_touch_event.position = position;
    msg.inject_touch_event.pressure = action == AMOTION_EVENT_ACTION_UP ? 0 : 1;
    msg.inject_touch_event.time = SC_TICK_TO_MS(time);
    return sc_controller_push_msg(controller, &msg);
}

// Send files to the device: on the app at the position (if screen_size is not
// empty), or to the Downloads
- (void)sendFiles:(NSArray<NSString *> *)paths
         position:(struct sc_position)position {
    if (!_controller || !_serial || !paths.count) {
        return;
    }
    NSString *adb = @(sc_adb_get_executable());
    NSString *serial = _serial;
    struct sc_controller *controller = _controller;
    NSString *label = files_label(paths);
    // A known folder, safe in a shell command
    NSString *target = sc_settings_phone_folder();
    NSString *target_name = sc_settings_phone_folder_name();

    // Only regular files can be dropped on an app
    BOOL on_app = position.point.x >= 0 && position.point.y >= 0
               && position.point.x < position.screen_size.width
               && position.point.y < position.screen_size.height;
    for (NSString *path in paths) {
        BOOL dir;
        if (![NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&dir]
                || dir) {
            on_app = NO;
        }
    }

    [self showToast:[NSString stringWithFormat:tr(@"Sending %@…", @"正在发送 %@…"),
                                               label]
             sticky:YES];

    dispatch_async(_sendQueue, ^{
        NSArray *shell = @[@"-s", serial, @"shell"];
        // Several files may have the same name: keep the first one
        NSString *prepare =
            @"if pm path local.scrcpy.companion >/dev/null 2>&1; then "
             "d=" SEND_DIR "; else d=" SEND_DIR_NO_APP "; fi; "
             "rm -rf $d && mkdir -p $d && echo $d";
        NSString *dir = run_adb(adb, [shell arrayByAddingObject:prepare]);
        BOOL ok = dir.length > 0;
        if (ok) {
            NSArray *push = [[@[@"-s", serial, @"push"]
                arrayByAddingObjectsFromArray:paths] arrayByAddingObject:dir];
            ok = run_adb(adb, push) != nil;
        }
        if (!ok) {
            LOGE("Could not push the files to the device");
            dispatch_async(dispatch_get_main_queue(), ^{
                [self showToast:tr(@"Could not send the files", @"发送失败")
                         sticky:NO];
            });
            return;
        }

        BOOL accepted = NO;
        if (on_app && [dir isEqualToString:@SEND_DIR]) {
            NSString *start = @"am start -W -n " SEND_ACTIVITY " >/dev/null 2>&1 "
                               "&& sleep 0.1 && echo started";
            if ([run_adb(adb, [shell arrayByAddingObject:start])
                    isEqualToString:@"started"]) {
                // Replay the drop: a short move is necessary to start the drag
                struct sc_position moved = position;
                moved.point.x += moved.point.x > 8 ? -6 : 6;
                struct {
                    enum android_motionevent_action action;
                    struct sc_position position;
                    useconds_t delay;
                } steps[] = {
                    {AMOTION_EVENT_ACTION_DOWN, position, 150000},
                    {AMOTION_EVENT_ACTION_MOVE, moved, 100000},
                    {AMOTION_EVENT_ACTION_MOVE, position, 250000},
                    {AMOTION_EVENT_ACTION_UP, position, 0},
                };
                for (size_t i = 0; i < sizeof(steps) / sizeof(steps[0]); ++i) {
                    enum android_motionevent_action action = steps[i].action;
                    struct sc_position at = steps[i].position;
                    __block BOOL sent;
                    dispatch_sync(dispatch_get_main_queue(), ^{
                        sent = [self injectTouch:action
                                              at:at
                                            time:0
                                      controller:controller];
                    });
                    if (!sent) {
                        break;
                    }
                    usleep(steps[i].delay);
                }
                NSString *wait =
                    @"r=" SEND_DIR "/.result; for i in $(seq 100); do "
                     "[ -f $r ] && { cat $r; exit; }; sleep 0.1; done";
                accepted = [run_adb(adb, [shell arrayByAddingObject:wait])
                               isEqualToString:@"1"];
            }
        }

        if (accepted) {
            // The files are kept until the next send: the app may read them later
            dispatch_async(dispatch_get_main_queue(), ^{
                [self showToast:[NSString stringWithFormat:
                                    tr(@"Sent %@", @"已发送 %@"), label]
                         sticky:NO];
            });
            return;
        }

        // Move them to their folder, without replacing any file
        NSString *move = [NSString stringWithFormat:
            @"cd %@ || exit 1; for f in *; do [ -e \"$f\" ] || continue; "
             "case \"$f\" in ?*.*) b=\"${f%%.*}\"; e=\".${f##*.}\";; "
             "*) b=\"$f\"; e=;; esac; "
             "mkdir -p %@; t=\"%@/$f\"; n=2; "
             "while [ -e \"$t\" ]; do t=\"%@/$b $n$e\"; n=$((n+1)); done; "
             "mv \"$f\" \"$t\" && find \"$t\" -type f; done; "
             "rm -rf %@ " SEND_DIR "/.result",
            dir, target, target, target,
            [dir isEqualToString:@SEND_DIR] ? @"" : dir];
        NSString *moved = run_adb(adb, [shell arrayByAddingObject:move]);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!moved) {
                [self showToast:tr(@"Could not send the files", @"发送失败")
                         sticky:NO];
                return;
            }
            // Make the photos and videos appear in the gallery
            if (controller == self->_controller) {
                for (NSString *file in [moved componentsSeparatedByString:@"\n"]) {
                    if (!file.length) {
                        continue;
                    }
                    struct sc_control_msg msg;
                    msg.type = SC_CONTROL_MSG_TYPE_SCAN_FILE;
                    msg.scan_file.path = strdup(file.UTF8String);
                    if (msg.scan_file.path
                            && !sc_controller_push_msg(controller, &msg)) {
                        free(msg.scan_file.path);
                    }
                }
            }
            [self showToast:[NSString stringWithFormat:
                                tr(@"%@ saved to “%@” on the phone",
                                   @"%@ 已存到手机的「%@」"), label, target_name]
                     sticky:NO];
        });
    });
}

- (void)chooseFilesToSend:(id)sender {
    (void) sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = YES;
    panel.prompt = tr(@"Send", @"发送");
    panel.message = [NSString stringWithFormat:
        tr(@"The files will be saved to “%@” on the phone (see Settings). "
            "You can also drop files on an app of the phone.",
           @"文件将存到手机的「%@」文件夹（可在设置中更改）。"
            "也可以把文件直接拖到手机里的 App 上。"),
        sc_settings_phone_folder_name()];
    [NSApp activateIgnoringOtherApps:YES];
    [panel beginWithCompletionHandler:^(NSModalResponse result) {
        if (result != NSModalResponseOK) {
            return;
        }
        NSMutableArray<NSString *> *paths = [NSMutableArray array];
        for (NSURL *url in panel.URLs) {
            [paths addObject:url.path];
        }
        [self sendFiles:paths position:(struct sc_position) {{0, 0}, {0, 0}}];
    }];
}

#define IME_SETTING @"show_ime_with_hard_keyboard"

// The user (or the device default, like on the emulator) may have asked to
// show the on-screen keyboard even with a physical keyboard. Disable it
// temporarily; the previous value is stored to be restored even after a crash.
- (void)disableImeWithHardKeyboard {
    NSDictionary *saved = [prefs() dictionaryForKey:@"imeRestore"];
    if ([saved[@"serial"] isEqualToString:_serial]) {
        // Already disabled (the original value is the saved one)
        [self adbShell:@"settings put secure " IME_SETTING @" 0"];
        return;
    }
    NSString *old = [self adbShell:@"settings get secure " IME_SETTING
                                   @"; settings put secure " IME_SETTING
                                   @" 0"];
    if (old && ![old isEqualToString:@"0"]) {
        [prefs() setObject:@{@"serial": _serial, @"value": old}
                    forKey:@"imeRestore"];
    }
}

- (void)restoreImeSetting {
    NSDictionary *saved = [prefs() dictionaryForKey:@"imeRestore"];
    if (!_serial || ![saved[@"serial"] isEqualToString:_serial]) {
        return;
    }
    NSString *value = saved[@"value"];
    NSString *command;
    if ([value isEqualToString:@"null"] || !value.length) {
        command = @"settings delete secure " IME_SETTING;
    } else if ([value rangeOfCharacterFromSet:
                    NSCharacterSet.decimalDigitCharacterSet.invertedSet]
                        .location == NSNotFound) {
        command = [@"settings put secure " IME_SETTING @" "
                      stringByAppendingString:value];
    } else {
        // Unexpected value, do not pass it to the shell
        [prefs() removeObjectForKey:@"imeRestore"];
        return;
    }
    if ([self adbShell:command]) {
        [prefs() removeObjectForKey:@"imeRestore"];
    }
}

- (void)setDisplayPower:(BOOL)on {
    [self setHideIme:!on];
    if (!_controller) {
        return;
    }
    struct sc_control_msg msg = {
        .type = SC_CONTROL_MSG_TYPE_SET_DISPLAY_POWER,
        .set_display_power = {
            .on = on,
        },
    };
    if (!sc_controller_push_msg(_controller, &msg)) {
        LOGW("Could not set display power");
    }
}

- (void)updateScreenTool {
    NSString *symbol = _screenOff ? @"moon.fill" : @"moon";
    NSString *label = _screenOff
        ? tr(@"Turn Phone Screen On", @"点亮手机屏幕")
        : tr(@"Turn Phone Screen Off", @"手机熄屏");
    NSImageSymbolConfiguration *config = [NSImageSymbolConfiguration
        configurationWithPointSize:TOOL_ICON_SIZE weight:NSFontWeightRegular];
    _screenTool.image = [[NSImage imageWithSystemSymbolName:symbol
                                   accessibilityDescription:label]
        imageWithSymbolConfiguration:config];
    _screenTool.contentTintColor =
        _screenOff ? NSColor.controlAccentColor : NSColor.secondaryLabelColor;
    _screenTool.toolTip = label;
    _screenTool.accessibilityLabel = label;
}

// The device screen stays off while mirroring (like iPhone Mirroring), to
// save battery. The choice is remembered for the next connections.
- (void)setScreenOff:(BOOL)off {
    if (off == _screenOff) {
        return;
    }
    _screenOff = off;
    [prefs() setBool:off forKey:@"screenOff"];
    [self updateScreenTool];
    [_settings refresh];
    if (_hasFrame) {
        [self setDisplayPower:!off];
    }
}

- (void)toggleScreenOff:(id)sender {
    (void) sender;
    [self setScreenOff:!_screenOff];
}

/* Settings (see mirror_settings.m) */

- (void)showSettings:(id)sender {
    (void) sender;
    if (!_settings) {
        _settings = [[SCSettings alloc] initWithDelegate:self];
    }
    [_settings show];
}

- (void)settingsSetScreenOff:(BOOL)off {
    [self setScreenOff:off];
}

- (void)applyWindowLevel {
    NSWindowLevel level = [prefs() boolForKey:@"alwaysOnTop"]
                        ? NSFloatingWindowLevel : NSNormalWindowLevel;
    _statusWindow.level = level;
    if (_phoneWindow) {
        _phoneWindow.level = level;
    }
}

- (void)settingsChanged:(NSString *)key {
    if ([key isEqualToString:@"alwaysOnTop"]) {
        [self applyWindowLevel];
    } else if ([key isEqualToString:@"pauseAwdl"]) {
        [self updateAwdl];
    }
}

- (BOOL)settingsCanReconnect {
    return _controller && _hasFrame;
}

- (void)settingsReconnect {
    if (![self settingsCanReconnect]) {
        return;
    }
    // The session ends (see event_loop()), then sc_mirror_ui_wait_retry()
    // returns immediately
    _reconnectNow = YES;
    sc_push_event(SC_EVENT_RECONNECT);
}

- (NSInteger)settingsVisibleMaxSize {
    return self.visibleMaxSize;
}

- (NSImage *)settingsWallpaper {
    CGImageRef image = create_background(_wallpaperGrid ?: _lastGrid);
    if (!image) {
        return nil;
    }
    NSImage *result = [[NSImage alloc] initWithCGImage:image size:NSZeroSize];
    CGImageRelease(image);
    return result;
}

- (void)settingsDisconnect {
    [self pauseMirroring:tr(@"Disconnected from the settings.",
                            @"已在设置中断开连接。")];
}

- (NSString *)settingsSerial {
    return _controller && _hasFrame ? _serial : nil;
}

- (NSString *)settingsDeviceId {
    return _deviceId;
}

- (void)settingsConnect {
    if ([self settingsCanReconnect]) {
        [self settingsReconnect];
    } else {
        // Stop waiting in sc_mirror_ui_wait_retry()
        _paused = NO;
        _retry = YES;
    }
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    SEL action = item.action;
    if (action == @selector(toggleScreenOff:)) {
        item.state = _screenOff ? NSControlStateValueOn
                                : NSControlStateValueOff;
        return _controller && _hasFrame;
    }
    if (action == @selector(goBack:) || action == @selector(goHome:)
            || action == @selector(showRecents:)
            || action == @selector(showNotifications:)
            || action == @selector(chooseFilesToSend:)) {
        return _controller && _hasFrame;
    }
    return YES;
}

- (void)createMenus {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:tr(@"Phone", @"手机")];
    struct {
        NSString *title;
        SEL action;
        NSString *key;
    } items[] = {
        {tr(@"Actual Size", @"默认大小"), @selector(actualSize:), @"0"},
        {tr(@"Larger", @"放大"), @selector(larger:), @"+"},
        {tr(@"Smaller", @"缩小"), @selector(smaller:), @"-"},
        {nil, NULL, nil},
        {tr(@"Home Screen", @"主屏幕"), @selector(goHome:), @"1"},
        {tr(@"Recent Apps", @"最近任务"), @selector(showRecents:), @"2"},
        {tr(@"Back", @"返回"), @selector(goBack:), @"3"},
        {tr(@"Notifications", @"通知栏"), @selector(showNotifications:), @"4"},
        {nil, NULL, nil},
        {tr(@"Send Files to Phone…", @"发送文件到手机…"),
            @selector(chooseFilesToSend:), @"o"},
        {nil, NULL, nil},
        {tr(@"Phone Screen Off", @"手机熄屏"), @selector(toggleScreenOff:),
            @"l"},
    };
    for (size_t i = 0; i < sizeof(items) / sizeof(items[0]); ++i) {
        if (!items[i].title) {
            [menu addItem:NSMenuItem.separatorItem];
            continue;
        }
        NSMenuItem *item = [menu addItemWithTitle:items[i].title
                                           action:items[i].action
                                    keyEquivalent:items[i].key];
        item.target = self;
    }

    NSMenuItem *root = [[NSMenuItem alloc] init];
    root.submenu = menu;
    NSMenu *main = NSApp.mainMenu;
    if (!main) {
        main = [[NSMenu alloc] init];
        NSApp.mainMenu = main;
    }
    // After the application menu
    [main insertItem:root atIndex:MIN(1, main.numberOfItems)];

    // "Settings…" in the application menu (or in the "Phone" menu if there is
    // none)
    NSMenu *app_menu = main.numberOfItems > 1 && main.itemArray[0] != root
                     ? main.itemArray[0].submenu : nil;
    // SDL creates one which does nothing, but takes the shortcut
    for (NSMenuItem *item in app_menu.itemArray) {
        if (!item.action && [item.keyEquivalent isEqualToString:@","]) {
            item.title = tr(@"Settings…", @"设置…");
            item.target = self;
            item.action = @selector(showSettings:);
            return;
        }
    }
    NSMenuItem *settings = [[NSMenuItem alloc]
        initWithTitle:tr(@"Settings…", @"设置…")
               action:@selector(showSettings:)
        keyEquivalent:@","];
    settings.target = self;
    if (app_menu) {
        NSInteger index = app_menu.numberOfItems > 0 ? 1 : 0;
        if (index) {
            [app_menu insertItem:NSMenuItem.separatorItem atIndex:index];
        }
        [app_menu insertItem:settings atIndex:index + (index ? 1 : 0)];
    } else {
        [menu addItem:NSMenuItem.separatorItem];
        [menu addItem:settings];
    }
}

/* Session */

- (void)updateName:(NSString *)name {
    [prefs() setObject:name forKey:@"name"];
    if (_customTitle) {
        return;
    }
    _statusView.deviceName = name;
    if (!_hasFrame && _statusView.status == SCStatusConnecting) {
        [_statusView refresh];
    }
    if (_sdlWindow) {
        SDL_SetWindowTitle(_sdlWindow, name.UTF8String);
    }
}

@end

static SCMirrorUI *ui;

bool
sc_mirror_ui_init_bundle(void) {
    @autoreleasepool {
        NSBundle *bundle = NSBundle.mainBundle;
        NSString *server = [bundle pathForResource:@"scrcpy-server" ofType:nil];
        if (!bundle.bundleIdentifier || !server) {
            return false;
        }

        // Do not override the variables set explicitly
        setenv("SCRCPY_SERVER_PATH", server.fileSystemRepresentation, 0);
        setenv("SCRCPY_ICON_DIR", bundle.resourcePath.fileSystemRepresentation,
               0);

        // An application started from the Finder does not inherit the PATH of
        // the shell, so adb would not be found
        const char *path = getenv("PATH");
        NSString *new_path = [NSString
            stringWithFormat:@"%s:/opt/homebrew/bin:/usr/local/bin:%@/Library/"
                              "Android/sdk/platform-tools",
                             path ? path : "/usr/bin:/bin", NSHomeDirectory()];
        setenv("PATH", new_path.fileSystemRepresentation, 1);
        return true;
    }
}

static void
show_status_window(const char *title, SCStatus status) {
    @autoreleasepool {
        if (!ui) {
            ui = [[SCMirrorUI alloc] init];
        }
        ui->_customTitle = title ? @(title) : nil;
        ui->_retry = NO;
        ++ui->_failure;
        ui->_statusView.failedHint = nil;
        [ui showStatus:status];
        ui->_statusWindow.alphaValue = 1;
        if (!ui->_statusWindow.visible) {
            [ui->_statusWindow makeKeyAndOrderFront:nil];
            [NSApp activateIgnoringOtherApps:YES];
        }
        [ui showToolbar];
        [ui->_statusWindow invalidateShadow];
    }
}

void
sc_mirror_ui_connecting(const char *title) {
    show_status_window(title, SCStatusConnecting);
}

// Return true to connect, false to quit
static bool
wait_for_user(void) {
    while (!ui->_retry && !ui->_quit) {
        @autoreleasepool {
            // Do not dequeue, the event will be processed by SDL. The timeout is
            // necessary to handle Ctrl+c.
            [NSApp nextEventMatchingMask:NSEventMaskAny
                               untilDate:[NSDate dateWithTimeIntervalSinceNow:0.25]
                                  inMode:NSDefaultRunLoopMode
                                 dequeue:NO];
            SDL_PumpEvents();
        }
        // Discard any event from the previous session
        SDL_Event event;
        while (SDL_PeepEvents(&event, 1, SDL_GETEVENT, SDL_EVENT_FIRST,
                              SDL_EVENT_LAST) == 1) {
            if (event.type == SDL_EVENT_QUIT) {
                ui->_quit = YES;
            }
        }
    }

    return !ui->_quit;
}

bool
sc_mirror_ui_wait_start(const struct scrcpy_options *opts) {
    // As in scrcpy(), which will find the video subsystem already initialized
    sc_sdl_set_hints(opts->render_driver, opts->disable_screensaver);
    if (!SDL_Init(SDL_INIT_VIDEO)) {
        LOGE("Could not initialize SDL video: %s", SDL_GetError());
        return false;
    }

    show_status_window(opts->window_title, SCStatusReady);
    return wait_for_user();
}

void
sc_mirror_ui_resolve_video(struct scrcpy_options *opts) {
    @autoreleasepool {
        auto_max_size = 0;
        auto_bit_rate = NO;
        if (opts->max_size == SC_MIRROR_UI_AUTO_MAX_SIZE) {
            opts->max_size = saved_max_size();
            auto_max_size = opts->max_size;
        }
        if (opts->video_bit_rate == SC_MIRROR_UI_AUTO_BIT_RATE) {
            // 0 for the default value: the size of the device is not known yet
            opts->video_bit_rate = opts->max_size
                                 ? bit_rate_for(opts->max_size, saved_aspect())
                                 : 0;
            auto_bit_rate = YES;
        }
        fixed_bit_rate = opts->video_bit_rate ? opts->video_bit_rate
                                                 : DEFAULT_BIT_RATE;
        if (opts->max_fps
                && !strcmp(opts->max_fps, SC_MIRROR_UI_AUTO_MAX_FPS)) {
            // Slightly more than the refresh rate, otherwise a frame which is
            // a bit early is dropped by the encoder
            static char fps[16];
            snprintf(fps, sizeof(fps), "%ld",
                     lround(refresh_rate() * 1.1));
            opts->max_fps = fps;
        }
        LOGI("Video: max size %" PRIu16 ", %" PRIu32 " kbps, %s fps",
             opts->max_size, fixed_bit_rate / 1000,
             opts->max_fps ? opts->max_fps : "unlimited");
    }
}

void
sc_mirror_ui_set_device(const char *serial, const char *device_name) {
    @autoreleasepool {
        if (!ui) {
            return;
        }
        if (![ui->_serial isEqualToString:@(serial)]) {
            // Another device (its password is another one)
            ui->_deviceId = nil;
        }
        ui->_serial = @(serial);
        // Connect to the same device next time, even if there are several (see
        // sc_wireless_find_device())
        [prefs() setObject:ui->_serial forKey:@"device"];
        setup_companion(ui->_serial);
        // Left by a previous session which did not terminate properly
        [ui restoreImeSetting];

        // The model is not always user-friendly (e.g. "PLK110"). Until the name
        // chosen by the user is known, keep the previous one if it was
        // retrieved for the same model.
        NSString *model = @(device_name) ?: @"Android";
        if (![[prefs() stringForKey:@"model"] isEqualToString:model]) {
            [prefs() setObject:model forKey:@"model"];
            [ui updateName:model];
        } else {
            [ui updateName:[prefs() stringForKey:@"name"] ?: model];
        }

        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/env"];
        task.arguments = @[@(sc_adb_get_executable()), @"-s", @(serial),
                           @"shell", @"settings", @"get", @"global",
                           @"device_name"];
        NSPipe *pipe = [NSPipe pipe];
        task.standardOutput = pipe;
        task.standardError = NSFileHandle.fileHandleWithNullDevice;
        task.standardInput = NSFileHandle.fileHandleWithNullDevice;
        task.terminationHandler = ^(NSTask *t) {
            NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
            NSString *name = [[[NSString alloc] initWithData:data
                                                    encoding:NSUTF8StringEncoding]
                stringByTrimmingCharactersInSet:
                    NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (t.terminationStatus || !name.length || name.length > 64
                    || [name isEqualToString:@"null"]) {
                return;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                [ui updateName:name];
            });
        };
        NSError *error;
        if (![task launchAndReturnError:&error]) {
            LOGD("Could not get device name: %s",
                 error.localizedDescription.UTF8String);
        }
    }
}

void
sc_mirror_ui_attach(struct sc_screen *screen, SDL_Window *window,
                    struct sc_controller *controller) {
    @autoreleasepool {
        assert(ui);
        ui->_screen = screen;
        ui->_sdlWindow = window;
        ui->_phoneWindow = (__bridge NSWindow *) SDL_GetPointerProperty(
            SDL_GetWindowProperties(window),
            SDL_PROP_WINDOW_COCOA_WINDOW_POINTER, NULL);
        ui->_controller = controller;
        ui->_lastKeepAlive = 0;
        ui->_homePackage = nil;
        ui->_onHome = NO;
        ui->_wallpaperUpdated = NO;
        ui->_imeKeyboard = NO;
        ui->_windowShown = NO;
        ui->_hasFrame = NO;

        NSWindow *phone = ui->_phoneWindow;
        phone.opaque = NO;
        phone.backgroundColor = NSColor.clearColor;
        phone.hasShadow = NO;
        phone.animationBehavior = NSWindowAnimationBehaviorNone;
        NSView *view = phone.contentView;
        view.wantsLayer = YES;
        view.layer.masksToBounds = YES;
        view.layer.cornerCurve = kCACornerCurveContinuous;
        view.layer.borderColor =
            [NSColor colorWithWhite:0.5 alpha:0.6].CGColor;
        // Above the video, which is a sublayer
        SDL_SetWindowMinimumSize(window, MIN_HEIGHT / 3, MIN_HEIGHT / 3);
        [ui applyWindowLevel];
    }
}

void
sc_mirror_ui_show_window(SDL_Window *window, struct sc_size content_size) {
    @autoreleasepool {
        assert(ui && ui->_sdlWindow == window);
        ui->_aspect = (CGFloat) content_size.width / content_size.height;

        // Replace the status window, keeping its position
        NSRect old = ui->_statusWindow.frame;
        NSRect area = ui.visibleFrame;
        NSSize size = fit_size(ui->_aspect,
                               MAX(old.size.width, old.size.height), area);
        NSRect rect = NSMakeRect(round(NSMidX(old) - size.width / 2),
                                 round(NSMidY(old) - size.height / 2),
                                 size.width, size.height);
        rect = [ui constrain:rect into:area];
        [ui setPhoneFrame:rect];
        [ui->_statusWindow setFrame:rect display:YES];

        // The content is not ready yet, avoid flickering
        BOOL active = NSApp.active;
        ui->_phoneWindow.alphaValue = 0;
        SDL_ShowWindow(window);
        [ui updatePhoneCorners];
        [ui->_phoneWindow addChildWindow:ui->_statusWindow
                                 ordered:NSWindowAbove];
        if (active) {
            [ui->_phoneWindow makeKeyWindow];
        }
        ui->_windowShown = YES;
    }
}

void
sc_mirror_ui_resize(struct sc_size content_size) {
    @autoreleasepool {
        assert(ui && ui->_phoneWindow);
        ui->_aspect = (CGFloat) content_size.width / content_size.height;
        NSRect old = ui->_phoneWindow.frame;
        NSRect area = ui.visibleFrame;
        // Not the current size, which may have been reduced to fit in the
        // screen in the other orientation
        CGFloat length = ui->_hasFrame ? preferred_length()
                                       : MAX(old.size.width, old.size.height);
        NSSize size = fit_size(ui->_aspect, length, area);
        NSRect rect = NSMakeRect(round(NSMidX(old) - size.width / 2),
                                 round(NSMidY(old) - size.height / 2),
                                 size.width, size.height);
        [ui setPhoneFrame:[ui constrain:rect into:area]];
    }
}

void
sc_mirror_ui_on_frame(void) {
    if (!ui || ui->_hasFrame) {
        return;
    }
    @autoreleasepool {
        ui->_hasFrame = YES;
        ui->_paused = NO;
        [ui noteActivity];
        [ui updateAwdl];
        [ui startLockWatch];
        [ui->_settings connectionChanged];
        for (SCToolButton *tool in ui->_tools) {
            tool.enabled = ui->_controller != NULL;
        }
        if (ui->_screenOff) {
            [ui setDisplayPower:NO];
        }
        BOOL toolbar = ui->_toolbarVisible;

        SCStatusWindow *status = ui->_statusWindow;
        NSWindow *phone = ui->_phoneWindow;
        phone.alphaValue = 1;
        [phone invalidateShadow];
        // The two windows have the same shape, do not cast a double shadow
        status.hasShadow = NO;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = reduce_motion() ? 0 : 0.4;
            status.animator.alphaValue = 0;
        } completionHandler:^{
            // A new status may have been displayed in the meantime
            if (ui->_hasFrame) {
                [phone removeChildWindow:status];
                [status orderOut:nil];
            }
        }];
        (void) toolbar;
        [ui showToolbar];
        [ui saveGeometry];
    }
}

void
sc_mirror_ui_detach(const AVFrame *last_frame, bool keep_open) {
    @autoreleasepool {
        if (!ui || !ui->_sdlWindow) {
            return;
        }
        SCStatusWindow *status = ui->_statusWindow;
        NSWindow *phone = ui->_phoneWindow;

        if (ui->_hasFrame) {
            [ui saveGeometry];
            NSData *grid = grid_from_frame(last_frame);
            if (grid) {
                ui->_lastGrid = grid;
                // Until the home screen has been seen (see checkHome:)
                if (is_colorful(grid)
                        && ![prefs() boolForKey:@"colorsFromHome"]) {
                    ui->_wallpaperGrid = grid;
                    [prefs() setObject:grid forKey:@"colors"];
                }
            }

            if (keep_open) {
                if (SDL_GetWindowFlags(ui->_sdlWindow) & SDL_WINDOW_FULLSCREEN) {
                    SDL_SetWindowFullscreen(ui->_sdlWindow, false);
                    SDL_SyncWindow(ui->_sdlWindow);
                }
                if (phone.miniaturized) {
                    [status setFrame:[ui initialFrame] display:NO];
                } else {
                    [status setFrame:phone.frame display:NO];
                }
                [ui showStatus:SCStatusLost];
                status.alphaValue = 0;
                status.hasShadow = NO;
                [phone addChildWindow:status ordered:NSWindowAbove];
                [NSAnimationContext
                    runAnimationGroup:^(NSAnimationContext *context) {
                    context.duration = reduce_motion() ? 0 : 0.35;
                    status.animator.alphaValue = 1;
                }];
                run_for(0.4);
            }
        }

        BOOL toolbar = ui->_toolbarVisible;
        ui->_toolbarVisible = NO;
        [ui->_toolbar.parentWindow removeChildWindow:ui->_toolbar];
        [ui->_toolbar orderOut:nil];

        // A child window would be hidden along with the SDL window
        [phone removeChildWindow:status];
        if (ui->_imeKeyboard) {
            // The keyboard is destroyed along with the server
            [ui restoreImeSetting];
        }
        ui->_controller = NULL;
        ui->_imeKeyboard = NO;
        ui->_dragOut = SCDragOutNone;
        ui->_pressInside = NO;
        ui->_dropFiles = nil;
        ui->_swiping = NO;
        ui->_screen = NULL;
        [ui hideToast];
        [ui stopLockWatch];
        [ui->_settings connectionChanged];
        ui->_windowShown = NO;
        ui->_hasFrame = NO;
        [ui updateAwdl];
        ui->_sdlWindow = NULL;
        ui->_phoneWindow = nil;

        if (keep_open) {
            status.alphaValue = 1;
            BOOL active = NSApp.active;
            [status orderFront:nil];
            if (active) {
                [status makeKeyWindow];
            }
            [status invalidateShadow];
            (void) toolbar;
            [ui showToolbar];
        } else {
            [status orderOut:nil];
        }
    }
}

// Like "Copy photo" in Google Photos: the copied content is put in the Mac
// clipboard, as a file (for the Finder) and as an image (for the other apps)
void
sc_mirror_ui_device_clipboard_file(const char *info) {
    @autoreleasepool {
        if (!ui || !ui->_serial) {
            return;
        }
        NSArray<NSString *> *columns =
            [@(info) componentsSeparatedByString:@"\t"];
        if (columns.count < 3 || ![columns[1] length]) {
            return;
        }
        NSString *remote = columns[0];
        NSString *name = [columns[1] lastPathComponent];
        UTType *type = [UTType typeWithMIMEType:columns[2]]
                    ?: [UTType typeWithFilenameExtension:name.pathExtension];
        NSString *adb = @(sc_adb_get_executable());
        NSString *serial = ui->_serial;

        NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *caches = [fm URLsForDirectory:NSCachesDirectory
                                   inDomains:NSUserDomainMask].firstObject;
        NSURL *root = [caches URLByAppendingPathComponent:
                          @"local.scrcpy.mirroring/Clipboard" isDirectory:YES];
        NSURL *dir = [root URLByAppendingPathComponent:NSUUID.UUID.UUIDString
                                           isDirectory:YES];
        NSURL *url = [dir URLByAppendingPathComponent:name];
        LOGI("Device clipboard: %s", name.UTF8String);

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            // Only the last copy is kept (the clipboard may reference it)
            [fm removeItemAtURL:root error:NULL];
            [fm createDirectoryAtURL:dir withIntermediateDirectories:YES
                          attributes:nil error:NULL];
            BOOL ok = run_adb(adb, @[@"-s", serial, @"pull", remote, url.path])
                   != nil;
            run_adb(adb, @[@"-s", serial, @"shell", @"rm", @"-f", remote]);
            if (!ok) {
                LOGW("Could not pull %s", remote.UTF8String);
                return;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
                [item setString:url.absoluteString
                        forType:NSPasteboardTypeFileURL];
                if ([type conformsToType:UTTypeImage]) {
                    NSData *data = [NSData dataWithContentsOfURL:url];
                    if (data) {
                        [item setData:data forType:type.identifier];
                    }
                    SCImageProvider *provider = [[SCImageProvider alloc] init];
                    provider.url = url;
                    [item setDataProvider:provider
                                 forTypes:@[NSPasteboardTypeTIFF]];
                }
                NSPasteboard *pasteboard = NSPasteboard.generalPasteboard;
                [pasteboard clearContents];
                [pasteboard writeObjects:@[item]];
                LOGI("Device clipboard copied: %s", name.UTF8String);
            });
        });
    }
}

bool
sc_mirror_ui_wait_retry(bool was_connected) {
    if (!ui) {
        // The failure occurred before the window was created
        return false;
    }

    if (ui->_reconnectNow) {
        ui->_reconnectNow = NO;
        return true;
    }

    ui->_retry = NO;
    ui->_quit = NO;
    @autoreleasepool {
        [ui->_settings refresh];
        [ui showStatus:was_connected ? SCStatusLost : SCStatusFailed];
        if (ui->_statusView.status == SCStatusFailed) {
            [ui diagnoseFailure];
        }
        if (!ui->_statusWindow.visible) {
            [ui->_statusWindow orderFront:nil];
        }
        [ui showToolbar];
    }

    return wait_for_user();
}

void
sc_mirror_ui_drop_file(const char *path, struct sc_position position) {
    @autoreleasepool {
        if (!ui || !ui->_controller) {
            return;
        }
        if (!ui->_dropFiles) {
            ui->_dropFiles = [NSMutableArray array];
        }
        [ui->_dropFiles addObject:@(path)];
        ui->_dropPosition = position;
    }
}

void
sc_mirror_ui_drop_complete(void) {
    @autoreleasepool {
        if (!ui) {
            return;
        }
        NSArray<NSString *> *files = ui->_dropFiles;
        ui->_dropFiles = nil;
        if (files.count) {
            [ui sendFiles:files position:ui->_dropPosition];
        }
    }
}
