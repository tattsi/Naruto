// Native iOS A19 Quick-Control & Metrics Overlay for Naruto: Rise of a Ninja (v23.19 FINAL DRAW-DIST+30HZ METAL 3).
// Self-contained, ARC-enabled, zero CAMetalLayer swizzle, zero background timer when FPS is OFF.
// Synchronized with backend_metal.mm (SETTINGS -> DISPLAY & EDIT -> A19 GFX) via ios_toggles.cfg.
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>

#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>

extern "C" void naruto_ios_set_fps_hud_enabled(bool enabled);
extern "C" void naruto_ios_consume_vk_frame_stats(uint32_t* outFrames, uint32_t* outMaxUs);

namespace {
static int hudGetBackendInt(const char* sym, int fallback, bool* outFound = nullptr) {
    using GetFn = int (*)(void);
    if (auto fn = reinterpret_cast<GetFn>(dlsym(RTLD_DEFAULT, sym))) {
        if (outFound) *outFound = true;
        return fn();
    }
    if (outFound) *outFound = false;
    return fallback;
}

static bool hudSetBackendInt(const char* sym, int val) {
    using SetFn = void (*)(int);
    if (auto fn = reinterpret_cast<SetFn>(dlsym(RTLD_DEFAULT, sym))) {
        fn(val);
        return true;
    }
    return false;
}

static bool hudIsNativeMetalActive(void) {
    bool found = false;
    int active = hudGetBackendInt("naruto_ios_is_metal_backend_active", 0, &found);
    if (found) return active != 0;
    const char* envBe = getenv("NARUTO_IOS_BACKEND");
    return !(envBe && std::strcmp(envBe, "vulkan") == 0);
}
}  // namespace

static NSString* narutoTogglesFilePath(void) {
    const char* home = getenv("HOME");
    if (!home || !home[0]) return nil;
    return [NSString stringWithFormat:@"%s/Documents/user/ios_toggles.cfg", home];
}

static NSString* narutoThermalShort(void) {
    switch ([NSProcessInfo processInfo].thermalState) {
        case NSProcessInfoThermalStateNominal:  return @"OK";
        case NSProcessInfoThermalStateFair:     return @"WARM";
        case NSProcessInfoThermalStateSerious:  return @"HOT";
        case NSProcessInfoThermalStateCritical: return @"THROT";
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
@property (nonatomic, strong) UIButton* ddButton;
@property (nonatomic, strong) UIButton* capButton;
@property (nonatomic, strong) UIButton* fxButton;
@property (nonatomic, strong) UIButton* fpsButton;
@property (nonatomic, strong) UIButton* mtlButton;
@property (nonatomic, strong) UILabel* toastLabel;
@property (nonatomic, strong) NSTimer* tickTimer;
@property (nonatomic, assign) int wideMode;          // 0=16:9, 1=Stretch
@property (nonatomic, assign) int ddMode;            // 0=Ultra, 1=High, 2=Med, 3=Low
@property (nonatomic, assign) int fpsCapMode;        // 60 or 30
@property (nonatomic, assign) int fxMode;            // 0=OFF, 1=MetalFX Spatial
@property (nonatomic, assign) BOOL fpsEnabled;
@property (nonatomic, assign) BOOL mtlHudEnabled;
@property (nonatomic, assign) NSUInteger toastSeq;
@property (nonatomic, assign) BOOL mtlHudArmedAtBoot;
@property (nonatomic, assign) BOOL panelExpanded;
@property (nonatomic, assign) BOOL started;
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
        _wideMode = 1;
        _ddMode = 2;
        _fpsCapMode = 60;
        _fxMode = 0;
        _fpsEnabled = YES;
        _mtlHudEnabled = _mtlHudArmedAtBoot;
        _panelExpanded = NO;
        _started = NO;
        _metalViewsSynced = NO;
        _pillCenterXRatio = 0.50;
        _pillCenterYRatio = 0.93;
        [self loadState];
        [self syncFpsCaptureFlag];
    }
    return self;
}

- (void)syncFpsCaptureFlag {
    naruto_ios_set_fps_hud_enabled(self.fpsEnabled != NO);
}

