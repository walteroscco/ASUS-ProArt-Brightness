// ProArt Brightness: hardware (DDC/CI) brightness for external monitors on Apple Silicon Macs.
// The way a display is matched to its DDC channel follows m1ddc,
// Copyright (c) 2021 waydabber, MIT License: https://github.com/waydabber/m1ddc
#import <Cocoa/Cocoa.h>
#import <IOKit/IOKitLib.h>
#import <QuartzCore/QuartzCore.h>
#import <ServiceManagement/ServiceManagement.h>
#include <dlfcn.h>
#include <unistd.h>
#include "ddc.h"
#include "snap.h"

// Private Apple interfaces. macOS has no public way to send DDC on Apple Silicon.
extern CFTypeRef IOAVServiceCreateWithService(CFAllocatorRef allocator, io_service_t service);
extern IOReturn IOAVServiceReadI2C(CFTypeRef service, uint32_t chip, uint32_t offset, void *buf, uint32_t size);
extern IOReturn IOAVServiceWriteI2C(CFTypeRef service, uint32_t chip, uint32_t offset, void *buf, uint32_t size);
extern CFDictionaryRef CoreDisplay_DisplayCreateInfoDictionary(CGDirectDisplayID display);

static NSString *const kVersion = @"1.9";
static const uint32_t kASUSVendor = 0x06B3;  // "AUS" in EDID

#pragma mark - Monitor

@interface Monitor : NSObject
@property (nonatomic) CGDirectDisplayID displayID;
@property (nonatomic, copy) NSString *name;
@property (nonatomic) int number;
@property (nonatomic) BOOL isASUS;
@property (nonatomic, strong) id service;   // IOAVServiceRef, nil if there is no DDC channel
@property (nonatomic) uint32_t chip;
@property (nonatomic) int maxValue;         // 0 until the monitor has answered
@property (nonatomic) int percent;
@property (nonatomic, copy) NSString *problem;
@property (nonatomic) BOOL writing;
@property (nonatomic) int generation;
@end

@implementation Monitor

- (BOOL)send:(uint8_t *)packet length:(int)length {
    BOOL ok = NO;
    for (int i = 0; i < 2; i++) {
        usleep(10000);
        ok = IOAVServiceWriteI2C((__bridge CFTypeRef)self.service, self.chip, DDC_HOST, packet, (uint32_t)length) == kIOReturnSuccess;
        if (!ok) break;
    }
    return ok;
}

// Blocking. Call from the DDC queue only.
- (BOOL)readCurrent:(int *)current max:(int *)max {
    if (!self.service) return NO;
    for (int attempt = 0; attempt < 5; attempt++) {
        uint8_t request[8], reply[12] = {0};
        int length = ddc_read_request(request, DDC_BRIGHTNESS);
        if ([self send:request length:length]) {
            usleep(50000);
            if (IOAVServiceReadI2C((__bridge CFTypeRef)self.service, self.chip, DDC_HOST, reply, sizeof reply) == kIOReturnSuccess &&
                ddc_parse_reply(reply, DDC_BRIGHTNESS, current, max)) return YES;
        }
        usleep(50000);
    }
    return NO;
}

// Blocking. Call from the DDC queue only.
- (BOOL)writePercent:(int)percent max:(int)max {
    if (!self.service) return NO;
    uint8_t packet[8];
    int length = ddc_write_request(packet, DDC_BRIGHTNESS, ddc_from_percent(percent, max));
    for (int attempt = 0; attempt < 3; attempt++) {
        if ([self send:packet length:length]) return YES;
        usleep(50000);
    }
    return NO;
}
@end

#pragma mark - Finding the monitors

static NSScreen *ScreenFor(CGDirectDisplayID displayID) {
    for (NSScreen *screen in [NSScreen screens])
        if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == displayID) return screen;
    return nil;
}

static BOOL IsExternal(io_service_t proxy) {
    id location = CFBridgingRelease(IORegistryEntryCreateCFProperty(proxy, CFSTR("Location"), kCFAllocatorDefault, 0));
    return [location isKindOfClass:[NSString class]] && [location isEqualToString:@"External"];
}

// Built-in HDMI ports on some Macs go through a converter chip that uses another address.
static BOOL IsHDMIConverter(io_service_t proxy) {
    io_registry_entry_t parent = 0;
    if (IORegistryEntryGetParentEntry(proxy, kIOServicePlane, &parent) != KERN_SUCCESS) return NO;
    id cls = CFBridgingRelease(IORegistryEntryCreateCFProperty(parent, CFSTR("EPICProviderClass"), kCFAllocatorDefault, 0));
    IOObjectRelease(parent);
    return [cls isKindOfClass:[NSString class]] && [cls isEqualToString:@"AppleDCPMCDP29XX"];
}

static void AttachDDC(Monitor *monitor, NSString *ioLocation) {
    io_registry_entry_t adapter = IORegistryEntryCopyFromPath(kIOMainPortDefault, (__bridge CFStringRef)ioLocation);
    if (!adapter) return;
    uint64_t wanted = 0;
    kern_return_t result = IORegistryEntryGetRegistryEntryID(adapter, &wanted);
    IOObjectRelease(adapter);
    if (result != KERN_SUCCESS) return;

    io_iterator_t iterator = 0;
    if (IORegistryEntryCreateIterator(IORegistryGetRootEntry(kIOMainPortDefault), kIOServicePlane,
                                      kIORegistryIterateRecursively, &iterator) != KERN_SUCCESS) return;
    BOOL ours = NO;
    io_service_t entry;
    while (!monitor.service && (entry = IOIteratorNext(iterator))) {
        io_name_t name = "";
        IORegistryEntryGetName(entry, name);
        if (IOObjectConformsTo(entry, "IOMobileFramebuffer")) {
            uint64_t entryID = 0;
            ours = IORegistryEntryGetRegistryEntryID(entry, &entryID) == KERN_SUCCESS && entryID == wanted;
        } else if (ours && strcmp(name, "DCPAVServiceProxy") == 0 && IsExternal(entry)) {
            monitor.service = CFBridgingRelease(IOAVServiceCreateWithService(kCFAllocatorDefault, entry));
            monitor.chip = IsHDMIConverter(entry) ? 0xB7 : 0x37;
        }
        IOObjectRelease(entry);
    }
    IOObjectRelease(iterator);
}

