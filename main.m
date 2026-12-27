// WindowCycle: hold Control+Option and press the left or right arrow to step through
// every open window, on every desktop. Letting go switches to the selected one.
//
// Windows keep a fixed order (desktop by desktop, and left to right on each), so pressing an arrow
// repeatedly visits all of them instead of bouncing between the last two.
//
// macOS has no public way to list or focus windows on other desktops, so this uses
// SkyLight, the framework behind the window server. Raising a window and reading its title
// need the Accessibility permission. Nothing runs until a shortcut is pressed.
//
// Optionally the strip shows a picture of each window instead of its app's icon. That needs the
// Screen Recording permission, so it is off until the user asks for it. Pictures are taken when
// the strip appears, and dropped when it goes.

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <ServiceManagement/ServiceManagement.h>
#import <stdatomic.h>

#pragma mark - Private system interfaces

// Weak, so a macOS version that drops one of these gives a message instead of a crash.
#define PRIVATE extern __attribute__((weak_import))
PRIVATE int SLSMainConnectionID(void);
PRIVATE CFArrayRef SLSCopyManagedDisplaySpaces(int connection);
PRIVATE CFArrayRef SLSCopyWindowsWithOptionsAndTags(int connection, uint32_t owner, CFArrayRef spaces, uint32_t options, uint64_t *setTags, uint64_t *clearTags);
PRIVATE CFArrayRef SLSCopySpacesForWindows(int connection, int mask, CFArrayRef windows);
PRIVATE CFTypeRef SLSWindowQueryWindows(int connection, CFArrayRef windows, int count);
PRIVATE CFTypeRef SLSWindowQueryResultCopyWindows(CFTypeRef query);
PRIVATE bool SLSWindowIteratorAdvance(CFTypeRef iterator);
PRIVATE uint32_t SLSWindowIteratorGetWindowID(CFTypeRef iterator);
PRIVATE uint32_t SLSWindowIteratorGetParentID(CFTypeRef iterator);
PRIVATE uint64_t SLSWindowIteratorGetTags(CFTypeRef iterator);
PRIVATE uint64_t SLSWindowIteratorGetAttributes(CFTypeRef iterator);
PRIVATE int SLSWindowIteratorGetLevel(CFTypeRef iterator);
PRIVATE CGError SLSGetWindowOwner(int connection, uint32_t window, int *owner);
PRIVATE CGError SLSGetConnectionPSN(int connection, ProcessSerialNumber *process);
PRIVATE CGError _SLPSSetFrontProcessWithOptions(ProcessSerialNumber *process, uint32_t window, uint32_t options);
PRIVATE CGError SLPSPostEventRecordTo(ProcessSerialNumber *process, uint8_t *record);
PRIVATE AXError _AXUIElementGetWindow(AXUIElementRef element, uint32_t *window);
PRIVATE AXUIElementRef _AXUIElementCreateWithRemoteToken(CFDataRef token);

static BOOL PrivateInterfacesExist(void) {
    return SLSMainConnectionID && SLSCopyManagedDisplaySpaces && SLSCopyWindowsWithOptionsAndTags && SLSCopySpacesForWindows &&
        SLSWindowQueryWindows &&
        SLSWindowQueryResultCopyWindows && SLSWindowIteratorAdvance && SLSWindowIteratorGetWindowID && SLSWindowIteratorGetParentID &&
        SLSWindowIteratorGetTags && SLSWindowIteratorGetAttributes && SLSWindowIteratorGetLevel && SLSGetWindowOwner &&
        SLSGetConnectionPSN && _SLPSSetFrontProcessWithOptions && SLPSPostEventRecordTo && _AXUIElementGetWindow &&
        _AXUIElementCreateWithRemoteToken;
}

static const int kSpaceTypeDesktop = 0;
static const int kAllSpacesMask = 7;
// Leaves out minimized windows and those of hidden apps.
static const uint32_t kVisibleWindowsOnly = 0x2;
static const uint32_t kUserGenerated = 0x200;

// Finding a window on another desktop means asking for its accessibility element by
// number. This is the layout of the token that names one.
static const size_t kTokenSize = 20;
static const size_t kTokenIDOffset = 12;
static const int32_t kTokenTag = 0x636f636f;
static const uint64_t kTokenScanLimit = 5000;
static const NSTimeInterval kTokenScanBudget = 0.3;
// Stops one unresponsive app from holding up the rest.
static const float kAccessibilityTimeout = 1.0;
// How long to keep trying to bring a window forward. Some only turn up once their app is
// using them. And when macOS finishes sliding to a desktop it puts that desktop's app in
// front, which undoes a switch made in the meantime.
static const NSTimeInterval kRaiseWait = 2.5;
static const useconds_t kRaiseCheckDelay = 200000;
static const useconds_t kStepAsideDelay = 60000;
// All can look well just before that happens, so look twice.
static const int kRaiseChecks = 2;

#pragma mark - Settings

static NSString *const kCurrentDesktopOnlyKey = @"currentDesktopOnly";
static NSString *const kShowPreviewsKey = @"showPreviews";

// Smaller windows are helpers, not something the user opened.
static const CGFloat kMinWindowSide = 60;
// A quick tap switches without flashing the strip.
static const NSTimeInterval kStripDelay = 0.15;
static const NSTimeInterval kTick = 1.0 / 60;
static const NSTimeInterval kRepeatDelay = 0.4;
static const NSTimeInterval kRepeatInterval = 0.12;
// While macOS is still sliding to another desktop, it reports the old front window.
static const NSTimeInterval kSwitchSettle = 1.0;
// macOS takes pictures one at a time, so asking for more at once only makes each one slower.
static const NSUInteger kCapturesAtOnce = 2;
// A picture that takes longer than this isn't coming.
static const NSTimeInterval kCaptureTimeout = 5.0;

#pragma mark - Windows

@interface Window : NSObject
@property(nonatomic) uint32_t number;
@property(nonatomic) pid_t pid;
@property(nonatomic) CGRect frame;
@property(nonatomic) NSUInteger place;
@property(nonatomic, copy) NSString *placeName;
@property(nonatomic, copy) NSString *appName;
@property(nonatomic, copy) NSString *title;
@property(nonatomic, strong) NSImage *icon;
@property(nonatomic) BOOL fullScreen;
// Nil until it has been taken, and for good if it can't be.
@property(nonatomic, strong) NSImage *preview;
@end

