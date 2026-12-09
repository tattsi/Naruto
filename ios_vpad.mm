#include <TargetConditionals.h>
#if TARGET_OS_IPHONE

#import <Foundation/Foundation.h>
#import <GameController/GameController.h>
#import <UIKit/UIKit.h>
#include <SDL3/SDL.h>
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

namespace {

enum VPadControlId {
    VPAD_CTL_LSTICK = 0,
    VPAD_CTL_RSTICK = 1,
    VPAD_CTL_DPAD   = 2,
    VPAD_CTL_A      = 3,
    VPAD_CTL_B      = 4,
    VPAD_CTL_X      = 5,
    VPAD_CTL_Y      = 6,
    VPAD_CTL_LB     = 7,
    VPAD_CTL_RB     = 8,
    VPAD_CTL_LT     = 9,
    VPAD_CTL_RT     = 10,
    VPAD_CTL_L3     = 11,
    VPAD_CTL_R3     = 12,
    VPAD_CTL_START  = 13,
    VPAD_CTL_BACK   = 14,
    VPAD_CTL_COUNT  = 15
};

struct VPadItemPos {
    CGFloat nx;     // normalized center X (0..1)
    CGFloat ny;     // normalized center Y (0..1)
    CGFloat scale;  // multiplier (0.6..1.6)
};

struct VPadState {
    std::mutex mtx;
    bool enabled = true;
    bool editMode = false;
    bool dynamicLeftStick = true;
    bool hapticsEnabled = true;
    CGFloat opacity = 0.65;
    VPadItemPos items[VPAD_CTL_COUNT];
    std::string layoutPath;
};

static VPadState g_vpad;

static VPadItemPos defaultPosFor(int idx) {
    switch (idx) {
        case VPAD_CTL_LSTICK: return {0.14, 0.72, 1.05};
        case VPAD_CTL_DPAD:   return {0.16, 0.34, 0.92};
        case VPAD_CTL_BACK:   return {0.43, 0.11, 0.85};
        case VPAD_CTL_START:  return {0.57, 0.11, 0.85};
        case VPAD_CTL_LB:     return {0.14, 0.13, 0.95};
        case VPAD_CTL_LT:     return {0.26, 0.13, 0.95};
        case VPAD_CTL_RB:     return {0.86, 0.13, 0.95};
        case VPAD_CTL_RT:     return {0.74, 0.13, 0.95};
        case VPAD_CTL_RSTICK: return {0.73, 0.75, 1.00};
        case VPAD_CTL_Y:      return {0.86, 0.44, 1.00};
        case VPAD_CTL_X:      return {0.79, 0.54, 1.00};
        case VPAD_CTL_B:      return {0.93, 0.54, 1.00};
        case VPAD_CTL_A:      return {0.86, 0.64, 1.00};
        case VPAD_CTL_L3:     return {0.27, 0.86, 0.82};
        case VPAD_CTL_R3:     return {0.61, 0.86, 0.82};
        default:              return {0.50, 0.50, 1.00};
    }
}

static const char* controlName(int idx) {
    switch (idx) {
        case VPAD_CTL_LSTICK: return "lstick";
        case VPAD_CTL_RSTICK: return "rstick";
        case VPAD_CTL_DPAD:   return "dpad";
        case VPAD_CTL_A:      return "a";
        case VPAD_CTL_B:      return "b";
        case VPAD_CTL_X:      return "x";
        case VPAD_CTL_Y:      return "y";
        case VPAD_CTL_LB:     return "lb";
        case VPAD_CTL_RB:     return "rb";
        case VPAD_CTL_LT:     return "lt";
        case VPAD_CTL_RT:     return "rt";
        case VPAD_CTL_L3:     return "l3";
        case VPAD_CTL_R3:     return "r3";
        case VPAD_CTL_START:  return "start";
        case VPAD_CTL_BACK:   return "back";
        default:              return "unk";
    }
}

static int controlIndexFromName(NSString* key) {
    if (!key) return -1;
    for (int i = 0; i < VPAD_CTL_COUNT; ++i) {
        if ([key isEqualToString:@(controlName(i))]) return i;
    }
    return -1;
}

static void resetLayoutLocked() {
    g_vpad.opacity = 0.65;
    g_vpad.dynamicLeftStick = true;
    g_vpad.hapticsEnabled = true;
    for (int i = 0; i < VPAD_CTL_COUNT; ++i) {
        g_vpad.items[i] = defaultPosFor(i);
    }
}

static std::string resolveLayoutFilePath() {
    const char* home = std::getenv("HOME");
    if (home && home[0]) {
        std::string dir = std::string(home) + "/Documents/user";
        NSString* nsDir = @(dir.c_str());
        [[NSFileManager defaultManager] createDirectoryAtPath:nsDir
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
        return dir + "/vpad_layout.json";
    }
    return "/tmp/vpad_layout.json";
}

static void loadLayoutLocked() {
    resetLayoutLocked();
    g_vpad.layoutPath = resolveLayoutFilePath();
    NSString* path = @(g_vpad.layoutPath.c_str());
    NSData* data = [NSData dataWithContentsOfFile:path];
    if (!data) return;
    NSError* err = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    if (![obj isKindOfClass:[NSDictionary class]]) return;
    NSDictionary* dict = (NSDictionary*)obj;

    if ([dict[@"opacity"] respondsToSelector:@selector(doubleValue)]) {
        CGFloat op = [dict[@"opacity"] doubleValue];
        g_vpad.opacity = std::clamp(op, (CGFloat)0.2, (CGFloat)1.0);
    }
    if ([dict[@"dynamicLeftStick"] respondsToSelector:@selector(boolValue)]) {
        g_vpad.dynamicLeftStick = [dict[@"dynamicLeftStick"] boolValue];
    }
    if ([dict[@"hapticsEnabled"] respondsToSelector:@selector(boolValue)]) {
        g_vpad.hapticsEnabled = [dict[@"hapticsEnabled"] boolValue];
    }
    NSDictionary* itemsDict = [dict[@"items"] isKindOfClass:[NSDictionary class]] ? dict[@"items"] : nil;
    if (itemsDict) {
        for (NSString* k in itemsDict) {
            int idx = controlIndexFromName(k);
            NSDictionary* entry = [itemsDict[k] isKindOfClass:[NSDictionary class]] ? itemsDict[k] : nil;
            if (idx >= 0 && entry) {
                VPadItemPos p = g_vpad.items[idx];
                if ([entry[@"nx"] respondsToSelector:@selector(doubleValue)])
                    p.nx = std::clamp((CGFloat)[entry[@"nx"] doubleValue], (CGFloat)0.04, (CGFloat)0.96);
                if ([entry[@"ny"] respondsToSelector:@selector(doubleValue)])
                    p.ny = std::clamp((CGFloat)[entry[@"ny"] doubleValue], (CGFloat)0.06, (CGFloat)0.94);
                if ([entry[@"scale"] respondsToSelector:@selector(doubleValue)])
                    p.scale = std::clamp((CGFloat)[entry[@"scale"] doubleValue], (CGFloat)0.6, (CGFloat)1.6);
                g_vpad.items[idx] = p;
            }
        }
    }
}

static void saveLayoutLocked() {
    if (g_vpad.layoutPath.empty()) g_vpad.layoutPath = resolveLayoutFilePath();
    NSMutableDictionary* itemsOut = [NSMutableDictionary dictionaryWithCapacity:VPAD_CTL_COUNT];
    for (int i = 0; i < VPAD_CTL_COUNT; ++i) {
        const VPadItemPos& p = g_vpad.items[i];
        itemsOut[@(controlName(i))] = @{
            @"nx": @(p.nx),
            @"ny": @(p.ny),
            @"scale": @(p.scale)
        };
    }
    NSDictionary* root = @{
        @"version": @1,
        @"opacity": @(g_vpad.opacity),
        @"dynamicLeftStick": @(g_vpad.dynamicLeftStick),
        @"hapticsEnabled": @(g_vpad.hapticsEnabled),
        @"items": itemsOut
    };
    NSError* err = nil;
    NSData* json = [NSJSONSerialization dataWithJSONObject:root
                                                 options:NSJSONWritingPrettyPrinted
                                                   error:&err];
    if (json && !err) {
        [json writeToFile:@(g_vpad.layoutPath.c_str()) atomically:YES];
    }
}

// SDL3 Virtual Joystick bridge
static SDL_VirtualJoystick* g_sdlVirtJoy = nullptr;
static SDL_JoystickID g_sdlJoyId = 0;
static bool g_sdlVirtReady = false;

static void ensureSDLVirtualJoystick() {
    if (g_sdlVirtReady && g_sdlVirtJoy) return;
    if (!SDL_WasInit(SDL_INIT_JOYSTICK)) {
        if (!SDL_InitSubSystem(SDL_INIT_JOYSTICK)) {
            return;
        }
    }
    SDL_VirtualJoystickDesc desc;
    SDL_INIT_INTERFACE(&desc);
    desc.type = SDL_JOYSTICK_TYPE_GAMEPAD;
    desc.naxes = 6;     // 0:LX, 1:LY, 2:RX, 3:RY, 4:LT(-32768..32767), 5:RT(-32768..32767)
    desc.nbuttons = 13; // 0:A, 1:B, 2:X, 3:Y, 4:Back, 5:Guide, 6:Start, 7:L3, 8:R3, 9:LB, 10:RB, 11:DPadUp, 12:DPadDown + DPadLeft/Right via hat or extra buttons
    desc.nhats = 1;
    desc.name = "NarutoRise iOS Touchpad";
    desc.vendor_id = 0x045E;
    desc.product_id = 0x028E;

    // Expose extra buttons (13=DPadLeft, 14=DPadRight) so custom keybinds work either way
    desc.nbuttons = 15;

    g_sdlJoyId = SDL_AttachVirtualJoystick(&desc);
    if (g_sdlJoyId != 0) {
        g_sdlVirtJoy = SDL_OpenJoystick(g_sdlJoyId);
        if (g_sdlVirtJoy) {
            g_sdlVirtReady = true;
            SDL_SetVirtualJoystickAxis(g_sdlVirtJoy, 4, -32768);
            SDL_SetVirtualJoystickAxis(g_sdlVirtJoy, 5, -32768);
            SDL_SetVirtualJoystickHat(g_sdlVirtJoy, 0, SDL_HAT_CENTERED);
            std::fprintf(stderr, "[ios_vpad] Attached SDL virtual gamepad id=%u\n", (unsigned)g_sdlJoyId);
        }
    }
}

static void vpadSetAxis(int axis, float normVal) {
    ensureSDLVirtualJoystick();
    if (!g_sdlVirtJoy) return;
    float clamped = std::clamp(normVal, -1.0f, 1.0f);
    Sint16 v = (Sint16)std::lround(clamped * 32767.0f);
    SDL_SetVirtualJoystickAxis(g_sdlVirtJoy, axis, v);
}

static void vpadSetTrigger(int axis, float norm01) {
    ensureSDLVirtualJoystick();
    if (!g_sdlVirtJoy) return;
    float clamped = std::clamp(norm01, 0.0f, 1.0f);
    Sint16 v = (Sint16)std::lround((clamped * 2.0f - 1.0f) * 32767.0f);
    SDL_SetVirtualJoystickAxis(g_sdlVirtJoy, axis, v);
}

static void vpadSetButton(int btnIndex, bool pressed) {
    ensureSDLVirtualJoystick();
    if (!g_sdlVirtJoy) return;
    SDL_SetVirtualJoystickButton(g_sdlVirtJoy, btnIndex, pressed ? true : false);
}

static void vpadSetHat(Uint8 hatMask) {
    ensureSDLVirtualJoystick();
    if (!g_sdlVirtJoy) return;
    SDL_SetVirtualJoystickHat(g_sdlVirtJoy, 0, hatMask);
}

static bool hasPhysicalGameController() {
    if (@available(iOS 14.0, *)) {
        for (GCController* c in [GCController controllers]) {
            if (c && !c.isAttachedToDevice) {
                return true;
            }
        }
    }
    return false;
}

} // namespace

// ============================================================================
// Objective-C UIKit Overlay + Layout Editor
// ============================================================================

@interface NarutoVPadButton : UIButton
@property (nonatomic, assign) int controlId;
@property (nonatomic, assign) int sdlButton;
@property (nonatomic, assign) int sdlTriggerAxis; // -1 if normal button, 4 for LT, 5 for RT
@property (nonatomic, strong) UIImpactFeedbackGenerator* haptics;
@property (nonatomic, copy) void (^onSelectForEdit)(int ctlId);
@property (nonatomic, copy) void (^onMovedForEdit)(int ctlId, CGPoint newCenter);
@end

@implementation NarutoVPadButton {
    CGPoint _panStartCenter;
}

- (instancetype)initWithControlId:(int)ctlId
                        title:(NSString*)title
                    sdlButton:(int)sdlBtn
               sdlTriggerAxis:(int)trigAxis {
    self = [super initWithFrame:CGRectMake(0, 0, 56, 56)];
    if (self) {
        _controlId = ctlId;
        _sdlButton = sdlBtn;
        _sdlTriggerAxis = trigAxis;
        self.exclusiveTouch = YES;
        self.backgroundColor = [[UIColor colorWithWhite:0.12 alpha:0.75] colorWithAlphaComponent:0.75];
        self.layer.borderWidth = 1.5;
        self.layer.borderColor = [UIColor colorWithWhite:0.95 alpha:0.45].CGColor;
        self.layer.cornerRadius = 28;
        [self setTitle:title forState:UIControlStateNormal];
        [self setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        self.titleLabel.font = [UIFont boldSystemFontOfSize:13];
        self.titleLabel.adjustsFontSizeToFitWidth = YES;
        self.titleLabel.minimumScaleFactor = 0.7;

        if (@available(iOS 10.0, *)) {
            _haptics = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            [_haptics prepare];
        }

        UIPanGestureRecognizer* pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        [self addGestureRecognizer:pan];
    }
    return self;
}

- (BOOL)isEditing {
    std::lock_guard<std::mutex> lock(g_vpad.mtx);
    return g_vpad.editMode;
}

- (BOOL)hapticsEnabled {
    std::lock_guard<std::mutex> lock(g_vpad.mtx);
    return g_vpad.hapticsEnabled;
}

- (void)triggerPress {
    if ([self hapticsEnabled] && _haptics) {
        [_haptics impactOccurred];
    }
    self.backgroundColor = [UIColor colorWithRed:0.95 green:0.45 blue:0.10 alpha:0.90];
    if (_sdlTriggerAxis >= 0) {
        vpadSetTrigger(_sdlTriggerAxis, 1.0f);
    } else if (_sdlButton >= 0) {
        vpadSetButton(_sdlButton, true);
    }
}

- (void)triggerRelease {
    self.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.78];
    if (_sdlTriggerAxis >= 0) {
        vpadSetTrigger(_sdlTriggerAxis, 0.0f);
    } else if (_sdlButton >= 0) {
        vpadSetButton(_sdlButton, false);
    }
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing]) {
        if (self.onSelectForEdit) self.onSelectForEdit(_controlId);
        _panStartCenter = self.center;
        return;
    }
    [super touchesBegan:touches withEvent:event];
    [self triggerPress];
}

- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing]) return;
    [super touchesEnded:touches withEvent:event];
    [self triggerRelease];
}

- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing]) return;
    [super touchesCancelled:touches withEvent:event];
    [self triggerRelease];
}

- (void)handlePan:(UIPanGestureRecognizer*)pan {
    if (![self isEditing]) return;
    UIView* sup = self.superview;
    if (!sup) return;
    if (pan.state == UIGestureRecognizerStateBegan) {
        if (self.onSelectForEdit) self.onSelectForEdit(_controlId);
        _panStartCenter = self.center;
    }
    CGPoint delta = [pan translationInView:sup];
    CGPoint target = CGPointMake(_panStartCenter.x + delta.x, _panStartCenter.y + delta.y);
    CGFloat halfW = self.bounds.size.width * 0.5;
    CGFloat halfH = self.bounds.size.height * 0.5;
    target.x = std::clamp(target.x, halfW + 6, sup.bounds.size.width - halfW - 6);
    target.y = std::clamp(target.y, halfH + 6, sup.bounds.size.height - halfH - 6);
    self.center = target;
    if (self.onMovedForEdit) {
        self.onMovedForEdit(_controlId, target);
    }
}

@end

@interface NarutoVPadStickView : UIView
@property (nonatomic, assign) int controlId;
@property (nonatomic, assign) int axisX;
@property (nonatomic, assign) int axisY;
@property (nonatomic, assign) int clickButton;
@property (nonatomic, assign) BOOL isLeftStick;
@property (nonatomic, copy) void (^onSelectForEdit)(int ctlId);
@property (nonatomic, copy) void (^onMovedForEdit)(int ctlId, CGPoint newCenter);
@end