static NSArray<Monitor *> *FindMonitors(void) {
    CGDirectDisplayID ids[16];
    uint32_t count = 0;
    CGGetOnlineDisplayList(16, ids, &count);
    NSMutableArray<Monitor *> *found = [NSMutableArray array];
    for (uint32_t i = 0; i < count; i++) {
        if (CGDisplayIsBuiltin(ids[i])) continue;
        NSDictionary *info = CFBridgingRelease(CoreDisplay_DisplayCreateInfoDictionary(ids[i]));
        NSString *location = info[@"IODisplayLocation"];
        if (![location isKindOfClass:[NSString class]]) continue;  // AirPlay, Sidecar, virtual
        Monitor *monitor = [Monitor new];
        monitor.displayID = ids[i];
        monitor.isASUS = CGDisplayVendorNumber(ids[i]) == kASUSVendor;
        NSString *name = ScreenFor(ids[i]).localizedName;
        if (!name) {
            id names = info[@"DisplayProductName"];
            if ([names isKindOfClass:[NSDictionary class]]) name = [[names allValues] firstObject];
        }
        // macOS adds its own "(1)" and "(2)" to identical monitors, which clashes with the numbers used here.
        NSRange suffix = name ? [name rangeOfString:@" \\([0-9]+\\)$" options:NSRegularExpressionSearch] : NSMakeRange(NSNotFound, 0);
        if (suffix.location != NSNotFound) name = [name substringToIndex:suffix.location];
        monitor.name = name ? name : @"External monitor";
        AttachDDC(monitor, location);
        [found addObject:monitor];
    }
    // ASUS first, then left to right as arranged in System Settings.
    [found sortUsingComparator:^NSComparisonResult(Monitor *a, Monitor *b) {
        if (a.isASUS != b.isASUS) return a.isASUS ? NSOrderedAscending : NSOrderedDescending;
        CGFloat ax = CGDisplayBounds(a.displayID).origin.x, bx = CGDisplayBounds(b.displayID).origin.x;
        return ax < bx ? NSOrderedAscending : ax > bx ? NSOrderedDescending : NSOrderedSame;
    }];
    int number = 1;
    for (Monitor *monitor in found) monitor.number = number++;
    return found;
}

#pragma mark - One monitor's row

@interface MonitorRow : NSStackView
@property (nonatomic, strong) Monitor *monitor;
@property (nonatomic, strong) NSSlider *slider;
@property (nonatomic, strong) NSTextField *value;
@property (nonatomic, strong) NSTextField *note;
- (void)refresh;
@end

// Same size as a medium macOS desktop widget.
static const CGFloat kWidgetWidth = 344, kWidgetHeight = 164, kCorner = 28;
static const CGFloat kWidth = kWidgetWidth - 36;

static NSImageView *Symbol(NSString *name, NSString *description) {
    NSImageView *view = [NSImageView imageViewWithImage:[NSImage imageWithSystemSymbolName:name accessibilityDescription:description]];
    view.contentTintColor = [NSColor secondaryLabelColor];
    return view;
}