@implementation Window
@end

// Tells app windows from the many helper windows apps create. The bits are undocumented;
// this is the same test the yabai window manager uses.
static BOOL IsRealWindow(CFTypeRef iterator) {
    uint64_t tags = SLSWindowIteratorGetTags(iterator), attributes = SLSWindowIteratorGetAttributes(iterator);
    BOOL shown = (attributes & 0x2) || (tags & 0x400000000000000);
    BOOL documentOrPanel = (tags & 0x1) || ((tags & 0x2) && (tags & 0x80000000));
    return SLSWindowIteratorGetParentID(iterator) == 0 && SLSWindowIteratorGetLevel(iterator) == 0 && shown && documentOrPanel;
}

static NSArray<NSNumber *> *RealWindowNumbers(NSArray<NSNumber *> *spaces) {
    int connection = SLSMainConnectionID();
    uint64_t setTags = 0, clearTags = 0;
    NSArray *all = CFBridgingRelease(SLSCopyWindowsWithOptionsAndTags(connection, 0, (__bridge CFArrayRef)spaces, kVisibleWindowsOnly, &setTags, &clearTags));
    if (!all.count) return @[];

    NSMutableArray *numbers = [NSMutableArray array];
    CFTypeRef query = SLSWindowQueryWindows(connection, (__bridge CFArrayRef)all, (int)all.count);
    CFTypeRef iterator = query ? SLSWindowQueryResultCopyWindows(query) : NULL;
    while (iterator && SLSWindowIteratorAdvance(iterator)) {
        if (IsRealWindow(iterator)) [numbers addObject:@(SLSWindowIteratorGetWindowID(iterator))];
    }
    if (iterator) CFRelease(iterator);
    if (query) CFRelease(query);
    return numbers;
}

static NSArray<NSDictionary *> *Describe(NSArray<NSNumber *> *numbers) {
    CFMutableArrayRef raw = CFArrayCreateMutable(NULL, 0, NULL);
    for (NSNumber *number in numbers) CFArrayAppendValue(raw, (const void *)number.unsignedLongValue);
    NSArray *descriptions = CFBridgingRelease(CGWindowListCreateDescriptionFromArray(raw));
    CFRelease(raw);
    return descriptions;
}

// Each Space in order, with the numbers of the Spaces inside it: a Split View has one
// for each half.
static NSArray<NSNumber *> *SpaceNumbers(NSDictionary *space) {
    NSMutableArray *numbers = [NSMutableArray arrayWithObject:space[@"id64"]];
    for (NSDictionary *tile in space[@"TileLayoutManager"][@"TileSpaces"]) {
        if (tile[@"id64"]) [numbers addObject:tile[@"id64"]];
    }
    return numbers;
}

static BOOL IsInFront(Window *window) {
    if (NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier != window.pid) return NO;
    int connection = SLSMainConnectionID();
    NSArray *homes = CFBridgingRelease(SLSCopySpacesForWindows(connection, kAllSpacesMask, (__bridge CFArrayRef)@[@(window.number)]));
    for (NSDictionary *display in CFBridgingRelease(SLSCopyManagedDisplaySpaces(connection))) {
        for (NSDictionary *space in display[@"Spaces"]) {
            if (![space[@"id64"] isEqual:display[@"Current Space"][@"id64"]]) continue;
            if ([SpaceNumbers(space) firstObjectCommonWithArray:homes ?: @[]]) return YES;
        }
    }
    return NO;
}

// The setting "Automatically rearrange Spaces based on most recent use", on by default.
static BOOL DesktopsRearrangeThemselves(void) {
    CFPreferencesAppSynchronize(CFSTR("com.apple.dock"));
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("mru-spaces"), CFSTR("com.apple.dock")));
    return value ? [value boolValue] : YES;
}

static NSArray<Window *> *OpenWindows(BOOL currentDesktopOnly) {
    NSMutableArray<Window *> *windows = [NSMutableArray array];
    NSMutableSet<NSNumber *> *seen = [NSMutableSet set];
    NSUInteger place = 0, desktop = 0;
    BOOL rearranging = DesktopsRearrangeThemselves();

    for (NSDictionary *display in CFBridgingRelease(SLSCopyManagedDisplaySpaces(SLSMainConnectionID()))) {
        NSArray<NSDictionary *> *spaces = display[@"Spaces"];
        NSMutableDictionary<NSNumber *, NSString *> *names = [NSMutableDictionary dictionary];
        for (NSDictionary *space in spaces) {
            BOOL isDesktop = [space[@"type"] intValue] == kSpaceTypeDesktop;
            names[space[@"id64"]] = isDesktop ? [NSString stringWithFormat:@"Desktop %lu", ++desktop] : @"Full screen";
        }
        // Each switch would change the order, and windows would be skipped or repeated.
        if (rearranging) spaces = [spaces sortedArrayUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"id64" ascending:YES]]];

        for (NSDictionary *space in spaces) {
            place++;
            if (currentDesktopOnly && ![space[@"id64"] isEqual:display[@"Current Space"][@"id64"]]) continue;

            for (NSDictionary *info in Describe(RealWindowNumbers(SpaceNumbers(space)))) {
                NSNumber *number = info[(__bridge NSString *)kCGWindowNumber];
                CGRect frame = CGRectZero;
                CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[(__bridge NSString *)kCGWindowBounds], &frame);
                pid_t pid = [info[(__bridge NSString *)kCGWindowOwnerPID] intValue];
                NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
                if (!app || pid == getpid() || app.activationPolicy == NSApplicationActivationPolicyProhibited) continue;
                if (frame.size.width < kMinWindowSide || frame.size.height < kMinWindowSide) continue;
                if ([info[(__bridge NSString *)kCGWindowAlpha] doubleValue] == 0) continue;
                // A window set to show on all desktops turns up on each one.
                if ([seen containsObject:number]) continue;
                [seen addObject:number];

                Window *window = [Window new];
                window.number = number.unsignedIntValue;
                window.pid = pid;
                window.frame = frame;
                window.place = place;
                window.placeName = names[space[@"id64"]];
                window.fullScreen = [space[@"type"] intValue] != kSpaceTypeDesktop;
                window.appName = app.localizedName ?: info[(__bridge NSString *)kCGWindowOwnerName] ?: @"";
                window.title = @"";
                window.icon = app.icon;
                [windows addObject:window];
            }
        }
    }

    [windows sortUsingComparator:^NSComparisonResult(Window *a, Window *b) {
        if (a.place != b.place) return a.place < b.place ? NSOrderedAscending : NSOrderedDescending;
        if (a.frame.origin.x != b.frame.origin.x) return a.frame.origin.x < b.frame.origin.x ? NSOrderedAscending : NSOrderedDescending;
        if (a.frame.origin.y != b.frame.origin.y) return a.frame.origin.y < b.frame.origin.y ? NSOrderedAscending : NSOrderedDescending;
        return a.number < b.number ? NSOrderedAscending : NSOrderedDescending;
    }];
    return windows;
}