- (void)loadState {
    NSUserDefaults* ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:@"naruto_ios_pill_x"]) {
        _pillCenterXRatio = (CGFloat)[ud doubleForKey:@"naruto_ios_pill_x"];
    }
    if ([ud objectForKey:@"naruto_ios_pill_y"]) {
        _pillCenterYRatio = (CGFloat)[ud doubleForKey:@"naruto_ios_pill_y"];
    }

    bool hasWide = false, hasDd = false, hasCap = false, hasFx = false, hasFps = false, hasMtl = false;
    int w = hudGetBackendInt("naruto_ios_get_wide_mode", 1, &hasWide);
    int dd = hudGetBackendInt("naruto_ios_get_draw_dist_mode", 2, &hasDd);
    int fc = hudGetBackendInt("naruto_ios_get_fps_cap_mode", 60, &hasCap);
    int fx = hudGetBackendInt("naruto_ios_get_metalfx_enabled", 0, &hasFx);
    int f = hudGetBackendInt("naruto_ios_get_fps_meter_enabled", 1, &hasFps);
    int m = hudGetBackendInt("naruto_ios_get_metal_hud_enabled", _mtlHudArmedAtBoot ? 1 : 0, &hasMtl);
    if (hasWide) _wideMode = w ? 1 : 0;
    if (hasDd) _ddMode = (dd >= 0 && dd <= 3) ? dd : 2;
    if (hasCap) _fpsCapMode = (fc == 30) ? 30 : 60;
    if (hasFx) _fxMode = (fx == 1) ? 1 : 0;
    if (hasFps) _fpsEnabled = (f != 0);
    if (hasMtl) _mtlHudEnabled = (m != 0);
    if (hasWide && hasDd && hasCap && hasFx && hasFps && hasMtl) return;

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
        if (!hasWide && [key isEqualToString:@"WIDE"]) {
            _wideMode = ([val intValue] != 0) ? 1 : 0;
        } else if (!hasFx && [key isEqualToString:@"NARUTO_IOS_METALFX"]) {
            _fxMode = ([val intValue] == 1) ? 1 : 0;
        } else if (!hasFps && ([key isEqualToString:@"FPS"] || [key isEqualToString:@"NARUTO_IOS_FPS_HUD"])) {
            _fpsEnabled = [val isEqualToString:@"1"];
        } else if (!hasMtl && ([key isEqualToString:@"MTL_HUD"] || [key isEqualToString:@"MTL_HUD_ENABLED"]) && !getenv("MTL_HUD_ENABLED")) {
            _mtlHudEnabled = [val isEqualToString:@"1"];
        } else if (!hasDd && ([key isEqualToString:@"DRAW_DIST"] || [key isEqualToString:@"NARUTO_IOS_DRAW_DIST"])) {
            int dv = [val intValue];
            if (dv >= 0 && dv <= 3) _ddMode = dv;
        } else if (!hasCap && ([key isEqualToString:@"FPS_CAP"] || [key isEqualToString:@"NARUTO_IOS_FPS_CAP"])) {
            _fpsCapMode = ([val intValue] == 30) ? 30 : 60;
        }
    }
}