@implementation MonitorRow
- (instancetype)initWithMonitor:(Monitor *)monitor target:(id)target action:(SEL)action {
    if (!(self = [super initWithFrame:NSZeroRect])) return nil;
    self.monitor = monitor;
    self.orientation = NSUserInterfaceLayoutOrientationVertical;
    self.alignment = NSLayoutAttributeLeading;
    self.spacing = 2;

    NSTextField *name = [NSTextField labelWithString:[NSString stringWithFormat:@"%d  %@", monitor.number, monitor.name]];
    name.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    name.lineBreakMode = NSLineBreakByTruncatingTail;
    [name setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [name setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    self.value = [NSTextField labelWithString:@""];
    self.value.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightSemibold];
    NSStackView *header = [NSStackView stackViewWithViews:@[name, self.value]];

    self.slider = [NSSlider sliderWithValue:0 minValue:0 maxValue:100 target:target action:action];
    self.slider.continuous = YES;
    self.slider.tag = monitor.number;
    [self.slider setAccessibilityLabel:[NSString stringWithFormat:@"Brightness of monitor %d, %@", monitor.number, monitor.name]];
    NSStackView *control = [NSStackView stackViewWithViews:@[Symbol(@"sun.min", @"Dimmer"), self.slider, Symbol(@"sun.max", @"Brighter")]];

    self.note = [NSTextField wrappingLabelWithString:@""];
    self.note.font = [NSFont systemFontOfSize:11];
    self.note.textColor = [NSColor secondaryLabelColor];
    self.note.preferredMaxLayoutWidth = kWidth;

    for (NSView *view in @[header, control, self.note]) {
        [self addArrangedSubview:view];
        [view.widthAnchor constraintEqualToConstant:kWidth].active = YES;
    }
    [self refresh];
    return self;
}

- (void)refresh {
    Monitor *m = self.monitor;
    self.slider.enabled = m.maxValue > 0;
    if (m.maxValue > 0) self.slider.intValue = m.percent;
    self.value.stringValue = m.maxValue > 0 ? [NSString stringWithFormat:@"%d%%", m.percent] : (m.problem ? @"" : @"Reading…");
    self.note.stringValue = m.problem ? m.problem : @"";
    self.note.hidden = m.problem == nil;
}
@end

#pragma mark - Widget look

@interface WidgetPanel : NSPanel
@end
@implementation WidgetPanel
- (BOOL)canBecomeKeyWindow { return YES; }
@end

// Apple's rounded corner eases into the straight edges instead of being a plain quarter circle.
static NSBezierPath *WidgetShape(NSRect box, CGFloat radius) {
    static const CGFloat c[10][2] = {  // distance along one edge and in from the other, for a radius of 1
        {0, 1.52866483}, {0, 1.08849296}, {0, 0.86840694}, {0.07491139, 0.63149379},
        {0.16905956, 0.37282383}, {0.37282383, 0.16905956}, {0.63149379, 0.07491139},
        {0.86840694, 0}, {1.08849296, 0}, {1.52866483, 0}};
    NSBezierPath *path = [NSBezierPath bezierPath];
    for (int corner = 0; corner < 4; corner++) {
        // Bottom left, bottom right, top right, top left. Every other corner runs through the points backwards.
        BOOL right = corner == 1 || corner == 2, up = corner >= 2, reversed = corner % 2 == 1;
        NSPoint p[10];
        for (int i = 0; i < 10; i++) {
            const CGFloat *from = c[reversed ? 9 - i : i];
            p[i] = NSMakePoint(right ? NSMaxX(box) - from[0] * radius : NSMinX(box) + from[0] * radius,
                               up ? NSMaxY(box) - from[1] * radius : NSMinY(box) + from[1] * radius);
        }
        if (corner == 0) [path moveToPoint:p[0]];
        else [path lineToPoint:p[0]];
        for (int i = 1; i < 10; i += 3) [path curveToPoint:p[i + 2] controlPoint1:p[i] controlPoint2:p[i + 1]];
    }
    [path closePath];
    return path;
}

// The see-through look macOS gives its own widgets, measured from screenshots of them. It is not plain
// transparency: the wallpaper is blurred, its brightness is evened out, and its color is mostly kept.
typedef struct { float m[20]; } ColorMatrix;  // same layout as CAColorMatrix: R, G, B, A rows of r g b a bias
@interface NSValue (PrivateColorMatrix)
+ (NSValue *)valueWithCAColorMatrix:(ColorMatrix)matrix;
@end

@interface GlassView : NSView
+ (instancetype)glassWithFrame:(NSRect)frame;  // nil if this macOS lacks the private pieces
@end
@implementation GlassView
- (NSView *)hitTest:(NSPoint)point { (void)point; return nil; }

// Every layer is kept at exactly the widget's size, so all four rounded corners land on its corners.
- (void)fitLayers {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (CALayer *layer in self.layer.sublayers)
        layer.frame = CGRectMake(0, 0, self.bounds.size.width, self.bounds.size.height);
    [CATransaction commit];
}
- (void)setFrameSize:(NSSize)size {
    [super setFrameSize:size];
    [self fitLayers];
}
- (void)layout {
    [super layout];
    [self fitLayers];
}

+ (id)filter:(NSString *)type {
    Class filterClass = NSClassFromString(@"CAFilter");
    SEL make = NSSelectorFromString(@"filterWithType:");
    if (![filterClass respondsToSelector:make]) return nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    return [filterClass performSelector:make withObject:type];
#pragma clang diagnostic pop
}

+ (instancetype)glassWithFrame:(NSRect)frame {
    Class backdropClass = NSClassFromString(@"CABackdropLayer");
    id blur = [self filter:@"gaussianBlur"], color = [self filter:@"colorMatrix"];
    if (!backdropClass || !blur || !color || ![NSValue respondsToSelector:@selector(valueWithCAColorMatrix:)]) return nil;

    const float chroma = 0.743f, brightness = 0.258f, lift = 0.020f, k = brightness - chroma;
    const float r = 0.2126f * k, g = 0.7152f * k, b = 0.0722f * k;
    ColorMatrix matrix = {{ chroma + r, g, b, 0, lift,
                            r, chroma + g, b, 0, lift,
                            r, g, chroma + b, 0, lift,
                            0, 0, 0, 1, 0 }};
    CALayer *backdrop = [backdropClass layer];
    @try {
        [blur setValue:@8 forKey:@"inputRadius"];
        [blur setValue:@(1) forKey:@"inputNormalizeEdges"];  // without this the effect fades out near the edges
        [color setValue:[NSValue valueWithCAColorMatrix:matrix] forKey:@"inputColorMatrix"];
        [backdrop setValue:@(1) forKey:@"windowServerAware"];  // look through the window at what is behind it
        backdrop.filters = @[blur, color];
    } @catch (NSException *exception) {
        return nil;
    }
    GlassView *view = [[self alloc] initWithFrame:frame];
    CALayer *root = [CALayer layer], *veil = [CALayer layer];
    root.cornerRadius = kCorner;
    root.cornerCurve = kCACornerCurveContinuous;
    root.masksToBounds = YES;
    veil.backgroundColor = [NSColor colorWithWhite:1 alpha:0.063].CGColor;
    veil.borderColor = [NSColor colorWithWhite:1 alpha:0.30].CGColor;
    veil.borderWidth = 0.5;
    for (CALayer *layer in @[backdrop, veil]) {
        layer.cornerRadius = kCorner;
        layer.cornerCurve = kCACornerCurveContinuous;
        [root addSublayer:layer];
    }
    backdrop.masksToBounds = YES;
    root.frame = CGRectMake(0, 0, frame.size.width, frame.size.height);
    view.layer = root;
    view.wantsLayer = YES;
    [view fitLayers];
    view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    return view;
}
@end

@interface WidgetView : NSView
@property (nonatomic, strong) GlassView *glass;
@property (nonatomic, copy) void (^dragged)(BOOL started, BOOL ended);
@property (nonatomic) BOOL dragging;
@property (nonatomic) NSPoint dragStart, originStart;
@property (nonatomic) BOOL simple;  // plain darkening instead of the measured look
@property (nonatomic, copy) NSMenu *(^makeMenu)(void);
@property (nonatomic) BOOL faded;
@end
@implementation WidgetView
- (void)setFaded:(BOOL)faded {
    _faded = faded;
    self.glass.hidden = !faded || self.simple;
    self.needsDisplay = YES;
}
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }

// Everything except the sliders and buttons is a handle for dragging.
- (NSView *)hitTest:(NSPoint)point {
    NSView *hit = [super hitTest:point];
    return !hit || [hit isKindOfClass:[NSSlider class]] || [hit isKindOfClass:[NSButton class]] ? hit : self;
}
- (void)mouseDown:(NSEvent *)event {
    (void)event;
    self.dragStart = [NSEvent mouseLocation];
    self.originStart = self.window.frame.origin;
    self.dragging = NO;
}
- (void)mouseDragged:(NSEvent *)event {
    (void)event;
    NSPoint mouse = [NSEvent mouseLocation];
    CGFloat dx = mouse.x - self.dragStart.x, dy = mouse.y - self.dragStart.y;
    if (!self.dragging && hypot(dx, dy) < 4) return;
    BOOL first = !self.dragging;
    self.dragging = YES;
    [self.window setFrameOrigin:NSMakePoint(self.originStart.x + dx, self.originStart.y + dy)];
    if (self.dragged) self.dragged(first, NO);
}
- (void)mouseUp:(NSEvent *)event {
    (void)event;
    if (!self.dragging) return;
    self.dragging = NO;
    if (self.dragged) self.dragged(NO, YES);
}
- (NSMenu *)menuForEvent:(NSEvent *)event {
    (void)event;
    return self.makeMenu ? self.makeMenu() : nil;
}
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    self.needsDisplay = YES;
}
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    BOOL dark = [[self.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]]
                 isEqualToString:NSAppearanceNameDarkAqua];
    NSBezierPath *shape = WidgetShape(NSInsetRect(self.bounds, 0.5, 0.5), kCorner);
    if (self.faded && self.glass && !self.simple) return;  // the glass draws everything
    if (self.faded) {
        // The window itself is clear, so this simply darkens the wallpaper behind it.
        [[NSColor colorWithWhite:0 alpha:0.52] setFill];
        [shape fill];
        [[NSColor colorWithWhite:1 alpha:0.16] setStroke];
        [shape stroke];
        return;
    }
    NSGradient *fill = [[NSGradient alloc] initWithStartingColor:[NSColor colorWithWhite:dark ? 0.27 : 1.0 alpha:1]
                                                     endingColor:[NSColor colorWithWhite:dark ? 0.17 : 0.96 alpha:1]];
    [fill drawInBezierPath:shape angle:-90];
    [[NSColor colorWithWhite:dark ? 1 : 0 alpha:dark ? 0.22 : 0.10] setStroke];
    shape.lineWidth = 1;
    [shape stroke];
}
@end

// The outline that shows where the widget will land.
static const CGFloat kOutline = 6;
@interface OutlineView : NSView
@end
@implementation OutlineView
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSBezierPath *path = WidgetShape(NSInsetRect(self.bounds, 1.5, 1.5), kCorner + kOutline - 1.5);
    path.lineWidth = 3;
    [[NSColor colorWithWhite:1 alpha:0.5] setStroke];
    [path stroke];
}
@end

// Blurs whatever is behind a window. A private call, so it is looked up at run time: without it the
// widget is still see-through, only sharper.
static void SetBlur(NSWindow *window, int radius) {
    int (*connection)(void) = (int (*)(void))dlsym(RTLD_DEFAULT, "CGSMainConnectionID");
    int (*blur)(int, int, int) = (int (*)(int, int, int))dlsym(RTLD_DEFAULT, "CGSSetWindowBackgroundBlurRadius");
    if (connection && blur && window.windowNumber > 0) blur(connection(), (int)window.windowNumber, radius);
}

#pragma mark - What has the focus

static BOOL FinderIsActive(void) {
    return [[NSWorkspace sharedWorkspace].frontmostApplication.bundleIdentifier isEqualToString:@"com.apple.finder"];
}

static NSArray<NSDictionary *> *WindowsOnScreen(void) {  // front to back
    return CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
}

static BOOL FinderHasWindows(void) {
    pid_t finder = [NSWorkspace sharedWorkspace].frontmostApplication.processIdentifier;  // only asked while Finder is active
    for (NSDictionary *window in WindowsOnScreen())
        if ([window[(__bridge id)kCGWindowOwnerPID] intValue] == finder && [window[(__bridge id)kCGWindowLayer] intValue] == 0) return YES;
    return NO;
}

// Other widgets on the desktop, in Cocoa coordinates. macOS gives out window positions without any permission.
static int OtherWidgets(SnapBox *boxes, int max) {
    static const CGFloat sizes[] = {164, 344, 704};  // small, medium or large, extra large
    CGFloat top = NSMaxY([NSScreen screens].firstObject.frame);
    pid_t me = getpid();
    int count = 0;
    for (NSDictionary *window in WindowsOnScreen()) {
        pid_t owner = [window[(__bridge id)kCGWindowOwnerPID] intValue];
        if (owner == me || [window[(__bridge id)kCGWindowLayer] intValue] >= 0 || [window[(__bridge id)kCGWindowAlpha] doubleValue] <= 0) continue;
        CGRect rect;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)window[(__bridge id)kCGWindowBounds], &rect)) continue;
        if (rect.size.width < 120 || rect.size.width > 780 || rect.size.height < 120 || rect.size.height > 780) continue;
        if ([[NSRunningApplication runningApplicationWithProcessIdentifier:owner].bundleIdentifier isEqualToString:@"com.apple.finder"]) continue;
        // A window can be larger than the widget drawn in it, to leave room for a shadow.
        CGFloat width = rect.size.width, height = rect.size.height;
        for (int i = 0; i < 3; i++) {
            if (rect.size.width - sizes[i] > 3 && rect.size.width - sizes[i] < 70) width = sizes[i];
            if (rect.size.height - sizes[i] > 3 && rect.size.height - sizes[i] < 70) height = sizes[i];
        }
        if (count == max) break;
        boxes[count++] = (SnapBox){ rect.origin.x + (rect.size.width - width) / 2,
                                top - rect.origin.y - (rect.size.height + height) / 2, width, height };
    }
    return count;
}

// A click on the desktop can make Finder active, and a click on a widget can make the widget host active.
static BOOL DesktopAppIsActive(void) {
    NSRunningApplication *front = [NSWorkspace sharedWorkspace].frontmostApplication;
    return FinderIsActive() || front.processIdentifier == getpid() || [front.bundleIdentifier isEqualToString:@"com.apple.notificationcenterui"];
}

// Desktop, icons and wallpaper windows have negative layers. The Dock and menu bar start at 20.
static BOOL PointIsOnDesktop(CGPoint point) {
    for (NSDictionary *window in WindowsOnScreen()) {
        int layer = [window[(__bridge id)kCGWindowLayer] intValue];
        if (layer >= 20 || [window[(__bridge id)kCGWindowAlpha] doubleValue] <= 0) continue;
        CGRect bounds;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)window[(__bridge id)kCGWindowBounds], &bounds)) continue;
        if (CGRectContainsPoint(bounds, point)) return layer < 0;
    }
    return YES;
}

