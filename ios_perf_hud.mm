// Native iOS A19 Quick-Control & Metrics Overlay for Naruto: Rise of a Ninja.
// Self-contained, ARC-enabled, zero-overhead when collapsed/disabled.
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <mach/mach.h>
#import <objc/message.h>

#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <time.h>

namespace {
std::atomic<uint32_t> g_presentFrames{0};
std::atomic<uint64_t> g_lastPresentNs{0};
std::atomic<uint32_t> g_maxFrameUs{0};
}  // namespace

extern "C" __attribute__((visibility("default"), used)) void naruto_ios_note_frame_present(void) {
    g_presentFrames.fetch_add(1, std::memory_order_relaxed);
    const uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const uint64_t prevNs = g_lastPresentNs.exchange(nowNs, std::memory_order_relaxed);
    if (prevNs != 0 && nowNs > prevNs) {
        const uint64_t deltaUs = (nowNs - prevNs) / 1000ULL;
        if (deltaUs < 500000ULL) {
            uint32_t cur = g_maxFrameUs.load(std::memory_order_relaxed);
            const uint32_t d = static_cast<uint32_t>(deltaUs);
            while (d > cur && !g_maxFrameUs.compare_exchange_weak(cur, d, std::memory_order_relaxed)) {
            }
        }
    }
}

static NSString* narutoTogglesFilePath(void) {
    const char* home = getenv("HOME");
    if (!home || !home[0]) return nil;
    return [NSString stringWithFormat:@"%s/Documents/user/ios_toggles.cfg", home];
}

static uint32_t narutoCurrentMemoryMB(void) {
    task_vm_info_data_t vmInfo;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &count) == KERN_SUCCESS) {
        return static_cast<uint32_t>(vmInfo.phys_footprint / (1024ULL * 1024ULL));
    }
    return 0;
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

// Passthrough container: touches outside visible pill/bar pass straight to the game & vpad.
@interface NarutoPerfPassthroughView : UIView
@property (nonatomic, copy) void (^onSafeAreaChanged)(void);
@end

@implementation NarutoPerfPassthroughView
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
@property (nonatomic, strong) UIButton* mtlButton;
@property (nonatomic, strong) UILabel* toastLabel;
@property (nonatomic, strong) NSTimer* tickTimer;
@property (nonatomic, assign) BOOL wideEnabled;
@property (nonatomic, assign) BOOL fpsEnabled;
@property (nonatomic, assign) BOOL mtlHudEnabled;
@property (nonatomic, assign) BOOL mtlHudArmedAtBoot;
@property (nonatomic, assign) BOOL panelExpanded;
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
        _fpsEnabled = YES;    // Компактная FPS-метрика включена по умолчанию (выкл в 1 тап)
        _mtlHudEnabled = _mtlHudArmedAtBoot;
        _panelExpanded = NO;
        _pillCenterXRatio = 0.50;
        _pillCenterYRatio = 0.93;
        [self loadState];
        [self saveState];
    }
    return self;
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
    }
}

- (void)saveState {
    NSString* path = narutoTogglesFilePath();
    if (!path) return;
    NSString* body = [NSString stringWithFormat:
        @"# Managed by NarutoRise iOS Quick HUD\n"
        @"WIDE=%d\n"
        @"FPS=%d\n"
        @"MTL_HUD=%d\n",
        self.wideEnabled ? 1 : 0,
        self.fpsEnabled ? 1 : 0,
        self.mtlHudEnabled ? 1 : 0];
    [body writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

- (void)start {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.tickTimer) return;
        self.lastTickTime = CACurrentMediaTime();
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onOrientationChanged:)
                                                     name:UIDeviceOrientationDidChangeNotification
                                                   object:nil];
        self.tickTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                          target:self
                                                        selector:@selector(onTick:)
                                                        userInfo:nil
                                                         repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:self.tickTimer forMode:NSRunLoopCommonModes];
        [self ensureAttached];
    });
}

- (void)onOrientationChanged:(NSNotification*)note {
    (void)note;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self layoutOverlay];
        [self applyWideTransformResettingFirst:YES];
    });
}