@implementation NarutoVPadStickView {
    UIView* _knobView;
    UITouch* _activeTouch;
    CGPoint _originCenter;
    CGPoint _panStartCenter;
    CGFloat _maxRadius;
    NSTimeInterval _lastTapTime;
}

- (instancetype)initWithControlId:(int)ctlId
                            axisX:(int)axX
                            axisY:(int)axY
                      clickButton:(int)btn
                      isLeftStick:(BOOL)isLeft {
    self = [super initWithFrame:CGRectMake(0, 0, 128, 128)];
    if (self) {
        _controlId = ctlId;
        _axisX = axX;
        _axisY = axY;
        _clickButton = btn;
        _isLeftStick = isLeft;
        _maxRadius = 42.0;
        self.exclusiveTouch = YES;
        self.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.55];
        self.layer.borderWidth = 1.5;
        self.layer.borderColor = [UIColor colorWithWhite:0.95 alpha:0.40].CGColor;
        self.layer.cornerRadius = 64.0;

        _knobView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 52, 52)];
        _knobView.center = CGPointMake(64, 64);
        _knobView.backgroundColor = [UIColor colorWithRed:0.95 green:0.45 blue:0.10 alpha:0.85];
        _knobView.layer.cornerRadius = 26.0;
        _knobView.layer.borderWidth = 1.5;
        _knobView.layer.borderColor = [UIColor whiteColor].CGColor;
        [self addSubview:_knobView];

        UIPanGestureRecognizer* pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        [self addGestureRecognizer:pan];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.layer.cornerRadius = self.bounds.size.width * 0.5;
    _maxRadius = self.bounds.size.width * 0.34;
    if (!_activeTouch) {
        _knobView.center = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    }
}