#pragma mark - App

@interface App : NSObject <NSApplicationDelegate>
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) NSStackView *content;
@property (nonatomic, strong) WidgetView *background;
@property (nonatomic) BOOL desktopFocused;  // the desktop, not a Finder window
@property (nonatomic) NSTimeInterval lastClick;
@property (nonatomic) pid_t frontApp;
@property (nonatomic, strong) NSTimer *focusTimer;
@property (nonatomic, strong) id clickMonitor, releaseMonitor;
@property (nonatomic, strong) NSWindow *outline;
@property (nonatomic) BOOL lifted;  // temporarily above other windows
@property (nonatomic, strong) NSButton *together;
@property (nonatomic, strong) NSArray<Monitor *> *monitors;
@property (nonatomic, strong) NSMutableArray<MonitorRow *> *rows;
@property (nonatomic, strong) NSMutableArray<NSWindow *> *badges;
@property (nonatomic, strong) dispatch_queue_t queue;
@end

@implementation App

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{@"together": @YES, @"float": @NO, @"visible": @YES}];
    self.queue = dispatch_queue_create("ddc", DISPATCH_QUEUE_SERIAL);
    self.badges = [NSMutableArray array];

    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
    NSStatusBarButton *button = self.statusItem.button;
    button.image = [NSImage imageWithSystemSymbolName:@"sun.max" accessibilityDescription:@"Monitor brightness"];
    button.toolTip = @"Monitor brightness. Right-click for options.";
    button.target = self;
    button.action = @selector(statusClicked:);
    [button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];

    [self buildPanel];
    [self rescan];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(displaysChanged:)
        name:NSApplicationDidChangeScreenParametersNotification object:nil];
    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self selector:@selector(displaysChanged:)
        name:NSWorkspaceDidWakeNotification object:nil];
    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self selector:@selector(activeAppChanged:)
        name:NSWorkspaceDidActivateApplicationNotification object:nil];
    __weak App *weakSelf = self;
    // The active app is also checked four times a second, in case a notification is early or missed.
    self.focusTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) {
        (void)timer;
        App *app = weakSelf;
        if ([NSWorkspace sharedWorkspace].frontmostApplication.processIdentifier != app.frontApp) [app activeAppChanged:nil];
    }];
    self.focusTimer.tolerance = 0.1;
    self.clickMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown
        handler:^(NSEvent *event) { [weakSelf clickedElsewhere:event]; }];
    // When the desktop is in use, a released mouse may have just dropped another widget here.
    self.releaseMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseUp handler:^(NSEvent *event) {
        (void)event;
        if (weakSelf.desktopFocused) [weakSelf makeRoomSoon];
    }];
    [self makeRoomSoon];
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"visible"]) [self.panel orderFrontRegardless];
    [self matchSystemWidgets];  // the blur needs the window to be on screen
}

// Opening the app again brings the widget forward.
- (BOOL)applicationShouldHandleReopen:(NSApplication *)application hasVisibleWindows:(BOOL)visible {
    (void)application; (void)visible;
    [self showLifted:YES];
    return NO;
}

- (void)buildPanel {
    self.panel = [[WidgetPanel alloc] initWithContentRect:NSMakeRect(0, 0, kWidgetWidth, kWidgetHeight)
        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
        backing:NSBackingStoreBuffered defer:NO];
    self.panel.title = @"Monitor brightness";
    self.panel.opaque = NO;
    self.panel.backgroundColor = [NSColor clearColor];
    self.panel.hasShadow = NO;
    self.panel.canHide = NO;
    self.panel.movableByWindowBackground = NO;  // WidgetView does the dragging
    self.panel.releasedWhenClosed = NO;
    self.panel.hidesOnDeactivate = NO;
    self.panel.becomesKeyOnlyIfNeeded = YES;

    self.content = [NSStackView stackViewWithViews:@[]];
    self.content.orientation = NSUserInterfaceLayoutOrientationVertical;
    self.content.alignment = NSLayoutAttributeLeading;
    self.content.spacing = 8;
    self.content.translatesAutoresizingMaskIntoConstraints = NO;

    WidgetView *background = [[WidgetView alloc] initWithFrame:NSMakeRect(0, 0, kWidgetWidth, kWidgetHeight)];
    __weak App *weakSelf = self;
    background.makeMenu = ^NSMenu *{ return [weakSelf optionsMenu]; };
    background.dragged = ^(BOOL started, BOOL ended) { [weakSelf widgetDragged:started ended:ended]; };
    background.glass = [GlassView glassWithFrame:background.bounds];
    if (background.glass) [background addSubview:background.glass];
    [background addSubview:self.content];
    [self.content.centerXAnchor constraintEqualToAnchor:background.centerXAnchor].active = YES;
    [self.content.centerYAnchor constraintEqualToAnchor:background.centerYAnchor].active = YES;
    self.panel.contentView = background;
    self.background = background;
    self.desktopFocused = FinderIsActive() && !FinderHasWindows();
    [self matchSystemWidgets];

    [self.panel center];
    // The first time, start in front of other windows so it is easy to find and drag into place.
    self.lifted = ![self.panel setFrameUsingName:@"widget"];
    [self.panel setFrameAutosaveName:@"widget"];
    [self applyLevel];
}

- (void)applyLevel {
    BOOL above = self.lifted || [[NSUserDefaults standardUserDefaults] boolForKey:@"float"];
    // Just above the desktop icons, where macOS keeps its own widgets.
    self.panel.level = above ? NSFloatingWindowLevel : CGWindowLevelForKey(kCGDesktopIconWindowLevelKey) + 1;
    self.panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorIgnoresCycle |
        NSWindowCollectionBehaviorStationary |  // stays put when a click on the wallpaper clears the windows away
        (above ? NSWindowCollectionBehaviorFullScreenAuxiliary : 0);
}

