#include <TargetConditionals.h>
#if TARGET_OS_IPHONE

#import <Foundation/Foundation.h>
#import <CoreHaptics/CoreHaptics.h>
#import <GameController/GameController.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#include <SDL3/SDL.h>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <pthread.h>
#include <string>
#include <time.h>
#include <type_traits>

namespace {

constexpr int kVPadConfigVersion = 5;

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

enum VPadActionKind {
    VPAD_ACT_NONE = 0,
    VPAD_ACT_GP_A,
    VPAD_ACT_GP_B,
    VPAD_ACT_GP_X,
    VPAD_ACT_GP_Y,
    VPAD_ACT_GP_LB,
    VPAD_ACT_GP_RB,
    VPAD_ACT_GP_LT,
    VPAD_ACT_GP_RT,
    VPAD_ACT_GP_L3,
    VPAD_ACT_GP_R3,
    VPAD_ACT_GP_START,
    VPAD_ACT_GP_BACK,
    VPAD_ACT_GP_DPAD_UP,
    VPAD_ACT_GP_DPAD_DOWN,
    VPAD_ACT_GP_DPAD_LEFT,
    VPAD_ACT_GP_DPAD_RIGHT,
    VPAD_ACT_KEY_SPACE,
    VPAD_ACT_KEY_W,
    VPAD_ACT_KEY_A,
    VPAD_ACT_KEY_S,
    VPAD_ACT_KEY_D,
    VPAD_ACT_KEY_E,
    VPAD_ACT_KEY_Q,
    VPAD_ACT_KEY_R,
    VPAD_ACT_KEY_F,
    VPAD_ACT_KEY_SHIFT,
    VPAD_ACT_KEY_CTRL,
    VPAD_ACT_KEY_ESC,
    VPAD_ACT_KEY_ENTER,
    VPAD_ACT_KEY_F1,
    VPAD_ACT_COUNT
};

struct VPadItemConfig {
    CGFloat nx;
    CGFloat ny;
    CGFloat scale;
    CGFloat itemAlpha;
    bool hidden;
    bool locked;
    bool toggleMode; // Hybrid Tap/Hold when true (quick tap latches, hold >= 240ms releases on lift)
    int shape;       // 0 = circle/capsule, 1 = rounded rect
    int accentHue;   // 0 = orange, 1 = cyan, 2 = crimson, 3 = emerald, 4 = gold, 5 = slate
    int action;      // VPadActionKind
};

struct VPadProfile {
    std::string name;
    bool enabled = true;
    bool editMode = false;
    bool snapToGrid = true;
    CGFloat gridStep = 0.02;
    bool dynamicLeftStick = false;
    bool dynamicRightStick = false;
    bool autoCenterStick = true;
    bool hapticsEnabled = true;
    bool cameraSwipeEnabled = true;
    CGFloat masterOpacity = 0.68;
    CGFloat stickDeadzone = 0.07;
    VPadItemConfig items[VPAD_CTL_COUNT];
};

struct VPadState {
    VPadProfile profile;
    std::string configPath;
};

static pthread_mutex_t g_vpadMtx = PTHREAD_MUTEX_INITIALIZER;

static VPadState& vpadState() {
    static VPadState s;
    return s;
}

struct VPadLockGuard {
    pthread_mutex_t& m;
    explicit VPadLockGuard(pthread_mutex_t& mtx) : m(mtx) { pthread_mutex_lock(&m); }
    ~VPadLockGuard() { pthread_mutex_unlock(&m); }
    VPadLockGuard(const VPadLockGuard&) = delete;
    VPadLockGuard& operator=(const VPadLockGuard&) = delete;
};

static bool isFaceButtonId(int ctlId) {
    return ctlId == VPAD_CTL_A || ctlId == VPAD_CTL_B ||
           ctlId == VPAD_CTL_X || ctlId == VPAD_CTL_Y;
}

static bool isTriggerButtonId(int ctlId) {
    return ctlId == VPAD_CTL_LT || ctlId == VPAD_CTL_RT;
}

static int defaultActionFor(int idx) {
    switch (idx) {
        case VPAD_CTL_A:     return VPAD_ACT_GP_A;
        case VPAD_CTL_B:     return VPAD_ACT_GP_B;
        case VPAD_CTL_X:     return VPAD_ACT_GP_X;
        case VPAD_CTL_Y:     return VPAD_ACT_GP_Y;
        case VPAD_CTL_LB:    return VPAD_ACT_GP_LB;
        case VPAD_CTL_RB:    return VPAD_ACT_GP_RB;
        case VPAD_CTL_LT:    return VPAD_ACT_GP_LT;
        case VPAD_CTL_RT:    return VPAD_ACT_GP_RT;
        case VPAD_CTL_L3:    return VPAD_ACT_GP_L3;
        case VPAD_CTL_R3:    return VPAD_ACT_GP_R3;
        case VPAD_CTL_START: return VPAD_ACT_GP_START;
        case VPAD_CTL_BACK:  return VPAD_ACT_GP_BACK;
        default:             return VPAD_ACT_NONE;
    }
}

static int defaultShapeFor(int idx) {
    switch (idx) {
        case VPAD_CTL_LSTICK:
        case VPAD_CTL_RSTICK:
        case VPAD_CTL_A:
        case VPAD_CTL_B:
        case VPAD_CTL_X:
        case VPAD_CTL_Y:
        case VPAD_CTL_LT:
        case VPAD_CTL_RT:
        case VPAD_CTL_LB:
        case VPAD_CTL_RB:
        case VPAD_CTL_START:
        case VPAD_CTL_BACK:
            return 0; // circle or capsule
        default:
            return 1; // rounded rect
    }
}

static int defaultHueFor(int idx) {
    switch (idx) {
        case VPAD_CTL_A:      return 3; // leaf emerald
        case VPAD_CTL_B:      return 2; // sharingan crimson
        case VPAD_CTL_X:      return 1; // chakra cyan
        case VPAD_CTL_Y:      return 4; // kunai gold
        case VPAD_CTL_LT:     return 1; // chakra cyan
        case VPAD_CTL_RT:     return 0; // shinobi orange
        case VPAD_CTL_LSTICK: return 0; // shinobi orange
        case VPAD_CTL_RSTICK: return 1; // chakra cyan
        default:              return 5; // silver-slate
    }
}

static VPadItemConfig defaultItemFor(int idx) {
    VPadItemConfig c{};
    c.scale = 1.0;
    c.itemAlpha = 1.0;
    c.hidden = false;
    c.locked = false;
    c.toggleMode = false;
    c.shape = defaultShapeFor(idx);
    c.accentHue = defaultHueFor(idx);
    c.action = defaultActionFor(idx);

    switch (idx) {
        case VPAD_CTL_LSTICK: c.nx = 0.13; c.ny = 0.72; c.scale = 1.00; break;
        case VPAD_CTL_RSTICK: c.nx = 0.72; c.ny = 0.77; c.scale = 0.88; break;
        case VPAD_CTL_DPAD:   c.nx = 0.12; c.ny = 0.42; c.scale = 0.84; break;
        case VPAD_CTL_A:      c.nx = 0.88; c.ny = 0.82; c.scale = 1.00; break;
        case VPAD_CTL_B:      c.nx = 0.94; c.ny = 0.67; c.scale = 1.00; break;
        case VPAD_CTL_X:      c.nx = 0.82; c.ny = 0.67; c.scale = 1.00; break;
        case VPAD_CTL_Y:      c.nx = 0.88; c.ny = 0.52; c.scale = 1.00; break;
        case VPAD_CTL_LT:     c.nx = 0.11; c.ny = 0.16; c.scale = 1.00; break;
        case VPAD_CTL_LB:     c.nx = 0.22; c.ny = 0.16; c.scale = 0.95; break;
        case VPAD_CTL_RT:     c.nx = 0.89; c.ny = 0.16; c.scale = 1.00; break;
        case VPAD_CTL_RB:     c.nx = 0.78; c.ny = 0.16; c.scale = 0.95; break;
        case VPAD_CTL_L3:     c.nx = 0.27; c.ny = 0.88; c.scale = 0.82; break;
        case VPAD_CTL_R3:     c.nx = 0.60; c.ny = 0.88; c.scale = 0.82; break;
        case VPAD_CTL_BACK:   c.nx = 0.44; c.ny = 0.10; c.scale = 0.90; break;
        case VPAD_CTL_START:  c.nx = 0.56; c.ny = 0.10; c.scale = 0.90; break;
        default:              c.nx = 0.50; c.ny = 0.50; break;
    }
    return c;
}

static void resetProfileLocked() {
    VPadProfile& p = vpadState().profile;
    p.name = "Shinobi";
    p.enabled = true;
    p.editMode = false;
    p.snapToGrid = true;
    p.gridStep = 0.02;
    p.dynamicLeftStick = false;
    p.dynamicRightStick = false;
    p.autoCenterStick = true;
    p.hapticsEnabled = true;
    p.cameraSwipeEnabled = true;
    p.masterOpacity = 0.68;
    p.stickDeadzone = 0.07;
    for (int i = 0; i < VPAD_CTL_COUNT; ++i) {
        p.items[i] = defaultItemFor(i);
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

static NSString* actionLabel(int act) {
    switch (act) {
        case VPAD_ACT_GP_A:          return @"A";
        case VPAD_ACT_GP_B:          return @"B";
        case VPAD_ACT_GP_X:          return @"X";
        case VPAD_ACT_GP_Y:          return @"Y";
        case VPAD_ACT_GP_LB:         return @"LB";
        case VPAD_ACT_GP_RB:         return @"RB";
        case VPAD_ACT_GP_LT:         return @"LT";
        case VPAD_ACT_GP_RT:         return @"RT";
        case VPAD_ACT_GP_L3:         return @"L3";
        case VPAD_ACT_GP_R3:         return @"R3";
        case VPAD_ACT_GP_START:      return @"START";
        case VPAD_ACT_GP_BACK:       return @"MAP";
        case VPAD_ACT_GP_DPAD_UP:    return @"D-UP";
        case VPAD_ACT_GP_DPAD_DOWN:  return @"D-DN";
        case VPAD_ACT_GP_DPAD_LEFT:  return @"D-LT";
        case VPAD_ACT_GP_DPAD_RIGHT: return @"D-RT";
        case VPAD_ACT_KEY_SPACE:     return @"K:SPC";
        case VPAD_ACT_KEY_W:         return @"K:W";
        case VPAD_ACT_KEY_A:         return @"K:A";
        case VPAD_ACT_KEY_S:         return @"K:S";
        case VPAD_ACT_KEY_D:         return @"K:D";
        case VPAD_ACT_KEY_E:         return @"K:E";
        case VPAD_ACT_KEY_Q:         return @"K:Q";
        case VPAD_ACT_KEY_R:         return @"K:R";
        case VPAD_ACT_KEY_F:         return @"K:F";
        case VPAD_ACT_KEY_SHIFT:     return @"K:SHF";
        case VPAD_ACT_KEY_CTRL:      return @"K:CTL";
        case VPAD_ACT_KEY_ESC:       return @"K:ESC";
        case VPAD_ACT_KEY_ENTER:     return @"K:ENT";
        case VPAD_ACT_KEY_F1:        return @"K:F1";
        default:                     return @"BTN";
    }
}

static SDL_Scancode actionToScancode(int act) {
    switch (act) {
        case VPAD_ACT_KEY_SPACE: return SDL_SCANCODE_SPACE;
        case VPAD_ACT_KEY_W:     return SDL_SCANCODE_W;
        case VPAD_ACT_KEY_A:     return SDL_SCANCODE_A;
        case VPAD_ACT_KEY_S:     return SDL_SCANCODE_S;
        case VPAD_ACT_KEY_D:     return SDL_SCANCODE_D;
        case VPAD_ACT_KEY_E:     return SDL_SCANCODE_E;
        case VPAD_ACT_KEY_Q:     return SDL_SCANCODE_Q;
        case VPAD_ACT_KEY_R:     return SDL_SCANCODE_R;
        case VPAD_ACT_KEY_F:     return SDL_SCANCODE_F;
        case VPAD_ACT_KEY_SHIFT: return SDL_SCANCODE_LSHIFT;
        case VPAD_ACT_KEY_CTRL:  return SDL_SCANCODE_LCTRL;
        case VPAD_ACT_KEY_ESC:   return SDL_SCANCODE_ESCAPE;
        case VPAD_ACT_KEY_ENTER: return SDL_SCANCODE_RETURN;
        case VPAD_ACT_KEY_F1:    return SDL_SCANCODE_F1;
        default:                 return SDL_SCANCODE_UNKNOWN;
    }
}

static UIColor* hueColor(int hue, CGFloat alpha) {
    switch (hue % 6) {
        case 0: return [UIColor colorWithRed:1.00 green:0.55 blue:0.15 alpha:alpha]; // shinobi orange
        case 1: return [UIColor colorWithRed:0.20 green:0.82 blue:1.00 alpha:alpha]; // chakra cyan
        case 2: return [UIColor colorWithRed:0.98 green:0.28 blue:0.35 alpha:alpha]; // sharingan crimson
        case 3: return [UIColor colorWithRed:0.22 green:0.90 blue:0.52 alpha:alpha]; // leaf emerald
        case 4: return [UIColor colorWithRed:1.00 green:0.83 blue:0.24 alpha:alpha]; // kunai gold
        default:return [UIColor colorWithRed:0.78 green:0.82 blue:0.90 alpha:alpha]; // silver-slate
    }
}

static std::string resolveConfigPath() {
    const char* home = std::getenv("HOME");
    if (home && home[0]) {
        std::string dir = std::string(home) + "/Documents/user";
        [[NSFileManager defaultManager] createDirectoryAtPath:@(dir.c_str())
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
        return dir + "/vpad_profiles.json";
    }
    return "/tmp/vpad_profiles.json";
}

static VPadProfile& activeProfileLocked() {
    return vpadState().profile;
}

static void parseProfileDictLocked(NSDictionary* dict) {
    resetProfileLocked();
    if (![dict isKindOfClass:[NSDictionary class]]) return;
    VPadProfile& p = vpadState().profile;

    if ([dict[@"name"] isKindOfClass:[NSString class]]) {
        p.name = [dict[@"name"] UTF8String];
    }
    if ([dict[@"enabled"] respondsToSelector:@selector(boolValue)])
        p.enabled = [dict[@"enabled"] boolValue];
    if ([dict[@"snapToGrid"] respondsToSelector:@selector(boolValue)])
        p.snapToGrid = [dict[@"snapToGrid"] boolValue];
    if ([dict[@"gridStep"] respondsToSelector:@selector(doubleValue)])
        p.gridStep = std::clamp((CGFloat)[dict[@"gridStep"] doubleValue], (CGFloat)0.005, (CGFloat)0.1);
    if ([dict[@"dynamicLeftStick"] respondsToSelector:@selector(boolValue)])
        p.dynamicLeftStick = [dict[@"dynamicLeftStick"] boolValue];
    if ([dict[@"dynamicRightStick"] respondsToSelector:@selector(boolValue)])
        p.dynamicRightStick = [dict[@"dynamicRightStick"] boolValue];
    if ([dict[@"autoCenterStick"] respondsToSelector:@selector(boolValue)])
        p.autoCenterStick = [dict[@"autoCenterStick"] boolValue];
    if ([dict[@"hapticsEnabled"] respondsToSelector:@selector(boolValue)])
        p.hapticsEnabled = [dict[@"hapticsEnabled"] boolValue];
    if ([dict[@"cameraSwipeEnabled"] respondsToSelector:@selector(boolValue)])
        p.cameraSwipeEnabled = [dict[@"cameraSwipeEnabled"] boolValue];
    if ([dict[@"masterOpacity"] respondsToSelector:@selector(doubleValue)])
        p.masterOpacity = std::clamp((CGFloat)[dict[@"masterOpacity"] doubleValue], (CGFloat)0.15, (CGFloat)1.0);
    if ([dict[@"stickDeadzone"] respondsToSelector:@selector(doubleValue)])
        p.stickDeadzone = std::clamp((CGFloat)[dict[@"stickDeadzone"] doubleValue], (CGFloat)0.0, (CGFloat)0.35);

    NSDictionary* itemsDict = [dict[@"items"] isKindOfClass:[NSDictionary class]] ? dict[@"items"] : nil;
    if (!itemsDict) return;
    for (NSString* k in itemsDict) {
        int idx = controlIndexFromName(k);
        NSDictionary* e = [itemsDict[k] isKindOfClass:[NSDictionary class]] ? itemsDict[k] : nil;
        if (idx < 0 || !e) continue;
        VPadItemConfig& ic = p.items[idx];
        if ([e[@"nx"] respondsToSelector:@selector(doubleValue)])
            ic.nx = std::clamp((CGFloat)[e[@"nx"] doubleValue], (CGFloat)0.03, (CGFloat)0.97);
        if ([e[@"ny"] respondsToSelector:@selector(doubleValue)])
            ic.ny = std::clamp((CGFloat)[e[@"ny"] doubleValue], (CGFloat)0.03, (CGFloat)0.96);
        if ([e[@"scale"] respondsToSelector:@selector(doubleValue)])
            ic.scale = std::clamp((CGFloat)[e[@"scale"] doubleValue], (CGFloat)0.45, (CGFloat)2.0);
        if ([e[@"itemAlpha"] respondsToSelector:@selector(doubleValue)])
            ic.itemAlpha = std::clamp((CGFloat)[e[@"itemAlpha"] doubleValue], (CGFloat)0.15, (CGFloat)1.0);
        if ([e[@"hidden"] respondsToSelector:@selector(boolValue)])
            ic.hidden = [e[@"hidden"] boolValue];
        if ([e[@"locked"] respondsToSelector:@selector(boolValue)])
            ic.locked = [e[@"locked"] boolValue];
        if ([e[@"toggleMode"] respondsToSelector:@selector(boolValue)])
            ic.toggleMode = [e[@"toggleMode"] boolValue];
        if ([e[@"shape"] respondsToSelector:@selector(intValue)])
            ic.shape = std::clamp([e[@"shape"] intValue], 0, 1);
        if ([e[@"accentHue"] respondsToSelector:@selector(intValue)])
            ic.accentHue = std::clamp([e[@"accentHue"] intValue], 0, 5);
        if ([e[@"action"] respondsToSelector:@selector(intValue)])
            ic.action = std::clamp([e[@"action"] intValue], 0, (int)VPAD_ACT_COUNT - 1);
    }
}

static NSDictionary* serializeProfileLocked(const VPadProfile& p) {
    NSMutableDictionary* itemsOut = [NSMutableDictionary dictionaryWithCapacity:VPAD_CTL_COUNT];
    for (int i = 0; i < VPAD_CTL_COUNT; ++i) {
        const VPadItemConfig& ic = p.items[i];
        itemsOut[@(controlName(i))] = @{
            @"nx": @(ic.nx),
            @"ny": @(ic.ny),
            @"scale": @(ic.scale),
            @"itemAlpha": @(ic.itemAlpha),
            @"hidden": @(ic.hidden),
            @"locked": @(ic.locked),
            @"toggleMode": @(ic.toggleMode),
            @"shape": @(ic.shape),
            @"accentHue": @(ic.accentHue),
            @"action": @(ic.action)
        };
    }
    return @{
        @"name": @(p.name.c_str()),
        @"enabled": @(p.enabled),
        @"snapToGrid": @(p.snapToGrid),
        @"gridStep": @(p.gridStep),
        @"dynamicLeftStick": @(p.dynamicLeftStick),
        @"dynamicRightStick": @(p.dynamicRightStick),
        @"autoCenterStick": @(p.autoCenterStick),
        @"hapticsEnabled": @(p.hapticsEnabled),
        @"cameraSwipeEnabled": @(p.cameraSwipeEnabled),
        @"masterOpacity": @(p.masterOpacity),
        @"stickDeadzone": @(p.stickDeadzone),
        @"items": itemsOut
    };
}

static void saveAllLocked() {
    if (vpadState().configPath.empty()) vpadState().configPath = resolveConfigPath();
    NSDictionary* root = @{
        @"version": @(kVPadConfigVersion),
        @"profile": serializeProfileLocked(vpadState().profile)
    };
    NSError* err = nil;
    NSData* json = [NSJSONSerialization dataWithJSONObject:root
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:&err];
    if (json && !err) {
        [json writeToFile:@(vpadState().configPath.c_str()) atomically:YES];
    }
}

static void loadAllLocked() {
    resetProfileLocked();
    vpadState().configPath = resolveConfigPath();
    NSData* data = [NSData dataWithContentsOfFile:@(vpadState().configPath.c_str())];
    if (!data) {
        saveAllLocked();
        return;
    }
    NSError* err = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    if (![obj isKindOfClass:[NSDictionary class]]) {
        saveAllLocked();
        return;
    }
    NSDictionary* root = (NSDictionary*)obj;
    int ver = [root[@"version"] respondsToSelector:@selector(intValue)] ? [root[@"version"] intValue] : 0;
    if (ver < kVPadConfigVersion) {
        saveAllLocked();
        return;
    }
    NSDictionary* profDict = [root[@"profile"] isKindOfClass:[NSDictionary class]]
        ? root[@"profile"]
        : (([root[@"slots"] isKindOfClass:[NSArray class]] && [(NSArray*)root[@"slots"] count] > 0)
            ? [(NSArray*)root[@"slots"] firstObject] : nil);
    if (profDict) {
        parseProfileDictLocked(profDict);
    }
}

static bool isHapticsEnabledFast() {
    VPadLockGuard lock(g_vpadMtx);
    return activeProfileLocked().hapticsEnabled;
}

} // namespace

// ============================================================================
// CoreHaptics Game Rumble & Tactile Feedback Bridge
// ============================================================================
@interface NarutoGameRumbleBridge : NSObject
+ (instancetype)shared;
- (void)applyRumbleLow:(uint16_t)low high:(uint16_t)high;
- (void)stopImmediate;
- (void)tapLight;
@end

@implementation NarutoGameRumbleBridge {
    CHHapticEngine* _engine API_AVAILABLE(ios(13.0));
    id<CHHapticAdvancedPatternPlayer> _player API_AVAILABLE(ios(13.0));
    UIImpactFeedbackGenerator* _tapGen;
    BOOL _engineStarted;
    BOOL _playerActive;
    uint64_t _lastRumbleNs;
}

+ (instancetype)shared {
    static NarutoGameRumbleBridge* inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[NarutoGameRumbleBridge alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _tapGen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        _engineStarted = NO;
        _playerActive = NO;
        _lastRumbleNs = 0;
        if (@available(iOS 13.0, *)) {
            if (CHHapticEngine.capabilitiesForHardware.supportsHaptics) {
                NSError* err = nil;
                _engine = [[CHHapticEngine alloc] initAndReturnError:&err];
                if (_engine && !err) {
                    __weak typeof(self) ws = self;
                    _engine.stoppedHandler = ^(CHHapticEngineStoppedReason reason) {
                        (void)reason;
                        __strong typeof(self) s = ws;
                        if (s) {
                            s->_engineStarted = NO;
                            s->_playerActive = NO;
                        }
                    };
                    _engine.resetHandler = ^{
                        __strong typeof(self) s = ws;
                        if (s) {
                            s->_engineStarted = NO;
                            s->_playerActive = NO;
                        }
                    };
                }
            }
        }
    }
    return self;
}

- (void)tapLight {
    if (!isHapticsEnabledFast()) return;
    [_tapGen impactOccurred];
}

- (void)stopImmediate {
    if (@available(iOS 13.0, *)) {
        if (_player && _playerActive) {
            [_player stopAtTime:CHHapticTimeImmediate error:nil];
            _playerActive = NO;
        }
    }
}

- (void)applyRumbleLow:(uint16_t)low high:(uint16_t)high {
    if (!isHapticsEnabledFast()) {
        [self stopImmediate];
        return;
    }
    if (@available(iOS 13.0, *)) {
        if (!_engine) return;
        float lowF = static_cast<float>(low) / 65535.0f;
        float highF = static_cast<float>(high) / 65535.0f;
        float intensity = std::clamp(std::max(lowF, highF * 0.85f), 0.0f, 1.0f);
        if (intensity < 0.03f) {
            [self stopImmediate];
            return;
        }
        uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (nowNs - _lastRumbleNs < 30000000ULL) return;
        _lastRumbleNs = nowNs;

        NSError* err = nil;
        if (!_engineStarted) {
            [_engine startAndReturnError:&err];
            if (err) return;
            _engineStarted = YES;
        }
        float sharpness = std::clamp(0.25f + highF * 0.65f, 0.1f, 0.95f);
        if (!_player) {
            CHHapticEventParameter* pInt = [[CHHapticEventParameter alloc]
                initWithParameterID:CHHapticEventParameterIDHapticIntensity value:intensity];
            CHHapticEventParameter* pShp = [[CHHapticEventParameter alloc]
                initWithParameterID:CHHapticEventParameterIDHapticSharpness value:sharpness];
            CHHapticEvent* ev = [[CHHapticEvent alloc]
                initWithEventType:CHHapticEventTypeHapticContinuous
                       parameters:@[pInt, pShp]
                     relativeTime:0
                         duration:0.45];
            CHHapticPattern* pat = [[CHHapticPattern alloc] initWithEvents:@[ev] parameters:@[] error:&err];
            if (pat && !err) {
                _player = [_engine createAdvancedPlayerWithPattern:pat error:&err];
            }
        }
        if (_player) {
            CHHapticDynamicParameter* dInt = [[CHHapticDynamicParameter alloc]
                initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl
                              value:intensity
                       relativeTime:0];
            CHHapticDynamicParameter* dShp = [[CHHapticDynamicParameter alloc]
                initWithParameterID:CHHapticDynamicParameterIDHapticSharpnessControl
                              value:sharpness
                       relativeTime:0];
            [_player sendParameters:@[dInt, dShp] atTime:CHHapticTimeImmediate error:nil];
            [_player startAtTime:CHHapticTimeImmediate error:nil];
            _playerActive = YES;
        }
    }
}

@end

namespace {

static SDL_JoystickID g_sdlJoyId = 0;
static SDL_Joystick* g_sdlVirtJoy = nullptr;
static bool g_sdlVirtReady = false;

static bool vpadRumbleCbBool(void* userdata, Uint16 lowFreq, Uint16 highFreq) {
    (void)userdata;
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NarutoGameRumbleBridge shared] applyRumbleLow:lowFreq high:highFreq];
    });
    return true;
}