- (BOOL)isEditing {
    std::lock_guard<std::mutex> lock(g_vpad.mtx);
    return g_vpad.editMode;
}

- (BOOL)isDynamicLeft {
    std::lock_guard<std::mutex> lock(g_vpad.mtx);
    return _isLeftStick && g_vpad.dynamicLeftStick;
}

- (void)updateStickFromPoint:(CGPoint)pt {
    CGPoint c = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    CGFloat dx = pt.x - c.x;
    CGFloat dy = pt.y - c.y;
    CGFloat dist = std::hypot(dx, dy);
    if (dist > _maxRadius && dist > 0.0001) {
        dx = dx * (_maxRadius / dist);
        dy = dy * (_maxRadius / dist);
    }
    _knobView.center = CGPointMake(c.x + dx, c.y + dy);

    float nx = (float)(dx / _maxRadius);
    float ny = (float)(dy / _maxRadius); // +1 is down on screen, matches SDL gamepad axis convention
    if (std::fabs(nx) < 0.08f) nx = 0.0f;
    if (std::fabs(ny) < 0.08f) ny = 0.0f;
    vpadSetAxis(_axisX, nx);
    vpadSetAxis(_axisY, ny);
}

- (void)resetStick {
    _activeTouch = nil;
    _knobView.center = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    vpadSetAxis(_axisX, 0.0f);
    vpadSetAxis(_axisY, 0.0f);
    if (_clickButton >= 0) {
        vpadSetButton(_clickButton, false);
    }
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing]) {
        if (self.onSelectForEdit) self.onSelectForEdit(_controlId);
        _panStartCenter = self.center;
        return;
    }
    UITouch* t = [touches anyObject];
    if (!t) return;

    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (now - _lastTapTime < 0.28 && _clickButton >= 0) {
        vpadSetButton(_clickButton, true);
    }
    _lastTapTime = now;

    _activeTouch = t;
    _originCenter = self.center;
    CGPoint loc = [t locationInView:self];
    if ([self isDynamicLeft] && self.superview) {
        CGPoint supLoc = [t locationInView:self.superview];
        CGFloat hw = self.bounds.size.width * 0.5;
        CGFloat hh = self.bounds.size.height * 0.5;
        supLoc.x = std::clamp(supLoc.x, hw + 6, self.superview.bounds.size.width - hw - 6);
        supLoc.y = std::clamp(supLoc.y, hh + 6, self.superview.bounds.size.height - hh - 6);
        self.center = supLoc;
        loc = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    }
    [self updateStickFromPoint:loc];
}

- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing] || !_activeTouch) return;
    if ([touches containsObject:_activeTouch]) {
        [self updateStickFromPoint:[_activeTouch locationInView:self]];
    }
}

- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing]) return;
    if (!_activeTouch || [touches containsObject:_activeTouch]) {
        if ([self isDynamicLeft]) {
            self.center = _originCenter;
        }
        [self resetStick];
    }
}

- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing]) return;
    if ([self isDynamicLeft]) {
        self.center = _originCenter;
    }
    [self resetStick];
}

- (void)handlePan:(UIPanGestureRecognizer*)pan {
    if (![self isEditing]) return;
    UIView* sup = self.superview;
    if (!sup) return;
    if (pan.state == UIGestureRecognizerStateBegan) {
        if (self.onSelectForEdit) self.onSelectForEdit(_controlId);
        _panStartCenter = self.center;
    }
    CGPoint delta = [pan translationInView:sup];
    CGPoint target = CGPointMake(_panStartCenter.x + delta.x, _panStartCenter.y + delta.y);
    CGFloat hw = self.bounds.size.width * 0.5;
    CGFloat hh = self.bounds.size.height * 0.5;
    target.x = std::clamp(target.x, hw + 6, sup.bounds.size.width - hw - 6);
    target.y = std::clamp(target.y, hh + 6, sup.bounds.size.height - hh - 6);
    self.center = target;
    _originCenter = target;
    if (self.onMovedForEdit) {
        self.onMovedForEdit(_controlId, target);
    }
}

@end

@interface NarutoVPadDpadView : UIView
@property (nonatomic, assign) int controlId;
@property (nonatomic, copy) void (^onSelectForEdit)(int ctlId);
@property (nonatomic, copy) void (^onMovedForEdit)(int ctlId, CGPoint newCenter);
@end

@implementation NarutoVPadDpadView {
    UITouch* _activeTouch;
    CGPoint _panStartCenter;
    Uint8 _currentHat;
}