// Sees clicks outside this app only. macOS needs no permission for mouse clicks.
- (void)clickedElsewhere:(NSEvent *)event {
    NSPoint mouse = [NSEvent mouseLocation];
    BOOL inside = NO;
    for (NSScreen *screen in [NSScreen screens]) inside = inside || NSPointInRect(mouse, screen.visibleFrame);
    if (!inside || !event.CGEvent) return;  // Dock or menu bar
    self.desktopFocused = PointIsOnDesktop(CGEventGetLocation(event.CGEvent));
    self.lastClick = [NSProcessInfo processInfo].systemUptime;
    [self focusChanged];
}

// Solid while the desktop itself is in use and see-through while any window is, like the widgets from macOS.
- (void)matchSystemWidgets {
    BOOL faded = !self.desktopFocused;
    self.panel.appearance = faded ? [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua] : nil;
    self.background.simple = [[NSUserDefaults standardUserDefaults] boolForKey:@"simple"];
    self.background.faded = faded;
    self.content.alphaValue = faded ? 0.77 : 1;
    SetBlur(self.panel, faded && (self.background.simple || !self.background.glass) ? 8 : 0);
}

- (void)activeAppChanged:(NSNotification *)notification {
    (void)notification;
    self.frontApp = [NSWorkspace sharedWorkspace].frontmostApplication.processIdentifier;
    if (!DesktopAppIsActive()) self.desktopFocused = NO;
    // Finder can also come forward from the Dock or with Command-Tab. A click has already been judged.
    else if (FinderIsActive() && [NSProcessInfo processInfo].systemUptime - self.lastClick > 1) self.desktopFocused = !FinderHasWindows();
    [self focusChanged];
}

- (void)focusChanged {
    [self matchSystemWidgets];
    if (self.background.faded) return;
    // A click on the desktop settles the widget back onto it.
    self.lifted = NO;
    [self applyLevel];
    if (self.panel.visible) [self.panel orderFrontRegardless];
}

- (void)showLifted:(BOOL)lifted {
    self.lifted = lifted;
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"visible"];
    [self applyLevel];
    [self.panel orderFrontRegardless];
    [self matchSystemWidgets];
    [self readAll];  // picks up changes made with the monitor's own buttons
}

- (void)fitPanel {
    // Grows past the standard size only when there is a message or a third monitor to fit.
    CGFloat height = MAX(kWidgetHeight, ceil(self.content.fittingSize.height) + 28);
    NSRect frame = NSMakeRect(NSMinX(self.panel.frame), NSMaxY(self.panel.frame) - height, kWidgetWidth, height);
    [self.panel setFrame:frame display:YES];

    BOOL onScreen = NO;
    for (NSScreen *screen in [NSScreen screens]) onScreen = onScreen || NSIntersectsRect(screen.visibleFrame, frame);
    if (!onScreen) [self.panel center];  // its monitor was unplugged
}

#pragma mark Placement

// Where the widget would land from its current position. NO if the screen has no free spot.
- (BOOL)findSpot:(NSRect *)spot {
    NSRect frame = self.panel.frame;
    NSPoint middle = NSMakePoint(NSMidX(frame), NSMidY(frame));
    NSScreen *screen = self.panel.screen ? self.panel.screen : [NSScreen screens].firstObject;
    for (NSScreen *candidate in [NSScreen screens]) if (NSPointInRect(middle, candidate.frame)) screen = candidate;
    NSRect area = screen.visibleFrame;
    SnapBox all[64], near[SNAP_MAX], result;
    int count = 0, total = OtherWidgets(all, 64);
    for (int i = 0; i < total && count < SNAP_MAX; i++)
        if (NSIntersectsRect(NSMakeRect(all[i].x, all[i].y, all[i].w, all[i].h), screen.frame)) near[count++] = all[i];
    BOOL found = snap_find((SnapBox){ frame.origin.x, frame.origin.y, frame.size.width, frame.size.height }, near, count,
                           (SnapBox){ area.origin.x, area.origin.y, area.size.width, area.size.height }, &result);
    *spot = NSMakeRect(round(result.x), round(result.y), frame.size.width, frame.size.height);
    return found;
}

- (void)moveTo:(NSRect)spot {
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = 0.2;
        [[self.panel animator] setFrame:spot display:YES];
    } completionHandler:^{
        [self.panel saveFrameUsingName:@"widget"];
        if (!self.background.dragging) [self applyLevel];
    }];
}

- (void)widgetDragged:(BOOL)started ended:(BOOL)ended {
    NSRect spot;
    BOOL found = [self findSpot:&spot];
    if (ended) {
        [self.outline orderOut:nil];
        [self moveTo:spot];
        return;
    }
    if (!self.outline) {
        self.outline = [[NSWindow alloc] initWithContentRect:spot styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        self.outline.releasedWhenClosed = NO;
        self.outline.opaque = NO;
        self.outline.backgroundColor = [NSColor clearColor];
        self.outline.hasShadow = NO;
        self.outline.ignoresMouseEvents = YES;
        self.outline.contentView = [OutlineView new];
    }
    [self.outline setFrame:NSInsetRect(spot, -kOutline, -kOutline) display:YES];
    if (started) {
        // Held above the other widgets while it is being moved.
        self.panel.level = NSFloatingWindowLevel;
        self.outline.level = NSFloatingWindowLevel;
        self.outline.collectionBehavior = self.panel.collectionBehavior;
        [self.outline orderFrontRegardless];
        [self.panel orderFrontRegardless];  // the widget stays above its outline
    }
    self.outline.alphaValue = found ? 1 : 0;
}

- (void)makeRoomSoon {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(makeRoom) object:nil];
    [self performSelector:@selector(makeRoom) withObject:nil afterDelay:0.35];
}

// Moves off any widget it is covering, and closes up small misalignments when other widgets have moved.
- (void)makeRoom {
    if (!self.panel.visible || self.background.dragging) return;
    SnapBox others[64];
    int count = OtherWidgets(others, 64);
    NSRect frame = self.panel.frame, spot;
    BOOL covering = !snap_clear((SnapBox){ frame.origin.x, frame.origin.y, frame.size.width, frame.size.height }, others, count, -2);
    if (![self findSpot:&spot]) return;
    CGFloat distance = hypot(spot.origin.x - frame.origin.x, spot.origin.y - frame.origin.y);
    if (covering || (distance >= 1 && distance < 40)) [self moveTo:spot];
}