- (void)saveStatePreservingUnknownKeys {
    NSString* path = narutoTogglesFilePath();
    if (!path) return;
    NSMutableArray<NSString*>* kept = [NSMutableArray array];
    NSString* existing = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (existing) {
        for (NSString* rawLine in [existing componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
            NSString* t = [rawLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (t.length == 0) continue;
            if ([t hasPrefix:@"WIDE="] || [t hasPrefix:@"FPS="] || [t hasPrefix:@"MTL_HUD="] ||
                [t hasPrefix:@"MTL_HUD_ENABLED="] || [t hasPrefix:@"NARUTO_IOS_FPS_HUD="] ||
                [t hasPrefix:@"NARUTO_IOS_METALFX="] || [t hasPrefix:@"DRAW_DIST="] ||
                [t hasPrefix:@"NARUTO_IOS_DRAW_DIST="] || [t hasPrefix:@"FPS_CAP="] ||
                [t hasPrefix:@"NARUTO_IOS_FPS_CAP="] || [t hasPrefix:@"DRS="] ||
                [t hasPrefix:@"NARUTO_IOS_DRS="]) {
                continue;
            }
            [kept addObject:t];
        }
    }
    [kept addObject:[NSString stringWithFormat:@"WIDE=%d", self.wideMode ? 1 : 0]];
    [kept addObject:[NSString stringWithFormat:@"FPS=%d", self.fpsEnabled ? 1 : 0]];
    [kept addObject:[NSString stringWithFormat:@"MTL_HUD=%d", self.mtlHudEnabled ? 1 : 0]];
    [kept addObject:[NSString stringWithFormat:@"NARUTO_IOS_METALFX=%d", self.fxMode ? 1 : 0]];
    [kept addObject:[NSString stringWithFormat:@"DRAW_DIST=%d", self.ddMode]];
    [kept addObject:[NSString stringWithFormat:@"FPS_CAP=%d", (self.fpsCapMode == 30) ? 30 : 60]];
    NSString* body = [[kept componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
    [body writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

- (void)start {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.started) return;
        self.started = YES;
        [self loadState];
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
        [nc addObserver:self
               selector:@selector(onDidEnterBackground:)
                   name:UIApplicationDidEnterBackgroundNotification
                 object:nil];
        if (@available(iOS 13.0, *)) {
            [nc addObserver:self
                   selector:@selector(onDidEnterBackground:)
                       name:UISceneDidEnterBackgroundNotification
                     object:nil];
            [nc addObserver:self
                   selector:@selector(onDidBecomeActive:)
                       name:UISceneDidActivateNotification
                     object:nil];
        }
        [nc addObserver:self
               selector:@selector(onExternalTogglesChanged:)
                   name:@"NarutoIosTogglesDidChangeNotification"
                 object:nil];
        [self ensureAttached];
        [self rescheduleTimer];
    });
}

- (void)onExternalTogglesChanged:(NSNotification*)note {
    (void)note;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self loadState];
        [self syncFpsCaptureFlag];
        if (!self.fpsEnabled && self.pillLabel) {
            self.pillLabel.text = @"⚡ HUD";
            self.pillLabel.textColor = [UIColor colorWithWhite:0.88 alpha:1.0];
        } else if (self.fpsEnabled) {
            uint32_t dummyF = 0, dummyM = 0;
            naruto_ios_consume_vk_frame_stats(&dummyF, &dummyM);
            self.lastTickTime = CACurrentMediaTime();
        }
        [self refreshButtons];
        self.metalViewsSynced = NO;
        [self syncMetalViewsIfNeeded:YES];
        [self rescheduleTimer];
        [self layoutOverlay];
    });
}

- (void)rescheduleTimer {
    if (self.tickTimer) {
        [self.tickTimer invalidate];
        self.tickTimer = nil;
    }
    if (!self.fpsEnabled && self.attachedWindow && self.overlayView && self.metalViewsSynced) {
        return;
    }
    NSTimeInterval interval = self.fpsEnabled ? 0.5 : 1.0;
    self.tickTimer = [NSTimer scheduledTimerWithTimeInterval:interval
                                                      target:self
                                                    selector:@selector(onTick:)
                                                    userInfo:nil
                                                     repeats:YES];
    self.tickTimer.tolerance = self.fpsEnabled ? 0.05 : 0.2;
    [[NSRunLoop mainRunLoop] addTimer:self.tickTimer forMode:NSRunLoopCommonModes];
}

- (void)onDidEnterBackground:(NSNotification*)note {
    (void)note;
    if (self.tickTimer) {
        [self.tickTimer invalidate];
        self.tickTimer = nil;
    }
}