static int vpadRumbleCbInt(void* userdata, Uint16 lowFreq, Uint16 highFreq) {
    vpadRumbleCbBool(userdata, lowFreq, highFreq);
    return 0;
}

template <typename FnPtr>
static void vpadBindRumbleCallback(FnPtr& field) {
    if constexpr (std::is_same_v<FnPtr, bool (*)(void*, Uint16, Uint16)>) {
        field = &vpadRumbleCbBool;
    } else if constexpr (std::is_same_v<FnPtr, int (*)(void*, Uint16, Uint16)>) {
        field = &vpadRumbleCbInt;
    }
}

static void ensureSDLVirtualJoystick(bool force = false) {
    if (g_sdlVirtReady && g_sdlVirtJoy && !force) return;
    if (!SDL_WasInit(SDL_INIT_JOYSTICK)) {
        if (!SDL_InitSubSystem(SDL_INIT_JOYSTICK | SDL_INIT_GAMEPAD)) {
            return;
        }
    }
    if (g_sdlVirtJoy) {
        SDL_CloseJoystick(g_sdlVirtJoy);
        g_sdlVirtJoy = nullptr;
    }
    if (g_sdlJoyId != 0) {
        SDL_DetachVirtualJoystick(g_sdlJoyId);
        g_sdlJoyId = 0;
    }
    g_sdlVirtReady = false;

    SDL_VirtualJoystickDesc desc;
    SDL_INIT_INTERFACE(&desc);
    desc.type = SDL_JOYSTICK_TYPE_GAMEPAD;
    desc.naxes = 6;
    desc.nbuttons = 15;
    desc.nhats = 1;
    desc.button_mask = 0x7FFF;
    desc.axis_mask = 0x3F;
    desc.name = "NarutoRise iOS Custom Pad";
    desc.vendor_id = 0x045E;
    desc.product_id = 0x028E;
    vpadBindRumbleCallback(desc.Rumble);

    g_sdlJoyId = SDL_AttachVirtualJoystick(&desc);
    if (g_sdlJoyId != 0) {
        g_sdlVirtJoy = SDL_OpenJoystick(g_sdlJoyId);
        if (g_sdlVirtJoy) {
            g_sdlVirtReady = true;
            SDL_SetJoystickVirtualAxis(g_sdlVirtJoy, 4, -32768);
            SDL_SetJoystickVirtualAxis(g_sdlVirtJoy, 5, -32768);
            SDL_SetJoystickVirtualHat(g_sdlVirtJoy, 0, SDL_HAT_CENTERED);
        }
    }
}

