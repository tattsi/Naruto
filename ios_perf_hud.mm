// Native iOS A19 Quick-Control & Metrics Overlay for Naruto: Rise of a Ninja (v12.0 MAX100).
// Self-contained, ARC-enabled, true zero-overhead when FPS is OFF.
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <time.h>

extern "C" void naruto_ios_set_fps_hud_enabled(bool enabled);
extern "C" void naruto_ios_consume_vk_frame_stats(uint32_t* outFrames, uint32_t* outMaxUs);

namespace {
std::atomic<bool> g_hudFpsActive{true};
std::atomic<uint32_t> g_drawableFrames{0};
std::atomic<uint64_t> g_lastDrawableNs{0};
std::atomic<uint32_t> g_maxDrawableUs{0};
std::atomic<bool> g_swizzleInstalled{false};
IMP g_origNextDrawableImp = nullptr;

static void narutoNoteDrawablePresented(void) {
    if (__builtin_expect(!g_hudFpsActive.load(std::memory_order_relaxed), 0)) {
        return;
    }
    g_drawableFrames.fetch_add(1, std::memory_order_relaxed);
    const uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const uint64_t prevNs = g_lastDrawableNs.exchange(nowNs, std::memory_order_relaxed);
    if (prevNs != 0 && nowNs > prevNs) {
        const uint64_t deltaUs = (nowNs - prevNs) / 1000ULL;
        if (deltaUs < 500000ULL) {
            uint32_t cur = g_maxDrawableUs.load(std::memory_order_relaxed);
            const uint32_t d = static_cast<uint32_t>(deltaUs);
            while (d > cur && !g_maxDrawableUs.compare_exchange_weak(cur, d, std::memory_order_relaxed)) {
            }
        }
    }
}

static id narutoSwizzledNextDrawable(id self, SEL _cmd) {
    using NextDrawableFn = id (*)(id, SEL);
    id drawable = g_origNextDrawableImp ? reinterpret_cast<NextDrawableFn>(g_origNextDrawableImp)(self, _cmd) : nil;
    if (drawable != nil && g_hudFpsActive.load(std::memory_order_relaxed)) {
        narutoNoteDrawablePresented();
    }
    return drawable;
}

static void narutoInstallDrawableFpsHook(void) {
    bool expected = false;
    if (!g_swizzleInstalled.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
        return;
    }
    Method m = class_getInstanceMethod([CAMetalLayer class], @selector(nextDrawable));
    if (m) {
        g_origNextDrawableImp = method_setImplementation(m, reinterpret_cast<IMP>(&narutoSwizzledNextDrawable));
    }
}

static CGFloat narutoTargetMetalScale(void) {
    CGFloat native = [[UIScreen mainScreen] nativeScale];
    if (native <= 0.0) native = 1.0;
    const char* envScale = getenv("NARUTO_IOS_METAL_SCALE");
    if (envScale && envScale[0]) {
        double v = strtod(envScale, nullptr);
        if (v >= 1.0 && v <= 4.0) return static_cast<CGFloat>(v);
    }
    return (native > 2.0) ? 2.0 : native;
}
}  // namespace

static NSString* narutoTogglesFilePath(void) {
    const char* home = getenv("HOME");
    if (!home || !home[0]) return nil;
    return [NSString stringWithFormat:@"%s/Documents/user/ios_toggles.cfg", home];
}

static NSString* narutoThermalShort(void) {
    switch ([NSProcessInfo processInfo].thermalState) {
        case NSProcessInfoThermalStateNominal: return @"OK";
        case NSProcessInfoThermalStateFair:    return @"WARM";
        case NSProcessInfoThermalStateSerious: return @"HOT";
        case NSProcessInfoThermalStateCritical:return @"THROT";
        default: return @"OK";
    }
}