- (instancetype)initWithControlId:(int)ctlId {
    self = [super initWithFrame:CGRectMake(0, 0, 120, 120)];
    if (self) {
        _controlId = ctlId;
        _currentHat = SDL_HAT_CENTERED;
        self.exclusiveTouch = YES;
        self.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.65];
        self.layer.borderWidth = 1.5;
        self.layer.borderColor = [UIColor colorWithWhite:0.95 alpha:0.42].CGColor;
        self.layer.cornerRadius = 18.0;

        UILabel* lbl = [[UILabel alloc] initWithFrame:self.bounds];
        lbl.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        lbl.textAlignment = NSTextAlignmentCenter;
        lbl.numberOfLines = 3;
        lbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.85];
        lbl.font = [UIFont boldSystemFontOfSize:12];
        lbl.text = @"▲\n◄   ►\n▼";
        [self addSubview:lbl];

        UIPanGestureRecognizer* pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        [self addGestureRecognizer:pan];
    }
    return self;
}

- (BOOL)isEditing {
    std::lock_guard<std::mutex> lock(g_vpad.mtx);
    return g_vpad.editMode;
}

- (void)updateHatFromPoint:(CGPoint)pt {
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat dx = (pt.x - w * 0.5) / (w * 0.5);
    CGFloat dy = (pt.y - h * 0.5) / (h * 0.5);
    Uint8 hat = SDL_HAT_CENTERED;
    if (std::hypot(dx, dy) >= 0.22) {
        if (dy < -0.35) hat |= SDL_HAT_UP;
        if (dy >  0.35) hat |= SDL_HAT_DOWN;
        if (dx < -0.35) hat |= SDL_HAT_LEFT;
        if (dx >  0.35) hat |= SDL_HAT_RIGHT;
    }
    if (hat != _currentHat) {
        _currentHat = hat;
        vpadSetHat(hat);
        vpadSetButton(11, (hat & SDL_HAT_UP) != 0);
        vpadSetButton(12, (hat & SDL_HAT_DOWN) != 0);
        vpadSetButton(13, (hat & SDL_HAT_LEFT) != 0);
        vpadSetButton(14, (hat & SDL_HAT_RIGHT) != 0);
    }
}

- (void)resetHat {
    _activeTouch = nil;
    _currentHat = SDL_HAT_CENTERED;
    vpadSetHat(SDL_HAT_CENTERED);
    vpadSetButton(11, false);
    vpadSetButton(12, false);
    vpadSetButton(13, false);
    vpadSetButton(14, false);
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing]) {
        if (self.onSelectForEdit) self.onSelectForEdit(_controlId);
        _panStartCenter = self.center;
        return;
    }
    UITouch* t = [touches anyObject];
    if (t) {
        _activeTouch = t;
        [self updateHatFromPoint:[t locationInView:self]];
    }
}

- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing] || !_activeTouch) return;
    if ([touches containsObject:_activeTouch]) {
        [self updateHatFromPoint:[_activeTouch locationInView:self]];
    }
}

- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing]) return;
    if (!_activeTouch || [touches containsObject:_activeTouch]) {
        [self resetHat];
    }
}

- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing]) return;
    [self resetHat];
}

- (void)handlePan:(UIPanGestureRecognizer*)pan {
    if (![self isEditing]) return;
    UIView* sup = self.superview;
    if (!sup) return;
    if (pan.state == UIGestureRecognizerStateBegan) {
        if (self.onSelectForEdit) self.onSelectForEdit(_controlId);
        _panStartCenter = self.center;
    }
    CGPoint delta = [pan translationInView:sup];
    CGPoint target = CGPointMake(_panStartCenter.x + delta.x, _panStartCenter.y + delta.y);
    CGFloat hw = self.bounds.size.width * 0.5;
    CGFloat hh = self.bounds.size.height * 0.5;
    target.x = std::clamp(target.x, hw + 6, sup.bounds.size.width - hw - 6);
    target.y = std::clamp(target.y, hh + 6, sup.bounds.size.height - hh - 6);
    self.center = target;
    if (self.onMovedForEdit) {
        self.onMovedForEdit(_controlId, target);
    }
}

@end

@interface NarutoVPadOverlayController : NSObject
@property (nonatomic, strong) UIView* containerView;
@property (nonatomic, strong) UIView* controlsLayer;
@property (nonatomic, strong) UIView* editorBar;
@property (nonatomic, strong) UIButton* togglePadBtn;
@property (nonatomic, strong) UIButton* editBtn;
@property (nonatomic, strong) UISlider* scaleSlider;
@property (nonatomic, strong) UISlider* opacitySlider;
@property (nonatomic, strong) UIButton* dynStickBtn;
@property (nonatomic, strong) UIButton* hapticBtn;
@property (nonatomic, assign) int selectedControlId;
+ (instancetype)shared;
- (void)installIfNeeded;
- (void)refreshPositions;
@end

@implementation NarutoVPadOverlayController {
    UIView* _controlViews[VPAD_CTL_COUNT];
    CGSize _baseSizes[VPAD_CTL_COUNT];
}

+ (instancetype)shared {
    static NarutoVPadOverlayController* inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[NarutoVPadOverlayController alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _selectedControlId = VPAD_CTL_LSTICK;
        {
            std::lock_guard<std::mutex> lock(g_vpad.mtx);
            loadLayoutLocked();
        }
        [self buildViews];
    }
    return self;
}

- (void)registerControl:(int)idx view:(UIView*)v baseSize:(CGSize)sz {
    _controlViews[idx] = v;
    _baseSizes[idx] = sz;
    [self.controlsLayer addSubview:v];
}