- (void)onDidBecomeActive:(NSNotification*)note {
    (void)note;
    uint32_t dummyF = 0, dummyM = 0;
    naruto_ios_consume_vk_frame_stats(&dummyF, &dummyM);
    self.lastTickTime = CACurrentMediaTime();
    self.metalViewsSynced = NO;
    [self ensureAttached];
    [self syncMetalViewsIfNeeded:NO];
    [self rescheduleTimer];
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
    btn.titleLabel.font = [UIFont monospacedSystemFontOfSize:10.0 weight:UIFontWeightSemibold];
    btn.titleLabel.adjustsFontSizeToFitWidth = YES;
    btn.titleLabel.minimumScaleFactor = 0.72;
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
    static NSString* const kDdLabels[4] = {@"DD: ULT", @"DD: HI", @"DD: MED", @"DD: LOW"};
    int dd = (self.ddMode >= 0 && self.ddMode <= 3) ? self.ddMode : 2;
    [self styleButton:self.wideButton
                title:(self.wideMode != 0) ? @"WIDE: ON" : @"WIDE: 16:9"
               active:(self.wideMode != 0)];
    [self styleButton:self.ddButton
                title:kDdLabels[dd]
               active:(dd != 0)];
    [self styleButton:self.capButton
                title:(self.fpsCapMode == 30) ? @"30 FPS" : @"60 FPS"
               active:(self.fpsCapMode == 30)];
    [self styleButton:self.fxButton
                title:(self.fxMode != 0) ? @"MFX: ON" : @"MFX: OFF"
               active:(self.fxMode != 0)];
    [self styleButton:self.fpsButton
                title:self.fpsEnabled ? @"FPS: ON" : @"FPS: OFF"
               active:self.fpsEnabled];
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

        UIView* pill = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 128, 24)];
        pill.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.68];
        pill.layer.cornerRadius = 12.0;
        pill.layer.borderWidth = 1.0;
        pill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.25].CGColor;
        pill.userInteractionEnabled = YES;
        pill.exclusiveTouch = NO;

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

        UIView* panel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 424, 36)];
        panel.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.88];
        panel.layer.cornerRadius = 11.0;
        panel.layer.borderWidth = 1.0;
        panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;
        panel.exclusiveTouch = NO;
        panel.hidden = !self.panelExpanded;

        self.wideButton = [self makeToggleButton:@selector(onToggleWide:)];
        self.ddButton   = [self makeToggleButton:@selector(onToggleDrawDist:)];
        self.capButton  = [self makeToggleButton:@selector(onToggleFpsCap:)];
        self.fxButton   = [self makeToggleButton:@selector(onToggleMetalFx:)];
        self.fpsButton  = [self makeToggleButton:@selector(onToggleFps:)];
        self.mtlButton  = [self makeToggleButton:@selector(onToggleMtlHud:)];

        self.wideButton.frame = CGRectMake(5,   4, 66, 28);
        self.ddButton.frame   = CGRectMake(75,  4, 68, 28);
        self.capButton.frame  = CGRectMake(147, 4, 64, 28);
        self.fxButton.frame   = CGRectMake(215, 4, 66, 28);
        self.fpsButton.frame  = CGRectMake(285, 4, 65, 28);
        self.mtlButton.frame  = CGRectMake(354, 4, 65, 28);
        [panel addSubview:self.wideButton];
        [panel addSubview:self.ddButton];
        [panel addSubview:self.capButton];
        [panel addSubview:self.fxButton];
        [panel addSubview:self.fpsButton];
        [panel addSubview:self.mtlButton];

        UILabel* toast = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 304, 24)];
        toast.backgroundColor = [UIColor colorWithRed:0.10 green:0.10 blue:0.14 alpha:0.92];
        toast.textColor = [UIColor colorWithRed:1.0 green:0.84 blue:0.42 alpha:1.0];
        toast.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
        toast.textAlignment = NSTextAlignmentCenter;
        toast.adjustsFontSizeToFitWidth = YES;
        toast.minimumScaleFactor = 0.72;
        toast.layer.cornerRadius = 8.0;
        toast.layer.masksToBounds = YES;
        toast.alpha = 0.0;
        toast.hidden = YES;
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

    for (UIView* mv in metalViews) {
        mv.opaque = YES;
        mv.layer.opaque = YES;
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

    CGFloat pillW = self.fpsEnabled ? 192.0 : 66.0;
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

    CGFloat panelW = 424.0;
    CGFloat panelH = 36.0;
    CGFloat availW = fmax(220.0, b.size.width - leftPad - rightPad);
    CGFloat pScale = fmin(1.0, availW / panelW);
    CGFloat effW = panelW * pScale;
    CGFloat effH = panelH * pScale;
    CGFloat minPx = leftPad + effW * 0.5;
    CGFloat maxPx = b.size.width - rightPad - effW * 0.5;
    CGFloat px = (maxPx > minPx) ? fmin(fmax(cx, minPx), maxPx) : (b.size.width * 0.5);
    CGFloat py = (cy > b.size.height * 0.5) ? (cy - pillH * 0.5 - effH * 0.5 - 6.0)
                                            : (cy + pillH * 0.5 + effH * 0.5 + 6.0);
    self.panelView.transform = CGAffineTransformIdentity;
    self.panelView.bounds = CGRectMake(0, 0, panelW, panelH);
    self.panelView.transform = (pScale < 0.999) ? CGAffineTransformMakeScale(pScale, pScale) : CGAffineTransformIdentity;
    self.panelView.center = CGPointMake(px, py);

    CGFloat ty = (cy > b.size.height * 0.5) ? (py - effH * 0.5 - 18.0) : (py + effH * 0.5 + 18.0);
    self.toastLabel.center = CGPointMake(px, ty);
}