static UIWindow* narutoFindActiveWindow(void) {
    if (@available(iOS 13.0, *)) {
        for (UIScene* scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene* ws = (UIWindowScene*)scene;
            for (UIWindow* w in ws.windows) {
                if (w.isKeyWindow && !w.hidden) return w;
            }
            for (UIWindow* w in ws.windows) {
                if (!w.hidden && w.bounds.size.width > 0.0) return w;
            }
        }
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    UIWindow* kw = [UIApplication sharedApplication].keyWindow;
    if (kw && !kw.hidden) return kw;
    for (UIWindow* w in [UIApplication sharedApplication].windows) {
        if (!w.hidden && w.bounds.size.width > 0.0) return w;
    }
#pragma clang diagnostic pop
    return nil;
}

static void narutoCollectMetalViews(UIView* root, NSMutableArray<UIView*>* outViews) {
    if (!root) return;
    if (![root isKindOfClass:[UIWindow class]] && [root.layer isKindOfClass:[CAMetalLayer class]]) {
        [outViews addObject:root];
    }
    for (UIView* sub in root.subviews) {
        narutoCollectMetalViews(sub, outViews);
    }
}

static void narutoApplyMetalHudToLayerTree(CALayer* layer, BOOL enabled) {
    if (!layer) return;
    if ([layer isKindOfClass:[CAMetalLayer class]]) {
        SEL setHudSel = NSSelectorFromString(@"setDeveloperHUDProperties:");
        if ([layer respondsToSelector:setHudSel]) {
            NSDictionary* props = @{@"mode": enabled ? @"default" : @"disabled"};
            ((void (*)(id, SEL, id))objc_msgSend)(layer, setHudSel, props);
        }
    }
    NSArray<CALayer*>* subs = [layer.sublayers copy];
    for (CALayer* sub in subs) {
        narutoApplyMetalHudToLayerTree(sub, enabled);
    }
}

// Passthrough container: touches outside visible pill/bar pass straight to the game & vpad.
@interface NarutoPerfPassthroughView : UIView
@property (nonatomic, copy) void (^onSafeAreaChanged)(void);
@end

@implementation NarutoPerfPassthroughView {
    CGSize _lastBoundsSize;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    if (!CGSizeEqualToSize(_lastBoundsSize, self.bounds.size)) {
        _lastBoundsSize = self.bounds.size;
        if (self.onSafeAreaChanged) self.onSafeAreaChanged();
    }
}
- (void)safeAreaInsetsDidChange {
    [super safeAreaInsetsDidChange];
    if (self.onSafeAreaChanged) self.onSafeAreaChanged();
}
- (UIView*)hitTest:(CGPoint)point withEvent:(UIEvent*)event {
    for (UIView* sub in [self.subviews reverseObjectEnumerator]) {
        if (sub.hidden || sub.alpha < 0.01 || !sub.userInteractionEnabled) continue;
        CGPoint local = [self convertPoint:point toView:sub];
        UIView* hit = [sub hitTest:local withEvent:event];
        if (hit) return hit;
    }
    return nil;
}
@end

@interface NarutoPerfHudController : NSObject
@property (nonatomic, weak) UIWindow* attachedWindow;
@property (nonatomic, strong) NarutoPerfPassthroughView* overlayView;
@property (nonatomic, strong) UIView* pillView;
@property (nonatomic, strong) UILabel* pillLabel;
@property (nonatomic, strong) UIView* panelView;
@property (nonatomic, strong) UIButton* wideButton;
@property (nonatomic, strong) UIButton* fpsButton;
@property (nonatomic, strong) UIButton* scaleButton;
@property (nonatomic, strong) UIButton* mtlButton;
@property (nonatomic, strong) UILabel* toastLabel;
@property (nonatomic, strong) NSTimer* tickTimer;
@property (nonatomic, assign) BOOL wideEnabled;
@property (nonatomic, assign) BOOL fpsEnabled;
@property (nonatomic, assign) BOOL mtlHudEnabled;
@property (nonatomic, assign) BOOL mtlHudArmedAtBoot;
@property (nonatomic, assign) CGFloat savedScale;
@property (nonatomic, assign) BOOL panelExpanded;
@property (nonatomic, assign) BOOL metalViewsSynced;
@property (nonatomic, assign) CFTimeInterval lastTickTime;
@property (nonatomic, assign) CGFloat pillCenterXRatio;
@property (nonatomic, assign) CGFloat pillCenterYRatio;
@end

@implementation NarutoPerfHudController

+ (instancetype)shared {
    static NarutoPerfHudController* inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[NarutoPerfHudController alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        const char* envHud = getenv("MTL_HUD_ENABLED");
        _mtlHudArmedAtBoot = (envHud && envHud[0] == '1');
        _wideEnabled = YES;   // Убираем полосы по бокам по умолчанию (можно вернуть в 1 тап)
        _fpsEnabled = YES;    // Компактная FPS-метрика (при OFF = 0% нагрузки на рендер-потоке)
        _mtlHudEnabled = _mtlHudArmedAtBoot;
        _savedScale = narutoTargetMetalScale();
        _panelExpanded = NO;
        _metalViewsSynced = NO;
        _pillCenterXRatio = 0.50;
        _pillCenterYRatio = 0.93;
        [self loadState];
        [self saveState];
        [self syncFpsCaptureFlag];
    }
    return self;
}

- (void)syncFpsCaptureFlag {
    const bool on = (self.fpsEnabled != NO);
    g_hudFpsActive.store(on, std::memory_order_relaxed);
    naruto_ios_set_fps_hud_enabled(on);
    if (!on) {
        g_lastDrawableNs.store(0, std::memory_order_relaxed);
    }
}

- (void)loadState {
    NSUserDefaults* ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:@"naruto_ios_pill_x"]) {
        _pillCenterXRatio = (CGFloat)[ud doubleForKey:@"naruto_ios_pill_x"];
    }
    if ([ud objectForKey:@"naruto_ios_pill_y"]) {
        _pillCenterYRatio = (CGFloat)[ud doubleForKey:@"naruto_ios_pill_y"];
    }
    NSString* path = narutoTogglesFilePath();
    if (!path) return;
    NSString* text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!text) return;
    for (NSString* rawLine in [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString* line = [rawLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (line.length == 0 || [line hasPrefix:@"#"]) continue;
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString* key = [[line substringToIndex:eq.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString* val = [[line substringFromIndex:eq.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if ([key isEqualToString:@"WIDE"]) _wideEnabled = [val isEqualToString:@"1"];
        else if ([key isEqualToString:@"FPS"]) _fpsEnabled = [val isEqualToString:@"1"];
        else if ([key isEqualToString:@"MTL_HUD"]) _mtlHudEnabled = [val isEqualToString:@"1"];
        else if ([key isEqualToString:@"SCALE"]) {
            double sc = [val doubleValue];
            if (sc >= 1.0 && sc <= 4.0) _savedScale = (CGFloat)sc;
        }
    }
}

- (void)saveState {
    NSString* path = narutoTogglesFilePath();
    if (!path) return;
    NSString* body = [NSString stringWithFormat:
        @"# Managed by NarutoRise iOS Quick HUD\n"
        @"WIDE=%d\n"
        @"FPS=%d\n"
        @"MTL_HUD=%d\n"
        @"SCALE=%.1f\n",
        self.wideEnabled ? 1 : 0,
        self.fpsEnabled ? 1 : 0,
        self.mtlHudEnabled ? 1 : 0,
        self.savedScale];
    [body writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

- (void)start {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.tickTimer) return;
        narutoInstallDrawableFpsHook();
        [self syncFpsCaptureFlag];
        self.lastTickTime = CACurrentMediaTime();
        NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self
               selector:@selector(onOrientationChanged:)
                   name:UIDeviceOrientationDidChangeNotification
                 object:nil];
        [nc addObserver:self
               selector:@selector(onDidBecomeActive:)
                   name:UIApplicationDidBecomeActiveNotification
                 object:nil];
        [self rescheduleTimer];
        [self ensureAttached];
    });
}

- (void)rescheduleTimer {
    if (self.tickTimer) {
        [self.tickTimer invalidate];
        self.tickTimer = nil;
    }
    NSTimeInterval interval = self.fpsEnabled ? 0.5 : 2.0;
    self.tickTimer = [NSTimer scheduledTimerWithTimeInterval:interval
                                                      target:self
                                                    selector:@selector(onTick:)
                                                    userInfo:nil
                                                     repeats:YES];
    self.tickTimer.tolerance = self.fpsEnabled ? 0.05 : 0.4;
    [[NSRunLoop mainRunLoop] addTimer:self.tickTimer forMode:NSRunLoopCommonModes];
}

- (void)onDidBecomeActive:(NSNotification*)note {
    (void)note;
    uint32_t dummyF = 0, dummyM = 0;
    naruto_ios_consume_vk_frame_stats(&dummyF, &dummyM);
    g_drawableFrames.exchange(0, std::memory_order_relaxed);
    g_maxDrawableUs.exchange(0, std::memory_order_relaxed);
    g_lastDrawableNs.store(0, std::memory_order_relaxed);
    self.lastTickTime = CACurrentMediaTime();
    self.metalViewsSynced = NO;
    [self syncMetalViewsIfNeeded:NO];
}

- (void)onOrientationChanged:(NSNotification*)note {
    (void)note;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self layoutOverlay];
        self.metalViewsSynced = NO;
        [self syncMetalViewsIfNeeded:YES];
    });
}