static NSUInteger IndexOfWindow(NSArray<Window *> *windows, uint32_t number) {
    return [windows indexOfObjectPassingTest:^BOOL(Window *window, NSUInteger index, BOOL *stop) {
        (void)index; (void)stop;
        return window.number == number;
    }];
}

// The window in use, or NSNotFound on an empty desktop.
static NSUInteger IndexOfFrontWindow(NSArray<Window *> *windows) {
    pid_t frontApp = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
    NSUInteger topmost = NSNotFound;
    // Front to back.
    NSArray *onScreen = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    for (NSDictionary *info in onScreen) {
        NSUInteger index = IndexOfWindow(windows, [info[(__bridge NSString *)kCGWindowNumber] unsignedIntValue]);
        if (index == NSNotFound) continue;
        if (windows[index].pid == frontApp) return index;
        if (topmost == NSNotFound) topmost = index;
    }
    return topmost;
}

// Puts a window's app in front with that window in use. The window itself still has to be
// raised, which is also what changes desktop, but only while its app is in front.
static void Activate(uint32_t number) {
    int owner = 0;
    ProcessSerialNumber process = {0, 0};
    if (SLSGetWindowOwner(SLSMainConnectionID(), number, &owner) != kCGErrorSuccess) return;
    if (SLSGetConnectionPSN(owner, &process) != kCGErrorSuccess) return;
    _SLPSSetFrontProcessWithOptions(&process, number, kUserGenerated);

    // Typing would still go to whichever of the app's windows was used last. These two
    // events, a mouse press and release that hit nothing, tell it which window to use.
    uint8_t record[0xf8] = {0};
    record[0x04] = sizeof record;
    record[0x3a] = 0x10;
    memcpy(record + 0x3c, &number, sizeof number);
    memset(record + 0x20, 0xff, 0x10);
    for (uint8_t phase = 1; phase <= 2; phase++) {
        record[0x08] = phase;
        SLPSPostEventRecordTo(&process, record);
    }
}

// Puts this app in front for a moment. It has no windows there, so nothing shows.
static void StepAside(void) {
    ProcessSerialNumber process = {0, 0};
    if (SLSGetConnectionPSN(SLSMainConnectionID(), &process) != kCGErrorSuccess) return;
    _SLPSSetFrontProcessWithOptions(&process, 0, kUserGenerated);
    usleep(kStepAsideDelay);
}

#pragma mark - Accessibility

static id Attribute(id element, CFStringRef name) {
    CFTypeRef value = NULL;
    if (AXUIElementCopyAttributeValue((__bridge AXUIElementRef)element, name, &value) != kAXErrorSuccess) return nil;
    return CFBridgingRelease(value);
}

static uint32_t NumberOfElement(id element) {
    uint32_t number = 0;
    _AXUIElementGetWindow((__bridge AXUIElementRef)element, &number);
    return number;
}

// Looks up the accessibility elements of windows, which raise them and know their titles.
// Asking an app can be slow, so this works on its own queue and remembers the answers.
@interface ElementFinder : NSObject
- (void)find:(NSArray<Window *> *)windows titleFound:(void (^)(uint32_t number, NSString *title))titleFound;
- (void)bringForward:(Window *)window;
@end

@implementation ElementFinder {
    dispatch_queue_t _queue;
    NSMutableDictionary<NSNumber *, id> *_elements;
    // Counts requests to bring a window forward, so an old one can tell it's been overtaken.
    atomic_uint _requests;
}

- (instancetype)init {
    self = [super init];
    _queue = dispatch_queue_create("local.windowcycle.accessibility", dispatch_queue_attr_make_with_qos_class(NULL, QOS_CLASS_USER_INITIATED, 0));
    _elements = [NSMutableDictionary dictionary];
    AXUIElementRef systemWide = AXUIElementCreateSystemWide();
    AXUIElementSetMessagingTimeout(systemWide, kAccessibilityTimeout);
    CFRelease(systemWide);
    return self;
}

- (id)elementForWindow:(uint32_t)number {
    @synchronized(_elements) {
        return _elements[@(number)];
    }
}

- (void)remember:(id)element number:(uint32_t)number {
    @synchronized(_elements) {
        _elements[@(number)] = element;
    }
}

- (void)forgetAllExcept:(NSArray<Window *> *)windows {
    NSSet *open = [NSSet setWithArray:[windows valueForKey:@"number"]];
    @synchronized(_elements) {
        for (NSNumber *number in _elements.allKeys) {
            if (![open containsObject:number]) [_elements removeObjectForKey:number];
        }
    }
}