static Sint16 g_lastAxisVal[6] = {0, 0, 0, 0, -32768, -32768};
static bool g_lastBtnVal[15] = {false};
static Uint8 g_lastHatVal = SDL_HAT_CENTERED;

static void vpadSetAxis(int axis, float normVal) {
    ensureSDLVirtualJoystick();
    if (!g_sdlVirtJoy) return;
    float clamped = std::clamp(normVal, -1.0f, 1.0f);
    Sint16 v = (Sint16)std::lround(clamped * 32767.0f);
    if (axis >= 0 && axis < 6) {
        if (g_lastAxisVal[axis] == v) return;
        g_lastAxisVal[axis] = v;
    }
    SDL_SetJoystickVirtualAxis(g_sdlVirtJoy, axis, v);
}

static void vpadSetTrigger(int axis, float norm01) {
    ensureSDLVirtualJoystick();
    if (!g_sdlVirtJoy) return;
    float clamped = std::clamp(norm01, 0.0f, 1.0f);
    Sint16 v = (Sint16)std::lround((clamped * 2.0f - 1.0f) * 32767.0f);
    if (axis >= 0 && axis < 6) {
        if (g_lastAxisVal[axis] == v) return;
        g_lastAxisVal[axis] = v;
    }
    SDL_SetJoystickVirtualAxis(g_sdlVirtJoy, axis, v);
}

static void vpadSetButton(int btnIndex, bool pressed) {
    ensureSDLVirtualJoystick();
    if (!g_sdlVirtJoy) return;
    if (btnIndex >= 0 && btnIndex < 15) {
        if (g_lastBtnVal[btnIndex] == pressed) return;
        g_lastBtnVal[btnIndex] = pressed;
    }
    SDL_SetJoystickVirtualButton(g_sdlVirtJoy, btnIndex, pressed);
}

static void vpadSetHat(Uint8 hatMask) {
    ensureSDLVirtualJoystick();
    if (!g_sdlVirtJoy) return;
    if (g_lastHatVal == hatMask) return;
    g_lastHatVal = hatMask;
    SDL_SetJoystickVirtualHat(g_sdlVirtJoy, 0, hatMask);
}

static void vpadSendKey(SDL_Scancode sc, bool pressed) {
    if (sc == SDL_SCANCODE_UNKNOWN) return;
    SDL_Event ev;
    SDL_zero(ev);
    ev.type = pressed ? SDL_EVENT_KEY_DOWN : SDL_EVENT_KEY_UP;
    ev.key.scancode = sc;
    ev.key.key = SDL_GetKeyFromScancode(sc, SDL_KMOD_NONE, false);
    ev.key.down = pressed;
    ev.key.repeat = false;
    SDL_PushEvent(&ev);
}

static void vpadApplyAction(int action, bool pressed) {
    switch (action) {
        case VPAD_ACT_GP_A:          vpadSetButton(0, pressed); break;
        case VPAD_ACT_GP_B:          vpadSetButton(1, pressed); break;
        case VPAD_ACT_GP_X:          vpadSetButton(2, pressed); break;
        case VPAD_ACT_GP_Y:          vpadSetButton(3, pressed); break;
        case VPAD_ACT_GP_BACK:       vpadSetButton(4, pressed); break;
        case VPAD_ACT_GP_START:      vpadSetButton(6, pressed); break;
        case VPAD_ACT_GP_L3:         vpadSetButton(7, pressed); break;
        case VPAD_ACT_GP_R3:         vpadSetButton(8, pressed); break;
        case VPAD_ACT_GP_LB:         vpadSetButton(9, pressed); break;
        case VPAD_ACT_GP_RB:         vpadSetButton(10, pressed); break;
        case VPAD_ACT_GP_LT:         vpadSetTrigger(4, pressed ? 1.0f : 0.0f); break;
        case VPAD_ACT_GP_RT:         vpadSetTrigger(5, pressed ? 1.0f : 0.0f); break;
        case VPAD_ACT_GP_DPAD_UP:
            vpadSetButton(11, pressed);
            vpadSetHat(pressed ? SDL_HAT_UP : SDL_HAT_CENTERED);
            break;
        case VPAD_ACT_GP_DPAD_DOWN:
            vpadSetButton(12, pressed);
            vpadSetHat(pressed ? SDL_HAT_DOWN : SDL_HAT_CENTERED);
            break;
        case VPAD_ACT_GP_DPAD_LEFT:
            vpadSetButton(13, pressed);
            vpadSetHat(pressed ? SDL_HAT_LEFT : SDL_HAT_CENTERED);
            break;
        case VPAD_ACT_GP_DPAD_RIGHT:
            vpadSetButton(14, pressed);
            vpadSetHat(pressed ? SDL_HAT_RIGHT : SDL_HAT_CENTERED);
            break;
        default: {
            SDL_Scancode sc = actionToScancode(action);
            if (sc != SDL_SCANCODE_UNKNOWN) vpadSendKey(sc, pressed);
            break;
        }
    }
}

static bool hasPhysicalGameController() {
    if (@available(iOS 14.0, *)) {
        for (GCController* c in [GCController controllers]) {
            if (c && c.extendedGamepad != nil) return true;
        }
    }
    return false;
}

// Track every logical SDL3 audio device opened by SDK/App so backgrounding silences audio cleanly
static pthread_mutex_t g_sdlAudioMtx = PTHREAD_MUTEX_INITIALIZER;
static SDL_AudioDeviceID g_sdlAudioDevs[32] = {0};
static int g_sdlAudioDevCount = 0;
static bool g_sdlAudioPausedForBg = false;