- (UIButton*)makeToggleButton:(SEL)action {
    UIButton* btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.titleLabel.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightSemibold];
    btn.titleLabel.adjustsFontSizeToFitWidth = YES;
    btn.titleLabel.minimumScaleFactor = 0.75;
    btn.layer.cornerRadius = 8.0;
    btn.layer.borderWidth = 1.0;
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)styleButton:(UIButton*)btn title:(NSString*)title active:(BOOL)active {
    [btn setTitle:title forState:UIControlStateNormal];
    if (active) {
        btn.backgroundColor = [UIColor colorWithRed:0.88 green:0.44 blue:0.12 alpha:0.88];
        btn.layer.borderColor = [UIColor colorWithRed:1.0 green:0.72 blue:0.35 alpha:0.95].CGColor;
        [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    } else {
        btn.backgroundColor = [UIColor colorWithWhite:0.14 alpha:0.84];
        btn.layer.borderColor = [UIColor colorWithWhite:0.45 alpha:0.65].CGColor;
        [btn setTitleColor:[UIColor colorWithWhite:0.85 alpha:1.0] forState:UIControlStateNormal];
    }
}

- (void)refreshButtons {
    [self styleButton:self.wideButton
                title:self.wideEnabled ? @"WIDE: ON" : @"WIDE: OFF"
               active:self.wideEnabled];
    [self styleButton:self.fpsButton
                title:self.fpsEnabled ? @"FPS: ON" : @"FPS: OFF"
               active:self.fpsEnabled];
    [self styleButton:self.scaleButton
                title:[NSString stringWithFormat:@"RES: %.1fx", self.savedScale]
               active:(self.savedScale <= 2.05)];
    [self styleButton:self.mtlButton
                title:self.mtlHudEnabled ? @"MTL: ON" : @"MTL: OFF"
               active:self.mtlHudEnabled];
}

- (void)ensureAttached {
    UIWindow* win = narutoFindActiveWindow();
    if (!win) return;

    if (self.attachedWindow != win || !self.overlayView || self.overlayView.superview != win) {
        [self.overlayView removeFromSuperview];
        NarutoPerfPassthroughView* ov = [[NarutoPerfPassthroughView alloc] initWithFrame:win.bounds];
        ov.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        ov.backgroundColor = [UIColor clearColor];
        ov.layer.zPosition = 9999.0;
        ov.layer.allowsGroupOpacity = NO;
        __weak typeof(self) weakHudSelf = self;
        ov.onSafeAreaChanged = ^{
            __strong typeof(self) s = weakHudSelf;
            if (s) {
                [s layoutOverlay];
                s.metalViewsSynced = NO;
                [s syncMetalViewsIfNeeded:YES];
            }
        };

        // Compact draggable pill
        UIView* pill = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 128, 24)];
        pill.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.68];
        pill.layer.cornerRadius = 12.0;
        pill.layer.borderWidth = 1.0;
        pill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.25].CGColor;
        pill.userInteractionEnabled = YES;
        pill.exclusiveTouch = YES;

        UILabel* lbl = [[UILabel alloc] initWithFrame:pill.bounds];
        lbl.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightSemibold];
        lbl.textColor = [UIColor colorWithRed:0.45 green:0.96 blue:0.55 alpha:1.0];
        lbl.textAlignment = NSTextAlignmentCenter;
        lbl.adjustsFontSizeToFitWidth = YES;
        lbl.minimumScaleFactor = 0.75;
        lbl.text = self.fpsEnabled ? @"⚡ -- FPS" : @"⚡ HUD";
        [pill addSubview:lbl];

        UITapGestureRecognizer* tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onPillTap:)];
        [pill addGestureRecognizer:tap];
        UIPanGestureRecognizer* pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPillPan:)];
        [pill addGestureRecognizer:pan];

        // Expandable 4-button toggle bar (WIDE / FPS / RES / MTL) — compact 306pt
        UIView* panel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 306, 36)];
        panel.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.88];
        panel.layer.cornerRadius = 11.0;
        panel.layer.borderWidth = 1.0;
        panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;
        panel.exclusiveTouch = YES;
        panel.hidden = !self.panelExpanded;

        self.wideButton  = [self makeToggleButton:@selector(onToggleWide:)];
        self.fpsButton   = [self makeToggleButton:@selector(onToggleFps:)];
        self.scaleButton = [self makeToggleButton:@selector(onCycleScale:)];
        self.mtlButton   = [self makeToggleButton:@selector(onToggleMtlHud:)];

        self.wideButton.frame  = CGRectMake(5,   4, 71, 28);
        self.fpsButton.frame   = CGRectMake(80,  4, 65, 28);
        self.scaleButton.frame = CGRectMake(149, 4, 77, 28);
        self.mtlButton.frame   = CGRectMake(230, 4, 71, 28);
        [panel addSubview:self.wideButton];
        [panel addSubview:self.fpsButton];
        [panel addSubview:self.scaleButton];
        [panel addSubview:self.mtlButton];

        // Short non-blocking toast for notices
        UILabel* toast = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 290, 24)];
        toast.backgroundColor = [UIColor colorWithRed:0.10 green:0.10 blue:0.14 alpha:0.92];
        toast.textColor = [UIColor colorWithRed:1.0 green:0.84 blue:0.42 alpha:1.0];
        toast.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
        toast.textAlignment = NSTextAlignmentCenter;
        toast.layer.cornerRadius = 8.0;
        toast.layer.masksToBounds = YES;
        toast.alpha = 0.0;
        toast.userInteractionEnabled = NO;

        [ov addSubview:panel];
        [ov addSubview:pill];
        [ov addSubview:toast];
        [win addSubview:ov];

        self.attachedWindow = win;
        self.overlayView = ov;
        self.pillView = pill;
        self.pillLabel = lbl;
        self.panelView = panel;
        self.toastLabel = toast;
        self.metalViewsSynced = NO;

        [self refreshButtons];
        [self layoutOverlay];
    } else if (win.subviews.lastObject != self.overlayView) {
        [win bringSubviewToFront:self.overlayView];
    }

    if (!self.metalViewsSynced) {
        [self syncMetalViewsIfNeeded:NO];
    }
}