- (void)find:(NSArray<Window *> *)windows titleFound:(void (^)(uint32_t, NSString *))titleFound {
    [self forgetAllExcept:windows];
    dispatch_async(_queue, ^{
        NSMutableDictionary<NSNumber *, NSMutableArray<Window *> *> *missing = [NSMutableDictionary dictionary];
        NSMutableSet<NSNumber *> *listed = [NSMutableSet set];
        // The quick answers first, so their titles don't wait for the slow ones.
        for (Window *window in windows) {
            if (![self elementForWindow:window.number] && ![listed containsObject:@(window.pid)]) {
                [listed addObject:@(window.pid)];
                [self listWindowsOfApp:window.pid];
            }
            if ([self elementForWindow:window.number]) {
                [self reportTitleOf:window to:titleFound];
            } else {
                if (!missing[@(window.pid)]) missing[@(window.pid)] = [NSMutableArray array];
                [missing[@(window.pid)] addObject:window];
            }
        }
        for (NSNumber *pid in missing) {
            // A second try, because a busy app may not have answered the first time.
            [self listWindowsOfApp:pid.intValue];
            NSIndexSet *stillMissing = [missing[pid] indexesOfObjectsPassingTest:^BOOL(Window *window, NSUInteger index, BOOL *stop) {
                (void)index; (void)stop;
                return ![self elementForWindow:window.number];
            }];
            if (stillMissing.count) [self scanApp:pid.intValue for:[missing[pid] objectsAtIndexes:stillMissing]];
            for (Window *window in missing[pid]) [self reportTitleOf:window to:titleFound];
        }
    });
}

- (void)reportTitleOf:(Window *)window to:(void (^)(uint32_t, NSString *))titleFound {
    id element = [self elementForWindow:window.number];
    NSString *title = element ? Attribute(element, kAXTitleAttribute) : nil;
    if (![title isKindOfClass:NSString.class] || !title.length) return;
    uint32_t number = window.number;
    dispatch_async(dispatch_get_main_queue(), ^{ titleFound(number, title); });
}

// Covers the current desktop, plus the window the app is using on any desktop. That is
// the only way to reach some windows, such as MATLAB's, from another desktop.
- (void)listWindowsOfApp:(pid_t)pid {
    id app = CFBridgingRelease(AXUIElementCreateApplication(pid));
    NSMutableArray *elements = [NSMutableArray arrayWithArray:Attribute(app, kAXWindowsAttribute) ?: @[]];
    id mainWindow = Attribute(app, kAXMainWindowAttribute), focusedWindow = Attribute(app, kAXFocusedWindowAttribute);
    if (mainWindow) [elements addObject:mainWindow];
    if (focusedWindow) [elements addObject:focusedWindow];
    for (id element in elements) {
        uint32_t number = NumberOfElement(element);
        if (number) [self remember:element number:number];
    }
}

// Covers every desktop, by trying element numbers until all the windows turn up.
- (void)scanApp:(pid_t)pid for:(NSArray<Window *> *)windows {
    NSMutableSet<NSNumber *> *wanted = [NSMutableSet setWithArray:[windows valueForKey:@"number"]];
    NSMutableData *token = [NSMutableData dataWithLength:kTokenSize];
    int32_t *header = token.mutableBytes;
    header[0] = pid;
    header[2] = kTokenTag;

    NSDate *start = [NSDate date];
    for (uint64_t identifier = 0; identifier < kTokenScanLimit && wanted.count && -start.timeIntervalSinceNow < kTokenScanBudget; identifier++) {
        memcpy((char *)token.mutableBytes + kTokenIDOffset, &identifier, sizeof identifier);
        id element = CFBridgingRelease(_AXUIElementCreateWithRemoteToken((__bridge CFDataRef)token));
        if (!element) continue;
        CFTypeRef role = NULL;
        AXError error = AXUIElementCopyAttributeValue((__bridge AXUIElementRef)element, kAXRoleAttribute, &role);
        // The app isn't answering, so every other request would just time out too.
        if (error == kAXErrorCannotComplete) return;
        // Buttons and other parts of a window also give its number.
        if (![CFBridgingRelease(role) isEqual:(__bridge NSString *)kAXWindowRole]) continue;
        uint32_t number = NumberOfElement(element);
        if (![wanted containsObject:@(number)]) continue;
        [self remember:element number:number];
        [wanted removeObject:@(number)];
    }
}

- (void)bringForward:(Window *)window {
    unsigned int request = atomic_fetch_add(&_requests, 1) + 1;
    Activate(window.number);
    // Not on the queue, which may be busy looking for other windows.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        NSDate *start = [NSDate date];
        int attempts = 0, confirmed = 0;
        while (confirmed < kRaiseChecks && -start.timeIntervalSinceNow < kRaiseWait && atomic_load(&self->_requests) == request) {
            if (!confirmed) {
                if (attempts++) {
                    // An app that is already in front won't switch to a window on a desktop
                    // that hasn't been shown yet, but it will when it comes to the front.
                    if (![self elementForWindow:window.number]) StepAside();
                    Activate(window.number);
                }
                if (![self elementForWindow:window.number]) [self listWindowsOfApp:window.pid];
                id element = [self elementForWindow:window.number];
                if (element) AXUIElementPerformAction((__bridge AXUIElementRef)element, kAXRaiseAction);
            }
            usleep(kRaiseCheckDelay);
            confirmed = IsInFront(window) ? confirmed + 1 : 0;
        }
    });
}

@end

#pragma mark - Previews

static BOOL PreviewsSupported(void) {
    if (@available(macOS 26.0, *)) return YES;
    return NO;
}

// The largest size, in points, at which a window fits in the given space without being enlarged.
static NSSize FittedSize(NSSize size, NSSize space) {
    CGFloat scale = MIN(1, MIN(space.width / MAX(size.width, 1), space.height / MAX(size.height, 1)));
    return NSMakeSize(MAX(1, size.width * scale), MAX(1, size.height * scale));
}

// Takes pictures of windows. Used from the main thread only.
@interface PreviewTaker : NSObject
// The pictures arrive one by one, in the order of the windows.
- (void)take:(NSArray<Window *> *)windows fitting:(NSSize)space scale:(CGFloat)scale taken:(void (^)(Window *window, NSImage *preview))taken;
- (void)stop;
@end

@implementation PreviewTaker {
    NSMutableArray<Window *> *_waiting;
    // When each unanswered request was made. They outlast stop, because macOS can't cancel them.
    NSMutableArray<NSDate *> *_running;
    // Counts calls to take and stop, so a late answer can tell it's no longer wanted.
    NSUInteger _round;
    // Carries on with the current round. A request left over from an earlier one calls it too,
    // since it was taking up a place.
    void (^_continue)(void);
}

- (instancetype)init {
    self = [super init];
    _waiting = [NSMutableArray array];
    _running = [NSMutableArray array];
    return self;
}