static void narutoVpadPauseAllSdlAudio(bool pause) {
    SDL_AudioDeviceID snap[32];
    int n = 0;
    pthread_mutex_lock(&g_sdlAudioMtx);
    if (pause && g_sdlAudioPausedForBg) {
        pthread_mutex_unlock(&g_sdlAudioMtx);
        return;
    }
    g_sdlAudioPausedForBg = pause;
    n = g_sdlAudioDevCount;
    for (int i = 0; i < n; ++i) snap[i] = g_sdlAudioDevs[i];
    pthread_mutex_unlock(&g_sdlAudioMtx);

    int touched = 0;
    for (int i = 0; i < n; ++i) {
        if (snap[i] == 0) continue;
        if (pause) {
            if (SDL_PauseAudioDevice(snap[i])) ++touched;
        } else {
            if (SDL_ResumeAudioDevice(snap[i])) ++touched;
        }
    }
    int physCount = 0;
    SDL_AudioDeviceID* phys = SDL_GetAudioPlaybackDevices(&physCount);
    if (phys) {
        for (int i = 0; i < physCount; ++i) {
            if (pause) SDL_PauseAudioDevice(phys[i]);
            else SDL_ResumeAudioDevice(phys[i]);
        }
        SDL_free(phys);
    }
    fprintf(stderr, "[ios_audio] SDL audio %s (tracked=%d, touched=%d, phys=%d)\n",
            pause ? "PAUSED" : "RESUMED", n, touched, physCount);
}

} // namespace

extern "C" __attribute__((visibility("default"), used))
void naruto_ios_register_sdl_audio_dev(uint32_t devId) {
    if (devId == 0) return;
    SDL_AudioDeviceID id = static_cast<SDL_AudioDeviceID>(devId);
    bool shouldPauseNow = false;
    pthread_mutex_lock(&g_sdlAudioMtx);
    bool exists = false;
    for (int i = 0; i < g_sdlAudioDevCount; ++i) {
        if (g_sdlAudioDevs[i] == id) { exists = true; break; }
    }
    if (!exists && g_sdlAudioDevCount < 32) {
        g_sdlAudioDevs[g_sdlAudioDevCount++] = id;
    }
    shouldPauseNow = g_sdlAudioPausedForBg;
    pthread_mutex_unlock(&g_sdlAudioMtx);
    if (shouldPauseNow) {
        SDL_PauseAudioDevice(id);
    }
}

extern "C" __attribute__((visibility("default"), used))
void naruto_ios_unregister_sdl_audio_dev(uint32_t devId) {
    if (devId == 0) return;
    SDL_AudioDeviceID id = static_cast<SDL_AudioDeviceID>(devId);
    pthread_mutex_lock(&g_sdlAudioMtx);
    for (int i = 0; i < g_sdlAudioDevCount; ++i) {
        if (g_sdlAudioDevs[i] == id) {
            g_sdlAudioDevs[i] = g_sdlAudioDevs[--g_sdlAudioDevCount];
            break;
        }
    }
    pthread_mutex_unlock(&g_sdlAudioMtx);
}

extern "C" __attribute__((visibility("default"), used))
void naruto_ios_pause_sdl_audio(bool pause) {
    narutoVpadPauseAllSdlAudio(pause);
}

// ============================================================================
// Lightweight UIKit Touch Views (v12.7 MAXOPT: zero shadowRadius, zero path churn)
// ============================================================================
@protocol NarutoVPadEditDelegate <NSObject>
- (void)vpadControlSelected:(int)ctlId;
- (void)vpadControl:(int)ctlId movedToPointInContainer:(CGPoint)pt;
@end

@interface NarutoVPadPassThroughView : UIView
@end

@implementation NarutoVPadPassThroughView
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

@interface NarutoEditGridView : UIView
- (void)rebuildGrid;
@end

@implementation NarutoEditGridView {
    CAShapeLayer* _gridLayer;
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor clearColor];
        _gridLayer = [CAShapeLayer layer];
        _gridLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
        _gridLayer.fillColor = nil;
        _gridLayer.lineWidth = 0.75;
        [self.layer addSublayer:_gridLayer];
    }
    return self;
}
- (void)rebuildGrid {
    CGRect b = self.bounds;
    if (b.size.width <= 1.0 || b.size.height <= 1.0) return;
    CGFloat step = 0.04;
    {
        VPadLockGuard lock(g_vpadMtx);
        step = std::max((CGFloat)0.02, activeProfileLocked().gridStep * 2.0);
    }
    UIBezierPath* path = [UIBezierPath bezierPath];
    for (CGFloat nx = step; nx < 1.0; nx += step) {
        CGFloat x = b.size.width * nx;
        [path moveToPoint:CGPointMake(x, 0)];
        [path addLineToPoint:CGPointMake(x, b.size.height)];
    }
    for (CGFloat ny = step; ny < 1.0; ny += step) {
        CGFloat y = b.size.height * ny;
        [path moveToPoint:CGPointMake(0, y)];
        [path addLineToPoint:CGPointMake(b.size.width, y)];
    }
    _gridLayer.frame = b;
    _gridLayer.path = path.CGPath;
}
@end

@interface NarutoCameraPadView : UIView
- (void)resetCameraPad;
@end

@implementation NarutoCameraPadView {
    UITouch* _camTouch;
    CGPoint _lastPt;
    NSTimer* _decayTimer;
    float _velX;
    float _velY;
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.multipleTouchEnabled = YES;
        self.exclusiveTouch = NO;
    }
    return self;
}
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent*)event {
    (void)event;
    bool allow = false;
    {
        VPadLockGuard lock(g_vpadMtx);
        const VPadProfile& p = activeProfileLocked();
        allow = p.enabled && !p.editMode && p.cameraSwipeEnabled;
    }
    if (!allow) return NO;
    return (point.x >= self.bounds.size.width * 0.45) && CGRectContainsPoint(self.bounds, point);
}
- (void)resetCameraPad {
    _camTouch = nil;
    _velX = 0.0f;
    _velY = 0.0f;
    if (_decayTimer) {
        [_decayTimer invalidate];
        _decayTimer = nil;
    }
    vpadSetAxis(2, 0.0f);
    vpadSetAxis(3, 0.0f);
}
- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if (_camTouch) return;
    UITouch* t = [touches anyObject];
    if (!t) return;
    _camTouch = t;
    _lastPt = [t locationInView:self];
    if (_decayTimer) {
        [_decayTimer invalidate];
        _decayTimer = nil;
    }
}
- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if (!_camTouch || ![touches containsObject:_camTouch]) return;
    CGPoint cur = [_camTouch locationInView:self];
    CGFloat dx = cur.x - _lastPt.x;
    CGFloat dy = cur.y - _lastPt.y;
    _lastPt = cur;
    constexpr float kSens = 0.065f;
    _velX = std::clamp(static_cast<float>(dx) * kSens, -1.0f, 1.0f);
    _velY = std::clamp(static_cast<float>(dy) * kSens, -1.0f, 1.0f);
    vpadSetAxis(2, _velX);
    vpadSetAxis(3, _velY);
    if (!_decayTimer) {
        _decayTimer = [NSTimer scheduledTimerWithTimeInterval:(1.0 / 60.0)
                                                       target:self
                                                     selector:@selector(onDecayTick:)
                                                     userInfo:nil
                                                      repeats:YES];
    }
}
- (void)onDecayTick:(NSTimer*)timer {
    (void)timer;
    _velX *= 0.65f;
    _velY *= 0.65f;
    if (std::fabs(_velX) < 0.03f && std::fabs(_velY) < 0.03f) {
        _velX = 0.0f;
        _velY = 0.0f;
        vpadSetAxis(2, 0.0f);
        vpadSetAxis(3, 0.0f);
        if (!_camTouch && _decayTimer) {
            [_decayTimer invalidate];
            _decayTimer = nil;
        }
        return;
    }
    vpadSetAxis(2, _velX);
    vpadSetAxis(3, _velY);
}
- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if (_camTouch && [touches containsObject:_camTouch]) {
        [self resetCameraPad];
    }
}
- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self touchesEnded:touches withEvent:event];
}
@end

// Clean 4A Custom Button: single crisp label, no secondary subtitles, zero shadowRadius
@interface NarutoCustomButton : UIView
@property (nonatomic, assign) int ctlId;
@property (nonatomic, weak) id<NarutoVPadEditDelegate> editDelegate;
- (instancetype)initWithControlId:(int)ctlId;
- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)selected editing:(BOOL)editing;
- (void)forceRelease;
@end

@implementation NarutoCustomButton {
    UILabel* _titleLbl;
    VPadItemConfig _cfg;
    BOOL _editing;
    BOOL _selected;
    BOOL _pressed;
    BOOL _latched;
    CFTimeInterval _touchDownTime;
    UITouch* _activeTouch;
    CGPoint _dragOffset;
}

- (instancetype)initWithControlId:(int)ctlId {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        _ctlId = ctlId;
        self.multipleTouchEnabled = NO;
        self.exclusiveTouch = YES;
        self.layer.shadowOpacity = 0.0f;
        self.layer.shadowRadius = 0.0f;
        self.layer.masksToBounds = YES;

        _titleLbl = [[UILabel alloc] initWithFrame:CGRectZero];
        _titleLbl.textAlignment = NSTextAlignmentCenter;
        _titleLbl.adjustsFontSizeToFitWidth = YES;
        _titleLbl.minimumScaleFactor = 0.65;
        _titleLbl.userInteractionEnabled = NO;
        [self addSubview:_titleLbl];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _titleLbl.frame = CGRectInset(self.bounds, 4, 2);
    CGFloat minDim = std::min(self.bounds.size.width, self.bounds.size.height);
    if (_cfg.shape == 0) {
        self.layer.cornerRadius = minDim * 0.5;
    } else {
        self.layer.cornerRadius = std::min((CGFloat)10.0, minDim * 0.28);
    }
}

- (void)updateAppearance {
    BOOL active = (_pressed || _latched);
    UIColor* accent = hueColor(_cfg.accentHue, 1.0);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (_editing && _selected) {
        self.backgroundColor = [accent colorWithAlphaComponent:0.38];
        self.layer.borderColor = [UIColor whiteColor].CGColor;
        self.layer.borderWidth = 2.2;
    } else if (active) {
        self.backgroundColor = [accent colorWithAlphaComponent:0.62];
        self.layer.borderColor = accent.CGColor;
        self.layer.borderWidth = 2.0;
    } else {
        self.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.56];
        self.layer.borderColor = [accent colorWithAlphaComponent:0.82].CGColor;
        self.layer.borderWidth = 1.5;
    }
    [CATransaction commit];
    _titleLbl.textColor = active ? [UIColor whiteColor] : [UIColor colorWithWhite:0.96 alpha:0.96];
}

- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)selected editing:(BOOL)editing {
    _cfg = cfg;
    _selected = selected;
    _editing = editing;

    self.hidden = (!editing && cfg.hidden);
    self.alpha = (editing && cfg.hidden) ? 0.24 : cfg.itemAlpha;

    // Clean 4A labels: primary symbol only, zero cluttered combat subtitles
    NSString* label = actionLabel(cfg.action);
    CGFloat fsize = isFaceButtonId(_ctlId) ? 18.0 : (isTriggerButtonId(_ctlId) ? 13.0 : 11.5);
    if (cfg.action == VPAD_ACT_GP_START) {
        label = @"START";
        fsize = 9.5;
    } else if (cfg.action == VPAD_ACT_GP_BACK) {
        label = @"MAP";
        fsize = 10.0;
    }
    _titleLbl.font = [UIFont systemFontOfSize:fsize weight:UIFontWeightBold];
    _titleLbl.text = label;
    [self updateAppearance];
    [self setNeedsLayout];
}