- (void)syncMetalViewsIfNeeded:(BOOL)resetFirst {
    UIWindow* win = self.attachedWindow;
    if (!win) return;
    NSMutableArray<UIView*>* metalViews = [NSMutableArray array];
    narutoCollectMetalViews(win, metalViews);
    if (metalViews.count == 0) {
        self.metalViewsSynced = NO;
        return;
    }

    const CGFloat targetScale = narutoTargetMetalScale();
    for (UIView* mv in metalViews) {
        CAMetalLayer* layer = (CAMetalLayer*)mv.layer;
        mv.opaque = YES;
        layer.opaque = YES;
        if (std::fabs(mv.contentScaleFactor - targetScale) > 0.01) {
            mv.contentScaleFactor = targetScale;
        }
        if (std::fabs(layer.contentsScale - targetScale) > 0.01) {
            layer.contentsScale = targetScale;
            CGSize px = CGSizeMake(std::lround(mv.bounds.size.width * targetScale),
                                   std::lround(mv.bounds.size.height * targetScale));
            if (px.width > 0 && px.height > 0) {
                layer.drawableSize = px;
            }
        }
    }

    [self applyWideTransformToViews:metalViews resettingFirst:resetFirst];
    [self applyLiveMetalHudPropertyToViews:metalViews];
    self.metalViewsSynced = YES;
}