- (UIButton*)makeToggleButton:(SEL)action {
    UIButton* btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.titleLabel.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightSemibold];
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
    [self styleButton:self.mtlButton
                title:self.mtlHudEnabled ? @"MTL HUD: ON" : @"MTL HUD: OFF"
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
        __weak typeof(self) weakHudSelf = self;
        ov.onSafeAreaChanged = ^{
            __strong typeof(self) s = weakHudSelf;
            if (s) [s layoutOverlay];
        };

        // Compact draggable pill
        UIView* pill = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 128, 24)];
        pill.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.68];
        pill.layer.cornerRadius = 12.0;
        pill.layer.borderWidth = 1.0;
        pill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.25].CGColor;
        pill.userInteractionEnabled = YES;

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

        // Expandable toggle bar
        UIView* panel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 294, 38)];
        panel.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.86];
        panel.layer.cornerRadius = 12.0;
        panel.layer.borderWidth = 1.0;
        panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
        panel.hidden = !self.panelExpanded;

        self.wideButton = [self makeToggleButton:@selector(onToggleWide:)];
        self.fpsButton = [self makeToggleButton:@selector(onToggleFps:)];
        self.mtlButton = [self makeToggleButton:@selector(onToggleMtlHud:)];

        self.wideButton.frame = CGRectMake(6, 5, 88, 28);
        self.fpsButton.frame = CGRectMake(100, 5, 84, 28);
        self.mtlButton.frame = CGRectMake(190, 5, 98, 28);
        [panel addSubview:self.wideButton];
        [panel addSubview:self.fpsButton];
        [panel addSubview:self.mtlButton];

        // Short non-blocking toast for Metal HUD relaunch notice
        UILabel* toast = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 270, 24)];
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

        [self refreshButtons];
        [self layoutOverlay];
    } else if (win.subviews.lastObject != self.overlayView) {
        [win bringSubviewToFront:self.overlayView];
    }

    [self applyWideTransformResettingFirst:NO];
    [self applyLiveMetalHudProperty];
}

- (void)layoutOverlay {
    if (!self.overlayView || !self.pillView || !self.panelView) return;
    CGRect b = self.overlayView.bounds;
    if (b.size.width <= 0.0 || b.size.height <= 0.0) return;

    UIEdgeInsets safe = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        safe = self.overlayView.safeAreaInsets;
    }
    // Keep pill & panel cleanly inside iPhone 17 rounded corners, Dynamic Island, and Home bar
    CGFloat leftPad   = fmax(safe.left, 22.0) + 6.0;
    CGFloat rightPad  = fmax(safe.right, 22.0) + 6.0;
    CGFloat topPad    = fmax(safe.top, 8.0) + 4.0;
    CGFloat bottomPad = fmax(safe.bottom, 10.0) + 4.0;

    CGFloat pillW = self.fpsEnabled ? 198.0 : 64.0;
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

    CGFloat panelW = 294.0;
    CGFloat panelH = 38.0;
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

- (void)applyWideTransformResettingFirst:(BOOL)resetFirst {
    UIWindow* win = self.attachedWindow;
    if (!win) return;
    CGSize sz = win.bounds.size;
    if (sz.width <= 0.0 || sz.height <= 0.0) return;

    CGFloat longSide = fmax(sz.width, sz.height);
    CGFloat shortSide = fmin(sz.width, sz.height);
    CGFloat screenAspect = longSide / shortSide;
    constexpr CGFloat kBaseAspect = 16.0 / 9.0;
    CGFloat scaleX = 1.0;
    if (self.wideEnabled && screenAspect > kBaseAspect + 0.02) {
        scaleX = fmin(screenAspect / kBaseAspect, 1.45);
    }

    NSMutableArray<UIView*>* metalViews = [NSMutableArray array];
    narutoCollectMetalViews(win, metalViews);
    for (UIView* mv in metalViews) {
        if (resetFirst) {
            mv.transform = CGAffineTransformIdentity;
            if (mv.superview) {
                mv.frame = mv.superview.bounds;
            }
        }
        CGAffineTransform target = (scaleX > 1.005)
            ? CGAffineTransformMakeScale(scaleX, 1.0)
            : CGAffineTransformIdentity;
        if (!CGAffineTransformEqualToTransform(mv.transform, target)) {
            mv.transform = target;
            if (mv.superview) mv.superview.clipsToBounds = YES;
        }
    }
}