- (void)stop {
    _round++;
    _continue = nil;
    [_waiting removeAllObjects];
}

- (void)take:(NSArray<Window *> *)windows fitting:(NSSize)space scale:(CGFloat)scale taken:(void (^)(Window *, NSImage *))taken {
    [self stop];
    if (@available(macOS 26.0, *)) {
        NSUInteger round = _round;
        [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:NO completionHandler:^(SCShareableContent *content, NSError *error) {
            if (!content) {
                NSLog(@"Can't list windows for previews: %@", error);
                return;
            }
            NSMutableDictionary<NSNumber *, SCWindow *> *sources = [NSMutableDictionary dictionary];
            for (SCWindow *source in content.windows) sources[@(source.windowID)] = source;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (round != self->_round) return;
                for (Window *window in windows) {
                    if (sources[@(window.number)]) [self->_waiting addObject:window];
                }
                __weak PreviewTaker *weakSelf = self;
                self->_continue = ^{ [weakSelf continueFrom:sources fitting:space scale:scale taken:taken]; };
                self->_continue();
            });
        }];
    }
}

- (void)continueFrom:(NSDictionary<NSNumber *, SCWindow *> *)sources fitting:(NSSize)space scale:(CGFloat)scale
               taken:(void (^)(Window *, NSImage *))taken API_AVAILABLE(macos(26.0)) {
    NSUInteger round = _round;
    [_running filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDate *start, NSDictionary *bindings) {
        (void)bindings;
        return -start.timeIntervalSinceNow < kCaptureTimeout;
    }]];
    while (_waiting.count && _running.count < kCapturesAtOnce) {
        Window *window = _waiting.firstObject;
        [_waiting removeObjectAtIndex:0];
        NSDate *start = [NSDate date];
        [_running addObject:start];
        NSSize size = FittedSize(window.frame.size, space);
        [self capture:sources[@(window.number)] fullScreen:window.fullScreen width:ceil(size.width * scale) height:ceil(size.height * scale) done:^(CGImageRef image, NSError *error) {
            NSImage *preview = image ? [[NSImage alloc] initWithCGImage:image size:size] : nil;
            if (!preview) NSLog(@"No preview of window %u: %@", window.number, error);
            dispatch_async(dispatch_get_main_queue(), ^{
                [self->_running removeObjectIdenticalTo:start];
                if (preview && round == self->_round) taken(window, preview);
                if (self->_continue) self->_continue();
            });
        }];
    }
}

- (void)capture:(SCWindow *)source fullScreen:(BOOL)fullScreen width:(size_t)width height:(size_t)height
           done:(void (^)(CGImageRef image, NSError *error))done API_AVAILABLE(macos(26.0)) {
    SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:source];
    // The newer call is lighter on the system, but fails for a full screen window that isn't
    // the one being shown.
    if (fullScreen) {
        SCStreamConfiguration *configuration = [SCStreamConfiguration new];
        configuration.width = width;
        configuration.height = height;
        configuration.showsCursor = NO;
        configuration.ignoreShadowsSingleWindow = YES;
        [SCScreenshotManager captureImageWithFilter:filter configuration:configuration completionHandler:done];
        return;
    }
    SCScreenshotConfiguration *configuration = [SCScreenshotConfiguration new];
    configuration.width = width;
    configuration.height = height;
    configuration.showsCursor = NO;
    configuration.ignoreShadows = YES;
    configuration.dynamicRange = SCScreenshotDynamicRangeSDR;
    [SCScreenshotManager captureScreenshotWithFilter:filter configuration:configuration completionHandler:^(SCScreenshotOutput *output, NSError *error) {
        done(output.sdrImage, error);
    }];
}

@end

#pragma mark - Strip

static const CGFloat kLargestCell = 88;
static const CGFloat kLargestPreviewCell = 208;
// Previews any smaller than this are hard to make out, so they go on another row instead.
static const CGFloat kSmallestPreviewCell = 130;
static const NSUInteger kMostRows = 3;
static const CGFloat kPreviewCellHeight = 0.68;
// Fractions of a cell's width, so everything shrinks together when there are many windows.
static const CGFloat kIconInset = 0.09;
static const CGFloat kPreviewInset = 0.05;
static const CGFloat kPreviewIcon = 0.2;
static const CGFloat kDesktopGap = 0.24;
static const CGFloat kPreviewDesktopGap = 0.12;
static const CGFloat kStripPadding = 22;
static const CGFloat kLabelHeight = 46;
static const CGFloat kNarrowestStrip = 380;
static const CGFloat kScreenMargin = 60;

@interface StripView : NSView
@property(nonatomic, copy) NSArray<Window *> *windows;
@property(nonatomic) NSUInteger selected;
@property(nonatomic) BOOL showsPreviews;
@end

@implementation StripView {
    // Chosen from the width of the screen, as the strip itself may end up narrower.
    NSUInteger _rows;
}

- (BOOL)isFlipped {
    return YES;
}

- (CGFloat)gapLength {
    return _showsPreviews ? kPreviewDesktopGap : kDesktopGap;
}

- (NSUInteger)windowsPerRow:(NSUInteger)rows {
    return (_windows.count + rows - 1) / rows;
}

// Whether a line goes before this window, because it's on another desktop than the last one.
- (BOOL)gapBefore:(NSUInteger)index perRow:(NSUInteger)perRow {
    return index % perRow && _windows[index].place != _windows[index - 1].place;
}

// The width of the row that starts with the given window, in cells.
- (CGFloat)rowLengthFrom:(NSUInteger)first perRow:(NSUInteger)perRow {
    NSUInteger end = MIN(first + perRow, _windows.count);
    CGFloat length = end - first;
    for (NSUInteger i = first; i < end; i++) length += [self gapBefore:i perRow:perRow] ? self.gapLength : 0;
    return length;
}

- (CGFloat)longestRow:(NSUInteger)perRow {
    CGFloat longest = 1;
    for (NSUInteger first = 0; first < _windows.count; first += perRow) longest = MAX(longest, [self rowLengthFrom:first perRow:perRow]);
    return longest;
}

- (CGFloat)cellFittingWidth:(CGFloat)width rows:(NSUInteger)rows {
    CGFloat largest = _showsPreviews ? kLargestPreviewCell : kLargestCell;
    return MIN(largest, (width - 2 * kStripPadding) / [self longestRow:[self windowsPerRow:rows]]);
}