- (void)layoutOverlay {
    if (!self.overlayView || !self.pillView || !self.panelView) return;
    CGRect b = self.overlayView.bounds;
    if (b.size.width <= 0.0 || b.size.height <= 0.0) return;

    UIEdgeInsets safe = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        safe = self.overlayView.safeAreaInsets;
    }
    CGFloat leftPad   = fmax(safe.left, 26.0) + 8.0;
    CGFloat rightPad  = fmax(safe.right, 26.0) + 8.0;
    CGFloat topPad    = fmax(safe.top, 10.0) + 6.0;
    CGFloat bottomPad = fmax(safe.bottom, 12.0) + 6.0;

    CGFloat pillW = self.fpsEnabled ? 176.0 : 66.0;
    CGFloat pillH = 24.0;
    CGFloat minCx = leftPad + pillW * 0.5;
    CGFloat maxCx = b.size.width - rightPad - pillW * 0.5;
    CGFloat cx = (maxCx > minCx) ? fmin(fmax(self.pillCenterXRatio * b.size.width, minCx), maxCx) : (b.size.width * 0.5);

    CGFloat minCy = topPad + pillH * 0.5;
    CGFloat maxCy = b.size.height - bottomPad - pillH * 0.5;
    CGFloat cy = (maxCy > minCy) ? fmin(fmax(self.pillCenterYRatio * b.size.height, minCy), maxCy) : (b.size.height * 0.5);

    self.pillView.bounds = CGRectMake(0, 0, pillW, pillH);
    self.pillView.center = CGPointMake(cx, cy);
    self.pillLabel.frame = self.pillView.bounds;

    CGFloat panelW = 306.0;
    CGFloat panelH = 36.0;
    CGFloat minPx = leftPad + panelW * 0.5;
    CGFloat maxPx = b.size.width - rightPad - panelW * 0.5;
    CGFloat px = (maxPx > minPx) ? fmin(fmax(cx, minPx), maxPx) : (b.size.width * 0.5);
    CGFloat py = (cy > b.size.height * 0.5) ? (cy - pillH * 0.5 - panelH * 0.5 - 6.0)
                                            : (cy + pillH * 0.5 + panelH * 0.5 + 6.0);
    self.panelView.bounds = CGRectMake(0, 0, panelW, panelH);
    self.panelView.center = CGPointMake(px, py);

    CGFloat ty = (cy > b.size.height * 0.5) ? (py - panelH * 0.5 - 18.0) : (py + panelH * 0.5 + 18.0);
    self.toastLabel.center = CGPointMake(px, ty);
}