- (void)applyLiveMetalHudProperty {
    UIWindow* win = self.attachedWindow;
    if (!win) return;
    SEL setHudSel = NSSelectorFromString(@"setDeveloperHUDProperties:");
    NSDictionary* props = @{@"mode": self.mtlHudEnabled ? @"default" : @"disabled"};
    NSMutableArray<UIView*>* metalViews = [NSMutableArray array];
    narutoCollectMetalViews(win, metalViews);
    for (UIView* mv in metalViews) {
        CAMetalLayer* layer = (CAMetalLayer*)mv.layer;
        if (layer && [layer respondsToSelector:setHudSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(layer, setHudSel, props);
        }
    }
}

- (void)onPillTap:(UITapGestureRecognizer*)gr {
    (void)gr;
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
    [self applyWideTransformResettingFirst:YES];
    [self showToast:self.wideEnabled ? @"Полосы убраны (Full Screen)" : @"Полосы возвращены (16:9)"];
}

- (void)onToggleFps:(UIButton*)sender {
    (void)sender;
    self.fpsEnabled = !self.fpsEnabled;
    [self saveState];
    [self refreshButtons];
    if (!self.fpsEnabled) {
        self.pillLabel.text = @"⚡ HUD";
        self.pillLabel.textColor = [UIColor colorWithWhite:0.88 alpha:1.0];
    }
    [self layoutOverlay];
}

- (void)onToggleMtlHud:(UIButton*)sender {
    (void)sender;
    self.mtlHudEnabled = !self.mtlHudEnabled;
    if (self.mtlHudEnabled) {
        setenv("MTL_HUD_ENABLED", "1", 1);
    } else {
        unsetenv("MTL_HUD_ENABLED");
    }
    [self saveState];
    [self refreshButtons];
    [self applyLiveMetalHudProperty];
    if (self.mtlHudEnabled && !self.mtlHudArmedAtBoot) {
        [self showToast:@"Metal HUD: ON (перезапусти игру)"];
    } else {
        [self showToast:self.mtlHudEnabled ? @"Metal HUD: ON" : @"Metal HUD: OFF"];
    }
}

- (void)onTick:(NSTimer*)timer {
    (void)timer;
    [self ensureAttached];

    const CFTimeInterval now = CACurrentMediaTime();
    const CFTimeInterval dt = now - self.lastTickTime;
    self.lastTickTime = now;

    const uint32_t frames = g_presentFrames.exchange(0, std::memory_order_relaxed);
    const uint32_t maxUs = g_maxFrameUs.exchange(0, std::memory_order_relaxed);

    if (!self.fpsEnabled || !self.pillLabel) return;

    if (dt > 0.05 && frames > 0) {
        const double fps = static_cast<double>(frames) / dt;
        const double avgMs = (dt * 1000.0) / static_cast<double>(frames);
        const uint32_t ramMB = narutoCurrentMemoryMB();
        NSString* therm = narutoThermalShort();
        (void)maxUs;
        self.pillLabel.text = [NSString stringWithFormat:@"%2.0f FPS | %.1fms | %uM %@",
                               fps, avgMs, ramMB, therm];
        if (fps >= 55.0) {
            self.pillLabel.textColor = [UIColor colorWithRed:0.42 green:0.96 blue:0.55 alpha:1.0];
        } else if (fps >= 35.0) {
            self.pillLabel.textColor = [UIColor colorWithRed:1.0 green:0.82 blue:0.35 alpha:1.0];
        } else {
            self.pillLabel.textColor = [UIColor colorWithRed:1.0 green:0.42 blue:0.40 alpha:1.0];
        }
    } else {
        const uint32_t ramMB = narutoCurrentMemoryMB();
        self.pillLabel.text = [NSString stringWithFormat:@"-- FPS | %uM %@", ramMB, narutoThermalShort()];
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