- (NSUInteger)rowsFittingWidth:(CGFloat)width {
    NSUInteger rows = 1;
    while (_showsPreviews && rows < kMostRows && [self cellFittingWidth:width rows:rows] < kSmallestPreviewCell) rows++;
    return rows;
}

- (CGFloat)heightOfCell:(CGFloat)cell {
    return _showsPreviews ? cell * kPreviewCellHeight : cell;
}

- (NSSize)sizeFittingWidth:(CGFloat)width {
    NSUInteger rows = _rows = [self rowsFittingWidth:width];
    CGFloat cell = [self cellFittingWidth:width rows:rows];
    CGFloat strip = MAX(kNarrowestStrip, ceil([self longestRow:[self windowsPerRow:rows]] * cell) + 2 * kStripPadding);
    return NSMakeSize(MIN(width, strip), ceil(2 * kStripPadding + rows * [self heightOfCell:cell] + kLabelHeight));
}

// The space for a picture in the largest cell.
+ (NSSize)previewSpace {
    CGFloat inset = 2 * kPreviewInset * kLargestPreviewCell;
    return NSMakeSize(kLargestPreviewCell - inset, kLargestPreviewCell * kPreviewCellHeight - inset);
}

- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    if (!_rows || _selected >= _windows.count) return;
    CGFloat width = self.bounds.size.width;
    NSUInteger rows = _rows, perRow = [self windowsPerRow:rows];
    CGFloat cell = [self cellFittingWidth:width rows:rows], height = [self heightOfCell:cell];
    CGFloat gap = cell * self.gapLength;
    CGFloat x = 0, y = kStripPadding;

    for (NSUInteger i = 0; i < _windows.count; i++) {
        if (i % perRow == 0) {
            x = (width - [self rowLengthFrom:i perRow:perRow] * cell) / 2;
            y = kStripPadding + i / perRow * height;
        }
        if ([self gapBefore:i perRow:perRow]) {
            [NSColor.separatorColor setFill];
            NSRectFillUsingOperation(NSMakeRect(round(x + gap / 2), y + height * 0.2, 1, height * 0.6), NSCompositingOperationSourceOver);
            x += gap;
        }
        NSRect frame = NSMakeRect(x, y, cell, height);
        if (i == _selected) {
            CGFloat radius = cell * (_showsPreviews ? 0.07 : 0.2);
            [[NSColor.labelColor colorWithAlphaComponent:0.16] setFill];
            [[NSBezierPath bezierPathWithRoundedRect:frame xRadius:radius yRadius:radius] fill];
        }
        if (_showsPreviews) {
            [self drawPreviewOf:_windows[i] in:NSInsetRect(frame, cell * kPreviewInset, cell * kPreviewInset) cell:cell];
        } else {
            [self drawImage:_windows[i].icon in:NSInsetRect(frame, cell * kIconInset, cell * kIconInset)];
        }
        x += cell;
    }

    Window *window = _windows[_selected];
    NSString *title = window.title.length ? window.title : window.appName;
    NSString *detail = window.title.length && ![window.title isEqual:window.appName]
        ? [NSString stringWithFormat:@"%@  ·  %@", window.appName, window.placeName]
        : window.placeName;
    CGFloat top = kStripPadding + rows * height + 10;
    [self drawLine:title at:top font:[NSFont systemFontOfSize:14 weight:NSFontWeightSemibold] color:NSColor.labelColor];
    [self drawLine:detail at:top + 21 font:[NSFont systemFontOfSize:12] color:NSColor.secondaryLabelColor];
}

- (void)drawImage:(NSImage *)image in:(NSRect)frame {
    [image drawInRect:frame fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
}

- (void)drawPreviewOf:(Window *)window in:(NSRect)space cell:(CGFloat)cell {
    if (!window.preview) {
        CGFloat side = space.size.height * 0.7;
        [self drawImage:window.icon in:NSMakeRect(NSMidX(space) - side / 2, NSMidY(space) - side / 2, side, side)];
        return;
    }
    // The picture was taken for the largest cell, so it shrinks with this one.
    CGFloat scale = cell / kLargestPreviewCell;
    NSSize size = NSMakeSize(window.preview.size.width * scale, window.preview.size.height * scale);
    NSRect frame = NSMakeRect(NSMidX(space) - size.width / 2, NSMidY(space) - size.height / 2, size.width, size.height);
    [self drawImage:window.preview in:frame];
    // Small pictures of windows look alike, so the app's icon stays, in the corner.
    CGFloat side = cell * kPreviewIcon;
    CGFloat x = MIN(NSMaxX(frame) - side * 0.75, NSMaxX(space) - side), y = MIN(NSMaxY(frame) - side * 0.75, NSMaxY(space) - side);
    [self drawImage:window.icon in:NSMakeRect(x, y, side, side)];
}

- (void)drawLine:(NSString *)text at:(CGFloat)y font:(NSFont *)font color:(NSColor *)color {
    NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
    style.alignment = NSTextAlignmentCenter;
    style.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [text drawInRect:NSMakeRect(kStripPadding, y, self.bounds.size.width - 2 * kStripPadding, 20)
        withAttributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: color, NSParagraphStyleAttributeName: style}];
}

@end

static NSImage *RoundedMask(CGFloat radius) {
    CGFloat side = 2 * radius + 1;
    NSImage *mask = [NSImage imageWithSize:NSMakeSize(side, side) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        [[NSBezierPath bezierPathWithRoundedRect:rect xRadius:radius yRadius:radius] fill];
        return YES;
    }];
    mask.capInsets = NSEdgeInsetsMake(radius, radius, radius, radius);
    mask.resizingMode = NSImageResizingModeStretch;
    return mask;
}

#pragma mark - App

typedef NS_ENUM(UInt32, Shortcut) { ShortcutLeft = 1, ShortcutRight, ShortcutCancel };

@interface Cycler : NSObject <NSApplicationDelegate, NSMenuDelegate>
- (void)shortcut:(Shortcut)shortcut pressed:(BOOL)pressed;
@end