- (void)showToast:(NSString*)msg {
    if (!self.toastLabel) return;
    self.toastLabel.text = msg;
    [self layoutOverlay];
    [UIView animateWithDuration:0.18 animations:^{
        self.toastLabel.alpha = 1.0;
    } completion:^(BOOL finished) {
        (void)finished;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [UIView animateWithDuration:0.25 animations:^{
                self.toastLabel.alpha = 0.0;
            }];
        });
    }];
}

- (void)applyWideTransformToViews:(NSArray<UIView*>*)metalViews resettingFirst:(BOOL)resetFirst {
    UIWindow* win = self.attachedWindow;
    if (!win) return;
    CGSize sz = win.bounds.size;
    if (sz.width <= 0.0 || sz.height <= 0.0) return;

    // Only stretch horizontally when actually in landscape; never distort during portrait launch transition
    constexpr CGFloat kBaseAspect = 16.0 / 9.0;
    CGFloat scaleX = 1.0;
    if (self.wideEnabled && sz.width > sz.height) {
        CGFloat screenAspect = sz.width / sz.height;
        if (screenAspect > kBaseAspect + 0.02) {
            scaleX = fmin(screenAspect / kBaseAspect, 1.45);
        }
    }

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (UIView* mv in metalViews) {
        UIView* sup = mv.superview;
        // Prefer superview.layer.sublayerTransform so mv.transform stays Identity!
        // This prevents UIKit autoresizingMask / SDL setFrame from corrupting mv.bounds & drawableSize.
        if (sup && ![sup isKindOfClass:[UIWindow class]]) {
            if (!CGAffineTransformIsIdentity(mv.transform)) {
                mv.transform = CGAffineTransformIdentity;
            }
            if (resetFirst || !CGRectEqualToRect(mv.bounds, sup.bounds)) {
                mv.bounds = sup.bounds;
                mv.center = CGPointMake(sup.bounds.size.width * 0.5, sup.bounds.size.height * 0.5);
            }
            CATransform3D target3D = (scaleX > 1.005)
                ? CATransform3DMakeScale(scaleX, 1.0, 1.0)
                : CATransform3DIdentity;
            if (!CATransform3DEqualToTransform(sup.layer.sublayerTransform, target3D)) {
                sup.layer.sublayerTransform = target3D;
                sup.clipsToBounds = YES;
            }
        } else {
            // Fallback if metal view sits directly in UIWindow: pin bounds & center (never touch .frame while transformed)
            CGRect targetBounds = sup ? sup.bounds : win.bounds;
            mv.autoresizingMask = UIViewAutoresizingNone;
            mv.bounds = CGRectMake(0.0, 0.0, targetBounds.size.width, targetBounds.size.height);
            mv.center = CGPointMake(targetBounds.size.width * 0.5, targetBounds.size.height * 0.5);
            CGAffineTransform target = (scaleX > 1.005)
                ? CGAffineTransformMakeScale(scaleX, 1.0)
                : CGAffineTransformIdentity;
            if (!CGAffineTransformEqualToTransform(mv.transform, target)) {
                mv.transform = target;
                if (sup) sup.clipsToBounds = YES;
            }
        }
    }
    [CATransaction commit];
}