- (void)forceRelease {
    _activeTouch = nil;
    if (_pressed || _latched) {
        _pressed = NO;
        _latched = NO;
        vpadApplyAction(_cfg.action, false);
        [self updateAppearance];
    }
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    UITouch* t = [touches anyObject];
    if (!t) return;
    if (_editing) {
        [self.editDelegate vpadControlSelected:_ctlId];
        if (!_cfg.locked && self.superview) {
            CGPoint pt = [t locationInView:self.superview];
            _dragOffset = CGPointMake(self.center.x - pt.x, self.center.y - pt.y);
            _activeTouch = t;
        }
        return;
    }
    _activeTouch = t;
    _touchDownTime = CACurrentMediaTime();
    if (_cfg.toggleMode && _latched) {
        _latched = NO;
        _pressed = NO;
        vpadApplyAction(_cfg.action, false);
        [self updateAppearance];
        return;
    }
    _pressed = YES;
    vpadApplyAction(_cfg.action, true);
    [[NarutoGameRumbleBridge shared] tapLight];
    [self updateAppearance];
}

- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if (!_editing || !_activeTouch || ![touches containsObject:_activeTouch]) return;
    if (_cfg.locked || !self.superview) return;
    CGPoint pt = [_activeTouch locationInView:self.superview];
    CGPoint target = CGPointMake(pt.x + _dragOffset.x, pt.y + _dragOffset.y);
    [self.editDelegate vpadControl:_ctlId movedToPointInContainer:target];
}

- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if (_activeTouch && ![touches containsObject:_activeTouch]) return;
    _activeTouch = nil;
    if (_editing) return;
    if (_cfg.toggleMode && _pressed) {
        CFTimeInterval held = CACurrentMediaTime() - _touchDownTime;
        if (held < 0.24) {
            _latched = YES;
            _pressed = NO;
            [self updateAppearance];
            return;
        }
    }
    if (_pressed) {
        _pressed = NO;
        vpadApplyAction(_cfg.action, false);
        [self updateAppearance];
    }
}

- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)touches;
    (void)event;
    if (_editing) {
        _activeTouch = nil;
        return;
    }
    [self forceRelease];
}

@end

// v12.7 MAXOPT Custom Stick: zero shadowRadius, zero per-move CGPath rebuilding (pure knob translation)
@interface NarutoCustomStick : UIView
@property (nonatomic, assign) int ctlId;
@property (nonatomic, assign) int axisX;
@property (nonatomic, assign) int axisY;
@property (nonatomic, weak) id<NarutoVPadEditDelegate> editDelegate;
- (instancetype)initWithControlId:(int)ctlId axisX:(int)ax axisY:(int)ay;
- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)selected editing:(BOOL)editing;
- (void)resetStick;
@end

@implementation NarutoCustomStick {
    CALayer* _ringLayer;
    CALayer* _knobLayer;
    VPadItemConfig _cfg;
    BOOL _editing;
    BOOL _selected;
    UITouch* _activeTouch;
    CGPoint _originInSelf;
    CGPoint _dragOffset;
}

- (instancetype)initWithControlId:(int)ctlId axisX:(int)ax axisY:(int)ay {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        _ctlId = ctlId;
        _axisX = ax;
        _axisY = ay;
        self.multipleTouchEnabled = NO;
        self.exclusiveTouch = YES;
        self.backgroundColor = [UIColor clearColor];

        _ringLayer = [CALayer layer];
        _ringLayer.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.42].CGColor;
        _ringLayer.borderWidth = 1.6;
        _ringLayer.shadowOpacity = 0.0f;
        _ringLayer.shadowRadius = 0.0f;
        [self.layer addSublayer:_ringLayer];

        _knobLayer = [CALayer layer];
        _knobLayer.borderWidth = 1.8;
        _knobLayer.shadowOpacity = 0.0f;
        _knobLayer.shadowRadius = 0.0f;
        [self.layer addSublayer:_knobLayer];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    CGFloat minDim = std::min(b.size.width, b.size.height);
    CGFloat knobDim = minDim * 0.42;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _ringLayer.frame = b;
    _ringLayer.cornerRadius = (_cfg.shape == 0) ? (minDim * 0.5) : std::min((CGFloat)18.0, minDim * 0.25);
    _knobLayer.bounds = CGRectMake(0, 0, knobDim, knobDim);
    _knobLayer.cornerRadius = knobDim * 0.5;
    if (!_activeTouch) {
        _originInSelf = CGPointMake(b.size.width * 0.5, b.size.height * 0.5);
        _knobLayer.position = _originInSelf;
    }
    [CATransaction commit];
}

- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)selected editing:(BOOL)editing {
    _cfg = cfg;
    _selected = selected;
    _editing = editing;

    self.hidden = (!editing && cfg.hidden);
    self.alpha = (editing && cfg.hidden) ? 0.24 : cfg.itemAlpha;

    UIColor* accent = hueColor(cfg.accentHue, 1.0);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _ringLayer.borderColor = (editing && selected)
        ? [UIColor whiteColor].CGColor
        : [accent colorWithAlphaComponent:0.78].CGColor;
    _ringLayer.borderWidth = (editing && selected) ? 2.2 : 1.6;
    _knobLayer.backgroundColor = [accent colorWithAlphaComponent:0.50].CGColor;
    _knobLayer.borderColor = accent.CGColor;
    [CATransaction commit];
    [self setNeedsLayout];
}

- (void)resetStick {
    _activeTouch = nil;
    CGPoint c = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    _originInSelf = c;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _knobLayer.position = c;
    [CATransaction commit];
    vpadSetAxis(_axisX, 0.0f);
    vpadSetAxis(_axisY, 0.0f);
}

- (void)updateStickForPoint:(CGPoint)pt {
    CGFloat radius = std::max((CGFloat)12.0, std::min(self.bounds.size.width, self.bounds.size.height) * 0.36);
    CGFloat dx = pt.x - _originInSelf.x;
    CGFloat dy = pt.y - _originInSelf.y;
    CGFloat dist = std::hypot(dx, dy);
    CGFloat clampedDist = std::min(dist, radius);
    CGFloat nx = 0.0;
    CGFloat ny = 0.0;
    if (dist > 0.001) {
        nx = (dx / dist) * (clampedDist / radius);
        ny = (dy / dist) * (clampedDist / radius);
    }

    CGPoint knobPt = CGPointMake(
        self.bounds.size.width * 0.5 + nx * radius,
        self.bounds.size.height * 0.5 + ny * radius
    );
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _knobLayer.position = knobPt;
    [CATransaction commit];

    float dz = 0.07f;
    {
        VPadLockGuard lock(g_vpadMtx);
        dz = static_cast<float>(activeProfileLocked().stickDeadzone);
    }
    float mag = static_cast<float>(std::hypot(nx, ny));
    if (mag < dz) {
        vpadSetAxis(_axisX, 0.0f);
        vpadSetAxis(_axisY, 0.0f);
    } else {
        float scaled = std::clamp((mag - dz) / std::max(0.05f, 1.0f - dz), 0.0f, 1.0f);
        float outX = static_cast<float>(nx / std::max((CGFloat)0.001, (CGFloat)mag)) * scaled;
        float outY = static_cast<float>(ny / std::max((CGFloat)0.001, (CGFloat)mag)) * scaled;
        vpadSetAxis(_axisX, outX);
        vpadSetAxis(_axisY, outY);
    }
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    UITouch* t = [touches anyObject];
    if (!t) return;
    if (_editing) {
        [self.editDelegate vpadControlSelected:_ctlId];
        if (!_cfg.locked && self.superview) {
            CGPoint pt = [t locationInView:self.superview];
            _dragOffset = CGPointMake(self.center.x - pt.x, self.center.y - pt.y);
            _activeTouch = t;
        }
        return;
    }
    _activeTouch = t;
    CGPoint pt = [t locationInView:self];
    bool isDyn = false;
    {
        VPadLockGuard lock(g_vpadMtx);
        const VPadProfile& p = activeProfileLocked();
        isDyn = (_ctlId == VPAD_CTL_LSTICK) ? p.dynamicLeftStick : p.dynamicRightStick;
    }
    _originInSelf = isDyn ? pt : CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    [self updateStickForPoint:pt];
}

- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if (!_activeTouch || ![touches containsObject:_activeTouch]) return;
    if (_editing) {
        if (!_cfg.locked && self.superview) {
            CGPoint pt = [_activeTouch locationInView:self.superview];
            [self.editDelegate vpadControl:_ctlId movedToPointInContainer:CGPointMake(pt.x + _dragOffset.x, pt.y + _dragOffset.y)];
        }
        return;
    }
    [self updateStickForPoint:[_activeTouch locationInView:self]];
}

- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if (_activeTouch && ![touches containsObject:_activeTouch]) return;
    if (_editing) {
        _activeTouch = nil;
        return;
    }
    [self resetStick];
}

- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self touchesEnded:touches withEvent:event];
}

@end

// Clean 8-Way D-Pad: crisp arrows, zero shadowRadius
@interface NarutoCustomDpad : UIView
@property (nonatomic, assign) int ctlId;
@property (nonatomic, weak) id<NarutoVPadEditDelegate> editDelegate;
- (instancetype)initWithControlId:(int)ctlId;
- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)selected editing:(BOOL)editing;
- (void)resetHat;
@end

@implementation NarutoCustomDpad {
    UILabel* _arrows[4]; // U, D, L, R
    VPadItemConfig _cfg;
    BOOL _editing;
    BOOL _selected;
    UITouch* _activeTouch;
    CGPoint _dragOffset;
    Uint8 _hatMask;
}

- (instancetype)initWithControlId:(int)ctlId {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        _ctlId = ctlId;
        _hatMask = SDL_HAT_CENTERED;
        self.multipleTouchEnabled = NO;
        self.exclusiveTouch = YES;
        self.backgroundColor = [UIColor colorWithWhite:0.07 alpha:0.46];
        self.layer.borderWidth = 1.5;
        self.layer.shadowOpacity = 0.0f;
        self.layer.shadowRadius = 0.0f;
        self.layer.masksToBounds = YES;

        NSArray<NSString*>* glyphs = @[@"▲", @"▼", @"◄", @"►"];
        for (int i = 0; i < 4; ++i) {
            UILabel* l = [[UILabel alloc] initWithFrame:CGRectZero];
            l.text = glyphs[i];
            l.textAlignment = NSTextAlignmentCenter;
            l.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
            l.textColor = [UIColor colorWithWhite:0.92 alpha:0.90];
            l.userInteractionEnabled = NO;
            [self addSubview:l];
            _arrows[i] = l;
        }
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat minDim = std::min(w, h);
    self.layer.cornerRadius = (_cfg.shape == 0) ? (minDim * 0.5) : std::min((CGFloat)16.0, minDim * 0.24);
    CGFloat cw = w / 3.0;
    CGFloat ch = h / 3.0;
    _arrows[0].frame = CGRectMake(cw, 0, cw, ch);        // Up
    _arrows[1].frame = CGRectMake(cw, ch * 2.0, cw, ch); // Down
    _arrows[2].frame = CGRectMake(0, ch, cw, ch);        // Left
    _arrows[3].frame = CGRectMake(cw * 2.0, ch, cw, ch); // Right
}

- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)selected editing:(BOOL)editing {
    _cfg = cfg;
    _selected = selected;
    _editing = editing;

    self.hidden = (!editing && cfg.hidden);
    self.alpha = (editing && cfg.hidden) ? 0.24 : cfg.itemAlpha;

    UIColor* accent = hueColor(cfg.accentHue, 1.0);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.layer.borderColor = (editing && selected)
        ? [UIColor whiteColor].CGColor
        : [accent colorWithAlphaComponent:0.75].CGColor;
    self.layer.borderWidth = (editing && selected) ? 2.2 : 1.5;
    [CATransaction commit];
    [self setNeedsLayout];
}