static OSStatus HotKeyEvent(EventHandlerCallRef next, EventRef event, void *context) {
    (void)next;
    EventHotKeyID hotKey;
    GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof hotKey, NULL, &hotKey);
    [(__bridge Cycler *)context shortcut:hotKey.id pressed:GetEventKind(event) == kEventHotKeyPressed];
    return noErr;
}

static OSStatus Register(UInt32 key, Shortcut shortcut, EventHotKeyRef *reference) {
    EventHotKeyID identifier = {'WCyc', shortcut};
    return RegisterEventHotKey(key, controlKey | optionKey, identifier, GetApplicationEventTarget(), 0, reference);
}

@implementation Cycler {
    NSStatusItem *_item;
    NSMenuItem *_permissionItem;
    NSMenuItem *_currentDesktopItem;
    NSMenuItem *_previewsItem;
    NSMenuItem *_previewPermissionItem;
    NSMenuItem *_loginItem;
    NSPanel *_panel;
    StripView *_strip;
    EventHotKeyRef _cancelKey;

    // While cycling. The timer only exists then.
    NSTimer *_timer;
    NSArray<Window *> *_windows;
    NSUInteger _start;
    NSUInteger _selected;
    NSDate *_startedAt;
    NSInteger _heldDirection;
    NSDate *_nextRepeat;

    uint32_t _lastFocused;
    NSDate *_lastFocusedAt;

    PreviewTaker *_previewTaker;
    ElementFinder *_finder;
    NSMutableDictionary<NSNumber *, NSString *> *_titles;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    if (!PrivateInterfacesExist()) {
        [self quitWithMessage:@"This version of macOS isn't supported" detail:@"WindowCycle relies on parts of macOS that this version no longer has."];
        return;
    }

    EventTypeSpec events[] = {{kEventClassKeyboard, kEventHotKeyPressed}, {kEventClassKeyboard, kEventHotKeyReleased}};
    InstallApplicationEventHandler(HotKeyEvent, 2, events, (__bridge void *)self, NULL);
    EventHotKeyRef left = NULL, right = NULL;
    if (Register(kVK_LeftArrow, ShortcutLeft, &left) != noErr || Register(kVK_RightArrow, ShortcutRight, &right) != noErr) {
        [self quitWithMessage:@"The shortcuts are already in use" detail:@"Another app has reserved Control+Option with the arrow keys. Change it there, then open WindowCycle again."];
        return;
    }
    _finder = [ElementFinder new];
    _previewTaker = [PreviewTaker new];
    _titles = [NSMutableDictionary dictionary];
    [self buildMenu];
    [self buildPanel];
    // Finding windows on other desktops takes a moment, so have them ready.
    if ([self askForPermission]) [self lookUp:OpenWindows(NO)];
}

- (BOOL)askForPermission {
    return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES});
}

- (void)quitWithMessage:(NSString *)message detail:(NSString *)detail {
    NSAlert *alert = [NSAlert new];
    alert.messageText = message;
    alert.informativeText = detail;
    [NSApp activateIgnoringOtherApps:YES];
    [alert runModal];
    [NSApp terminate:nil];
}

#pragma mark Cycling

- (void)shortcut:(Shortcut)shortcut pressed:(BOOL)pressed {
    if (shortcut == ShortcutCancel) {
        if (pressed) [self finishSwitching:NO];
        return;
    }
    NSInteger direction = shortcut == ShortcutRight ? 1 : -1;
    if (!pressed) {
        if (_heldDirection == direction) _heldDirection = 0;
        return;
    }
    _heldDirection = direction;
    _nextRepeat = [NSDate dateWithTimeIntervalSinceNow:kRepeatDelay];
    if (!_timer && !([self askForPermission] && [self begin])) return;
    [self step:direction];
}

- (void)lookUp:(NSArray<Window *> *)windows {
    // Last known titles do until the current ones arrive.
    NSMutableDictionary *titles = [NSMutableDictionary dictionary];
    for (Window *window in windows) {
        window.title = _titles[@(window.number)] ?: @"";
        if (window.title.length) titles[@(window.number)] = window.title;
    }
    _titles = titles;

    [_finder find:windows titleFound:^(uint32_t number, NSString *title) {
        self->_titles[@(number)] = title;
        NSUInteger index = IndexOfWindow(self->_windows, number);
        if (!self->_windows || index == NSNotFound) return;
        self->_windows[index].title = title;
        if (index == self->_selected) self->_strip.needsDisplay = YES;
    }];
}

- (BOOL)begin {
    _windows = OpenWindows([NSUserDefaults.standardUserDefaults boolForKey:kCurrentDesktopOnlyKey]);
    if (!_windows.count) {
        NSBeep();
        return NO;
    }
    _start = NSNotFound;
    if (_lastFocusedAt && -_lastFocusedAt.timeIntervalSinceNow < kSwitchSettle) _start = IndexOfWindow(_windows, _lastFocused);
    if (_start == NSNotFound) _start = IndexOfFrontWindow(_windows);
    _selected = _start;
    _startedAt = [NSDate date];
    _strip.windows = _windows;
    [self lookUp:_windows];
    Register(kVK_Escape, ShortcutCancel, &_cancelKey);

    _timer = [NSTimer timerWithTimeInterval:kTick target:self selector:@selector(tick) userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
    return YES;
}

- (void)step:(NSInteger)direction {
    NSUInteger count = _windows.count;
    if (_selected == NSNotFound) {
        _selected = direction > 0 ? 0 : count - 1;
    } else {
        _selected = (_selected + count + direction) % count;
    }
    _strip.selected = _selected;
    _strip.needsDisplay = YES;
}

- (void)tick {
    CGEventFlags held = CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState);
    CGEventFlags needed = kCGEventFlagMaskControl | kCGEventFlagMaskAlternate;
    if ((held & needed) != needed) {
        [self finishSwitching:YES];
        return;
    }
    if (_heldDirection && _nextRepeat.timeIntervalSinceNow <= 0) {
        _nextRepeat = [NSDate dateWithTimeIntervalSinceNow:kRepeatInterval];
        [self step:_heldDirection];
    }
    if (!_panel.visible && -_startedAt.timeIntervalSinceNow >= kStripDelay) [self showStrip];
}