- (void)applyLiveMetalHudPropertyToViews:(NSArray<UIView*>*)metalViews {
    (void)metalViews;
    if (self.attachedWindow) {
        narutoApplyMetalHudToLayerTree(self.attachedWindow.layer, self.mtlHudEnabled);
    }
}

- (void)onPillTap:(UITapGestureRecognizer*)gr {
    (void)gr;
    if (self.attachedWindow && self.overlayView && self.attachedWindow.subviews.lastObject != self.overlayView) {
        [self.attachedWindow bringSubviewToFront:self.overlayView];
    }
    self.panelExpanded = !self.panelExpanded;
    self.panelView.hidden = !self.panelExpanded;
    [self layoutOverlay];
}

- (void)onPillPan:(UIPanGestureRecognizer*)gr {
    if (!self.overlayView) return;
    CGRect b = self.overlayView.bounds;
    if (b.size.width <= 0.0 || b.size.height <= 0.0) return;
    CGPoint delta = [gr translationInView:self.overlayView];
    [gr setTranslation:CGPointZero inView:self.overlayView];
    CGPoint c = self.pillView.center;
    c.x += delta.x;
    c.y += delta.y;
    self.pillCenterXRatio = fmin(fmax(c.x / b.size.width, 0.05), 0.95);
    self.pillCenterYRatio = fmin(fmax(c.y / b.size.height, 0.05), 0.95);
    [self layoutOverlay];
    if (gr.state == UIGestureRecognizerStateEnded) {
        NSUserDefaults* ud = [NSUserDefaults standardUserDefaults];
        [ud setDouble:self.pillCenterXRatio forKey:@"naruto_ios_pill_x"];
        [ud setDouble:self.pillCenterYRatio forKey:@"naruto_ios_pill_y"];
    }
}

- (void)onToggleWide:(UIButton*)sender {
    (void)sender;
    self.wideEnabled = !self.wideEnabled;
    [self saveState];
    [self refreshButtons];
    self.metalViewsSynced = NO;
    [self syncMetalViewsIfNeeded:YES];
    [self showToast:self.wideEnabled ? @"Полосы убраны (Full Screen)" : @"Полосы возвращены (16:9)"];
}

- (void)onToggleFps:(UIButton*)sender {
    (void)sender;
    self.fpsEnabled = !self.fpsEnabled;
    [self syncFpsCaptureFlag];
    [self rescheduleTimer];
    [self saveState];
    [self refreshButtons];
    if (!self.fpsEnabled) {
        self.pillLabel.text = @"⚡ HUD";
        self.pillLabel.textColor = [UIColor colorWithWhite:0.88 alpha:1.0];
    } else {
        uint32_t dummyF = 0, dummyM = 0;
        naruto_ios_consume_vk_frame_stats(&dummyF, &dummyM);
        g_drawableFrames.exchange(0, std::memory_order_relaxed);
        g_maxDrawableUs.exchange(0, std::memory_order_relaxed);
        self.lastTickTime = CACurrentMediaTime();
    }
    [self layoutOverlay];
}