- (void)applyHatMask:(Uint8)mask {
    if (_hatMask == mask) return;
    _hatMask = mask;
    vpadSetHat(mask);
    vpadSetButton(11, (mask & SDL_HAT_UP) != 0);
    vpadSetButton(12, (mask & SDL_HAT_DOWN) != 0);
    vpadSetButton(13, (mask & SDL_HAT_LEFT) != 0);
    vpadSetButton(14, (mask & SDL_HAT_RIGHT) != 0);

    UIColor* hi = hueColor(_cfg.accentHue, 1.0);
    UIColor* lo = [UIColor colorWithWhite:0.90 alpha:0.85];
    _arrows[0].textColor = (mask & SDL_HAT_UP)    ? hi : lo;
    _arrows[1].textColor = (mask & SDL_HAT_DOWN)  ? hi : lo;
    _arrows[2].textColor = (mask & SDL_HAT_LEFT)  ? hi : lo;
    _arrows[3].textColor = (mask & SDL_HAT_RIGHT) ? hi : lo;
}

- (void)resetHat {
    _activeTouch = nil;
    [self applyHatMask:SDL_HAT_CENTERED];
}

- (void)updateHatForPoint:(CGPoint)pt {
    CGFloat cx = self.bounds.size.width * 0.5;
    CGFloat cy = self.bounds.size.height * 0.5;
    CGFloat dx = pt.x - cx;
    CGFloat dy = pt.y - cy;
    CGFloat dz = std::min(cx, cy) * 0.22;
    if (std::hypot(dx, dy) < dz) {
        [self applyHatMask:SDL_HAT_CENTERED];
        return;
    }
    Uint8 mask = SDL_HAT_CENTERED;
    if (dy < -dz * 0.7) mask |= SDL_HAT_UP;
    else if (dy > dz * 0.7) mask |= SDL_HAT_DOWN;
    if (dx < -dz * 0.7) mask |= SDL_HAT_LEFT;
    else if (dx > dz * 0.7) mask |= SDL_HAT_RIGHT;
    [self applyHatMask:mask];
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    UITouch* t = [touches anyObject];
    if (!t) return;
    if (_editing) {
        [self.editDelegate vpadControlSelected:_ctlId];
        if (!_cfg.locked && self.superview) {
            CGPoint pt = [t locationInView:self.superview];
            _dragOffset = CGPointMake(self.center.x - pt.x, self.center.y - pt.y);
            _activeTouch = t;
        }
        return;
    }
    _activeTouch = t;
    [self updateHatForPoint:[t locationInView:self]];
    [[NarutoGameRumbleBridge shared] tapLight];
}

- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if (!_activeTouch || ![touches containsObject:_activeTouch]) return;
    if (_editing) {
        if (!_cfg.locked && self.superview) {
            CGPoint pt = [_activeTouch locationInView:self.superview];
            [self.editDelegate vpadControl:_ctlId movedToPointInContainer:CGPointMake(pt.x + _dragOffset.x, pt.y + _dragOffset.y)];
        }
        return;
    }
    [self updateHatForPoint:[_activeTouch locationInView:self]];
}

- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if (_activeTouch && ![touches containsObject:_activeTouch]) return;
    if (_editing) {
        _activeTouch = nil;
        return;
    }
    [self resetHat];
}

- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self touchesEnded:touches withEvent:event];
}

@end

// ============================================================================
// Studio Controller (Clean 3B Top Pill: PAD | EDIT, Full Customizer in EDIT mode)
// ============================================================================
@interface NarutoVPadStudioController : NSObject <NarutoVPadEditDelegate>
@property (nonatomic, strong) NarutoVPadPassThroughView* containerView;
@property (nonatomic, strong) NarutoVPadPassThroughView* controlsLayer;
@property (nonatomic, strong) NarutoCameraPadView* cameraPadView;
@property (nonatomic, strong) NarutoEditGridView* editGridView;
@property (nonatomic, strong) UIView* topToolbar;
@property (nonatomic, strong) UIButton* toggleBtn;
@property (nonatomic, strong) UIButton* studioBtn;
@property (nonatomic, strong) UIView* studioPanel;
@property (nonatomic, strong) UIButton* ctlPickerBtn;
@property (nonatomic, strong) UIButton* bindBtn;
@property (nonatomic, strong) UIButton* shapeBtn;
@property (nonatomic, strong) UIButton* colorBtn;
@property (nonatomic, strong) UILabel* infoLbl;
@property (nonatomic, strong) UIButton* toggleModeBtn;
@property (nonatomic, strong) UIButton* hideCtlBtn;
@property (nonatomic, strong) UIButton* lockCtlBtn;
@property (nonatomic, strong) UIButton* snapBtn;
@property (nonatomic, strong) UIButton* dynStickBtn;
@property (nonatomic, strong) UIButton* camSwipeBtn;
@property (nonatomic, strong) UIButton* hapticBtn;
@property (nonatomic, strong) UISlider* scaleSlider;
@property (nonatomic, strong) UISlider* itemAlphaSlider;
@property (nonatomic, strong) UISlider* masterAlphaSlider;
@property (nonatomic, strong) UISlider* deadzoneSlider;
@property (nonatomic, assign) int selectedCtl;
+ (instancetype)shared;
- (void)installIfNeeded;
@end

@implementation NarutoVPadStudioController {
    UIView* _views[VPAD_CTL_COUNT];
    CGSize _baseSizes[VPAD_CTL_COUNT];
}

+ (instancetype)shared {
    static NarutoVPadStudioController* inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[NarutoVPadStudioController alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        {
            VPadLockGuard lock(g_vpadMtx);
            loadAllLocked();
        }
        _selectedCtl = VPAD_CTL_LT;
        _baseSizes[VPAD_CTL_LSTICK] = CGSizeMake(124, 124);
        _baseSizes[VPAD_CTL_RSTICK] = CGSizeMake(112, 112);
        _baseSizes[VPAD_CTL_DPAD]   = CGSizeMake(108, 108);
        _baseSizes[VPAD_CTL_A]      = CGSizeMake(54, 54);
        _baseSizes[VPAD_CTL_B]      = CGSizeMake(54, 54);
        _baseSizes[VPAD_CTL_X]      = CGSizeMake(54, 54);
        _baseSizes[VPAD_CTL_Y]      = CGSizeMake(54, 54);
        _baseSizes[VPAD_CTL_LB]     = CGSizeMake(62, 32);
        _baseSizes[VPAD_CTL_RB]     = CGSizeMake(62, 32);
        _baseSizes[VPAD_CTL_LT]     = CGSizeMake(66, 36);
        _baseSizes[VPAD_CTL_RT]     = CGSizeMake(66, 36);
        _baseSizes[VPAD_CTL_L3]     = CGSizeMake(42, 30);
        _baseSizes[VPAD_CTL_R3]     = CGSizeMake(42, 30);
        _baseSizes[VPAD_CTL_START]  = CGSizeMake(56, 26);
        _baseSizes[VPAD_CTL_BACK]   = CGSizeMake(56, 26);

        [self buildUI];

        NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(onSystemLayoutEvent:) name:UIDeviceOrientationDidChangeNotification object:nil];
        [nc addObserver:self selector:@selector(onSystemLayoutEvent:) name:GCControllerDidConnectNotification object:nil];
        [nc addObserver:self selector:@selector(onSystemLayoutEvent:) name:GCControllerDidDisconnectNotification object:nil];
        [nc addObserver:self selector:@selector(onAppResignOrBackground:) name:UIApplicationWillResignActiveNotification object:nil];
        [nc addObserver:self selector:@selector(onAppResignOrBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    }
    return self;
}

- (void)onSystemLayoutEvent:(NSNotification*)note {
    (void)note;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self refreshAll];
    });
}

- (void)onAppResignOrBackground:(NSNotification*)note {
    (void)note;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self releaseAllControls];
    });
}