- (void)finishSwitching:(BOOL)switching {
    if (!_timer) return;
    [_timer invalidate];
    _timer = nil;
    _heldDirection = 0;
    if (_cancelKey) UnregisterEventHotKey(_cancelKey);
    _cancelKey = NULL;
    [_panel orderOut:nil];
    [_previewTaker stop];

    if (switching && _selected != _start) {
        Window *window = _windows[_selected];
        _lastFocused = window.number;
        _lastFocusedAt = [NSDate date];
        [_finder bringForward:window];
    }
    _windows = nil;
    _strip.windows = @[];
}

#pragma mark Interface

- (void)buildPanel {
    _panel = [[NSPanel alloc] initWithContentRect:NSZeroRect
                                        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                          backing:NSBackingStoreBuffered
                                            defer:YES];
    _panel.level = NSPopUpMenuWindowLevel;
    _panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary |
        NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle;
    _panel.opaque = NO;
    _panel.backgroundColor = NSColor.clearColor;
    _panel.hasShadow = YES;
    _panel.ignoresMouseEvents = YES;
    _panel.hidesOnDeactivate = NO;
    _panel.animationBehavior = NSWindowAnimationBehaviorNone;

    NSVisualEffectView *background = [NSVisualEffectView new];
    background.material = NSVisualEffectMaterialPopover;
    background.state = NSVisualEffectStateActive;
    background.maskImage = RoundedMask(26);
    _strip = [StripView new];
    _strip.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [background addSubview:_strip];
    _panel.contentView = background;
}

- (void)showStrip {
    NSRect screen = NSScreen.mainScreen.frame;
    // Without the permission, the icons do.
    _strip.showsPreviews = [self wantsPreviews] && CGPreflightScreenCaptureAccess();
    NSSize size = [_strip sizeFittingWidth:screen.size.width - 2 * kScreenMargin];
    [_panel setFrame:NSMakeRect(round(NSMidX(screen) - size.width / 2), round(NSMidY(screen) - size.height / 2), size.width, size.height) display:NO];
    _strip.frame = _panel.contentView.bounds;
    [_panel orderFrontRegardless];
    [_panel invalidateShadow];
    if (_strip.showsPreviews) [self takePreviews];
}

- (void)takePreviews {
    // The selected window first, then the ones closest to it.
    NSMutableArray<Window *> *order = [NSMutableArray array];
    NSInteger count = _windows.count, selected = _selected;
    for (NSInteger distance = 0; distance < count; distance++) {
        if (selected + distance < count) [order addObject:_windows[selected + distance]];
        if (distance && selected - distance >= 0) [order addObject:_windows[selected - distance]];
    }
    [_previewTaker take:order fitting:StripView.previewSpace scale:NSScreen.mainScreen.backingScaleFactor taken:^(Window *window, NSImage *preview) {
        window.preview = preview;
        self->_strip.needsDisplay = YES;
    }];
}

- (BOOL)wantsPreviews {
    return PreviewsSupported() && [NSUserDefaults.standardUserDefaults boolForKey:kShowPreviewsKey];
}

- (void)buildMenu {
    NSMenu *menu = [NSMenu new];
    menu.delegate = self;
    NSMenuItem *hint = [menu addItemWithTitle:@"Hold ⌃⌥ and press ← or →" action:nil keyEquivalent:@""];
    hint.enabled = NO;
    _permissionItem = [menu addItemWithTitle:@"Allow Accessibility Access…" action:@selector(askForPermission) keyEquivalent:@""];
    _permissionItem.target = self;
    [menu addItem:NSMenuItem.separatorItem];
    _currentDesktopItem = [menu addItemWithTitle:@"Current Desktop Only" action:@selector(toggleCurrentDesktop) keyEquivalent:@""];
    _previewsItem = [menu addItemWithTitle:@"Show Window Previews" action:@selector(togglePreviews) keyEquivalent:@""];
    _previewsItem.target = self;
    _previewsItem.hidden = !PreviewsSupported();
    _previewPermissionItem = [menu addItemWithTitle:@"Allow Screen Recording for Previews…" action:@selector(openScreenRecordingSettings) keyEquivalent:@""];
    _previewPermissionItem.target = self;
    _loginItem = [menu addItemWithTitle:@"Open at Login" action:@selector(toggleLogin) keyEquivalent:@""];
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"Quit WindowCycle" action:@selector(terminate:) keyEquivalent:@"q"];
    _currentDesktopItem.target = self;
    _loginItem.target = self;

    _item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    _item.button.image = [NSImage imageWithSystemSymbolName:@"macwindow.on.rectangle" accessibilityDescription:@"WindowCycle"];
    _item.menu = menu;
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    (void)menu;
    _permissionItem.hidden = AXIsProcessTrusted();
    _currentDesktopItem.state = [NSUserDefaults.standardUserDefaults boolForKey:kCurrentDesktopOnlyKey];
    _previewsItem.state = [self wantsPreviews];
    _previewPermissionItem.hidden = ![self wantsPreviews] || CGPreflightScreenCaptureAccess();
    _loginItem.state = SMAppService.mainAppService.status == SMAppServiceStatusEnabled;
}

- (void)toggleCurrentDesktop {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setBool:![defaults boolForKey:kCurrentDesktopOnlyKey] forKey:kCurrentDesktopOnlyKey];
}

- (void)togglePreviews {
    BOOL show = ![self wantsPreviews];
    [NSUserDefaults.standardUserDefaults setBool:show forKey:kShowPreviewsKey];
    if (show && !CGPreflightScreenCaptureAccess()) CGRequestScreenCaptureAccess();
}

// macOS only shows its own request once.
- (void)openScreenRecordingSettings {
    CGRequestScreenCaptureAccess();
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"]];
}

- (void)toggleLogin {
    SMAppService *service = SMAppService.mainAppService;
    NSError *error = nil;
    BOOL done = service.status == SMAppServiceStatusEnabled ? [service unregisterAndReturnError:&error] : [service registerAndReturnError:&error];
    if (!done) {
        [NSApp activateIgnoringOtherApps:YES];
        [[NSAlert alertWithError:error] runModal];
    }
}

@end

int main(void) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        Cycler *cycler = [Cycler new];
        app.delegate = cycler;
        [app run];
    }
}