- (void)buildViews {
    self.containerView = [[UIView alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.containerView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.containerView.backgroundColor = [UIColor clearColor];
    self.containerView.userInteractionEnabled = YES;

    // Pass-through container: only child controls / buttons intercept touches
    self.controlsLayer = [[UIView alloc] initWithFrame:self.containerView.bounds];
    self.controlsLayer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.controlsLayer.backgroundColor = [UIColor clearColor];
    [self.containerView addSubview:self.controlsLayer];

    __weak typeof(self) weakSelf = self;
    void (^selectBlock)(int) = ^(int ctlId) {
        __strong typeof(self) s = weakSelf;
        if (!s) return;
        s.selectedControlId = ctlId;
        [s syncSlidersFromSelected];
        [s highlightSelectedControl];
    };
    void (^moveBlock)(int, CGPoint) = ^(int ctlId, CGPoint newCenter) {
        __strong typeof(self) s = weakSelf;
        if (!s || !s.controlsLayer) return;
        CGFloat w = std::max((CGFloat)1.0, s.controlsLayer.bounds.size.width);
        CGFloat h = std::max((CGFloat)1.0, s.controlsLayer.bounds.size.height);
        std::lock_guard<std::mutex> lock(g_vpad.mtx);
        g_vpad.items[ctlId].nx = std::clamp(newCenter.x / w, (CGFloat)0.04, (CGFloat)0.96);
        g_vpad.items[ctlId].ny = std::clamp(newCenter.y / h, (CGFloat)0.06, (CGFloat)0.94);
    };

    NarutoVPadStickView* lstick = [[NarutoVPadStickView alloc] initWithControlId:VPAD_CTL_LSTICK
                                                                         axisX:0
                                                                         axisY:1
                                                                   clickButton:7
                                                                   isLeftStick:YES];
    lstick.onSelectForEdit = selectBlock;
    lstick.onMovedForEdit = moveBlock;
    [self registerControl:VPAD_CTL_LSTICK view:lstick baseSize:CGSizeMake(128, 128)];

    NarutoVPadStickView* rstick = [[NarutoVPadStickView alloc] initWithControlId:VPAD_CTL_RSTICK
                                                                         axisX:2
                                                                         axisY:3
                                                                   clickButton:8
                                                                   isLeftStick:NO];
    rstick.onSelectForEdit = selectBlock;
    rstick.onMovedForEdit = moveBlock;
    [self registerControl:VPAD_CTL_RSTICK view:rstick baseSize:CGSizeMake(116, 116)];

    NarutoVPadDpadView* dpad = [[NarutoVPadDpadView alloc] initWithControlId:VPAD_CTL_DPAD];
    dpad.onSelectForEdit = selectBlock;
    dpad.onMovedForEdit = moveBlock;
    [self registerControl:VPAD_CTL_DPAD view:dpad baseSize:CGSizeMake(116, 116)];

    struct BtnSpec { int idx; NSString* title; int sdlBtn; int trigAxis; CGSize sz; };
    BtnSpec btnSpecs[] = {
        {VPAD_CTL_A,     @"A",     0,  -1, CGSizeMake(58, 58)},
        {VPAD_CTL_B,     @"B",     1,  -1, CGSizeMake(58, 58)},
        {VPAD_CTL_X,     @"X",     2,  -1, CGSizeMake(58, 58)},
        {VPAD_CTL_Y,     @"Y",     3,  -1, CGSizeMake(58, 58)},
        {VPAD_CTL_LB,    @"LB",    9,  -1, CGSizeMake(62, 36)},
        {VPAD_CTL_RB,    @"RB",    10, -1, CGSizeMake(62, 36)},
        {VPAD_CTL_LT,    @"LT",    -1,  4, CGSizeMake(62, 36)},
        {VPAD_CTL_RT,    @"RT",    -1,  5, CGSizeMake(62, 36)},
        {VPAD_CTL_L3,    @"L3",    7,  -1, CGSizeMake(46, 34)},
        {VPAD_CTL_R3,    @"R3",    8,  -1, CGSizeMake(46, 34)},
        {VPAD_CTL_START, @"START", 6,  -1, CGSizeMake(64, 32)},
        {VPAD_CTL_BACK,  @"BACK",  4,  -1, CGSizeMake(64, 32)},
    };
    for (const auto& b : btnSpecs) {
        NarutoVPadButton* btn = [[NarutoVPadButton alloc] initWithControlId:b.idx
                                                                   title:b.title
                                                               sdlButton:b.sdlBtn
                                                          sdlTriggerAxis:b.trigAxis];
        btn.onSelectForEdit = selectBlock;
        btn.onMovedForEdit = moveBlock;
        [self registerControl:b.idx view:btn baseSize:b.sz];
    }

    // Top-right compact HUD buttons (PAD toggle + EDIT layout)
    self.togglePadBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.togglePadBtn.frame = CGRectMake(20, 14, 72, 30);
    self.togglePadBtn.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.65];
    self.togglePadBtn.layer.cornerRadius = 8;
    [self.togglePadBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.togglePadBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    [self.togglePadBtn setTitle:@"PAD: ON" forState:UIControlStateNormal];
    [self.togglePadBtn addTarget:self action:@selector(onTogglePad) forControlEvents:UIControlEventTouchUpInside];
    [self.containerView addSubview:self.togglePadBtn];

    self.editBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.editBtn.frame = CGRectMake(100, 14, 72, 30);
    self.editBtn.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.65];
    self.editBtn.layer.cornerRadius = 8;
    [self.editBtn setTitleColor:[UIColor orangeColor] forState:UIControlStateNormal];
    self.editBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    [self.editBtn setTitle:@"EDIT" forState:UIControlStateNormal];
    [self.editBtn addTarget:self action:@selector(onToggleEdit) forControlEvents:UIControlEventTouchUpInside];
    [self.containerView addSubview:self.editBtn];

    // Editor toolbar (visible only when editMode == true)
    self.editorBar = [[UIView alloc] initWithFrame:CGRectMake(180, 10, 520, 40)];
    self.editorBar.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.88];
    self.editorBar.layer.cornerRadius = 10;
    self.editorBar.layer.borderWidth = 1;
    self.editorBar.layer.borderColor = [UIColor orangeColor].CGColor;
    self.editorBar.hidden = YES;

    UILabel* szLbl = [[UILabel alloc] initWithFrame:CGRectMake(10, 10, 48, 20)];
    szLbl.text = @"Size";
    szLbl.textColor = [UIColor whiteColor];
    szLbl.font = [UIFont systemFontOfSize:12];
    [self.editorBar addSubview:szLbl];

    self.scaleSlider = [[UISlider alloc] initWithFrame:CGRectMake(54, 5, 96, 30)];
    self.scaleSlider.minimumValue = 0.6f;
    self.scaleSlider.maximumValue = 1.6f;
    self.scaleSlider.value = 1.0f;
    [self.scaleSlider addTarget:self action:@selector(onScaleChanged:) forControlEvents:UIControlEventValueChanged];
    [self.editorBar addSubview:self.scaleSlider];

    UILabel* opLbl = [[UILabel alloc] initWithFrame:CGRectMake(158, 10, 48, 20)];
    opLbl.text = @"Alpha";
    opLbl.textColor = [UIColor whiteColor];
    opLbl.font = [UIFont systemFontOfSize:12];
    [self.editorBar addSubview:opLbl];

    self.opacitySlider = [[UISlider alloc] initWithFrame:CGRectMake(200, 5, 84, 30)];
    self.opacitySlider.minimumValue = 0.25f;
    self.opacitySlider.maximumValue = 1.0f;
    self.opacitySlider.value = 0.65f;
    [self.opacitySlider addTarget:self action:@selector(onOpacityChanged:) forControlEvents:UIControlEventValueChanged];
    [self.editorBar addSubview:self.opacitySlider];

    self.dynStickBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.dynStickBtn.frame = CGRectMake(292, 6, 62, 28);
    self.dynStickBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    [self.dynStickBtn setTitleColor:[UIColor cyanColor] forState:UIControlStateNormal];
    [self.dynStickBtn setTitle:@"DynL:ON" forState:UIControlStateNormal];
    [self.dynStickBtn addTarget:self action:@selector(onToggleDynStick) forControlEvents:UIControlEventTouchUpInside];
    [self.editorBar addSubview:self.dynStickBtn];

    self.hapticBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.hapticBtn.frame = CGRectMake(358, 6, 56, 28);
    self.hapticBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    [self.hapticBtn setTitleColor:[UIColor greenColor] forState:UIControlStateNormal];
    [self.hapticBtn setTitle:@"Vib:ON" forState:UIControlStateNormal];
    [self.hapticBtn addTarget:self action:@selector(onToggleHaptic) forControlEvents:UIControlEventTouchUpInside];
    [self.editorBar addSubview:self.hapticBtn];

    UIButton* resetBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    resetBtn.frame = CGRectMake(418, 6, 52, 28);
    resetBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    [resetBtn setTitleColor:[UIColor yellowColor] forState:UIControlStateNormal];
    [resetBtn setTitle:@"Reset" forState:UIControlStateNormal];
    [resetBtn addTarget:self action:@selector(onResetLayout) forControlEvents:UIControlEventTouchUpInside];
    [self.editorBar addSubview:resetBtn];

    UIButton* saveBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    saveBtn.frame = CGRectMake(472, 6, 44, 28);
    saveBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    [saveBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [saveBtn setTitle:@"Done" forState:UIControlStateNormal];
    [saveBtn addTarget:self action:@selector(onSaveAndCloseEdit) forControlEvents:UIControlEventTouchUpInside];
    [self.editorBar addSubview:saveBtn];

    [self.containerView addSubview:self.editorBar];
    [self refreshPositions];
}

- (void)syncSlidersFromSelected {
    std::lock_guard<std::mutex> lock(g_vpad.mtx);
    int idx = std::clamp(self.selectedControlId, 0, (int)VPAD_CTL_COUNT - 1);
    self.scaleSlider.value = (float)g_vpad.items[idx].scale;
    self.opacitySlider.value = (float)g_vpad.opacity;
    [self.dynStickBtn setTitle:(g_vpad.dynamicLeftStick ? @"DynL:ON" : @"DynL:OFF") forState:UIControlStateNormal];
    [self.hapticBtn setTitle:(g_vpad.hapticsEnabled ? @"Vib:ON" : @"Vib:OFF") forState:UIControlStateNormal];
}

- (void)highlightSelectedControl {
    bool editing = false;
    {
        std::lock_guard<std::mutex> lock(g_vpad.mtx);
        editing = g_vpad.editMode;
    }
    for (int i = 0; i < VPAD_CTL_COUNT; ++i) {
        UIView* v = _controlViews[i];
        if (!v) continue;
        if (editing && i == self.selectedControlId) {
            v.layer.borderColor = [UIColor orangeColor].CGColor;
            v.layer.borderWidth = 2.5;
        } else {
            v.layer.borderColor = [UIColor colorWithWhite:0.95 alpha:0.45].CGColor;
            v.layer.borderWidth = 1.5;
        }
    }
}

- (void)onTogglePad {
    bool nowEnabled = true;
    {
        std::lock_guard<std::mutex> lock(g_vpad.mtx);
        g_vpad.enabled = !g_vpad.enabled;
        nowEnabled = g_vpad.enabled;
        if (!nowEnabled) g_vpad.editMode = false;
    }
    [self.togglePadBtn setTitle:(nowEnabled ? @"PAD: ON" : @"PAD: OFF") forState:UIControlStateNormal];
    self.controlsLayer.hidden = !nowEnabled;
    self.editorBar.hidden = YES;
    [self.editBtn setTitle:@"EDIT" forState:UIControlStateNormal];
    [self highlightSelectedControl];
}

- (void)onToggleEdit {
    bool nowEdit = false;
    {
        std::lock_guard<std::mutex> lock(g_vpad.mtx);
        if (!g_vpad.enabled) g_vpad.enabled = true;
        g_vpad.editMode = !g_vpad.editMode;
        nowEdit = g_vpad.editMode;
    }
    self.controlsLayer.hidden = NO;
    [self.togglePadBtn setTitle:@"PAD: ON" forState:UIControlStateNormal];
    self.editorBar.hidden = !nowEdit;
    [self.editBtn setTitle:(nowEdit ? @"EDITING" : @"EDIT") forState:UIControlStateNormal];
    [self syncSlidersFromSelected];
    [self highlightSelectedControl];
    if (!nowEdit) {
        std::lock_guard<std::mutex> lock(g_vpad.mtx);
        saveLayoutLocked();
    }
}

- (void)onScaleChanged:(UISlider*)sender {
    {
        std::lock_guard<std::mutex> lock(g_vpad.mtx);
        int idx = std::clamp(self.selectedControlId, 0, (int)VPAD_CTL_COUNT - 1);
        g_vpad.items[idx].scale = std::clamp((CGFloat)sender.value, (CGFloat)0.6, (CGFloat)1.6);
    }
    [self refreshPositions];
}

- (void)onOpacityChanged:(UISlider*)sender {
    {
        std::lock_guard<std::mutex> lock(g_vpad.mtx);
        g_vpad.opacity = std::clamp((CGFloat)sender.value, (CGFloat)0.25, (CGFloat)1.0);
    }
    [self refreshPositions];
}

- (void)onToggleDynStick {
    {
        std::lock_guard<std::mutex> lock(g_vpad.mtx);
        g_vpad.dynamicLeftStick = !g_vpad.dynamicLeftStick;
    }
    [self syncSlidersFromSelected];
}

- (void)onToggleHaptic {
    {
        std::lock_guard<std::mutex> lock(g_vpad.mtx);
        g_vpad.hapticsEnabled = !g_vpad.hapticsEnabled;
    }
    [self syncSlidersFromSelected];
}

- (void)onResetLayout {
    {
        std::lock_guard<std::mutex> lock(g_vpad.mtx);
        resetLayoutLocked();
        saveLayoutLocked();
    }
    [self syncSlidersFromSelected];
    [self refreshPositions];
}

- (void)onSaveAndCloseEdit {
    {
        std::lock_guard<std::mutex> lock(g_vpad.mtx);
        g_vpad.editMode = false;
        saveLayoutLocked();
    }
    self.editorBar.hidden = YES;
    [self.editBtn setTitle:@"EDIT" forState:UIControlStateNormal];
    [self highlightSelectedControl];
}

- (void)refreshPositions {
    CGFloat w = std::max((CGFloat)1.0, self.containerView.bounds.size.width);
    CGFloat h = std::max((CGFloat)1.0, self.containerView.bounds.size.height);

    // Layout top HUD cleanly inside safe area
    UIEdgeInsets safe = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        safe = self.containerView.safeAreaInsets;
    }
    CGFloat topY = std::max((CGFloat)12.0, safe.top + 8.0);
    CGFloat rightEdge = w - std::max((CGFloat)12.0, safe.right + 10.0);
    self.editBtn.center = CGPointMake(rightEdge - 36.0, topY + 15.0);
    self.togglePadBtn.center = CGPointMake(rightEdge - 116.0, topY + 15.0);
    self.editorBar.center = CGPointMake(w * 0.5, topY + 46.0);

    bool enabled = true;
    bool editing = false;
    CGFloat op = 0.65;
    VPadItemPos snap[VPAD_CTL_COUNT];
    {
        std::lock_guard<std::mutex> lock(g_vpad.mtx);
        enabled = g_vpad.enabled;
        editing = g_vpad.editMode;
        op = g_vpad.opacity;
        for (int i = 0; i < VPAD_CTL_COUNT; ++i) snap[i] = g_vpad.items[i];
    }

    bool hideForPhysPad = (!editing && hasPhysicalGameController());
    self.controlsLayer.hidden = (!enabled || hideForPhysPad);
    self.controlsLayer.alpha = op;

    for (int i = 0; i < VPAD_CTL_COUNT; ++i) {
        UIView* v = _controlViews[i];
        if (!v) continue;
        CGFloat bw = _baseSizes[i].width * snap[i].scale;
        CGFloat bh = _baseSizes[i].height * snap[i].scale;
        v.frame = CGRectMake(0, 0, bw, bh);
        v.center = CGPointMake(snap[i].nx * w, snap[i].ny * h);
        [v setNeedsLayout];
    }
}