#pragma mark Scanning

- (void)displaysChanged:(NSNotification *)notification {
    (void)notification;
    // Monitors need a moment before they answer DDC after a wake or a reconnect.
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(rescan) object:nil];
    [self performSelector:@selector(rescan) withObject:nil afterDelay:2];
}

- (void)rescan {
    self.monitors = FindMonitors();
    self.rows = [NSMutableArray array];
    for (NSView *view in [self.content.arrangedSubviews copy]) [view removeFromSuperview];

    for (Monitor *monitor in self.monitors) {
        MonitorRow *row = [[MonitorRow alloc] initWithMonitor:monitor target:self action:@selector(sliderMoved:)];
        [self.rows addObject:row];
        [self.content addArrangedSubview:row];
    }
    if (self.monitors.count == 0) {
        [self.content addArrangedSubview:[NSTextField labelWithString:@"No external monitors connected."]];
    } else {
        self.together = [NSButton checkboxWithTitle:@"Move together" target:self action:@selector(togetherChanged:)];
        self.together.state = [[NSUserDefaults standardUserDefaults] boolForKey:@"together"] ? NSControlStateValueOn : NSControlStateValueOff;
        self.together.hidden = self.monitors.count < 2;
        NSView *space = [NSView new];
        [space setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
        NSButton *identify = [NSButton buttonWithTitle:@"Identify" target:self action:@selector(identify:)];
        identify.controlSize = NSControlSizeSmall;
        identify.font = [NSFont systemFontOfSize:11];
        self.together.controlSize = NSControlSizeSmall;
        self.together.font = [NSFont systemFontOfSize:11];
        identify.toolTip = @"Show each monitor's number on its screen";
        NSStackView *footer = [NSStackView stackViewWithViews:@[self.together, space, identify]];
        [self.content addArrangedSubview:footer];
        [footer.widthAnchor constraintEqualToConstant:kWidth].active = YES;
    }
    [self fitPanel];
    [self readAll];
    [self makeRoomSoon];
}

- (void)readAll {
    for (Monitor *monitor in self.monitors) {
        if (monitor.writing) continue;
        int generation = monitor.generation;
        dispatch_async(self.queue, ^{
            int current = 0, max = 0;
            BOOL ok = [monitor readCurrent:&current max:&max];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation != monitor.generation) return;  // the slider moved in the meantime
                if (ok) {
                    monitor.maxValue = max;
                    monitor.percent = ddc_to_percent(current, max);
                    monitor.problem = nil;
                } else {
                    monitor.maxValue = 0;
                    monitor.problem = monitor.service
                        ? @"No answer. Turn on DDC/CI in the monitor's own menu, then right-click the menu bar sun and choose Refresh."
                        : @"This connection can't carry brightness commands. Try a direct USB-C or USB-C to DisplayPort cable.";
                }
                [self refreshRows];
            });
        });
    }
}

- (void)refreshRows {
    for (MonitorRow *row in self.rows) [row refresh];
    [self fitPanel];
}

#pragma mark Changing brightness

- (void)sliderMoved:(NSSlider *)slider {
    int percent = (int)lround(slider.doubleValue);
    BOOL all = self.together.state == NSControlStateValueOn;
    for (Monitor *monitor in self.monitors) {
        if (monitor.maxValue <= 0 || (!all && monitor.number != slider.tag)) continue;
        if (monitor.percent == percent) continue;
        monitor.percent = percent;
        monitor.generation++;
        if (!monitor.writing) {
            monitor.writing = YES;
            [self pump:monitor];
        }
    }
    for (MonitorRow *row in self.rows) [row refresh];
}

// Sends only the newest value, so a fast drag never builds up a backlog.
- (void)pump:(Monitor *)monitor {
    int percent = monitor.percent, max = monitor.maxValue;
    dispatch_async(self.queue, ^{
        BOOL ok = [monitor writePercent:percent max:max];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (monitor.percent != percent) { [self pump:monitor]; return; }
            monitor.writing = NO;
            [self verify:monitor sent:ok];
        });
    });
}

// Reads the value back once the slider rests: some picture modes lock brightness.
- (void)verify:(Monitor *)monitor sent:(BOOL)sent {
    int generation = monitor.generation, wanted = monitor.percent;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), self.queue, ^{
        int current = 0, max = 0;
        BOOL ok = [monitor readCurrent:&current max:&max];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != monitor.generation) return;
            monitor.problem = nil;
            if (ok) {
                monitor.maxValue = max;
                monitor.percent = ddc_to_percent(current, max);
                if (abs(monitor.percent - wanted) > 2)
                    monitor.problem = @"The monitor kept its own level. Its picture mode, HDR or auto-dimming setting may be locking brightness.";
            } else if (!sent) {
                monitor.problem = @"The monitor didn't accept the change. Try again.";
            }
            [self refreshRows];
        });
    });
}

- (void)togetherChanged:(NSButton *)sender {
    [[NSUserDefaults standardUserDefaults] setBool:sender.state == NSControlStateValueOn forKey:@"together"];
}

#pragma mark Identify