- (UIButton*)makePill:(NSString*)title frame:(CGRect)frame color:(UIColor*)color action:(SEL)sel compact:(BOOL)compact {
    UIButton* b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = frame;
    b.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.86];
    b.layer.cornerRadius = compact ? 8.0 : 7.0;
    b.layer.borderWidth = 1.0;
    b.layer.borderColor = [color colorWithAlphaComponent:0.75].CGColor;
    b.titleLabel.font = [UIFont monospacedSystemFontOfSize:(compact ? 9.5 : 10.0) weight:UIFontWeightBold];
    b.titleLabel.adjustsFontSizeToFitWidth = YES;
    b.titleLabel.minimumScaleFactor = 0.7;
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:color forState:UIControlStateNormal];
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)buildUI {
    CGRect initFrame = [[UIScreen mainScreen] bounds];
    self.containerView = [[NarutoVPadPassThroughView alloc] initWithFrame:initFrame];
    self.containerView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.containerView.backgroundColor = [UIColor clearColor];

    self.cameraPadView = [[NarutoCameraPadView alloc] initWithFrame:initFrame];
    self.cameraPadView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.containerView addSubview:self.cameraPadView];

    self.editGridView = [[NarutoEditGridView alloc] initWithFrame:initFrame];
    self.editGridView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.editGridView.hidden = YES;
    [self.containerView addSubview:self.editGridView];

    self.controlsLayer = [[NarutoVPadPassThroughView alloc] initWithFrame:initFrame];
    self.controlsLayer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.controlsLayer.backgroundColor = [UIColor clearColor];
    [self.containerView addSubview:self.controlsLayer];

    NarutoCustomStick* ls = [[NarutoCustomStick alloc] initWithControlId:VPAD_CTL_LSTICK axisX:0 axisY:1];
    ls.editDelegate = self;
    _views[VPAD_CTL_LSTICK] = ls;

    NarutoCustomStick* rs = [[NarutoCustomStick alloc] initWithControlId:VPAD_CTL_RSTICK axisX:2 axisY:3];
    rs.editDelegate = self;
    _views[VPAD_CTL_RSTICK] = rs;

    NarutoCustomDpad* dp = [[NarutoCustomDpad alloc] initWithControlId:VPAD_CTL_DPAD];
    dp.editDelegate = self;
    _views[VPAD_CTL_DPAD] = dp;

    for (int i = VPAD_CTL_A; i < VPAD_CTL_COUNT; ++i) {
        NarutoCustomButton* btn = [[NarutoCustomButton alloc] initWithControlId:i];
        btn.editDelegate = self;
        _views[i] = btn;
    }
    for (int i = 0; i < VPAD_CTL_COUNT; ++i) {
        [self.controlsLayer addSubview:_views[i]];
    }

    // Clean 3B Compact Toolbar: PAD | EDIT only
    self.topToolbar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 84, 22)];
    self.topToolbar.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.72];
    self.topToolbar.layer.cornerRadius = 11.0;
    self.topToolbar.layer.borderWidth = 1.0;
    self.topToolbar.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;

    self.toggleBtn = [self makePill:@"PAD"  frame:CGRectMake(2,  1, 38, 20)
                              color:[UIColor colorWithWhite:0.94 alpha:0.95] action:@selector(onTogglePad) compact:YES];
    self.studioBtn = [self makePill:@"EDIT" frame:CGRectMake(42, 1, 40, 20)
                              color:hueColor(0, 0.96) action:@selector(onToggleStudio) compact:YES];
    [self.topToolbar addSubview:self.toggleBtn];
    [self.topToolbar addSubview:self.studioBtn];
    [self.containerView addSubview:self.topToolbar];

    // Full multi-row Studio Customizer bar
    CGFloat pw = 620, ph = 112;
    self.studioPanel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, pw, ph)];
    self.studioPanel.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.94];
    self.studioPanel.layer.cornerRadius = 12;
    self.studioPanel.layer.borderWidth = 1.5;
    self.studioPanel.layer.borderColor = hueColor(0, 0.9).CGColor;
    self.studioPanel.hidden = YES;

    // Row 1 (y = 8)
    self.ctlPickerBtn = [self makePill:@"Ctl: LT"   frame:CGRectMake(8,   8, 84, 26)
                                 color:[UIColor yellowColor] action:@selector(onCycleControl) compact:NO];
    self.bindBtn      = [self makePill:@"Bind: LT"  frame:CGRectMake(98,  8, 96, 26)
                                 color:[UIColor orangeColor] action:@selector(onCycleAction) compact:NO];
    self.shapeBtn     = [self makePill:@"Shape:Rnd" frame:CGRectMake(200, 8, 86, 26)
                                 color:[UIColor whiteColor] action:@selector(onCycleShape) compact:NO];
    self.colorBtn     = [self makePill:@"Color"     frame:CGRectMake(292, 8, 68, 26)
                                 color:[UIColor greenColor] action:@selector(onCycleColor) compact:NO];
    self.infoLbl = [[UILabel alloc] initWithFrame:CGRectMake(368, 8, 244, 26)];
    self.infoLbl.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    self.infoLbl.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightMedium];
    self.infoLbl.textAlignment = NSTextAlignmentRight;
    self.infoLbl.text = @"Drag item • Tap to edit";

    // Row 2 (y = 40) — 8 pills cleanly spaced across 620pt
    self.toggleModeBtn = [self makePill:@"Hyb:OFF"  frame:CGRectMake(8,   40, 74, 26)
                                  color:[UIColor whiteColor] action:@selector(onToggleMode) compact:NO];
    self.hideCtlBtn    = [self makePill:@"Show:YES" frame:CGRectMake(87,  40, 72, 26)
                                  color:[UIColor whiteColor] action:@selector(onToggleHideCtl) compact:NO];
    self.lockCtlBtn    = [self makePill:@"Lock:NO"  frame:CGRectMake(164, 40, 68, 26)
                                  color:[UIColor whiteColor] action:@selector(onToggleLockCtl) compact:NO];
    self.snapBtn       = [self makePill:@"Grid:ON"  frame:CGRectMake(237, 40, 66, 26)
                                  color:[UIColor cyanColor] action:@selector(onToggleSnap) compact:NO];
    self.dynStickBtn   = [self makePill:@"Stk:STAT" frame:CGRectMake(308, 40, 76, 26)
                                  color:[UIColor cyanColor] action:@selector(onToggleDynStick) compact:NO];
    self.camSwipeBtn   = [self makePill:@"Cam:SWP"  frame:CGRectMake(389, 40, 76, 26)
                                  color:[UIColor cyanColor] action:@selector(onToggleCamSwipe) compact:NO];
    self.hapticBtn     = [self makePill:@"Vib:ON"   frame:CGRectMake(470, 40, 64, 26)
                                  color:[UIColor greenColor] action:@selector(onToggleHaptic) compact:NO];
    UIButton* resetBtn = [self makePill:@"Reset"    frame:CGRectMake(539, 40, 73, 26)
                                  color:[UIColor colorWithRed:1.0 green:0.45 blue:0.45 alpha:1.0]
                                 action:@selector(onResetProfile) compact:NO];

    // Row 3 (y = 74)
    UILabel* lSz = [[UILabel alloc] initWithFrame:CGRectMake(10, 76, 30, 22)];
    lSz.text = @"Sz"; lSz.textColor = [UIColor whiteColor]; lSz.font = [UIFont boldSystemFontOfSize:10];
    self.scaleSlider = [[UISlider alloc] initWithFrame:CGRectMake(38, 72, 92, 30)];
    self.scaleSlider.minimumValue = 0.45f; self.scaleSlider.maximumValue = 2.0f;
    [self.scaleSlider addTarget:self action:@selector(onScaleChanged:) forControlEvents:UIControlEventValueChanged];

    UILabel* lIA = [[UILabel alloc] initWithFrame:CGRectMake(136, 76, 32, 22)];
    lIA.text = @"B-Op"; lIA.textColor = [UIColor whiteColor]; lIA.font = [UIFont boldSystemFontOfSize:10];
    self.itemAlphaSlider = [[UISlider alloc] initWithFrame:CGRectMake(166, 72, 86, 30)];
    self.itemAlphaSlider.minimumValue = 0.15f; self.itemAlphaSlider.maximumValue = 1.0f;
    [self.itemAlphaSlider addTarget:self action:@selector(onItemAlphaChanged:) forControlEvents:UIControlEventValueChanged];

    UILabel* lMA = [[UILabel alloc] initWithFrame:CGRectMake(258, 76, 34, 22)];
    lMA.text = @"All"; lMA.textColor = [UIColor whiteColor]; lMA.font = [UIFont boldSystemFontOfSize:10];
    self.masterAlphaSlider = [[UISlider alloc] initWithFrame:CGRectMake(286, 72, 86, 30)];
    self.masterAlphaSlider.minimumValue = 0.15f; self.masterAlphaSlider.maximumValue = 1.0f;
    [self.masterAlphaSlider addTarget:self action:@selector(onMasterAlphaChanged:) forControlEvents:UIControlEventValueChanged];

    UILabel* lDZ = [[UILabel alloc] initWithFrame:CGRectMake(378, 76, 26, 22)];
    lDZ.text = @"DZ"; lDZ.textColor = [UIColor whiteColor]; lDZ.font = [UIFont boldSystemFontOfSize:10];
    self.deadzoneSlider = [[UISlider alloc] initWithFrame:CGRectMake(402, 72, 86, 30)];
    self.deadzoneSlider.minimumValue = 0.0f; self.deadzoneSlider.maximumValue = 0.35f;
    [self.deadzoneSlider addTarget:self action:@selector(onDeadzoneChanged:) forControlEvents:UIControlEventValueChanged];

    UIButton* saveBtn = [self makePill:@"Save & Exit" frame:CGRectMake(496, 74, 116, 28)
                                 color:[UIColor greenColor] action:@selector(onSaveAndExit) compact:NO];

    for (UIView* sub in @[
        self.ctlPickerBtn, self.bindBtn, self.shapeBtn, self.colorBtn, self.infoLbl,
        self.toggleModeBtn, self.hideCtlBtn, self.lockCtlBtn,
        self.snapBtn, self.dynStickBtn, self.camSwipeBtn, self.hapticBtn, resetBtn,
        lSz, self.scaleSlider, lIA, self.itemAlphaSlider, lMA, self.masterAlphaSlider,
        lDZ, self.deadzoneSlider, saveBtn
    ]) {
        [self.studioPanel addSubview:sub];
    }

    [self.containerView addSubview:self.studioPanel];
    [self syncControlsToSelected];
    [self refreshAll];
}

- (void)vpadControlSelected:(int)ctlId {
    if (ctlId < 0 || ctlId >= VPAD_CTL_COUNT) return;
    self.selectedCtl = ctlId;
    [self syncControlsToSelected];
    [self refreshAll];
}

- (void)vpadControl:(int)ctlId movedToPointInContainer:(CGPoint)pt {
    if (ctlId < 0 || ctlId >= VPAD_CTL_COUNT) return;
    CGFloat w = std::max((CGFloat)1.0, self.containerView.bounds.size.width);
    CGFloat h = std::max((CGFloat)1.0, self.containerView.bounds.size.height);
    CGFloat nx = std::clamp(pt.x / w, (CGFloat)0.03, (CGFloat)0.97);
    CGFloat ny = std::clamp(pt.y / h, (CGFloat)0.03, (CGFloat)0.96);
    {
        VPadLockGuard lock(g_vpadMtx);
        VPadProfile& p = activeProfileLocked();
        if (p.snapToGrid && p.gridStep > 0.001) {
            nx = std::round(nx / p.gridStep) * p.gridStep;
            ny = std::round(ny / p.gridStep) * p.gridStep;
        }
        p.items[ctlId].nx = std::clamp(nx, (CGFloat)0.03, (CGFloat)0.97);
        p.items[ctlId].ny = std::clamp(ny, (CGFloat)0.03, (CGFloat)0.96);
    }
    self.selectedCtl = ctlId;
    [self syncControlsToSelected];
    [self refreshAll];
}

- (void)releaseAllControls {
    [[NarutoGameRumbleBridge shared] stopImmediate];
    [self.cameraPadView resetCameraPad];
    for (int i = 0; i < VPAD_CTL_COUNT; ++i) {
        if ([_views[i] isKindOfClass:[NarutoCustomButton class]]) {
            [(NarutoCustomButton*)_views[i] forceRelease];
        } else if ([_views[i] isKindOfClass:[NarutoCustomStick class]]) {
            [(NarutoCustomStick*)_views[i] resetStick];
        } else if ([_views[i] isKindOfClass:[NarutoCustomDpad class]]) {
            [(NarutoCustomDpad*)_views[i] resetHat];
        }
    }
}

- (void)syncControlsToSelected {
    VPadLockGuard lock(g_vpadMtx);
    const VPadProfile& p = activeProfileLocked();
    int cIdx = std::clamp(self.selectedCtl, 0, (int)VPAD_CTL_COUNT - 1);
    const VPadItemConfig& ic = p.items[cIdx];

    [self.toggleBtn setTitle:(p.enabled ? @"PAD" : @"OFF") forState:UIControlStateNormal];
    [self.ctlPickerBtn setTitle:[NSString stringWithFormat:@"Ctl: %@", [@(controlName(cIdx)) uppercaseString]]
                       forState:UIControlStateNormal];
    if (cIdx >= VPAD_CTL_A) {
        self.bindBtn.enabled = YES;
        [self.bindBtn setTitle:[NSString stringWithFormat:@"Bind: %@", actionLabel(ic.action)]
                      forState:UIControlStateNormal];
    } else {
        self.bindBtn.enabled = NO;
        [self.bindBtn setTitle:@"Axis/Hat" forState:UIControlStateNormal];
    }

    [self.shapeBtn setTitle:(ic.shape == 0 ? @"Shape:Rnd" : @"Shape:Box") forState:UIControlStateNormal];
    [self.colorBtn setTitleColor:hueColor(ic.accentHue, 1.0) forState:UIControlStateNormal];
    [self.toggleModeBtn setTitle:(ic.toggleMode ? @"Hyb:ON" : @"Hyb:OFF") forState:UIControlStateNormal];
    [self.toggleModeBtn setTitleColor:(ic.toggleMode ? [UIColor greenColor] : [UIColor whiteColor])
                            forState:UIControlStateNormal];
    [self.hideCtlBtn setTitle:(ic.hidden ? @"Show:NO" : @"Show:YES") forState:UIControlStateNormal];
    [self.lockCtlBtn setTitle:(ic.locked ? @"Lock:YES" : @"Lock:NO") forState:UIControlStateNormal];
    [self.snapBtn setTitle:(p.snapToGrid ? @"Grid:ON" : @"Grid:OFF") forState:UIControlStateNormal];

    NSString* stkLabel = @"Stk:STAT";
    if (p.dynamicLeftStick && p.dynamicRightStick) stkLabel = @"Stk:DYN";
    else if (p.dynamicLeftStick) stkLabel = @"Stk:L-DYN";
    else if (p.dynamicRightStick) stkLabel = @"Stk:R-DYN";
    [self.dynStickBtn setTitle:stkLabel forState:UIControlStateNormal];

    [self.camSwipeBtn setTitle:(p.cameraSwipeEnabled ? @"Cam:SWP" : @"Cam:OFF") forState:UIControlStateNormal];
    [self.camSwipeBtn setTitleColor:(p.cameraSwipeEnabled ? [UIColor cyanColor] : [UIColor colorWithWhite:0.75 alpha:1.0])
                           forState:UIControlStateNormal];
    [self.hapticBtn setTitle:(p.hapticsEnabled ? @"Vib:ON" : @"Vib:OFF") forState:UIControlStateNormal];

    self.scaleSlider.value = (float)ic.scale;
    self.itemAlphaSlider.value = (float)ic.itemAlpha;
    self.masterAlphaSlider.value = (float)p.masterOpacity;
    self.deadzoneSlider.value = (float)p.stickDeadzone;

    self.infoLbl.text = [NSString stringWithFormat:@"%@ • x:%.2f y:%.2f s:%.2f",
                         @(p.name.c_str()), ic.nx, ic.ny, ic.scale];
}