- (void)attachToActiveWindow {
    UIWindow* targetWin = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene* scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                UIWindowScene* ws = (UIWindowScene*)scene;
                for (UIWindow* win in ws.windows) {
                    if (win.isKeyWindow) {
                        targetWin = win;
                        break;
                    }
                }
                if (!targetWin && ws.windows.count > 0) {
                    targetWin = ws.windows.firstObject;
                }
                if (targetWin) break;
            }
        }
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (!targetWin) {
        targetWin = [UIApplication sharedApplication].keyWindow ?: [UIApplication sharedApplication].windows.firstObject;
    }
#pragma clang diagnostic pop

    if (!targetWin) return;
    if (self.containerView.superview != targetWin) {
        [self.containerView removeFromSuperview];
        self.containerView.frame = targetWin.bounds;
        [targetWin addSubview:self.containerView];
    }
    [targetWin bringSubviewToFront:self.containerView];
    [self refreshPositions];
}

- (void)installIfNeeded {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self attachToActiveWindow];
        // Retry once after SDL creates its window
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self attachToActiveWindow];
        });
    });
}

@end

extern "C" void naruto_ios_vpad_init(void) {
    if ([NSThread isMainThread]) {
        [[NarutoVPadOverlayController shared] installIfNeeded];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NarutoVPadOverlayController shared] installIfNeeded];
        });
    }
}

__attribute__((constructor))
static void naruto_ios_vpad_ctor(void) {
    naruto_ios_vpad_init();
}

#endif // TARGET_OS_IPHONE