- (void)identify:(id)sender {
    (void)sender;
    [self clearBadges];
    for (Monitor *monitor in self.monitors) {
        NSScreen *screen = ScreenFor(monitor.displayID);
        if (!screen) continue;
        NSRect area = screen.frame;
        NSRect frame = NSMakeRect(NSMidX(area) - 130, NSMidY(area) - 130, 260, 260);
        NSWindow *badge = [[NSWindow alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        badge.releasedWhenClosed = NO;
        badge.level = NSScreenSaverWindowLevel;
        badge.ignoresMouseEvents = YES;
        badge.backgroundColor = [NSColor colorWithWhite:0 alpha:0.8];
        badge.opaque = NO;
        NSTextField *label = [NSTextField labelWithString:[NSString stringWithFormat:@"%d", monitor.number]];
        label.font = [NSFont systemFontOfSize:170 weight:NSFontWeightSemibold];
        label.textColor = [NSColor whiteColor];
        label.alignment = NSTextAlignmentCenter;
        CGFloat height = label.fittingSize.height;
        label.frame = NSMakeRect(0, (260 - height) / 2, 260, height);
        [badge.contentView addSubview:label];
        [badge orderFrontRegardless];
        [self.badges addObject:badge];
    }
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(clearBadges) object:nil];
    [self performSelector:@selector(clearBadges) withObject:nil afterDelay:2.5];
}

- (void)clearBadges {
    for (NSWindow *badge in self.badges) [badge close];
    [self.badges removeAllObjects];
}

#pragma mark Menu bar

- (void)statusClicked:(id)sender {
    (void)sender;
    NSEvent *event = [NSApp currentEvent];
    if (event.type == NSEventTypeRightMouseUp || (event.modifierFlags & NSEventModifierFlagControl)) {
        [self showMenu];
        return;
    }
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"float"] && self.panel.visible) [self toggleVisible:nil];
    else [self showLifted:!(self.panel.visible && self.lifted)];
}

- (void)toggleVisible:(id)sender {
    (void)sender;
    if (!self.panel.visible) { [self showLifted:NO]; return; }
    self.lifted = NO;
    [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"visible"];
    [self.panel orderOut:nil];
}

- (NSMenu *)optionsMenu {
    NSMenu *menu = [NSMenu new];
    [menu addItemWithTitle:@"Refresh" action:@selector(rescan) keyEquivalent:@""];
    [menu addItemWithTitle:self.panel.visible ? @"Hide widget" : @"Show widget" action:@selector(toggleVisible:) keyEquivalent:@""];
    NSMenuItem *onTop = [menu addItemWithTitle:@"Always float above windows" action:@selector(toggleOnTop:) keyEquivalent:@""];
    onTop.state = [[NSUserDefaults standardUserDefaults] boolForKey:@"float"] ? NSControlStateValueOn : NSControlStateValueOff;
    if (self.background.glass) {
        NSMenuItem *simple = [menu addItemWithTitle:@"Simpler see-through look" action:@selector(toggleSimple:) keyEquivalent:@""];
        simple.state = self.background.simple ? NSControlStateValueOn : NSControlStateValueOff;
    }
    NSMenuItem *login = [menu addItemWithTitle:@"Open at login" action:@selector(toggleLogin:) keyEquivalent:@""];
    login.state = [SMAppService mainAppService].status == SMAppServiceStatusEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    for (NSMenuItem *item in menu.itemArray) item.target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    NSString *active = [NSWorkspace sharedWorkspace].frontmostApplication.localizedName;
    SnapBox others[64];
    int count = OtherWidgets(others, 64);
    NSString *status = [NSString stringWithFormat:@"Version %@, %@ (%@), %d other widgets found", kVersion,
                        self.background.faded ? @"see-through" : @"solid", active ? active : @"no app", count];
    [menu addItemWithTitle:status action:NULL keyEquivalent:@""].enabled = NO;
    [menu addItemWithTitle:@"Quit" action:@selector(terminate:) keyEquivalent:@"q"].target = NSApp;
    return menu;
}

- (void)showMenu {
    self.statusItem.menu = [self optionsMenu];
    [self.statusItem.button performClick:nil];
    self.statusItem.menu = nil;
}

- (void)toggleSimple:(id)sender {
    (void)sender;
    [[NSUserDefaults standardUserDefaults] setBool:!self.background.simple forKey:@"simple"];
    [self matchSystemWidgets];
}

- (void)toggleOnTop:(id)sender {
    (void)sender;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:![defaults boolForKey:@"float"] forKey:@"float"];
    self.lifted = NO;
    [self applyLevel];
}

- (void)toggleLogin:(id)sender {
    (void)sender;
    SMAppService *service = [SMAppService mainAppService];
    NSError *error = nil;
    BOOL ok = service.status == SMAppServiceStatusEnabled ? [service unregisterAndReturnError:&error] : [service registerAndReturnError:&error];
    if (!ok) {
        [NSApp activateIgnoringOtherApps:YES];
        [[NSAlert alertWithError:error] runModal];
    }
}
@end

#pragma mark - Command line

static int CommandLineMain(int argc, const char *argv[]) {
    NSArray<Monitor *> *monitors = FindMonitors();
    if (strcmp(argv[1], "--list") == 0) {
        if (monitors.count == 0) printf("No external monitors found.\n");
        for (Monitor *m in monitors) {
            int current = 0, max = 0;
            BOOL ok = [m readCurrent:&current max:&max];
            printf("%d  %s%s  ", m.number, m.name.UTF8String, m.isASUS ? " (ASUS)" : "");
            if (ok) printf("brightness %d%%\n", ddc_to_percent(current, max));
            else printf("%s\n", m.service ? "no answer: turn on DDC/CI in the monitor's menu" : "no DDC channel on this connection");
        }
        return 0;
    }
    if (strcmp(argv[1], "--set") == 0 && argc == 4) {
        BOOL all = strcmp(argv[2], "all") == 0, matched = NO, failed = NO;
        char *end = NULL;
        long percent = strtol(argv[3], &end, 10);
        if (end != argv[3] && *end == 0 && percent >= 0 && percent <= 100) {
            for (Monitor *m in monitors) {
                if (!all && m.number != atoi(argv[2])) continue;
                matched = YES;
                int current = 0, max = 0;
                if (![m readCurrent:&current max:&max] || ![m writePercent:(int)percent max:max]) {
                    failed = YES;
                    fprintf(stderr, "Monitor %d did not respond.\n", m.number);
                }
            }
            if (!matched) fprintf(stderr, "No such monitor. Use --list.\n");
            return matched && !failed ? 0 : 1;
        }
    }
    fprintf(stderr, "Usage: ProArtBrightness [--list | --set <number|all> <0-100>]\n");
    return 2;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSApplication *application = [NSApplication sharedApplication];
        if (argc > 1 && strncmp(argv[1], "--", 2) == 0) return CommandLineMain(argc, argv);
        [application setActivationPolicy:NSApplicationActivationPolicyAccessory];
        static App *delegate;
        delegate = [App new];
        application.delegate = delegate;
        [application run];
    }
    return 0;
}