- (void)onTogglePad {
    bool nowOn = true;
    {
        VPadLockGuard lock(g_vpadMtx);
        VPadProfile& p = activeProfileLocked();
        p.enabled = !p.enabled;
        nowOn = p.enabled;
        if (!nowOn) p.editMode = false;
    }
    if (!nowOn) [self releaseAllControls];
    [self.toggleBtn setTitle:(nowOn ? @"PAD" : @"OFF") forState:UIControlStateNormal];
    self.studioPanel.hidden = YES;
    [self.studioBtn setTitle:@"EDIT" forState:UIControlStateNormal];
    [self refreshAll];
}

- (void)onToggleStudio {
    bool nowEdit = false;
    {
        VPadLockGuard lock(g_vpadMtx);
        VPadProfile& p = activeProfileLocked();
        if (!p.enabled) p.enabled = true;
        p.editMode = !p.editMode;
        nowEdit = p.editMode;
    }
    [self releaseAllControls];
    [self.toggleBtn setTitle:@"PAD" forState:UIControlStateNormal];
    self.studioPanel.hidden = !nowEdit;
    [self.studioBtn setTitle:(nowEdit ? @"DONE" : @"EDIT") forState:UIControlStateNormal];
    [self syncControlsToSelected];
    [self refreshAll];
    if (!nowEdit) {
        VPadLockGuard lock(g_vpadMtx);
        saveAllLocked();
    }
}

- (void)onCycleControl {
    self.selectedCtl = (self.selectedCtl + 1) % VPAD_CTL_COUNT;
    [self syncControlsToSelected];
    [self refreshAll];
}

- (void)onCycleAction {
    if (self.selectedCtl < VPAD_CTL_A) return;
    [self releaseAllControls];
    {
        VPadLockGuard lock(g_vpadMtx);
        VPadItemConfig& ic = activeProfileLocked().items[self.selectedCtl];
        int nextAct = ic.action + 1;
        if (nextAct >= VPAD_ACT_COUNT) nextAct = VPAD_ACT_GP_A;
        ic.action = nextAct;
    }
    [self syncControlsToSelected];
    [self refreshAll];
}

- (void)onCycleShape {
    {
        VPadLockGuard lock(g_vpadMtx);
        VPadItemConfig& ic = activeProfileLocked().items[self.selectedCtl];
        ic.shape = (ic.shape == 0) ? 1 : 0;
    }
    [self syncControlsToSelected];
    [self refreshAll];
}

- (void)onCycleColor {
    {
        VPadLockGuard lock(g_vpadMtx);
        VPadItemConfig& ic = activeProfileLocked().items[self.selectedCtl];
        ic.accentHue = (ic.accentHue + 1) % 6;
    }
    [self syncControlsToSelected];
    [self refreshAll];
}

- (void)onToggleMode {
    [self releaseAllControls];
    {
        VPadLockGuard lock(g_vpadMtx);
        VPadItemConfig& ic = activeProfileLocked().items[self.selectedCtl];
        ic.toggleMode = !ic.toggleMode;
    }
    [self syncControlsToSelected];
    [self refreshAll];
}

- (void)onToggleHideCtl {
    {
        VPadLockGuard lock(g_vpadMtx);
        VPadItemConfig& ic = activeProfileLocked().items[self.selectedCtl];
        ic.hidden = !ic.hidden;
    }
    [self syncControlsToSelected];
    [self refreshAll];
}

- (void)onToggleLockCtl {
    {
        VPadLockGuard lock(g_vpadMtx);
        VPadItemConfig& ic = activeProfileLocked().items[self.selectedCtl];
        ic.locked = !ic.locked;
    }
    [self syncControlsToSelected];
    [self refreshAll];
}

- (void)onToggleSnap {
    {
        VPadLockGuard lock(g_vpadMtx);
        activeProfileLocked().snapToGrid = !activeProfileLocked().snapToGrid;
    }
    [self syncControlsToSelected];
    [self refreshAll];
}

- (void)onToggleDynStick {
    {
        VPadLockGuard lock(g_vpadMtx);
        VPadProfile& p = activeProfileLocked();
        if (!p.dynamicLeftStick && !p.dynamicRightStick) {
            p.dynamicLeftStick = true;
            p.dynamicRightStick = false;
        } else if (p.dynamicLeftStick && !p.dynamicRightStick) {
            p.dynamicLeftStick = true;
            p.dynamicRightStick = true;
        } else {
            p.dynamicLeftStick = false;
            p.dynamicRightStick = false;
        }
    }
    [self syncControlsToSelected];
}

- (void)onToggleCamSwipe {
    [self.cameraPadView resetCameraPad];
    {
        VPadLockGuard lock(g_vpadMtx);
        activeProfileLocked().cameraSwipeEnabled = !activeProfileLocked().cameraSwipeEnabled;
    }
    [self syncControlsToSelected];
}

- (void)onToggleHaptic {
    bool nowOn = true;
    {
        VPadLockGuard lock(g_vpadMtx);
        activeProfileLocked().hapticsEnabled = !activeProfileLocked().hapticsEnabled;
        nowOn = activeProfileLocked().hapticsEnabled;
    }
    if (!nowOn) {
        [[NarutoGameRumbleBridge shared] stopImmediate];
    }
    [self syncControlsToSelected];
}

- (void)onResetProfile {
    [self releaseAllControls];
    {
        VPadLockGuard lock(g_vpadMtx);
        resetProfileLocked();
        vpadState().profile.editMode = true;
        saveAllLocked();
    }
    [self syncControlsToSelected];
    [self refreshAll];
}

- (void)onScaleChanged:(UISlider*)sender {
    {
        VPadLockGuard lock(g_vpadMtx);
        activeProfileLocked().items[self.selectedCtl].scale =
            std::clamp((CGFloat)sender.value, (CGFloat)0.45, (CGFloat)2.0);
    }
    [self syncControlsToSelected];
    [self refreshAll];
}

- (void)onItemAlphaChanged:(UISlider*)sender {
    {
        VPadLockGuard lock(g_vpadMtx);
        activeProfileLocked().items[self.selectedCtl].itemAlpha =
            std::clamp((CGFloat)sender.value, (CGFloat)0.15, (CGFloat)1.0);
    }
    [self refreshAll];
}

- (void)onMasterAlphaChanged:(UISlider*)sender {
    {
        VPadLockGuard lock(g_vpadMtx);
        activeProfileLocked().masterOpacity =
            std::clamp((CGFloat)sender.value, (CGFloat)0.15, (CGFloat)1.0);
    }
    [self refreshAll];
}

- (void)onDeadzoneChanged:(UISlider*)sender {
    {
        VPadLockGuard lock(g_vpadMtx);
        activeProfileLocked().stickDeadzone =
            std::clamp((CGFloat)sender.value, (CGFloat)0.0, (CGFloat)0.35);
    }
}

- (void)onSaveAndExit {
    {
        VPadLockGuard lock(g_vpadMtx);
        activeProfileLocked().editMode = false;
        saveAllLocked();
    }
    self.studioPanel.hidden = YES;
    [self.studioBtn setTitle:@"EDIT" forState:UIControlStateNormal];
    [self refreshAll];
}

- (void)refreshAll {
    CGFloat w = std::max((CGFloat)1.0, self.containerView.bounds.size.width);
    CGFloat h = std::max((CGFloat)1.0, self.containerView.bounds.size.height);

    UIEdgeInsets safe = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) safe = self.containerView.safeAreaInsets;
    CGFloat topY = std::max((CGFloat)6.0, safe.top + 4.0);
    CGFloat rightX = w - std::max((CGFloat)10.0, safe.right + 6.0);

    self.topToolbar.center = CGPointMake(rightX - 42.0, topY + 11.0);

    CGFloat panelScale = (w < 636.0) ? std::max((CGFloat)0.55, (w - 16.0) / 620.0) : 1.0;
    self.studioPanel.transform = CGAffineTransformMakeScale(panelScale, panelScale);
    self.studioPanel.center = CGPointMake(w * 0.5, topY + 66.0 * panelScale);

    bool enabled = true;
    bool editing = false;
    bool showGrid = false;
    CGFloat masterOp = 0.68;
    VPadItemConfig snapCfg[VPAD_CTL_COUNT];
    {
        VPadLockGuard lock(g_vpadMtx);
        const VPadProfile& p = activeProfileLocked();
        enabled = p.enabled;
        editing = p.editMode;
        showGrid = p.editMode && p.snapToGrid;
        masterOp = p.masterOpacity;
        for (int i = 0; i < VPAD_CTL_COUNT; ++i) snapCfg[i] = p.items[i];
    }

    self.editGridView.hidden = !showGrid;
    if (showGrid) [self.editGridView rebuildGrid];

    bool hideForPhys = (!editing && hasPhysicalGameController());
    self.controlsLayer.hidden = (!enabled || hideForPhys);
    self.controlsLayer.alpha = masterOp;

    for (int i = 0; i < VPAD_CTL_COUNT; ++i) {
        UIView* v = _views[i];
        if (!v) continue;
        const VPadItemConfig& ic = snapCfg[i];
        CGFloat bw = _baseSizes[i].width * ic.scale;
        CGFloat bh = _baseSizes[i].height * ic.scale;
        v.bounds = CGRectMake(0, 0, bw, bh);
        v.center = CGPointMake(ic.nx * w, ic.ny * h);

        BOOL isSel = (i == self.selectedCtl);
        if ([v isKindOfClass:[NarutoCustomButton class]]) {
            [(NarutoCustomButton*)v applyVisualConfig:ic selected:isSel editing:editing];
        } else if ([v isKindOfClass:[NarutoCustomStick class]]) {
            [(NarutoCustomStick*)v applyVisualConfig:ic selected:isSel editing:editing];
        } else if ([v isKindOfClass:[NarutoCustomDpad class]]) {
            [(NarutoCustomDpad*)v applyVisualConfig:ic selected:isSel editing:editing];
        }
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
                    if (win.isKeyWindow && !win.hidden) { targetWin = win; break; }
                }
                if (!targetWin && ws.windows.count > 0) targetWin = ws.windows.firstObject;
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
        UIView* perfOverlay = nil;
        Class perfCls = NSClassFromString(@"NarutoPerfPassthroughView");
        if (perfCls) {
            for (UIView* sub in targetWin.subviews) {
                if ([sub isKindOfClass:perfCls]) {
                    perfOverlay = sub;
                    break;
                }
            }
        }
        if (perfOverlay) {
            [targetWin insertSubview:self.containerView belowSubview:perfOverlay];
        } else {
            [targetWin addSubview:self.containerView];
        }
    }
    ensureSDLVirtualJoystick(false);
    [self refreshAll];
}

- (void)attachWithRetries:(int)remaining {
    [self attachToActiveWindow];
    if (self.containerView.superview != nil || remaining <= 0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self attachWithRetries:(remaining - 1)];
    });
}

- (void)installIfNeeded {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self attachWithRetries:15];
    });
}

@end

extern "C" __attribute__((visibility("default"), used)) void naruto_ios_vpad_init(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[NarutoVPadStudioController shared] installIfNeeded];
    });
}

__attribute__((constructor, used))
static void naruto_ios_vpad_ctor(void) {
    /* Never touch UIKit or C++ globals synchronously inside dyld constructors.
       Wait until UIApplicationMain starts the main runloop. */
    naruto_ios_vpad_init();
}

#endif // TARGET_OS_IPHONE