- (void)onCycleScale:(UIButton*)sender {
    (void)sender;
    if (self.savedScale < 1.75) {
        self.savedScale = 2.0;
    } else if (self.savedScale < 2.5) {
        self.savedScale = 3.0;
    } else {
        self.savedScale = 1.5;
    }
    [self saveState];
    [self refreshButtons];
    [self showToast:[NSString stringWithFormat:@"Scale %.1fx (перезапусти игру)", self.savedScale]];
}

- (void)onToggleMtlHud:(UIButton*)sender {
    (void)sender;
    self.mtlHudEnabled = !self.mtlHudEnabled;
    NSUserDefaults* ud = [NSUserDefaults standardUserDefaults];
    [ud setBool:self.mtlHudEnabled forKey:@"MetalHudEnabled"];
    [ud setBool:self.mtlHudEnabled forKey:@"MetalHUDEnabled"];
    if (self.mtlHudEnabled) {
        setenv("MTL_HUD_ENABLED", "1", 1);
    } else {
        unsetenv("MTL_HUD_ENABLED");
    }
    [self saveState];
    [self refreshButtons];
    self.metalViewsSynced = NO;
    [self syncMetalViewsIfNeeded:NO];
    if (self.mtlHudEnabled && !self.mtlHudArmedAtBoot) {
        [self showToast:@"Metal HUD: ON (перезапусти игру)"];
    } else {
        [self showToast:self.mtlHudEnabled ? @"Metal HUD: ON" : @"Metal HUD: OFF"];
    }
}

- (void)onTick:(NSTimer*)timer {
    (void)timer;
    if (!self.attachedWindow || !self.overlayView || self.overlayView.superview != self.attachedWindow || !self.metalViewsSynced) {
        [self ensureAttached];
    } else if (self.attachedWindow.subviews.lastObject != self.overlayView) {
        [self.attachedWindow bringSubviewToFront:self.overlayView];
    }

    if (!self.fpsEnabled || !self.pillLabel) return;

    const CFTimeInterval now = CACurrentMediaTime();
    const CFTimeInterval dt = now - self.lastTickTime;
    self.lastTickTime = now;

    uint32_t vkFrames = 0;
    uint32_t vkMaxUs = 0;
    naruto_ios_consume_vk_frame_stats(&vkFrames, &vkMaxUs);

    const uint32_t drawFrames = g_drawableFrames.exchange(0, std::memory_order_relaxed);
    const uint32_t drawMaxUs = g_maxDrawableUs.exchange(0, std::memory_order_relaxed);

    const uint32_t frames = (vkFrames > 0) ? vkFrames : drawFrames;
    const uint32_t maxUs = (vkFrames > 0) ? vkMaxUs : drawMaxUs;

    if (dt > 0.05 && frames > 0) {
        const double fps = static_cast<double>(frames) / dt;
        const double avgMs = (dt * 1000.0) / static_cast<double>(frames);
        NSString* therm = narutoThermalShort();
        const double worstMs = (maxUs > 0) ? (static_cast<double>(maxUs) / 1000.0) : avgMs;
        self.pillLabel.text = [NSString stringWithFormat:@"%2.0f FPS %.1f(%.0f)ms %@",
                               fps, avgMs, worstMs, therm];
        if (fps >= 55.0) {
            self.pillLabel.textColor = [UIColor colorWithRed:0.42 green:0.96 blue:0.55 alpha:1.0];
        } else if (fps >= 35.0) {
            self.pillLabel.textColor = [UIColor colorWithRed:1.0 green:0.82 blue:0.35 alpha:1.0];
        } else {
            self.pillLabel.textColor = [UIColor colorWithRed:1.0 green:0.42 blue:0.40 alpha:1.0];
        }
    } else {
        self.pillLabel.text = [NSString stringWithFormat:@"-- FPS | %@", narutoThermalShort()];
        self.pillLabel.textColor = [UIColor colorWithWhite:0.80 alpha:1.0];
    }
}

@end

__attribute__((constructor, used))
static void naruto_ios_perf_hud_init(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [[NarutoPerfHudController shared] start];
    });
}