- (void)showToast:(NSString*)msg {
    if (!self.toastLabel) return;
    NSUInteger seq = ++self.toastSeq;
    self.toastLabel.text = msg;
    self.toastLabel.hidden = NO;
    [self layoutOverlay];
    [UIView animateWithDuration:0.18 animations:^{
        self.toastLabel.alpha = 1.0;
    } completion:^(BOOL finished) {
        (void)finished;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (self.toastSeq != seq) return;
            [UIView animateWithDuration:0.25 animations:^{
                self.toastLabel.alpha = 0.0;
            } completion:^(BOOL f2) {
                (void)f2;
                if (self.toastSeq == seq) self.toastLabel.hidden = YES;
            }];
        });
    }];
}

- (void)applyWideTransformToViews:(NSArray<UIView*>*)metalViews resettingFirst:(BOOL)resetFirst {
    UIWindow* win = self.attachedWindow;
    if (!win) return;
    CGSize sz = win.bounds.size;
    if (sz.width <= 0.0 || sz.height <= 0.0) return;

    const bool nativeMetal = hudIsNativeMetalActive();
    constexpr CGFloat kBaseAspect = 16.0 / 9.0;
    CGFloat scaleX = 1.0;
    if (!nativeMetal && self.wideMode != 0 && sz.width > sz.height) {
        CGFloat screenAspect = sz.width / sz.height;
        if (screenAspect > kBaseAspect + 0.02) {
            scaleX = fmin(screenAspect / kBaseAspect, 1.45);
        }
    }

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (UIView* mv in metalViews) {
        UIView* sup = mv.superview;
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
    self.wideMode = self.wideMode ? 0 : 1;
    if (!hudSetBackendInt("naruto_ios_set_wide_mode", self.wideMode)) {
        [self saveStatePreservingUnknownKeys];
    }
    [self refreshButtons];
    self.metalViewsSynced = NO;
    [self syncMetalViewsIfNeeded:YES];
    NSString* msg = self.wideMode ? @"WIDE: ON (Весь экран)" : @"WIDE: 16:9 (Оригинал)";
    [self showToast:msg];
}

- (void)onToggleDrawDist:(UIButton*)sender {
    (void)sender;
    self.ddMode = (self.ddMode + 1) % 4;
    if (!hudSetBackendInt("naruto_ios_set_draw_dist_mode", self.ddMode)) {
        char buf[8];
        snprintf(buf, sizeof(buf), "%d", self.ddMode);
        setenv("NARUTO_IOS_DRAW_DIST", buf, 1);
        [self saveStatePreservingUnknownKeys];
    }
    [self refreshButtons];
    static NSString* const kDdToasts[4] = {
        @"Draw Distance: Ultra (100% оригинал)",
        @"Draw Distance: High (80%)",
        @"Draw Distance: Med (65% — баланс Конохи)",
        @"Draw Distance: Low (50% — макс FPS)"
    };
    [self showToast:kDdToasts[self.ddMode]];
}

- (void)onToggleFpsCap:(UIButton*)sender {
    (void)sender;
    self.fpsCapMode = (self.fpsCapMode == 30) ? 60 : 30;
    if (!hudSetBackendInt("naruto_ios_set_fps_cap_mode", self.fpsCapMode)) {
        char buf[8];
        snprintf(buf, sizeof(buf), "%d", self.fpsCapMode);
        setenv("NARUTO_IOS_FPS_CAP", buf, 1);
        [self saveStatePreservingUnknownKeys];
    }
    [self refreshButtons];
    NSString* msg = (self.fpsCapMode == 30)
        ? @"30 FPS Коноха (холодный режим, бои 60 FPS)"
        : @"60 FPS везде (интерполяция Конохи)";
    [self showToast:msg];
}

- (void)onToggleMetalFx:(UIButton*)sender {
    (void)sender;
    self.fxMode = self.fxMode ? 0 : 1;
    if (!hudSetBackendInt("naruto_ios_set_metalfx_enabled", self.fxMode)) {
        char buf[4];
        snprintf(buf, sizeof(buf), "%d", self.fxMode);
        setenv("NARUTO_IOS_METALFX", buf, 1);
        [self saveStatePreservingUnknownKeys];
    }
    [self refreshButtons];
    NSString* msg = self.fxMode ? @"MetalFX Spatial: ON" : @"MetalFX: OFF (1-pass Bilinear)";
    [self showToast:msg];
}

- (void)onToggleFps:(UIButton*)sender {
    (void)sender;
    self.fpsEnabled = !self.fpsEnabled;
    if (!hudSetBackendInt("naruto_ios_set_fps_meter_enabled", self.fpsEnabled ? 1 : 0)) {
        [self syncFpsCaptureFlag];
        [self saveStatePreservingUnknownKeys];
    }
    [self refreshButtons];
    if (!self.fpsEnabled) {
        self.pillLabel.text = @"⚡ HUD";
        self.pillLabel.textColor = [UIColor colorWithWhite:0.88 alpha:1.0];
    } else {
        uint32_t dummyF = 0, dummyM = 0;
        naruto_ios_consume_vk_frame_stats(&dummyF, &dummyM);
        self.lastTickTime = CACurrentMediaTime();
    }
    [self rescheduleTimer];
    [self layoutOverlay];
}

- (void)onToggleMtlHud:(UIButton*)sender {
    (void)sender;
    self.mtlHudEnabled = !self.mtlHudEnabled;
    NSUserDefaults* ud = [NSUserDefaults standardUserDefaults];
    [ud setBool:self.mtlHudEnabled forKey:@"MetalHudEnabled"];
    [ud setBool:self.mtlHudEnabled forKey:@"MetalHUDEnabled"];
    if (!hudSetBackendInt("naruto_ios_set_metal_hud_enabled", self.mtlHudEnabled ? 1 : 0)) {
        if (self.mtlHudEnabled) {
            setenv("MTL_HUD_ENABLED", "1", 1);
        } else {
            unsetenv("MTL_HUD_ENABLED");
        }
        [self saveStatePreservingUnknownKeys];
    }
    [self refreshButtons];
    self.metalViewsSynced = NO;
    [self syncMetalViewsIfNeeded:NO];
    if (self.mtlHudEnabled && !self.mtlHudArmedAtBoot) {
        [self showToast:@"Metal HUD: ON (перезапусти если не виден)"];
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

    if (!self.fpsEnabled) {
        if (self.attachedWindow && self.overlayView && self.metalViewsSynced) {
            [self rescheduleTimer];
        }
        return;
    }
    if (!self.pillLabel) return;

    const CFTimeInterval now = CACurrentMediaTime();
    const CFTimeInterval dt = now - self.lastTickTime;
    self.lastTickTime = now;

    uint32_t frames = 0;
    uint32_t maxUs = 0;
    naruto_ios_consume_vk_frame_stats(&frames, &maxUs);

    if (dt > 0.05 && frames > 0) {
        const double fps = static_cast<double>(frames) / dt;
        const double avgMs = (dt * 1000.0) / static_cast<double>(frames);
        NSString* therm = narutoThermalShort();
        const double worstMs = (maxUs > 0) ? (static_cast<double>(maxUs) / 1000.0) : avgMs;
        self.pillLabel.text = [NSString stringWithFormat:@"%2.0f FPS %.1f(%.0f)ms %@",
                               fps, avgMs, worstMs, therm];
        const double greenFloor = (self.fpsCapMode == 30) ? 28.0 : 55.0;
        const double yellowFloor = (self.fpsCapMode == 30) ? 22.0 : 35.0;
        if (fps >= greenFloor) {
            self.pillLabel.textColor = [UIColor colorWithRed:0.42 green:0.96 blue:0.55 alpha:1.0];
        } else if (fps >= yellowFloor) {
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
